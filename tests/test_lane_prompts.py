"""Offline tests: every lane backend renders the same card-scope rule (fork F13, keystone #1003).

Run: python3 tests/test_lane_prompts.py

The read helper prints the rule (`--card <N> --prompt`). The legacy `claude-p`
runner and the Codex lane render it from there; the workflow backend cannot run a
script, so super-board-wave.js repeats it and the last test keeps the copies equal.
Nothing here calls GitHub, Codex or Claude: fake `codex` and halt files live in a
temporary folder.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

BIN = Path(__file__).resolve().parents[1] / 'scripts'
HELPER = BIN / 'super-board-github-read.py'
RUNNER = BIN / 'super-board-run.sh'
LANE = BIN / 'super-board-lane.sh'
WAVE = BIN.parent / 'workflows' / 'super-board-wave.js'
ADVERSARIAL = BIN / 'super-board-adversarial-review.py'
# What the Adversarial step (fork F16) adds to a Review lane prompt; none of it may appear when it is off.
# What Codex as a second Adversarial reviewer (ADR-0008) adds; none of it may appear when it is off.
CODEX_MARKS = ('[reviewer:codex]', 'super-review/adversarial-codex', '--reviewer codex', 'X<n>',
               'replace only that line and keep the other')
CODEX_T3_MARKS = ('target provider codex', 'Codex review ran on codex-cli')
ADVERSARIAL_MARKS = ('.claude/bin/super-board-adversarial-review.py', '[reviewer:gemini]', 'Claude dispute',
                     'super-review/adversarial', 'disputed', 'Exit 23',
                     '--kind review-finding')
# What the T3 backend (#45) adds; none of it may appear under agy-cli.
T3_MARKS = ('T3', 'delegate_task', 'antigravity', 'gemini-4-neon', '--print-request', '--from-result')

FAKE_CODEX = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
Path(os.environ['FAKE_CODEX_PROMPT']).write_text(sys.stdin.read())
output = sys.argv[sys.argv.index('--output-last-message') + 1]
Path(output).write_text(json.dumps({'status': 'failed', 'column': 'Ready', 'detail': 'stub',
                                    'prUrl': None, 'branch': None, 'priorFindings': None, 'note': None}))
'''

FAKE_ISSUE_GH = '''#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if args[:2] == ['issue', 'view']:
    print(json.dumps({'labels': []} if args[args.index('--json') + 1] == 'labels' else {'number': int(args[2]), 'title': 'fixture', 'body': ''}))
else:
    sys.exit('unexpected gh fixture call: ' + str(args))
'''

WAVE_HARNESS = '''
const fs = require('fs')
const [path, cards] = process.argv.slice(1)
const source = fs.readFileSync(path, 'utf8').replace(/^export const meta/m, 'const meta')
const prompts = {}
const agent = async (prompt, options) => {
  prompts[options.label] = prompt
  return { status: 'failed', column: 'QA', detail: 'stub' }
}
const pipeline = async (items, ...stages) => Promise.all(items.map(async (item) => {
  let result = await stages[0](item)
  for (const stage of stages.slice(1)) result = await stage(result, item)
  return result
}))
const wave = new Function('args', 'agent', 'pipeline', 'log', `return (async () => {\\n${source}\\n})()`)
const extra = process.argv[3] ? JSON.parse(process.argv[3]) : {}
wave({ configPath: 'cfg.json', cards: JSON.parse(cards), ...extra }, agent, pipeline, () => {})
  .then(() => console.log(JSON.stringify(prompts)), (e) => { console.error(e.message); process.exit(3) })
'''


def clean_env(**extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith(('SB_', 'SUPER_BOARD_'))}
    env.update(extra)
    return env


def adversarial_rule(backend=None, codex=None):
    with tempfile.TemporaryDirectory() as tmp:
        command = ['python3', str(ADVERSARIAL), '--prompt']
        if backend is not None or codex is not None:
            block = {'enabled': True, **({'backend': backend} if backend else {}), **({'codex': codex} if codex else {})}
            path = Path(tmp) / 'cfg.json'
            path.write_text(json.dumps({'adversarial_reviewer': block}))
            command += ['--config', str(path)]
        result = subprocess.run(command, capture_output=True, text=True, env=clean_env())
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


def card_scope(card):
    result = subprocess.run(['python3', str(HELPER), '--card', str(card), '--prompt'],
                            capture_output=True, text=True, env=clean_env())
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


class HelperPrintsTheRule(unittest.TestCase):
    def test_rule_names_the_card_and_both_exit_codes(self):
        rule = card_scope(808)
        self.assertIn('--card 808', rule)
        self.assertIn('Exit 77', rule)
        self.assertIn('only card #808 halted', rule)
        self.assertIn('"card-halt:"', rule)
        self.assertIn('Exit 79 still halts the run', rule)

    def test_prompt_without_a_card_is_refused(self):
        result = subprocess.run(['python3', str(HELPER), '--prompt'], capture_output=True, text=True, env=clean_env())
        self.assertNotEqual(result.returncode, 0)


class LegacyRunnerPrompt(unittest.TestCase):
    """The `claude-p` worker prompt, rendered by the runner's own lane_prompt()."""

    def render(self, lane):
        card = json.dumps([{'number': 808, 'status': 'Ready', 'labels': [], 'lane': lane}])
        result = subprocess.run(['bash', '-c', 'SB_LIB_ONLY=1 . "$1"; lane_prompt "$2" 808 "$3"', '_', str(RUNNER), lane, card],
                                capture_output=True, text=True, env=clean_env())
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_every_lane_prompt_carries_the_card_scope_rule(self):
        for lane, skill in (('build', 'super-build'), ('qa', 'super-qa'), ('review', 'super-review')):
            with self.subTest(lane=lane):
                prompt = self.render(lane)
                self.assertIn(card_scope(808), prompt)
                self.assertIn(f'Run {skill} on issue #808', prompt)

    def test_unknown_lane_renders_nothing(self):
        result = subprocess.run(['bash', '-c', 'SB_LIB_ONLY=1 . "$1"; lane_prompt nope 808 "[]"', '_', str(RUNNER)],
                                capture_output=True, text=True, env=clean_env())
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')


def item(number, status='Ready'):
    return {'id': f'I{number}', 'status': status, 'labels': [],
            'content': {'type': 'Issue', 'number': number, 'title': f'card {number}', 'assignees': []}}


class LegacyRunnerSkipsHaltedCard(unittest.TestCase):
    """Without the skip, the reaper frees the claim and the runner redispatches the halted card every tick."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.halt = Path(self.tmp.name) / 'github-halt.json'

    def top_card(self):
        items = json.dumps({'items': [item(808), item(809)]})
        script = ('SB_LIB_ONLY=1 . "$1"; issue_is_open() { return 0; }; PROJECT_ITEMS_JSON=$2; '
                  'top_card_in_column Ready; echo "TOP=$TOP_ISSUE"')
        result = subprocess.run(['bash', '-c', script, '_', str(RUNNER), items], capture_output=True, text=True,
                                env=clean_env(SB_GITHUB_HALT_FILE=str(self.halt)))
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip().splitlines()[-1]

    def test_card_halted_card_is_passed_over(self):
        (self.halt.parent / 'github-halt-card-808.json').write_text(json.dumps({'reason': 'HTTP 502'}))
        self.assertEqual(self.top_card(), 'TOP=809')

    def test_without_a_marker_the_top_card_is_first(self):
        self.assertEqual(self.top_card(), 'TOP=808')


class LegacyRunnerLeavesHaltedCardInBuilding(unittest.TestCase):
    """The run-start sweep returns stranded Building cards to Ready; a card-halted one must not move or be written to."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.halt = Path(self.tmp.name) / 'github-halt.json'
        self.calls = Path(self.tmp.name) / 'calls.log'
        self.calls.touch()

    def sweep(self):
        items = json.dumps({'items': [item(808, 'Building'), item(809, 'Building')]})
        script = ('SB_LIB_ONLY=1 . "$1"; BOT_LOGIN=bot; PROJECT_ITEMS_JSON=$2; git() { :; }; '
                  'set_card_status() { echo "MOVE $1 -> $2" >> "$CALLS"; }; '
                  'gh_write_once() { echo "GH $1 $2 $3" >> "$CALLS"; }; '
                  'reclaim_stranded_building')
        result = subprocess.run(['bash', '-c', script, '_', str(RUNNER), items], capture_output=True, text=True,
                                cwd=self.tmp.name,
                                env=clean_env(SB_GITHUB_HALT_FILE=str(self.halt), CALLS=str(self.calls)))
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout, self.calls.read_text().splitlines()

    def test_card_halted_card_stays_in_building(self):
        (self.halt.parent / 'github-halt-card-808.json').write_text(json.dumps({'reason': 'HTTP 502'}))
        out, calls = self.sweep()
        self.assertEqual([c for c in calls if '808' in c], [])
        self.assertIn('MOVE I809 -> Ready', calls)
        self.assertIn('skip #808 — card-halt', out)
        self.assertIn('--resume --card 808', out)

    def test_without_a_marker_every_stranded_card_returns_to_ready(self):
        _, calls = self.sweep()
        self.assertIn('MOVE I808 -> Ready', calls)
        self.assertIn('MOVE I809 -> Ready', calls)


class CodexLanePrompt(unittest.TestCase):
    """The Codex lane end to end, up to `codex exec`; a fake codex saves the prompt it was sent."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = self.root = Path(self.tmp.name) / 'repo'
        subprocess.run(['git', 'init', '-q', str(root)], check=True)
        for skill in ('super-board', 'super-build', 'verification-before-completion', 'code-review'):
            (root / '.agents/skills' / skill).mkdir(parents=True)
            (root / '.agents/skills' / skill / 'SKILL.md').write_text(f'# {skill}\n')
        (root / 'config.json').write_text(json.dumps({'verify_commands': ['true']}))
        fake = Path(self.tmp.name) / 'bin'
        fake.mkdir()
        (fake / 'codex').write_text(FAKE_CODEX)
        (fake / 'codex').chmod(0o755)
        (Path(self.tmp.name) / 'home').mkdir()
        self.prompt = Path(self.tmp.name) / 'prompt.txt'
        self.env = clean_env(PATH=f"{fake}:{os.environ['PATH']}", FAKE_CODEX_PROMPT=str(self.prompt),
                             SB_GITHUB_HALT_FILE=str(Path(self.tmp.name) / 'github-halt.json'),
                             SUPER_BOARD_SKILLS_HOME=str(Path(self.tmp.name) / 'home'))

    def test_build_lane_prompt_carries_the_card_scope_rule(self):
        card = json.dumps({'number': 808, 'status': 'Ready', 'title': 'card', 'labels': ['docs'], 'body': ''})
        result = subprocess.run(['bash', str(LANE), '--backend', 'codex', '--config', 'config.json',
                                 '--card', card, '--lane', 'build', '--codex'],
                                capture_output=True, text=True, env=self.env, cwd=self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['detail'], 'stub')
        self.assertIn(card_scope(808), self.prompt.read_text())


@unittest.skipUnless(shutil.which('node'), 'node is not installed')
class WorkflowLanePromptMatchesTheHelper(unittest.TestCase):
    """super-board-wave.js keeps its own copy (no subprocess in the Workflow runtime); it must not drift."""

    def test_wave_lane_prompt_carries_the_helpers_rule(self):
        cards = json.dumps([{'number': 808, 'status': 'QA', 'title': 'card', 'lane': 'qa', 'labels': []}])
        result = subprocess.run(['node', '-e', WAVE_HARNESS, str(WAVE), cards], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(card_scope(808), json.loads(result.stdout)['qa:#808'])


class RunnerPrintsTheAdversarialRule(unittest.TestCase):
    """One copy of the Review lane's Adversarial step (fork F16), printed by the runner itself."""

    def test_rule_names_the_runner_label_dispute_and_no_self_clear(self):
        rule = adversarial_rule()
        self.assertIn('.claude/bin/super-board-adversarial-review.py', rule)
        self.assertIn('[reviewer:gemini]', rule)
        self.assertIn('Dispute one only with file:line proof', rule)
        self.assertIn('Never set a super-review/adversarial status (-gemini, -codex) yourself', rule)
        self.assertIn('--dispute <that file> --prior adversarial.json', rule)
        self.assertIn('"Claude dispute"', rule)
        self.assertNotIn('needs-you', rule, 'a Claude dispute needs no human (ADR-0006)')
        self.assertIn('Exit 23 = no passing Adversarial review on this head: run the Adversarial step', rule)

    def test_t3_backend_adds_the_child_task_with_the_agy_cli_fallback(self):
        rule = adversarial_rule('t3')
        self.assertTrue(rule.startswith(adversarial_rule() + ' '))
        for part in ('delegate_task', 'provider antigravity', 'model gemini-4-neon', 'thought_level',
                     '--print-request', '--from-result <that file>', 'same --config --pr --head --card --prior',
                     '11 failed open', 'If T3 tools (delegate_task) are not available, run the agy-cli command',
                     '⚠️ T3 tools unavailable — Adversarial review ran on agy-cli'):
            with self.subTest(part=part):
                self.assertIn(part, rule)

    def test_agy_cli_backend_names_no_t3(self):
        for backend in (None, 'agy-cli'):
            with self.subTest(backend=backend):
                rule = adversarial_rule(backend)
                for mark in T3_MARKS:
                    self.assertNotIn(mark, rule)

    def test_codex_adds_its_rule_after_the_gemini_rules(self):
        for backend in (None, 't3'):
            with self.subTest(backend=backend):
                rule = adversarial_rule(backend, codex={'enabled': True})
                self.assertTrue(rule.startswith(adversarial_rule(backend) + ' Codex (adversarial_reviewer.codex.enabled'))
                for mark in CODEX_MARKS:
                    self.assertIn(mark, rule)
                for mark in CODEX_T3_MARKS:
                    self.assertNotIn(mark, rule)

    def test_codex_t3_backend_adds_its_child_task(self):
        rule = adversarial_rule(codex={'enabled': True, 'backend': 't3'})
        self.assertTrue(rule.startswith(adversarial_rule(codex={'enabled': True}) + ' Codex backend t3'))
        for mark in CODEX_T3_MARKS + ('--reviewer codex --print-request', '--reviewer codex --from-result'):
            self.assertIn(mark, rule)

    def test_codex_off_names_none_of_it(self):
        for codex in ({'enabled': False}, {'enabled': False, 'backend': 't3'}):
            with self.subTest(codex=codex):
                rule = adversarial_rule(codex=codex)
                self.assertEqual(rule, adversarial_rule())
                for mark in CODEX_MARKS + CODEX_T3_MARKS:
                    self.assertNotIn(mark, rule)

    def test_unknown_backend_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'cfg.json'
            path.write_text(json.dumps({'adversarial_reviewer': {'backend': 'web'}}))
            result = subprocess.run(['python3', str(ADVERSARIAL), '--prompt', '--config', str(path)],
                                    capture_output=True, text=True, env=clean_env())
        self.assertEqual(result.returncode, 64)


class PreExistingFindingsInTheRule(unittest.TestCase):
    """ADR-0009: the lane rule tells the Reviewer a Pre-existing finding never blocks and is filed."""

    def test_the_rule_files_pre_existing_findings_to_backlog(self):
        rule = adversarial_rule()
        for part in ('pre-existing', 'never blocks', '--kind review-finding', 'bug:review-finding', 'Backlog'):
            with self.subTest(part=part):
                self.assertIn(part, rule)


class AdversarialStepInEveryBackend(unittest.TestCase):
    """Enabled → the Review lane prompt carries the rule; disabled → it names none of it (fork F16)."""

    def assert_off(self, prompt):
        for mark in ADVERSARIAL_MARKS:
            self.assertNotIn(mark, prompt)

    # legacy claude -p
    def legacy(self, lane, config):
        card = json.dumps([{'number': 808, 'status': 'Review', 'labels': [], 'lane': lane}])
        with tempfile.TemporaryDirectory() as tmp:
            env = clean_env()
            if config is not None:
                path = Path(tmp) / 'cfg.json'
                path.write_text(json.dumps(config))
                env['CONFIG_PATH'] = str(path)
            result = subprocess.run(['bash', '-c', 'SB_LIB_ONLY=1 . "$1"; lane_prompt "$2" 808 "$3"', '_', str(RUNNER),
                                     lane, card], capture_output=True, text=True, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_legacy_review_prompt_enabled(self):
        self.assertIn(adversarial_rule(), self.legacy('review', {'adversarial_reviewer': {'enabled': True}}))

    def test_legacy_review_prompt_t3_and_agy_cli(self):
        t3 = self.legacy('review', {'adversarial_reviewer': {'enabled': True, 'backend': 't3'}})
        self.assertIn(adversarial_rule('t3'), t3)
        cli = self.legacy('review', {'adversarial_reviewer': {'enabled': True, 'backend': 'agy-cli'}})
        self.assertIn(adversarial_rule(), cli)
        for mark in T3_MARKS:
            self.assertNotIn(mark, cli)

    def test_legacy_prompts_disabled_or_other_lanes(self):
        for lane, config in (('review', None), ('review', {}), ('review', {'adversarial_reviewer': {'enabled': False}}),
                             ('build', {'adversarial_reviewer': {'enabled': True}}),
                             ('qa', {'adversarial_reviewer': {'enabled': True}})):
            with self.subTest(lane=lane, config=config):
                self.assert_off(self.legacy(lane, config))

    # run --codex
    def codex(self, lane, config):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            root = tmp / 'repo'
            subprocess.run(['git', 'init', '-q', str(root)], check=True)
            subprocess.run(['python3', str(BIN.parent / 'tests/fixtures/install_worker_skills.py'), str(root)], check=True)
            (tmp / 'config.json').write_text(json.dumps({'verify_commands': ['true'], **config}))
            (tmp / 'bin').mkdir()
            (tmp / 'bin' / 'codex').write_text(FAKE_CODEX)
            (tmp / 'bin' / 'codex').chmod(0o755)
            (tmp / 'bin' / 'gh').write_text(FAKE_ISSUE_GH)
            (tmp / 'bin' / 'gh').chmod(0o755)
            (tmp / 'home').mkdir()
            prompt = tmp / 'prompt.txt'
            env = clean_env(PATH=f"{tmp / 'bin'}:{os.environ['PATH']}", FAKE_CODEX_PROMPT=str(prompt),
                            SB_GITHUB_HALT_FILE=str(tmp / 'github-halt.json'), SUPER_BOARD_SKILLS_HOME=str(tmp / 'home'))
            card = json.dumps({'number': 808, 'status': 'Review' if lane == 'review' else 'Ready', 'title': 'card'})
            result = subprocess.run(['bash', str(LANE), '--backend', 'codex', '--config', str(tmp / 'config.json'),
                                     '--card', card, '--lane', lane, '--codex'],
                                    capture_output=True, text=True, env=env, cwd=root)
            self.assertEqual(result.returncode, 0, result.stderr)
            return prompt.read_text()

    def test_codex_review_prompt_enabled(self):
        self.assertIn(adversarial_rule(), self.codex('review', {'adversarial_reviewer': {'enabled': True}}))

    def test_codex_review_prompt_t3_and_agy_cli(self):
        t3 = self.codex('review', {'adversarial_reviewer': {'enabled': True, 'backend': 't3'}})
        self.assertIn(adversarial_rule('t3'), t3)
        cli = self.codex('review', {'adversarial_reviewer': {'enabled': True, 'backend': 'agy-cli'}})
        for mark in T3_MARKS:
            self.assertNotIn(mark, cli)

    def test_codex_prompts_disabled_or_other_lanes(self):
        for lane, config in (('review', {}), ('review', {'adversarial_reviewer': {'enabled': False}}),
                             ('build', {'adversarial_reviewer': {'enabled': True}})):
            with self.subTest(lane=lane, config=config):
                self.assert_off(self.codex(lane, config))

    # Workflow: no config access, so the orchestrator passes adversarialReviewer
    def wave(self, extra):
        cards = json.dumps([{'number': 808, 'status': 'Review', 'title': 'card', 'lane': 'review', 'labels': []},
                            {'number': 809, 'status': 'QA', 'title': 'card', 'lane': 'qa', 'labels': []}])
        return subprocess.run(['node', '-e', WAVE_HARNESS, str(WAVE), cards, json.dumps(extra)],
                              capture_output=True, text=True)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_review_prompt_enabled_matches_the_runner(self):
        result = self.wave({'adversarialReviewer': True})
        self.assertEqual(result.returncode, 0, result.stderr)
        prompts = json.loads(result.stdout)
        self.assertIn(adversarial_rule(), prompts['review:#808'])
        self.assert_off(prompts['qa:#809'])

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_review_prompt_t3_matches_the_runner(self):
        result = self.wave({'adversarialReviewer': True, 'adversarialBackend': 't3'})
        self.assertEqual(result.returncode, 0, result.stderr)
        prompts = json.loads(result.stdout)
        self.assertIn(adversarial_rule('t3'), prompts['review:#808'])
        self.assert_off(prompts['qa:#809'])
        for mark in T3_MARKS:
            self.assertNotIn(mark, prompts['qa:#809'])

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_review_prompt_agy_cli_names_no_t3(self):
        for extra in ({'adversarialReviewer': True}, {'adversarialReviewer': True, 'adversarialBackend': 'agy-cli'}):
            with self.subTest(extra=extra):
                result = self.wave(extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                review = json.loads(result.stdout)['review:#808']
                self.assertIn(adversarial_rule(), review)
                for mark in T3_MARKS:
                    self.assertNotIn(mark, review)

    def test_legacy_review_prompt_with_codex(self):
        prompt = self.legacy('review', {'adversarial_reviewer': {'enabled': True, 'codex': {'enabled': True}}})
        self.assertIn(adversarial_rule(codex={'enabled': True}), prompt)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_review_prompt_with_codex_matches_the_runner(self):
        cases = (({'adversarialCodex': True}, {'enabled': True}, None),
                 ({'adversarialCodex': True, 'adversarialCodexBackend': 't3'}, {'enabled': True, 'backend': 't3'}, None),
                 ({'adversarialCodex': True, 'adversarialBackend': 't3', 'adversarialCodexBackend': 'codex-cli'},
                  {'enabled': True}, 't3'))
        for extra, codex, backend in cases:
            with self.subTest(extra=extra):
                result = self.wave({'adversarialReviewer': True, **extra})
                self.assertEqual(result.returncode, 0, result.stderr)
                prompts = json.loads(result.stdout)
                self.assertIn(adversarial_rule(backend, codex=codex), prompts['review:#808'])
                for mark in CODEX_MARKS:
                    self.assertNotIn(mark, prompts['qa:#809'])

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_codex_without_the_reviewer_adds_nothing(self):
        result = self.wave({'adversarialReviewer': False, 'adversarialCodex': True, 'adversarialCodexBackend': 't3'})
        self.assertEqual(result.returncode, 0, result.stderr)
        for prompt in json.loads(result.stdout).values():
            for mark in CODEX_MARKS + CODEX_T3_MARKS:
                self.assertNotIn(mark, prompt)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_refuses_bad_codex_args(self):
        for extra in ({'adversarialCodex': 'true'}, {'adversarialCodexBackend': 'web'}):
            with self.subTest(extra=extra):
                result = self.wave({'adversarialReviewer': True, **extra})
                self.assertNotEqual(result.returncode, 0)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_t3_backend_without_the_reviewer_adds_nothing(self):
        result = self.wave({'adversarialReviewer': False, 'adversarialBackend': 't3'})
        self.assertEqual(result.returncode, 0, result.stderr)
        for prompt in json.loads(result.stdout).values():
            self.assert_off(prompt)
            for mark in T3_MARKS:
                self.assertNotIn(mark, prompt)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_refuses_an_unknown_backend(self):
        for value in ('T3', 'cli', True, {'backend': 't3'}):
            with self.subTest(value=value):
                result = self.wave({'adversarialReviewer': True, 'adversarialBackend': value})
                self.assertEqual(result.returncode, 3)
                self.assertIn('adversarialBackend', result.stderr)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_prompts_disabled(self):
        for extra in ({}, {'adversarialReviewer': False}):
            with self.subTest(extra=extra):
                result = self.wave(extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                for prompt in json.loads(result.stdout).values():
                    self.assert_off(prompt)

    @unittest.skipUnless(shutil.which('node'), 'node is not installed')
    def test_wave_refuses_a_non_boolean_flag(self):
        for value in ('false', 'true', 1, {'enabled': False}):
            with self.subTest(value=value):
                result = self.wave({'adversarialReviewer': value})
                self.assertEqual(result.returncode, 3)
                self.assertIn('adversarialReviewer', result.stderr)


if __name__ == '__main__':
    unittest.main()
