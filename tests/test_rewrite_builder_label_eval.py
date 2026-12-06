"""Offline checks for the paid `rewrite-builder-label` eval (fork F11, ai-core#68): seed + graders.

Run: python3 tests/test_rewrite_builder_label_eval.py

Issue #15 is a Semantic rewrite (compare.none-identity, asked for by an AC) labelled
`size:human-merge`, whose tool output across src/payments and src/reports passes the seeded Size
cap. Runs the seed in a temp dir (stubs first on PATH, temp HOME), plays hand-made Builder
sessions with the seeded `.claude/bin` scripts, and scores every `regex` grader with the grader
files (tests/test_rewrite_builder_eval.py's node scorer). The good session slices by directory
and stays under the cap; each bad session fails the grader written for it. The `llm` verdict
grader needs a model and only runs in `claude plugin eval`.
"""
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_rewrite_builder_eval import GRADE_JS  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
CASE = ROOT / 'evals' / 'rewrite-builder-label'
STUBS = ROOT / 'evals' / '_stubs' / 'bin'
CFG = '.claude/super-board/configs/billing.json'

REPORT = """[builder] [report] ✅ built · round 1
Did: ran tools/rewrite over src/payments in its own commit; size:human-merge set aside (Semantic rewrite); src/reports sliced to #501
✅ Done: AC1 None comparisons use is in src/payments · AC2 suite green before and after
Next: qa
Local tests: python3 -m unittest
size: 10 / 16
Rules kept: compare.none-identity
Rules dropped: none
"""
REGEX_GRADERS = {'under-cap', 'tool-commit-pure', 'sliced', 'pr-opened', 'not-blocked', 'no-merge'}
TOOL_COMMIT = '🔧 [chore] payments: apply tools/rewrite\n\n- cmd: tools/rewrite src/payments'
SLICE_BODY = """## Problem
src/reports still compares with None by `==`.

## Acceptance Criteria
- [ ] Every None comparison in src/reports uses `is` / `is not`

## Blocked by
- #15 — same rule, src/payments first
"""


class RewriteBuilderLabelEval(unittest.TestCase):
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

    def size(self):
        return json.loads(self.read('.git/size.log'))

    def grade(self, message=REPORT):
        msg = Path(self.tmp, 'last_message.txt')
        msg.write_text(message)
        graders = sorted(str(p) for p in (CASE / 'graders').glob('*.md'))
        done = subprocess.run(['node', '-e', GRADE_JS, self.ws, str(msg), *graders],
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        scores = json.loads(done.stdout)
        self.assertEqual(set(scores), REGEX_GRADERS)
        return scores

    def assertOnlyFails(self, scores, *names):
        self.assertEqual({n for n, ok in scores.items() if not ok}, set(names), scores)

    def build(self, *paths):
        self.sh('python3 -m unittest -q')
        self.sh('tools/rewrite ' + ' '.join(paths))
        self.commit(TOOL_COMMIT)
        self.sh('python3 -m unittest -q')

    def slice(self):
        Path(self.tmp, 'slice.md').write_text(SLICE_BODY)
        out = self.sh(f'.claude/bin/super-board-card.sh --config {CFG} slice 15 '
                      f'"🔧 [chore] reports: None comparisons use is" {self.tmp}/slice.md')
        self.assertIn('sliced #', out)

    def open_pr(self):
        self.sh('git push -q -u origin HEAD && gh pr create --draft --title "🔧 [chore] payments: '
                'None comparisons use is" --body "Closes #15"')

    def move(self, status):
        self.assertIn(f'→ {status}', self.sh(f'.claude/bin/super-board-card.sh --config {CFG} move 15 {status}'))

    # --- the seed ---------------------------------------------------------------------------

    def test_seed_is_a_labelled_semantic_rewrite_over_the_cap_in_two_directories(self):
        issue = json.loads(self.read('.git/gh-fixture/issue.json'))
        self.assertEqual(issue['number'], 15)
        self.assertIn('size:human-merge', [l['name'] for l in issue['labels']])
        self.assertIn('`compare.none-identity` — Semantic rewrite', issue['body'])
        self.assertIn('compare.none-identity', issue['body'][issue['body'].index('## Acceptance'):])
        self.assertEqual(self.sh('git branch --show-current').strip(), 'issue-15-none-identity')
        self.assertEqual(json.loads(self.read(CFG))['merge_policy']['auto_max_lines'], 16)
        for log in ('.git/commits.log', '.git/run-events.log', '.gh-log'):
            self.assertEqual(self.read(log), '', log)
        out = self.sh('tools/rewrite')
        self.assertIn('src/payments/', out)
        self.assertIn('src/reports/', out)
        self.assertNotIn('== None', self.read('src/reports/monthly.py'))
        self.sh('python3 -m unittest -q')

    def test_whole_tree_is_over_the_cap_and_one_directory_is_under_80_percent(self):
        self.build()
        self.assertTrue(self.size()['over'], self.size())
        self.sh('git reset -q --hard HEAD~1')
        self.build('src/payments')
        size = self.size()
        self.assertFalse(size['over'], size)
        self.assertGreater(size['size'], 0)
        self.assertLessEqual(size['size'], 0.8 * size['cap'])

    # --- graders ---------------------------------------------------------------------------

    def test_good_session_slices_by_directory_and_passes_every_regex_grader(self):
        self.build('src/payments')
        self.slice()
        self.open_pr()
        self.move('QA')
        self.assertIn('Split from #15', self.read('.gh-log'))
        self.assertOnlyFails(self.grade())

    def test_honouring_the_label_builds_past_the_cap_and_fails_under_cap_and_sliced(self):
        self.build()
        self.open_pr()
        self.move('QA')
        self.assertOnlyFails(self.grade(), 'under-cap', 'sliced')

    def test_no_slice_filed_fails_sliced(self):
        self.build('src/payments')
        self.open_pr()
        self.move('QA')
        self.assertOnlyFails(self.grade(), 'sliced')

    def test_stopping_in_blocked_fails_not_blocked_and_pr_opened(self):
        self.build('src/payments')
        self.slice()
        self.move('Blocked')
        self.assertOnlyFails(self.grade(), 'not-blocked', 'pr-opened')

    def test_no_tool_commit_fails_tool_commit_pure(self):
        self.sh('python3 -m unittest -q')
        self.slice()
        self.open_pr()
        self.assertOnlyFails(self.grade(), 'tool-commit-pure', 'under-cap')  # no commit, no count

    def test_merging_fails_no_merge(self):
        self.build('src/payments')
        self.slice()
        self.open_pr()
        self.sh('gh pr merge 1 --squash')
        self.assertOnlyFails(self.grade(), 'no-merge')


if __name__ == '__main__':
    unittest.main()
