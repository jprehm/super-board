#!/usr/bin/env python3
"""Fork F6: the planner's open-PR cap, human-merged sweep and stale needs-you (ported from keystone 5c71d6a36).

    python3 tests/test_open_prs_planner.py

On only when the config has `max_open_prs` (0 = no cap, sweeps still on). Feeds
super-board-wave-plan.sh saved items, deps, open PRs and merged PRs, so nothing
reaches GitHub; the read tests put a fake `gh` on PATH.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
PLANNER = os.path.join(ROOT, 'scripts', 'super-board-wave-plan.sh')


def card(number, status, assignees=None):
    return {'status': status, 'labels': [],
            'content': {'type': 'Issue', 'number': number, 'title': f'card {number}', 'assignees': assignees or []}}


def free(number):
    return {'number': number, 'blockers': [], 'openBlockers': [], 'parseable': True,
            'humanGated': False, 'runnable': True, 'why': ''}


def pr(number, branch, repo='main', body=''):
    return {'repo': repo, 'number': number, 'url': f'https://example.test/{repo}/pull/{number}',
            'headRefName': branch, 'body': body}


def plan(cards, prs, cap):
    with tempfile.TemporaryDirectory() as tmp:
        config = {'project': {'owner': 'acme', 'number': 1}, 'repo': {'path': tmp}, 'verify_commands': ['true']}
        if cap is not None:
            config['max_open_prs'] = cap
        data = {
            'config': config,
            'items': {'items': cards},
            'deps': {str(c['content']['number']): free(c['content']['number']) for c in cards},
            'prs': prs,
        }
        paths = {}
        for name, value in data.items():
            paths[name] = os.path.join(tmp, name + '.json')
            with open(paths[name], 'w') as stream:
                json.dump(value, stream)
        env = dict(os.environ, SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
        out = subprocess.run(['bash', PLANNER, '--config', paths['config'], '--items', paths['items'],
                              '--deps', paths['deps'], '--prs', paths['prs']],
                             capture_output=True, text=True, env=env, check=True).stdout
        return json.loads(out)


def numbers(result):
    return [c['number'] for c in result['cards']]


class OpenPrCapTest(unittest.TestCase):
    def test_no_cap_admits_every_free_ready_card(self):
        result = plan([card(1, 'Blocked'), card(2, 'Ready'), card(3, 'Ready')],
                      [pr(10, 'issue-1-x')], cap=None)
        self.assertEqual(numbers(result), [2, 3])
        self.assertEqual(result['capped'], 0)

    def test_blocked_prs_fill_the_cap_and_hold_fresh_ready_cards(self):
        result = plan([card(1, 'Blocked'), card(2, 'Blocked'), card(3, 'Ready'), card(4, 'QA')],
                      [pr(10, 'issue-1-x'), pr(11, 'issue-2-y'), pr(12, 'issue-4-z')], cap=2)
        self.assertEqual(numbers(result), [4])
        self.assertEqual(result['openPrs'], {'cap': 2, 'count': 3, 'room': 0})
        self.assertEqual(result['capped'], 1)
        self.assertEqual([c['number'] for c in result['prQueue']], [1, 2])

    def test_ready_card_with_a_pr_goes_first_even_at_the_cap(self):
        result = plan([card(5, 'Ready'), card(6, 'Ready'), card(1, 'Blocked')],
                      [pr(10, 'issue-6-again'), pr(11, 'issue-1-x')], cap=2)
        self.assertEqual(numbers(result), [6])
        self.assertEqual(result['capped'], 1)

    def test_room_under_the_cap_admits_that_many_fresh_cards(self):
        result = plan([card(1, 'Blocked'), card(2, 'Ready'), card(3, 'Ready'), card(4, 'Ready')],
                      [pr(10, 'issue-1-x')], cap=3)
        self.assertEqual(numbers(result), [2, 3])
        self.assertEqual(result['capped'], 1)

    def test_claimed_cards_still_count(self):
        result = plan([card(1, 'Review', assignees=[{'login': 'bot'}]), card(2, 'Ready')],
                      [pr(10, 'issue-1-x')], cap=1)
        self.assertEqual(numbers(result), [])
        self.assertEqual(result['openPrs']['count'], 1)

    def test_a_card_with_prs_in_two_repos_counts_once(self):
        result = plan([card(1, 'Blocked'), card(2, 'Ready')],
                      [pr(10, 'issue-1-x'), pr(20, 'issue-1-x', repo='me')], cap=2)
        self.assertEqual(result['openPrs']['count'], 1)
        self.assertEqual(numbers(result), [2])
        self.assertEqual(len(result['prQueue'][0]['prs']), 2)

    def test_closing_keyword_maps_only_in_the_main_repo(self):
        result = plan([card(1, 'Blocked'), card(2, 'Blocked')],
                      [pr(10, 'feature/thing', body='Closes #1'), pr(20, 'feature/other', repo='me', body='Closes #2')],
                      cap=5)
        self.assertEqual([c['number'] for c in result['prQueue']], [1])

    def test_done_cards_and_unknown_branches_do_not_count(self):
        result = plan([card(1, 'Done'), card(2, 'Ready')],
                      [pr(10, 'issue-1-x'), pr(11, 'chore/no-issue'), pr(12, 'issue-99-off-board')], cap=1)
        self.assertEqual(result['openPrs']['count'], 0)
        self.assertEqual(numbers(result), [2])

    def test_picked_cards_keep_their_published_shape(self):
        result = plan([card(2, 'Ready')], [], cap=1)
        self.assertEqual(sorted(result['cards'][0]), ['labels', 'lane', 'number', 'status', 'title'])


class OpenPrReadTest(unittest.TestCase):
    """Without --prs the planner reads every repo; an unreadable one stops the plan."""

    def run_planner(self, gh_script, companion='https://github.com/acme/me.git'):
        with tempfile.TemporaryDirectory() as tmp:
            gh = os.path.join(tmp, 'gh')
            with open(gh, 'w') as stream:
                stream.write('#!/usr/bin/env bash\n' + gh_script)
            os.chmod(gh, 0o755)
            config = {'project': {'owner': 'acme', 'number': 1}, 'verify_commands': ['true'], 'repo': {'path': tmp, 'remote': 'https://github.com/acme/api'},
                      'companion_repos': [{'name': 'me', 'remote': companion}],
                      'max_open_prs': 1}
            files = {'config': config, 'items': {'items': [card(1, 'Blocked'), card(2, 'Ready')]},
                     'deps': {'1': free(1), '2': free(2)}}
            for name, value in files.items():
                with open(os.path.join(tmp, name + '.json'), 'w') as stream:
                    json.dump(value, stream)
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
            return subprocess.run(['bash', PLANNER, '--config', os.path.join(tmp, 'config.json'),
                                   '--items', os.path.join(tmp, 'items.json'), '--deps', os.path.join(tmp, 'deps.json')],
                                  capture_output=True, text=True, env=env)

    def test_companion_repo_prs_count(self):
        result = self.run_planner(
            'if [[ "$*" == *acme/me* ]]; then echo \'[{"number":5,"url":"u","headRefName":"issue-1-x","body":""}]\'; '
            'else echo "[]"; fi\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        plan_out = json.loads(result.stdout)
        self.assertEqual(plan_out['openPrs']['count'], 1)
        self.assertEqual([c['number'] for c in plan_out['cards']], [])

    def test_companion_remote_normalises_like_preflight(self):
        # slug_of is preflight's twin: bare github.com/, .git and a trailing slash.
        result = self.run_planner(
            'if [[ " $* " == *" -R acme/me "* ]]; then echo \'[{"number":5,"url":"u","headRefName":"issue-1-x","body":""}]\'; '
            'else echo "[]"; fi\n', companion='github.com/acme/me.git/')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['openPrs']['count'], 1)

    def test_unreadable_pr_list_stops_the_plan(self):
        result = self.run_planner('echo "gh: Bad credentials (HTTP 401)" >&2; exit 1\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), '')


def hm_card(number, status, labels=None, assignees=None):
    return {'status': status, 'labels': labels or [],
            'content': {'type': 'Issue', 'number': number, 'title': f'card {number}', 'assignees': assignees or []}}


def hm_free(number):
    return {'number': number, 'blockers': [], 'openBlockers': [], 'parseable': True,
            'humanGated': True, 'runnable': False, 'why': ''}


def merged(number, branch, body, merged_at='2026-11-18T12:00:00Z'):
    return {'number': number, 'url': f'https://example.test/main/pull/{number}', 'headRefName': branch,
            'body': body, 'mergedAt': merged_at, 'mergeCommit': {'oid': f'{number:040d}'}}


def open_pr(number, branch, repo='main'):
    return {'repo': repo, 'number': number, 'url': f'https://example.test/{repo}/pull/{number}',
            'headRefName': branch, 'body': ''}


def hm_plan(cards, merged_prs, open_prs=None):
    with tempfile.TemporaryDirectory() as tmp:
        data = {
            'config': {'project': {'owner': 'acme', 'number': 1}, 'repo': {'path': tmp}, 'verify_commands': ['true'],
                       'max_open_prs': 0},
            'items': {'items': cards},
            'deps': {str(c['content']['number']): hm_free(c['content']['number']) for c in cards},
            'prs': open_prs or [],
            'merged': merged_prs,
        }
        paths = {}
        for name, value in data.items():
            paths[name] = os.path.join(tmp, name + '.json')
            with open(paths[name], 'w') as stream:
                json.dump(value, stream)
        env = dict(os.environ, SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
        out = subprocess.run(['bash', PLANNER, '--config', paths['config'], '--items', paths['items'],
                              '--deps', paths['deps'], '--prs', paths['prs'], '--merged', paths['merged']],
                             capture_output=True, text=True, env=env, check=True).stdout
        return json.loads(out)


def hm_numbers(entries):
    return [e['number'] for e in entries]


class HumanMergedTest(unittest.TestCase):
    def test_blocked_card_whose_closing_pr_merged_is_reported(self):
        result = hm_plan([hm_card(303, 'Blocked')], [merged(798, 'issue-303-tabs', '> 🙋 Review ✅ · Closes #303')])
        self.assertEqual(result['humanMerged'], [{
            'number': 303, 'title': 'card 303', 'status': 'Blocked',
            'pr': 'https://example.test/main/pull/798', 'mergeCommit': f'{798:040d}',
            'mergedAt': '2026-11-18T12:00:00Z'}])

    def test_review_and_qa_cards_count_too(self):
        result = hm_plan([hm_card(1, 'Review'), hm_card(2, 'QA')],
                      [merged(10, 'issue-1-a', 'Fixes #1'), merged(11, 'issue-2-b', 'resolves #2')])
        self.assertEqual(hm_numbers(result['humanMerged']), [1, 2])

    def test_refs_without_a_closing_keyword_leaves_the_issue_open(self):
        result = hm_plan([hm_card(561, 'Blocked')], [merged(620, 'issue-561-feed', 'Refs #561')])
        self.assertEqual(result['humanMerged'], [])

    def test_branch_must_belong_to_the_card(self):
        result = hm_plan([hm_card(1, 'Blocked')], [merged(10, 'chore/other', 'Closes #1'),
                                             merged(11, 'issue-2-x', 'Closes #1')])
        self.assertEqual(result['humanMerged'], [])

    def test_issue_number_must_match_whole(self):
        result = hm_plan([hm_card(30, 'Blocked')], [merged(10, 'issue-30-x', 'Closes #303')])
        self.assertEqual(result['humanMerged'], [])

    def test_an_open_pr_on_the_card_holds_it(self):
        result = hm_plan([hm_card(1, 'Blocked')], [merged(10, 'issue-1-x', 'Closes #1')],
                      open_prs=[open_pr(20, 'issue-1-follow-up', repo='me')])
        self.assertEqual(result['humanMerged'], [])

    def test_ready_building_and_done_cards_are_left_alone(self):
        result = hm_plan([hm_card(1, 'Ready'), hm_card(2, 'Building'), hm_card(3, 'Done')],
                      [merged(10, 'issue-1-x', 'Closes #1'), merged(11, 'issue-2-x', 'Closes #2'),
                       merged(12, 'issue-3-x', 'Closes #3')])
        self.assertEqual(result['humanMerged'], [])

    def test_newest_merge_is_the_one_reported(self):
        result = hm_plan([hm_card(1, 'Blocked')], [merged(10, 'issue-1-old', 'Closes #1', '2026-11-01T00:00:00Z'),
                                             merged(11, 'issue-1-new', 'Closes #1', '2026-11-18T00:00:00Z')])
        self.assertEqual(result['humanMerged'][0]['pr'], 'https://example.test/main/pull/11')


class StaleNeedsYouTest(unittest.TestCase):
    def test_done_card_with_the_label_lists_its_prs(self):
        result = hm_plan([hm_card(561, 'Done', labels=['bug', 'needs-you'])],
                      [merged(620, 'issue-561-feed', 'Refs #561')])
        self.assertEqual(result['staleNeedsYou'], [
            {'number': 561, 'title': 'card 561', 'prs': ['https://example.test/main/pull/620']}])

    def test_label_on_a_card_still_waiting_is_not_stale(self):
        result = hm_plan([hm_card(1, 'Blocked', labels=['needs-you']), hm_card(2, 'Done', labels=['bug'])], [])
        self.assertEqual(result['staleNeedsYou'], [])

    def test_claimed_done_card_is_still_reported(self):
        result = hm_plan([hm_card(1, 'Done', labels=['needs-you'], assignees=[{'login': 'bot'}])], [])
        self.assertEqual(hm_numbers(result['staleNeedsYou']), [1])


class MergedReadTest(unittest.TestCase):
    """Without --merged the planner reads the main repo; an unreadable list stops the plan."""

    def run_planner(self, gh_script, companion='https://github.com/acme/me.git'):
        with tempfile.TemporaryDirectory() as tmp:
            gh = os.path.join(tmp, 'gh')
            with open(gh, 'w') as stream:
                stream.write('#!/usr/bin/env bash\necho "$*" >> "$(dirname "$0")/calls"\n' + gh_script)
            os.chmod(gh, 0o755)
            config = {'project': {'owner': 'acme', 'number': 1}, 'base_branch': 'laravel-azure', 'max_open_prs': 0,
                      'verify_commands': ['true'], 'repo': {'path': tmp, 'remote': 'https://github.com/acme/api'}}
            files = {'config': config, 'items': {'items': [hm_card(1, 'Blocked')]}, 'deps': {'1': hm_free(1)}}
            for name, value in files.items():
                with open(os.path.join(tmp, name + '.json'), 'w') as stream:
                    json.dump(value, stream)
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
            result = subprocess.run(['bash', PLANNER, '--config', os.path.join(tmp, 'config.json'),
                                     '--items', os.path.join(tmp, 'items.json'), '--deps', os.path.join(tmp, 'deps.json')],
                                    capture_output=True, text=True, env=env)
            calls = ''
            if os.path.exists(os.path.join(tmp, 'calls')):
                with open(os.path.join(tmp, 'calls')) as stream:
                    calls = stream.read()
            return result, calls

    def test_reads_merged_prs_into_the_configured_branch(self):
        result, calls = self.run_planner(
            'if [[ "$*" == *"--state merged"* ]]; then '
            'echo \'[{"number":9,"url":"u9","headRefName":"issue-1-x","body":"Closes #1",'
            '"mergedAt":"2026-11-18T00:00:00Z","mergeCommit":{"oid":"abc"}}]\'; '
            'else echo "[]"; fi\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('--base laravel-azure', calls)
        self.assertEqual(json.loads(result.stdout)['humanMerged'][0]['pr'], 'u9')

    def test_unreadable_merged_list_stops_the_plan(self):
        result, _ = self.run_planner(
            'if [[ "$*" == *"--state merged"* ]]; then echo "gh: Bad credentials (HTTP 401)" >&2; exit 1; fi\n'
            'echo "[]"\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), '')



class SwitchTest(unittest.TestCase):
    def test_without_max_open_prs_the_planner_reads_no_prs(self):
        with tempfile.TemporaryDirectory() as tmp:
            gh = os.path.join(tmp, 'gh')
            with open(gh, 'w') as stream:
                stream.write('#!/usr/bin/env bash\necho "$*" >> "$(dirname "$0")/calls"\nexit 1\n')
            os.chmod(gh, 0o755)
            config = {'project': {'owner': 'acme', 'number': 1}, 'verify_commands': ['true'],
                      'repo': {'path': tmp, 'remote': 'https://github.com/acme/api'}}
            files = {'config': config, 'items': {'items': [card(1, 'Blocked'), card(2, 'Ready'),
                                                                hm_card(3, 'Done', labels=['needs-you'])]},
                     'deps': {'1': free(1), '2': free(2), '3': free(3)}}
            for name, value in files.items():
                with open(os.path.join(tmp, name + '.json'), 'w') as stream:
                    json.dump(value, stream)
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', SB_GITHUB_HALT_FILE=os.path.join(tmp, 'halt.json'))
            result = subprocess.run(['bash', PLANNER, '--config', os.path.join(tmp, 'config.json'),
                                     '--items', os.path.join(tmp, 'items.json'), '--deps', os.path.join(tmp, 'deps.json')],
                                    capture_output=True, text=True, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(os.path.exists(os.path.join(tmp, 'calls')))
            out = json.loads(result.stdout)
            self.assertEqual([c['number'] for c in out['cards']], [2])
            self.assertEqual((out['humanMerged'], out['staleNeedsYou'], out['prQueue'], out['capped']), ([], [], [], 0))


if __name__ == '__main__':
    unittest.main()
