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

FAKE_CODEX = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
Path(os.environ['FAKE_CODEX_PROMPT']).write_text(sys.stdin.read())
output = sys.argv[sys.argv.index('--output-last-message') + 1]
Path(output).write_text(json.dumps({'status': 'failed', 'column': 'Ready', 'detail': 'stub',
                                    'prUrl': None, 'branch': None, 'priorFindings': None}))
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
wave({ configPath: 'cfg.json', cards: JSON.parse(cards) }, agent, pipeline, () => {})
  .then(() => console.log(JSON.stringify(prompts)))
'''


def clean_env(**extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith(('SB_', 'SUPER_BOARD_'))}
    env.update(extra)
    return env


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


if __name__ == '__main__':
    unittest.main()
