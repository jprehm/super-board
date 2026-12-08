#!/usr/bin/env python3
"""Fork F5: the blocked-by planner (ported from keystone 140cc1420, a96fcd703, fbca1c98f). Stdlib only.

    python3 tests/test_blocked_by_planner.py

- `blocked-by: #32` reads like `blocked-by: 32` (run.md tells lanes to write `#<lower>`).
- A `blocked-by: -` Block comment gates a card only while it sits in Blocked; on a
  Ready card a person dragged back, the issue body governs again.
- An answered 🙋 gate (a trusted `done`, or a newer non-🙋 Block comment) frees a
  Ready card for the Builder. It never approves a merge.
"""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
SCRIPTS = os.path.join(ROOT, 'scripts')

_spec = importlib.util.spec_from_file_location('approval', os.path.join(SCRIPTS, 'super-board-approval.py'))
approval = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(approval)

GATE = '[reviewer] [blocker] 🙋 Your turn\nReason tag: 🙋 needs you · Owner: someone\nblocked-by: -'
AC = '## Acceptance Criteria\n- [ ] it works'


def comment(body, at, login='owner', kind='User', edited=None):
    return {'body': body, 'created_at': at, 'updated_at': edited or at,
            'user': {'login': login, 'type': kind}}


def permission(login):
    return {'owner': 'admin', 'reader': 'read'}.get(login)


def deps(issues, only=''):
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, 'issues.json')
        with open(path, 'w') as stream:
            json.dump(issues, stream)
        args = ['bash', os.path.join(SCRIPTS, 'super-board-deps.sh'), '--from', path]
        if only:
            args += ['--issues', only]
        env = dict(os.environ, SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
        return json.loads(subprocess.run(args, capture_output=True, text=True, env=env, check=True).stdout)


def issue(number, body, comments=(), labels=()):
    return {'number': number, 'title': f'card {number}', 'state': 'OPEN', 'body': body,
            'labels': {'nodes': [{'name': name} for name in labels]}, 'comments': {'nodes': [{'body': c} for c in comments]}}


class HashInBlockedByTest(unittest.TestCase):
    def test_a_leading_hash_reads_as_the_issue_number(self):
        graph = deps([issue(5, AC + '\n## Blocked by\n- None.', ['parked\nblocked-by: #6, #7']), issue(6, AC), issue(7, AC)])
        self.assertTrue(graph['5']['parseable'], graph['5']['why'])
        self.assertEqual(graph['5']['blockers'], [6, 7])

    def test_a_bare_hash_is_still_unparseable(self):
        graph = deps([issue(5, AC + '\n## Blocked by\n- None.', ['parked\nblocked-by: #'])])
        self.assertFalse(graph['5']['parseable'])


class StaleGateDepsTest(unittest.TestCase):
    def test_the_body_reading_is_reported_beside_the_comment(self):
        graph = deps([issue(5, AC + '\n## Blocked by\n- #6', ['creds needed\nblocked-by: -']), issue(6, AC)])
        self.assertTrue(graph['5']['humanGated'])
        self.assertEqual(graph['5']['body'], {'parseable': True, 'blockers': [6], 'openBlockers': [6], 'why': ''})


class GateClearedTest(unittest.TestCase):
    def test_no_gate_is_not_cleared(self):
        self.assertFalse(approval.gate_cleared([comment('hello', '2026-11-15T00:00:00Z')], permission))

    def test_open_gate_is_not_cleared(self):
        self.assertFalse(approval.gate_cleared([comment(GATE, '2026-11-15T00:00:00Z')], permission))

    def test_trusted_done_after_gate_clears_it(self):
        comments = [comment(GATE, '2026-11-15T00:00:00Z'), comment('done', '2026-11-17T00:00:00Z')]
        self.assertTrue(approval.gate_cleared(comments, permission))

    def test_done_before_gate_does_not_clear_it(self):
        comments = [comment('done', '2026-11-14T00:00:00Z'), comment(GATE, '2026-11-15T00:00:00Z')]
        self.assertFalse(approval.gate_cleared(comments, permission))

    def test_done_without_write_access_does_not_clear_it(self):
        comments = [comment(GATE, '2026-11-15T00:00:00Z'), comment('done', '2026-11-17T00:00:00Z', login='reader')]
        self.assertFalse(approval.gate_cleared(comments, permission))

    def test_done_from_a_bot_does_not_clear_it(self):
        comments = [comment(GATE, '2026-11-15T00:00:00Z'), comment('done', '2026-11-17T00:00:00Z', kind='Bot')]
        self.assertFalse(approval.gate_cleared(comments, permission))

    def test_edited_done_does_not_clear_it(self):
        comments = [comment(GATE, '2026-11-15T00:00:00Z'),
                    comment('done', '2026-11-17T00:00:00Z', edited='2026-11-17T01:00:00Z')]
        self.assertFalse(approval.gate_cleared(comments, permission))

    def test_newer_plain_block_comment_clears_it(self):
        decision = '[owner] [decision] ✅ unblocked\nNext: builder\nblocked-by: -'
        comments = [comment(GATE, '2026-11-15T00:00:00Z'), comment(decision, '2026-11-16T00:00:00Z', login='reader')]
        self.assertTrue(approval.gate_cleared(comments, permission))

    def test_newer_gate_reopens_it(self):
        comments = [comment(GATE, '2026-11-15T00:00:00Z'), comment('done', '2026-11-16T00:00:00Z'),
                    comment(GATE, '2026-11-17T00:00:00Z')]
        self.assertFalse(approval.gate_cleared(comments, permission))


class PlannerTest(unittest.TestCase):
    def plan(self, entry, status='Ready'):
        with tempfile.TemporaryDirectory() as tmp:
            paths = {}
            data = {
                'config': {'project': {'owner': 'acme', 'number': 1}, 'repo': {'path': tmp},
                           'verify_commands': ['true']},
                'items': {'items': [{'status': status, 'labels': ['bug'],
                                     'content': {'type': 'Issue', 'number': 7, 'title': 'card', 'assignees': []}}]},
                'deps': {'7': dict({'number': 7, 'blockers': [], 'openBlockers': [], 'parseable': True,
                                    'humanGated': True, 'runnable': False, 'why': '',
                                    'body': {'parseable': True, 'blockers': [], 'openBlockers': [], 'why': ''},
                                    'needsYou': False, 'needsYouDone': False}, **entry)},
            }
            for name, value in data.items():
                paths[name] = os.path.join(tmp, name + '.json')
                with open(paths[name], 'w') as stream:
                    json.dump(value, stream)
            env = dict(os.environ, SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
            out = subprocess.run(['bash', os.path.join(SCRIPTS, 'super-board-wave-plan.sh'), '--config', paths['config'],
                                  '--items', paths['items'], '--deps', paths['deps']],
                                 capture_output=True, text=True, env=env, check=True).stdout
            return json.loads(out)

    def picked(self, entry, status='Ready'):
        return [card['number'] for card in self.plan(entry, status)['cards']]

    def test_stale_gate_on_a_ready_card_follows_the_body(self):
        self.assertEqual(self.picked({}), [7])

    def test_stale_gate_with_an_open_body_blocker_stays_out(self):
        self.assertEqual(self.picked({'body': {'parseable': True, 'blockers': [6], 'openBlockers': [6], 'why': ''}}), [])

    def test_stale_gate_with_an_unreadable_body_is_flagged(self):
        plan = self.plan({'body': {'parseable': False, 'blockers': [], 'openBlockers': [], 'why': 'no section'}})
        self.assertEqual(plan['cards'], [])
        self.assertEqual([(f['number'], f['why']) for f in plan['flag']], [(7, 'no section')])

    def test_a_gate_on_a_blocked_card_is_never_swept(self):
        self.assertEqual(self.plan({}, status='Blocked')['sweep'], [])

    def test_open_needs_you_gate_keeps_ready_card_out_of_the_wave(self):
        self.assertEqual(self.picked({'needsYou': True, 'needsYouCleared': False}), [])

    def test_cleared_needs_you_gate_lets_ready_card_into_the_wave(self):
        self.assertEqual(self.picked({'needsYou': True, 'needsYouCleared': True}), [7])


if __name__ == '__main__':
    unittest.main()
