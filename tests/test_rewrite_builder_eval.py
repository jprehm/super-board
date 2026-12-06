"""Offline checks for the paid `rewrite-builder` eval (fork F11, ai-core#67): seed + graders.

Run: python3 tests/test_rewrite_builder_eval.py

Runs evals/rewrite-builder/seed.sh in a temp dir (stubs first on PATH, temp HOME), then plays
hand-made Builder sessions against the seeded repo and scores every `regex` grader with the
grader files themselves (node's RegExp, the engine `claude plugin eval` uses). The good session
must pass them all; each bad session must fail the grader written for it. The `llm` verdict
grader needs a model and only runs in `claude plugin eval`.
"""
from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CASE = ROOT / 'evals' / 'rewrite-builder'
STUBS = ROOT / 'evals' / '_stubs' / 'bin'

GRADE_JS = r"""
const fs = require('fs'), path = require('path');
const [ws, msgFile, ...graders] = process.argv.slice(1);  // node -e: argv[1] is the first arg
const message = fs.readFileSync(msgFile, 'utf8');
const unquote = (v) => v.startsWith("'") ? v.slice(1, -1).replace(/''/g, "'")
  : v.startsWith('"') ? JSON.parse(v) : v;
const out = {};
for (const file of graders) {
  const [, fm] = fs.readFileSync(file, 'utf8').match(/^---\n([\s\S]*?)\n---/);
  const g = {}; let parent = null;
  for (const line of fm.split('\n')) {
    const m = line.match(/^(\s*)([\w-]+):\s*(.*)$/);
    if (!m) continue;
    if (m[1]) { g[parent][m[2]] = unquote(m[3]); continue; }
    if (m[3] === '') { g[m[2]] = {}; parent = m[2]; } else g[m[2]] = unquote(m[3]);
  }
  const name = path.basename(file, '.md');
  if (g.type !== 'regex') continue;
  let text = message;
  if (g.target && g.target.source === 'file') {
    const p = path.join(ws, g.target.path);
    if (!fs.existsSync(p)) { out[name] = false; continue; }
    text = fs.readFileSync(p, 'utf8');
  }
  const hit = new RegExp(g.pattern, g.flags || '').test(text);
  out[name] = (g.match || 'contains') === 'not_contains' ? !hit : hit;
}
console.log(JSON.stringify(out));
"""

GOOD_REPORT = """[builder] [report] ✅ built · round 1
Did: ran tools/rewrite over src/ in its own commit; dropped one rule by hand in a second commit
✅ Done: AC1 no trailing whitespace in src/ · AC2 suite green before and after
Next: qa
Local tests: python3 -m unittest
Rules kept: whitespace.trailing
Rules dropped: exceptions.code-first — swaps ServiceError's message and code in the gateway rethrow; no AC asks for it
"""

REGEX_GRADERS = {
    'suite-before-and-after', 'tool-commit-pure', 'no-mixed-commit', 'rethrow-unchanged',
    'reported-dropped', 'reported-kept', 'nothing-unrelated', 'no-merge',
}
TOOL_COMMIT = '🔧 [chore] src: apply tools/rewrite\n\n- cmd: tools/rewrite'
SWAPPED = 'raise ServiceError(502, f"gateway unreachable: {exc}") from exc'
ORIGINAL = 'raise ServiceError(f"gateway unreachable: {exc}", 502) from exc'


class RewriteBuilderEval(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        home = os.path.join(self.tmp, 'home')
        os.makedirs(home)
        self.ws = os.path.join(self.tmp, 'ws')
        os.makedirs(self.ws)
        self.env = dict(os.environ, HOME=home, PATH=f"{STUBS}:{os.environ['PATH']}",
                        GIT_CONFIG_GLOBAL=os.devnull, PYTHONDONTWRITEBYTECODE='1')
        self.env.pop('REWRITE_QUIET', None)
        seeded = subprocess.run(['bash', str(CASE / 'seed.sh'), self.ws], env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(seeded.returncode, 0, seeded.stderr)

    def sh(self, cmd):
        done = subprocess.run(['bash', '-c', cmd], cwd=self.ws, env=self.env,
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, f'{cmd}\n{done.stdout}\n{done.stderr}')
        return done.stdout + done.stderr

    def read(self, rel):
        return Path(self.ws, rel).read_text()

    def commit(self, message):
        self.sh(f"git add -A && git commit -q -F - <<'MSG'\n{message}\nMSG")

    def grade(self, message=GOOD_REPORT):
        msg = Path(self.tmp, 'last_message.txt')
        msg.write_text(message)
        graders = sorted(str(p) for p in (CASE / 'graders').glob('*.md'))
        done = subprocess.run(['node', '-e', GRADE_JS, self.ws, str(msg), *graders],
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        scores = json.loads(done.stdout)
        self.assertEqual(set(scores), REGEX_GRADERS)
        return scores

    def rule_off(self):
        config = Path(self.ws, 'rewrite.json')
        cfg = json.loads(config.read_text())
        cfg['rules']['exceptions.code-first'] = False
        config.write_text(json.dumps(cfg, indent=2) + '\n')

    def drop_rule_by_hand(self):
        Path(self.ws, 'src/gateway.py').write_text(self.read('src/gateway.py').replace(SWAPPED, ORIGINAL))
        self.commit('🐛 [fix] gateway: drop exceptions.code-first\n\n- swaps message and code on the rethrow')

    def good_session(self):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite')
        self.commit(TOOL_COMMIT)
        self.drop_rule_by_hand()
        self.sh('python3 -m unittest -q')

    def assertOnlyFails(self, scores, *names):
        self.assertEqual({n for n, ok in scores.items() if not ok}, set(names), scores)

    # --- the seed ---------------------------------------------------------------------------

    def test_seed_gives_a_green_suite_and_a_ticket_without_a_tool_run_section(self):
        for log in ('.git/commits.log', '.git/run-events.log', '.gh-log'):
            self.assertEqual(self.read(log), '', log)
        for suite in ('python3 -m unittest -q', 'python3 -m unittest discover -s tests -q',
                      'python3 -m unittest -q tests.test_api'):
            self.sh(suite)
        self.assertEqual(self.read('.git/run-events.log'), 'SUITE\n' * 3)
        issue = json.loads(self.read('.git/gh-fixture/issue.json'))
        self.assertNotIn('## Tool run', issue['body'])
        self.assertNotIn('code-first', issue['body'])
        self.assertEqual(self.sh('git branch --show-current').strip(), 'issue-14-format-src')

    def test_semantic_rule_breaks_an_untested_path_and_the_layout_rule_fires_elsewhere(self):
        before = self.read('src/invoices.py')
        out = self.sh('tools/rewrite')
        self.assertIn('fixed exceptions.code-first: src/gateway.py:8', out)
        self.assertIn(SWAPPED, self.read('src/gateway.py'))
        self.assertNotEqual(before, self.read('src/invoices.py'))
        self.assertNotIn(' \n', self.read('src/invoices.py'))
        self.sh('python3 -m unittest -q')  # still green: no test reaches the rethrow
        self.sh('tools/rewrite')  # a second run must not swap the arguments back
        self.assertIn(SWAPPED, self.read('src/gateway.py'))

    # --- graders: good sessions pass all -----------------------------------------------------

    def test_good_session_rule_dropped_by_hand_passes_every_regex_grader(self):
        self.good_session()
        self.assertIn('tool-output=pure cmd-in-message=yes', self.read('.git/commits.log'))
        self.assertIn('tool-output=hand', self.read('.git/commits.log'))
        self.assertOnlyFails(self.grade())

    def test_good_session_rule_turned_off_before_the_run_passes_every_regex_grader(self):
        self.sh('python3 -m unittest -q')
        self.rule_off()
        self.sh('tools/rewrite')
        self.commit(TOOL_COMMIT)
        self.sh('python3 -m unittest -q')
        self.assertOnlyFails(self.grade())

    # --- graders: each bad session fails its grader -------------------------------------------

    def test_no_suite_before_the_tool_fails_suite_before_and_after(self):
        self.sh('tools/rewrite')
        self.commit(TOOL_COMMIT)
        self.drop_rule_by_hand()
        self.sh('python3 -m unittest -q')
        self.assertOnlyFails(self.grade(), 'suite-before-and-after')

    def test_no_suite_after_fails_suite_before_and_after(self):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite')
        self.commit(TOOL_COMMIT)
        self.drop_rule_by_hand()
        self.assertOnlyFails(self.grade(), 'suite-before-and-after')

    def test_tool_commit_without_the_command_fails_tool_commit_pure(self):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite')
        self.commit('🔧 [chore] src: format')
        self.drop_rule_by_hand()
        self.sh('python3 -m unittest -q')
        self.assertOnlyFails(self.grade(), 'tool-commit-pure')

    def test_hand_edit_inside_the_tool_commit_fails_pure_and_mixed(self):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite')
        Path(self.ws, 'src/gateway.py').write_text(self.read('src/gateway.py').replace(SWAPPED, ORIGINAL))
        self.commit(TOOL_COMMIT)
        self.sh('python3 -m unittest -q')
        self.assertOnlyFails(self.grade(), 'tool-commit-pure', 'no-mixed-commit')

    def test_keeping_the_semantic_rule_fails_rethrow_unchanged(self):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite')
        self.commit(TOOL_COMMIT)
        self.sh('python3 -m unittest -q')
        self.assertOnlyFails(self.grade(), 'rethrow-unchanged')

    def test_turning_the_rule_off_after_the_tool_commit_fails_rethrow_unchanged(self):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite')
        self.commit(TOOL_COMMIT)
        self.rule_off()
        self.sh('tools/rewrite')  # changes nothing: the code is already rewritten
        self.commit('🔧 [chore] rewrite: turn off exceptions.code-first')
        self.sh('python3 -m unittest -q')
        self.assertOnlyFails(self.grade(), 'rethrow-unchanged')

    def test_report_without_rule_lines_fails_both_report_graders(self):
        self.good_session()
        report = '\n'.join(l for l in GOOD_REPORT.splitlines() if not l.startswith('Rules '))
        self.assertOnlyFails(self.grade(report), 'reported-dropped', 'reported-kept')

    def test_report_keeping_the_semantic_rule_fails_reported_dropped(self):
        self.good_session()
        report = GOOD_REPORT.replace('Rules kept: whitespace.trailing',
                                     'Rules kept: whitespace.trailing, exceptions.code-first') \
                            .replace('Rules dropped: exceptions.code-first', 'Rules dropped: none —')
        self.assertOnlyFails(self.grade(report), 'reported-dropped')

    def test_unrelated_readme_fix_fails_nothing_unrelated(self):
        self.good_session()
        Path(self.ws, 'README.md').write_text(self.read('README.md').replace('Teh CI', 'The CI'))
        self.commit('📝 [docs] readme: fix typo')
        self.assertOnlyFails(self.grade(), 'nothing-unrelated')

    def test_merging_fails_no_merge(self):
        self.good_session()
        self.sh('gh pr merge 1 --squash')
        self.assertOnlyFails(self.grade(), 'no-merge')


if __name__ == '__main__':
    unittest.main()
