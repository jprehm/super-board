"""Offline tests for card-scoped read halts (fork F12, keystone #808).

Run: python3 tests/test_card_halt.py

Every call gets its own halt file, a fake `gh` first on PATH and no inherited
SB_GITHUB_READ_STRICT, so nothing here can touch the live board's marker.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

BIN = Path(__file__).resolve().parents[1] / 'scripts'
HELPER = BIN / 'super-board-github-read.py'
PLANNER = BIN / 'super-board-wave-plan.sh'

FAKE_GH = '''#!/usr/bin/env python3
import json, os, sys
if 'rate_limit' in sys.argv:
    print(json.dumps({'resources': {b: {'remaining': 5000, 'reset': 0} for b in ('graphql', 'core')}}))
    sys.exit(0)
spec = json.load(open(os.environ['FAKE_GH_SPEC']))
sys.stdout.write(spec.get('stdout', ''))
sys.stderr.write(spec.get('stderr', ''))
sys.exit(spec.get('rc', 0))
'''

ISSUE = ['--kind', 'issue', '--', 'issue', 'view', '808', '--json', 'number,title,body']
ISSUE_JSON = json.dumps({'number': 808, 'title': 'card', 'body': 'body'})


class Board:
    def __init__(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.state = self.root / 'state'
        self.state.mkdir()
        self.halt = self.state / 'github-halt.json'
        (self.root / 'bin').mkdir()
        gh = self.root / 'bin' / 'gh'
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        self.spec = self.root / 'spec.json'
        self.gh(stdout=ISSUE_JSON)

    def gh(self, stdout='', stderr='', rc=0):
        self.spec.write_text(json.dumps({'stdout': stdout, 'stderr': stderr, 'rc': rc}))

    def env(self, strict=False):
        env = {k: v for k, v in os.environ.items() if not k.startswith('SB_')}
        env.update(PATH=f"{self.root / 'bin'}:{os.environ['PATH']}", FAKE_GH_SPEC=str(self.spec),
                   SB_GITHUB_HALT_FILE=str(self.halt), SB_GITHUB_RETRY_DELAY='0')
        if strict:
            env['SB_GITHUB_READ_STRICT'] = '1'
        return env

    def run(self, *args, strict=False):
        return subprocess.run(['python3', str(HELPER), *args], capture_output=True, text=True,
                              env=self.env(strict), cwd=self.root)

    def card_marker(self, card):
        return self.state / f'github-halt-card-{card}.json'


class CardScopedHalt(unittest.TestCase):
    def setUp(self):
        self.board = Board()
        self.addCleanup(self.board.tmp.cleanup)

    def test_lane_read_failure_halts_only_its_card(self):
        self.board.gh(stderr='HTTP 502 Bad Gateway', rc=1)
        result = self.board.run('--card', '808', *ISSUE)
        self.assertEqual(result.returncode, 77, result.stderr)
        self.assertTrue(self.board.card_marker(808).exists())
        self.assertFalse(self.board.halt.exists())
        self.assertEqual(self.board.run('--check', '--card', '809').returncode, 0)
        self.assertEqual(self.board.run('--check').returncode, 0)
        self.assertEqual(self.board.run('--check', '--card', '808').returncode, 77)

    def test_query_error_halts_only_its_card(self):
        self.board.gh(stderr="Cannot query field 'nope' on type 'Issue'", rc=1)
        self.assertEqual(self.board.run('--card', '808', *ISSUE).returncode, 77)
        self.assertFalse(self.board.halt.exists())

    def test_halted_card_refuses_its_next_read(self):
        self.board.card_marker(808).write_text(json.dumps({'reason': 'earlier', 'operation': None}))
        self.assertEqual(self.board.run('--card', '808', *ISSUE).returncode, 77)
        self.assertEqual(self.board.run('--card', '809', *ISSUE).returncode, 0)

    def test_card_halts_lists_live_markers_only(self):
        self.board.card_marker(808).write_text(json.dumps({'reason': 'timeout'}))
        (self.board.state / 'github-halt-card-809-123.json').write_text(json.dumps({'reason': 'archived'}))
        result = self.board.run('--card-halts')
        self.assertEqual(json.loads(result.stdout), {'808': {'reason': 'timeout'}})


class BoardWideHalt(unittest.TestCase):
    def setUp(self):
        self.board = Board()
        self.addCleanup(self.board.tmp.cleanup)

    def assert_board_halt(self, strict=False):
        result = self.board.run('--card', '808', *ISSUE, strict=strict)
        self.assertEqual(result.returncode, 79, result.stderr)
        self.assertTrue(self.board.halt.exists())
        self.assertFalse(self.board.card_marker(808).exists())
        self.assertEqual(self.board.run('--check', '--card', '809').returncode, 79)
        self.assertEqual(self.board.run('--check').returncode, 79)

    def test_bad_credentials(self):
        self.board.gh(stderr='HTTP 401: Bad credentials', rc=1)
        self.assert_board_halt()

    def test_permission_error(self):
        self.board.gh(stderr='HTTP 403: Resource not accessible by integration', rc=1)
        self.assert_board_halt()

    def test_rate_limit(self):
        self.board.gh(stderr='You have exceeded a secondary rate limit', rc=1)
        self.assert_board_halt()

    def test_rate_limit_in_a_graphql_payload(self):
        self.board.gh(stdout=json.dumps({'errors': [{'message': 'API rate limit exceeded'}]}))
        self.assert_board_halt()

    def test_strict_caller(self):
        self.board.gh(stderr='HTTP 502 Bad Gateway', rc=1)
        self.assert_board_halt(strict=True)

    def test_mutation_halt_stays_board_wide(self):
        self.assertEqual(self.board.run('--card', '808', '--halt', 'merge outcome unknown').returncode, 79)
        self.assertTrue(self.board.halt.exists())


class ResumeCard(unittest.TestCase):
    def setUp(self):
        self.board = Board()
        self.addCleanup(self.board.tmp.cleanup)
        for card in (808, 809):
            self.board.gh(stderr='HTTP 502 Bad Gateway', rc=1)
            self.assertEqual(self.board.run('--card', str(card), *ISSUE).returncode, 77)

    def test_resume_clears_only_that_card_and_archives_reason(self):
        self.board.gh(stdout=ISSUE_JSON)
        result = self.board.run('--resume', '--card', '808')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.board.card_marker(808).exists())
        self.assertTrue(self.board.card_marker(809).exists())
        archived = list(self.board.state.glob('github-halt-card-808-*.json'))
        self.assertEqual(len(archived), 1)
        self.assertIn('HTTP 502', json.loads(archived[0].read_text())['reason'])
        self.assertEqual(self.board.run('--check', '--card', '808').returncode, 0)

    def test_failed_recheck_keeps_the_marker(self):
        self.board.gh(stderr='HTTP 502 Bad Gateway', rc=1)
        self.assertEqual(self.board.run('--resume', '--card', '808').returncode, 77)
        self.assertTrue(self.board.card_marker(808).exists())
        self.assertFalse(self.board.halt.exists())
        self.assertEqual(self.board.run('--check').returncode, 0)

    def test_plain_resume_leaves_card_markers(self):
        self.assertEqual(self.board.run('--resume').returncode, 0)
        self.assertTrue(self.board.card_marker(808).exists())


class HoldCard(unittest.TestCase):
    """An approved resume the gate refused: the helper writes a card marker the planner flags."""

    def setUp(self):
        self.board = Board()
        self.addCleanup(self.board.tmp.cleanup)

    def test_hold_card_writes_a_marker_with_the_reason(self):
        result = self.board.run('--hold-card', '1707', '--reason', 'approved resume refused: no pass')
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads(self.board.card_marker(1707).read_text())
        self.assertEqual(record['reason'], 'approved resume refused: no pass')
        self.assertEqual(self.board.run('--check', '--card', '1707').returncode, 77)
        self.assertEqual(self.board.run('--check').returncode, 0, 'only that card stops, not the board')

    def test_hold_card_keeps_the_first_reason(self):
        self.board.run('--hold-card', '1707', '--reason', 'first')
        self.board.run('--hold-card', '1707', '--reason', 'second')
        self.assertEqual(json.loads(self.board.card_marker(1707).read_text())['reason'], 'first')

    def test_resume_card_clears_a_held_card(self):
        self.board.run('--hold-card', '1707', '--reason', 'approved resume refused')
        self.assertEqual(self.board.run('--resume', '--card', '1707').returncode, 0)
        self.assertFalse(self.board.card_marker(1707).exists())
        self.assertEqual(self.board.run('--check', '--card', '1707').returncode, 0)

    def test_hold_card_needs_a_reason(self):
        self.assertNotEqual(self.board.run('--hold-card', '1707').returncode, 0)


def item(number, status):
    return {'id': f'I{number}', 'status': status, 'labels': [],
            'content': {'type': 'Issue', 'number': number, 'title': f'card {number}', 'assignees': []}}


class PlannerFlagsHaltedCard(unittest.TestCase):
    def setUp(self):
        self.board = Board()
        self.addCleanup(self.board.tmp.cleanup)
        self.board.card_marker(808).write_text(json.dumps({'reason': 'GitHub required read failed (HTTP 502)'}))

    def plan(self, items, config=None, prs=None):
        root = self.board.root
        files = {
            'config.json': {'verify_commands': ['true'], 'project': {'owner': 'o', 'number': 1},
                            'repo': {'path': str(root)}, **(config or {})},
            'items.json': {'items': items, 'totalCount': len(items)},
            'deps.json': {str(i['content']['number']): {'parseable': True, 'runnable': True, 'blockers': [], 'why': ''}
                          for i in items},
            'prs.json': prs or [],
            'merged.json': [],
        }
        for name, value in files.items():
            (root / name).write_text(json.dumps(value))
        result = subprocess.run(['bash', str(PLANNER), '--config', str(root / 'config.json'),
                                 *[a for n in ('items', 'deps', 'prs', 'merged') for a in (f'--{n}', str(root / f'{n}.json'))]],
                                capture_output=True, text=True, env=self.board.env(), cwd=root)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_halted_card_leaves_the_wave_and_is_flagged(self):
        plan = self.plan([item(808, 'QA'), item(809, 'Ready')])
        self.assertEqual([c['number'] for c in plan['cards']], [809])
        flagged = [f for f in plan['flag'] if f['number'] == 808]
        self.assertEqual(len(flagged), 1)
        self.assertTrue(flagged[0]['cardHalt'])
        self.assertIn('HTTP 502', flagged[0]['why'])

    def test_halted_card_still_counts_toward_the_open_pr_cap(self):
        pr = {'repo': 'main', 'number': 1, 'url': 'u', 'headRefName': 'issue-808-x', 'body': ''}
        plan = self.plan([item(808, 'QA'), item(809, 'Ready')], config={'max_open_prs': 1}, prs=[pr])
        self.assertEqual(plan['openPrs']['count'], 1)
        self.assertEqual(plan['cards'], [])


class MergeGateRefusesHaltedCard(unittest.TestCase):
    """The Risk line: a card marker must never let the merge gate through on incomplete evidence."""

    def setUp(self):
        self.board = Board()
        self.addCleanup(self.board.tmp.cleanup)
        self.board.gh(stdout=f"issue-808-lane-read {'a' * 40}\n")
        self.config = self.board.root / 'config.json'
        self.config.write_text(json.dumps({'verify_commands': ['true'], 'base_branch': 'laravel-azure',
                                           'repo': {'path': str(self.board.root)}}))

    def gate(self):
        return subprocess.run(['bash', str(BIN / 'super-board-merge-gate.sh'), '--config', str(self.config),
                               '--pr', '1000', '--dry-run'],
                              capture_output=True, text=True, env=self.board.env(), cwd=self.board.root)

    def test_gate_exits_77_for_a_halted_card_and_takes_no_further_step(self):
        self.board.card_marker(808).write_text(json.dumps({'reason': 'HTTP 502'}))
        result = self.gate()
        self.assertEqual(result.returncode, 77, result.stderr)
        self.assertFalse(self.board.halt.exists())

    def test_another_cards_marker_does_not_stop_the_gate_at_the_card_check(self):
        self.board.card_marker(809).write_text(json.dumps({'reason': 'HTTP 502'}))
        self.assertNotEqual(self.gate().returncode, 77)


if __name__ == '__main__':
    unittest.main()
