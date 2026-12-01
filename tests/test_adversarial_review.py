"""Offline tests for the Adversarial review runner (fork F16, ADR-0005). Stdlib only.

    python3 tests/test_adversarial_review.py

A fake `agy` (tests/fixtures/fake_agy.py, shaped like real agy 1.5.20 stream-json output)
and a fake `gh` sit first on a PATH that holds no real agy, so nothing leaves the machine.
Each case checks only what a caller sees: the exit code, the `super-review/adversarial`
status POSTs the fake gh recorded, and the JSON the runner prints.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
RUNNER = os.path.join(ROOT, 'scripts', 'super-board-adversarial-review.py')
FAKE_AGY = os.path.join(ROOT, 'tests', 'fixtures', 'fake_agy.py')
CONTEXT = 'super-review/adversarial'
FAIL_OPEN = 'Adversarial review skipped — Claude reviewed alone'
CLEAN, BLOCKING, FAILED_OPEN, SKIPPED_BLOCKED, HEAD_MOVED, USAGE = 0, 10, 11, 14, 6, 64
SHA = 'a' * 40
OTHER = 'b' * 40

FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
d = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
def read(name):
    return open(os.path.join(d, name)).read()
with open(os.path.join(d, 'gh-calls.jsonl'), 'a') as log:
    log.write(json.dumps(args) + '\n')
if args[:1] == ['api'] and '/commits/' in args[-1] and '/statuses' in args[-1] and '-X' not in args:
    sha = args[-1].split('/commits/')[1].split('/')[0]
    path = os.path.join(d, 'statuses.jsonl')
    posted = [json.loads(l) for l in open(path) if l.strip()] if os.path.exists(path) else []
    print(json.dumps([{k: s[k] for k in ('context', 'state', 'description')}
                      for s in reversed(posted) if s['path'].endswith('/statuses/' + sha)])); sys.exit(0)
if args[:1] == ['api'] and '/statuses/' in ' '.join(args):
    if os.path.exists(os.path.join(d, 'status-fail')):
        sys.stderr.write('HTTP 500\n'); sys.exit(1)
    fields = dict(a.split('=', 1) for a in args if '=' in a and not a.startswith('repos/'))
    path = next(a for a in args if a.startswith('repos/'))
    with open(os.path.join(d, 'statuses.jsonl'), 'a') as log:
        log.write(json.dumps({'path': path, **fields}) + '\n')
    print('{}'); sys.exit(0)
if args[:1] == ['api'] and 'graphql' in args:
    sys.stdout.write(read('approval-pr')); sys.exit(0)
if args[:1] == ['api'] and args[-1].endswith('/permission'):
    print(json.dumps({'permission': 'admin'})); sys.exit(0)
if args[:1] == ['api'] and '/comments' in args[-1]:
    number = args[-1].split('/issues/')[1].split('/')[0]
    path = os.path.join(d, 'comments-' + number)
    sys.stdout.write(read('comments-' + number) if os.path.exists(path) else '[[]]'); sys.exit(0)
if args[:2] == ['pr', 'diff']:
    sys.stdout.write(read('diff')); sys.exit(0)
if args[:2] == ['pr', 'view'] and '--json' in args:
    fields = args[args.index('--json') + 1]
    if fields == 'headRefName,headRefOid':
        heads = read('heads').split()
        n = int(read('head-reads')) if os.path.exists(os.path.join(d, 'head-reads')) else 0
        open(os.path.join(d, 'head-reads'), 'w').write(str(n + 1))
        print('issue-1-feature ' + heads[min(n, len(heads) - 1)])
        if os.path.exists(os.path.join(d, 'vanish-after-head')):
            os.remove(os.path.abspath(__file__))
        sys.exit(0)
    sys.stdout.write(read('meta')); sys.exit(0)
if args[:2] == ['issue', 'view']:
    sys.stdout.write(read('issue-' + args[2])); sys.exit(0)
sys.stderr.write('fake gh: unexpected call: ' + ' '.join(args) + '\n')
sys.exit(1)
'''

DIFF = ('diff --git a/calc.py b/calc.py\nnew file mode 100644\n--- /dev/null\n+++ b/calc.py\n'
        '@@ -0,0 +1,2 @@\n+def add(a, b):\n+    return a - b\n')


def finding(cls='Bug', severity='Blocker', prior_id='', line=2):
    return {'prior_id': prior_id, 'class': cls, 'severity': severity, 'file': 'calc.py', 'line': line,
            'claim': f'{cls} {severity} claim', 'evidence': 'calc.py:2 returns a - b'}


def payload(findings=(), rechecks=()):
    return json.dumps({'hypotheses': ['add must return the sum'], 'rechecks': list(rechecks),
                       'findings': list(findings)})


class RunnerBase(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.bin = os.path.join(self.dir, 'bin')
        os.makedirs(self.bin)
        self.install('gh', FAKE_GH)
        shutil.copy(FAKE_AGY, os.path.join(self.bin, 'agy'))
        os.chmod(os.path.join(self.bin, 'agy'), 0o755)
        self.write('heads', SHA)
        self.write('diff', DIFF)
        self.write('meta', json.dumps({
            'files': [{'path': 'calc.py'}], 'labels': [], 'body': 'Builder says: adds add(). Closes #1',
            'additions': 2, 'deletions': 0, 'changedFiles': 1, 'title': 'Add add()', 'headRefOid': SHA,
            'baseRefName': 'main', 'closingIssuesReferences': [{'number': 1}]}))
        self.write('issue-1', json.dumps({'number': 1, 'title': 'add', 'body':
                                          '## Acceptance Criteria\n- [ ] add(a, b) returns the sum'}))
        self.config = {'repo': {'remote': 'https://github.com/acme/app'},
                       'adversarial_reviewer': {'enabled': True, 'model': 'Gemini 4 Neon',
                                                'thought_level': 'high', 'timeout': '20m'}}

    def tearDown(self):
        self.tmp.cleanup()

    def install(self, name, text):
        self.write(name, text)
        os.chmod(os.path.join(self.bin, name), 0o755)

    def write(self, name, text):
        with open(os.path.join(self.bin, name), 'w') as stream:
            stream.write(text)

    def read(self, name):
        with open(os.path.join(self.bin, name)) as stream:
            return stream.read()

    def lines(self, name):
        path = os.path.join(self.bin, name)
        if not os.path.exists(path):
            return []
        with open(path) as stream:
            return [json.loads(line) for line in stream if line.strip()]

    def run_runner(self, *extra, agy_mode='success', agy_payload=None, prior=None, env=None, head=SHA, prior_text=None):
        config_path = os.path.join(self.dir, 'config.json')
        with open(config_path, 'w') as stream:
            json.dump(self.config, stream)
        command = [sys.executable, RUNNER, '--config', config_path, '--pr', '7', '--head', head]
        if prior is not None:
            prior_path = os.path.join(self.dir, 'prior.json')
            with open(prior_path, 'w') as stream:
                json.dump(prior, stream)
            command += ['--prior', prior_path]
        if prior_text is not None:
            prior_path = os.path.join(self.dir, 'prior_report.md')
            with open(prior_path, 'w') as stream:
                stream.write(prior_text)
            command += ['--prior', prior_path]
        environment = {'PATH': f'{self.bin}:/usr/bin:/bin', 'HOME': self.dir,
                       'SB_AGY_TEST_LOG': os.path.join(self.bin, 'agy-calls.jsonl'),
                       'SB_AGY_TEST_MODE': agy_mode,
                       'SB_GITHUB_HALT_FILE': os.path.join(self.dir, 'github-halt.json'),
                       'SB_GITHUB_RETRY_DELAY': '0', **(env or {})}
        if agy_payload is not None:
            environment['SB_AGY_TEST_PAYLOAD'] = agy_payload
        result = subprocess.run(command + list(extra), capture_output=True, text=True, env=environment,
                                cwd=self.dir, timeout=60)
        self.stderr = result.stderr
        try:
            self.out = json.loads(result.stdout)
        except ValueError:
            self.out = None
        return result.returncode

    def assert_status(self, state, description_part=None, sha=SHA):
        statuses = self.lines('statuses.jsonl')
        self.assertEqual(len(statuses), 1, f'one status write expected, got {statuses}; stderr: {self.stderr}')
        status = statuses[0]
        self.assertEqual(status['path'], f'repos/acme/app/statuses/{sha}')
        self.assertEqual(status['context'], CONTEXT)
        self.assertEqual(status['state'], state)
        self.assertLessEqual(len(status['description']), 140)
        if description_part:
            self.assertIn(description_part, status['description'])
        return status

    def assert_failed_open(self, code):
        self.assertEqual(code, FAILED_OPEN, self.stderr)
        self.assert_status('success', FAIL_OPEN)
        self.assertEqual(self.out['verdict'], 'failed-open')
        self.assertTrue(self.out['reason'])
        self.assertEqual(self.out['findings'], [])


class RunnerTest(RunnerBase):

    # --- verdicts from a real agy call -------------------------------------------------

    def test_clean_findings_set_success_and_exit_clean(self):
        code = self.run_runner(agy_payload=payload())
        self.assertEqual(code, CLEAN, self.stderr)
        self.assert_status('success', 'clean')
        self.assertEqual(self.out['verdict'], 'clean')
        self.assertEqual(self.out['findings'], [])
        self.assertEqual(self.out['head'], SHA)

    def test_a_blocker_sets_failure_and_exits_blocking_with_full_findings(self):
        code = self.run_runner(agy_payload=payload([finding('Bug', 'Blocker')]))
        self.assertEqual(code, BLOCKING, self.stderr)
        self.assert_status('failure', 'G1')
        self.assertEqual(self.out['verdict'], 'blocking')
        [item] = self.out['findings']
        for key, want in (('class', 'Bug'), ('severity', 'Blocker'), ('file', 'calc.py'), ('line', 2),
                          ('claim', 'Bug Blocker claim'), ('evidence', 'calc.py:2 returns a - b'), ('id', 'G1')):
            self.assertEqual(item[key], want)
        self.assertTrue(item['blocking'])

    def test_a_should_fix_blocks(self):
        code = self.run_runner(agy_payload=payload([finding('Verification miss', 'Should-fix')]))
        self.assertEqual(code, BLOCKING, self.stderr)
        self.assert_status('failure')

    def test_only_nits_over_engineering_and_deepening_are_clean(self):
        # Over-engineering is always Should-fix in super-review, but never blocks on its own.
        code = self.run_runner(agy_payload=payload([finding('Scope drift', 'Nit'),
                                                    finding('Over-engineering', 'Should-fix'),
                                                    finding('Bug', 'Deepening')]))
        self.assertEqual(code, CLEAN, self.stderr)
        self.assert_status('success', 'clean')
        self.assertEqual(len(self.out['findings']), 3)
        self.assertFalse(any(f['blocking'] for f in self.out['findings']))

    def test_model_comes_from_config_model_and_thought_level(self):
        self.config['adversarial_reviewer'].update(thought_level='xhigh', timeout='7m')
        self.run_runner(agy_payload=payload())
        [call] = self.lines('agy-calls.jsonl')
        args = call['args']
        self.assertEqual(args[args.index('--model') + 1], 'Gemini 4 Neon (XHigh)')
        self.assertEqual(args[args.index('--print-timeout') + 1], '7m')
        self.assertIn('--json-schema', args)

    def test_agy_runs_tool_less_with_context_on_stdin_not_argv(self):
        self.run_runner(agy_payload=payload())
        [call] = self.lines('agy-calls.jsonl')
        args = call['args']
        self.assertEqual(json.loads(args[args.index('--settings') + 1]), {'toolPermission': 'strict'})
        self.assertEqual(args[args.index('--mode') + 1], 'plan')
        self.assertNotIn('-p', args)
        self.assertNotIn('--dangerously-skip-permissions', args)
        message = json.loads(call['stdin'])
        self.assertEqual(message['event'], 'user')
        content = message['message']['content']
        for part in ('return a - b', 'add(a, b) returns the sum', 'Builder says', 'Add add()'):
            self.assertIn(part, content)
            self.assertFalse(any(part in a for a in args), f'{part!r} must not be in argv')

    # --- fail open ---------------------------------------------------------------------

    def test_agy_non_zero_exit_fails_open(self):
        self.assert_failed_open(self.run_runner(agy_mode='exit', env={'SB_AGY_TEST_EXIT': '1'}))

    def test_agy_non_zero_exit_fails_open_even_with_a_payload(self):
        self.assert_failed_open(self.run_runner(agy_payload=payload([finding()]), env={'SB_AGY_TEST_EXIT': '3'}))
        self.assertIn('exited 3', self.out['reason'])

    def test_agy_print_timeout_fails_open(self):
        # stream-json print timeout: exit 0, status SUCCESS, finished_reason print_timeout.
        self.assert_failed_open(self.run_runner(agy_mode='timeout'))
        self.assertIn('print_timeout', self.out['reason'])

    def test_agy_hanging_past_the_limit_fails_open(self):
        self.config['adversarial_reviewer']['timeout'] = '1s'
        self.assert_failed_open(self.run_runner(agy_mode='hang', env={'SB_ADVERSARIAL_GRACE_S': '0'}))

    def test_agy_non_success_status_fails_open(self):
        self.assert_failed_open(self.run_runner(agy_mode='error'))

    def test_denied_tool_with_empty_response_fails_open(self):
        self.assert_failed_open(self.run_runner(agy_mode='denied'))
        self.assertIn('denied', self.out['reason'])

    def test_no_result_event_fails_open(self):
        self.assert_failed_open(self.run_runner(agy_mode='noresult'))

    def test_schema_mismatch_fails_open(self):
        bad = [json.dumps({'findings': [finding()]}),  # rechecks/hypotheses missing
               payload([{**finding(), 'severity': 'Critical'}]),
               payload([{**finding(), 'line': '2'}]),
               payload([{**finding(), 'extra': 1}])]
        for text in bad:
            with self.subTest(text=text):
                os.remove(os.path.join(self.bin, 'statuses.jsonl')) if self.lines('statuses.jsonl') else None
                self.assert_failed_open(self.run_runner(agy_payload=text))
                self.assertIn('schema', self.out['reason'])

    def test_agy_missing_fails_open(self):
        os.remove(os.path.join(self.bin, 'agy'))
        self.assert_failed_open(self.run_runner())
        self.assertIn('not installed', self.out['reason'])
        self.assert_status('success', FAIL_OPEN + ' (agy unavailable)')

    def test_agy_that_cannot_start_fails_open(self):
        os.chmod(os.path.join(self.bin, 'agy'), 0o644)
        self.assert_failed_open(self.run_runner())

    def test_agy_undecodable_output_fails_open(self):
        self.install('agy', '#!/bin/sh\ncat >/dev/null\nprintf "\\377\\376 not utf-8\\n"\n')
        self.assert_failed_open(self.run_runner())

    # --- head pinning and earlier findings ---------------------------------------------

    def test_status_always_goes_on_the_expected_head(self):
        for mode, text in (('success', payload()), ('success', payload([finding()])), ('error', None)):
            with self.subTest(mode=mode, text=text):
                os.remove(os.path.join(self.bin, 'statuses.jsonl')) if self.lines('statuses.jsonl') else None
                self.run_runner(agy_mode=mode, agy_payload=text)
                self.assert_status(self.lines('statuses.jsonl')[0]['state'], sha=SHA)

    def test_head_moved_before_review_sets_no_status(self):
        self.write('heads', OTHER)
        meta = json.loads(self.read('meta'))
        self.write('meta', json.dumps({**meta, 'headRefOid': OTHER}))
        self.assertEqual(self.run_runner(agy_payload=payload()), HEAD_MOVED)
        self.assertEqual(self.lines('statuses.jsonl'), [])
        self.assertEqual(self.lines('agy-calls.jsonl'), [])

    def test_head_moved_during_the_diff_read_sets_no_status(self):
        self.write('heads', OTHER)  # metadata still shows SHA, the re-read after the diff does not
        self.assertEqual(self.run_runner(agy_payload=payload()), HEAD_MOVED)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_earlier_findings_reach_agy_and_keep_their_ids(self):
        prior = [{'id': 'G3', 'class': 'Bug', 'severity': 'Blocker', 'file': 'calc.py', 'line': 2,
                  'claim': 'subtracts instead of adding', 'evidence': 'return a - b'}]
        code = self.run_runner(prior=prior, agy_payload=payload(
            [finding('Bug', 'Blocker', prior_id='G3'), finding('Gap', 'Nit')],
            [{'id': 'G3', 'verdict': 'not fixed', 'evidence': 'calc.py:2 still a - b'}]))
        [call] = self.lines('agy-calls.jsonl')
        self.assertIn('subtracts instead of adding', json.loads(call['stdin'])['message']['content'])
        self.assertEqual(code, BLOCKING)
        self.assertEqual([f['id'] for f in self.out['findings']], ['G3', 'G4'])
        self.assertEqual(self.out['rechecks'][0]['verdict'], 'not fixed')

    def test_a_not_fixed_earlier_blocker_still_blocks_when_not_re_reported(self):
        prior = {'findings': [{'id': 'G1', 'class': 'Bug', 'severity': 'Blocker', 'file': 'calc.py', 'line': 2,
                               'claim': 'subtracts', 'evidence': 'a - b'}]}
        code = self.run_runner(prior=prior, agy_payload=payload(
            [], [{'id': 'G1', 'verdict': 'not fixed', 'evidence': 'still a - b'}]))
        self.assertEqual(code, BLOCKING, self.stderr)
        self.assertEqual(self.out['findings'][0]['id'], 'G1')

    def test_a_fixed_earlier_finding_clears(self):
        prior = [{'id': 'G1', 'class': 'Bug', 'severity': 'Blocker', 'file': 'calc.py', 'line': 2,
                  'claim': 'subtracts', 'evidence': 'a - b'}]
        code = self.run_runner(prior=prior, agy_payload=payload(
            [], [{'id': 'G1', 'verdict': 'fixed', 'evidence': 'calc.py:2 returns a + b'}]))
        self.assertEqual(code, CLEAN, self.stderr)
        self.assert_status('success', 'clean')

    # --- --from-result (T3 backend hands the payload in) ---------------------------------

    HEAD_READ = ['pr', 'view', '7', '--repo', 'acme/app', '--json', 'headRefName,headRefOid']

    def from_result(self, text, *extra, backend='t3', path=None, prior=None):
        self.config['adversarial_reviewer']['backend'] = backend
        if path is None:
            path = os.path.join(self.dir, 'result.json')
            with open(path, 'w') as stream:
                stream.write(text)
        if os.path.exists(os.path.join(self.bin, 'agy')):
            os.remove(os.path.join(self.bin, 'agy'))
        code = self.run_runner('--from-result', path, *extra, prior=prior)
        reads = [c for c in self.lines('gh-calls.jsonl') if c[:1] != ['api']]
        self.assertTrue(all(c[:len(self.HEAD_READ)] == self.HEAD_READ for c in reads),
                        f'--from-result reads only the PR head, got {reads}')
        return code

    def test_from_result_clean(self):
        self.assertEqual(self.from_result(payload([finding('Gap', 'Nit')])), CLEAN, self.stderr)
        self.assert_status('success', 'clean')
        self.assertEqual(self.out['source'], 'result')

    def test_from_result_blocking(self):
        self.assertEqual(self.from_result(payload([finding('Bug', 'Should-fix')])), BLOCKING, self.stderr)
        self.assert_status('failure')
        self.assertEqual(self.out['findings'][0]['class'], 'Bug')

    def test_from_result_fail_open(self):
        for text in ('not json', json.dumps({'findings': 'none'}), '', '```json\n{"findings": [}\n```'):
            with self.subTest(text=text):
                os.remove(os.path.join(self.bin, 'statuses.jsonl')) if self.lines('statuses.jsonl') else None
                self.assert_failed_open(self.from_result(text))

    def test_from_result_missing_file_fails_open(self):
        self.assert_failed_open(self.from_result('', path=os.path.join(self.dir, 'never-written.json')))
        self.assert_status('success', FAIL_OPEN + ' (T3 answer unusable)')

    def test_from_result_takes_a_fenced_json_answer(self):
        text = 'Here is my review.\n```json\n' + payload([finding('Bug', 'Blocker')]) + '\n```\n'
        self.assertEqual(self.from_result(text), BLOCKING, self.stderr)
        self.assert_status('failure')

    def test_from_result_is_refused_under_agy_cli(self):
        for backend in ('agy-cli', None):
            with self.subTest(backend=backend):
                if backend is None:
                    self.config['adversarial_reviewer'].pop('backend', None)
                    code = self.run_runner('--from-result', os.path.join(self.dir, 'result.json'))
                else:
                    code = self.from_result(payload(), backend=backend)
                self.assertEqual(code, USAGE, self.stderr)
                self.assertIn('backend', self.stderr)
                self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_from_result_head_moved_sets_no_status(self):
        self.write('heads', OTHER)
        self.assertEqual(self.from_result(payload()), HEAD_MOVED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])
        self.assertIn('head-moved', self.stderr)

    def test_from_result_status_goes_on_the_expected_head(self):
        self.assertEqual(self.from_result(payload()), CLEAN, self.stderr)
        self.assert_status('success', sha=SHA)

    def test_unknown_backend_is_a_usage_error(self):
        self.config['adversarial_reviewer']['backend'] = 'gemini-web'
        self.assertEqual(self.run_runner(agy_payload=payload()), USAGE)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    # --- --print-request (the T3 child gets the CLI's prompt and schema) ------------------

    def test_print_request_prints_the_cli_prompt_and_schema_without_agy_or_status(self):
        self.config['adversarial_reviewer']['backend'] = 't3'
        prior = [{'id': 'G1', 'class': 'Bug', 'severity': 'Blocker', 'file': 'calc.py', 'line': 2,
                  'claim': 'earlier claim', 'evidence': 'x'}]
        self.assertEqual(self.run_runner('--print-request', prior=prior), CLEAN, self.stderr)
        self.assertEqual(self.lines('agy-calls.jsonl'), [], '--print-request must not call agy')
        self.assertEqual(self.lines('statuses.jsonl'), [])
        out = self.out
        self.assertEqual(out['provider'], 'antigravity')
        self.assertEqual(out['model'], 'gemini-4-neon')
        self.assertEqual(out['thought_level'], 'high')
        self.assertEqual(out['head'], SHA)
        self.assertEqual(out['schema']['required'], ['hypotheses', 'rechecks', 'findings'])
        self.assertEqual(out['schema']['properties']['findings']['items']['properties']['severity']['enum'],
                         ['Blocker', 'Should-fix', 'Nit', 'Deepening'])
        for part in ('return a - b', 'Add add()', 'add(a, b) returns the sum', 'earlier claim', 'You are the Adversarial reviewer'):
            with self.subTest(part=part):
                self.assertIn(part, out['prompt'])
        # The child task text is the same prompt plus the schema, for a child with no schema parameter.
        self.assertTrue(out['task'].startswith(out['prompt']))
        self.assertIn(json.dumps(out['schema']), out['task'])

    def test_print_request_matches_what_the_cli_sends_agy(self):
        self.assertEqual(self.run_runner('--print-request'), CLEAN, self.stderr)
        printed = self.out['prompt']
        self.run_runner(agy_payload=payload())
        sent = self.lines('agy-calls.jsonl')[-1]
        self.assertEqual(json.loads(sent['stdin'])['message']['content'], printed)

    def test_print_request_head_moved_prints_nothing(self):
        self.write('heads', OTHER)
        self.assertEqual(self.run_runner('--print-request'), HEAD_MOVED)
        self.assertIsNone(self.out)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_print_request_takes_no_result_or_override(self):
        self.assertEqual(self.run_runner('--print-request', '--human-override'), USAGE)
        self.assertEqual(self.run_runner('--print-request', '--from-result', 'x.json'), USAGE)

    # --- edges ---------------------------------------------------------------------------

    def test_no_status_flag_sets_nothing_but_reports(self):
        code = self.run_runner('--no-status', agy_payload=payload([finding()]))
        self.assertEqual(code, BLOCKING)
        self.assertEqual(self.lines('statuses.jsonl'), [])
        self.assertFalse(self.out['status']['set'])
        self.assertEqual(self.out['status']['state'], 'failure')

    def test_status_write_failure_has_its_own_exit(self):
        self.write('status-fail', '')
        self.assertEqual(self.run_runner(agy_payload=payload()), 12)
        self.assertFalse(self.out['status']['set'])

    def test_status_write_that_cannot_start_exits_12_with_json(self):
        path = os.path.join(self.dir, 'result.json')
        with open(path, 'w') as stream:
            stream.write(payload())
        self.config['adversarial_reviewer']['backend'] = 't3'
        self.write('vanish-after-head', '')  # gh answers the head read, then is gone for the status write
        self.install('gh', FAKE_GH.replace('#!/usr/bin/env python3', '#!' + sys.executable, 1))  # PATH has no python3
        self.assertEqual(self.run_runner('--from-result', path, env={'PATH': self.bin}), 12, self.stderr)
        self.assertEqual(self.out['verdict'], 'clean')
        self.assertFalse(self.out['status']['set'])

    def test_a_halted_run_sets_no_status(self):
        path = os.path.join(self.dir, 'result.json')
        with open(path, 'w') as stream:
            stream.write(payload())
        with open(os.path.join(self.dir, 'github-halt.json'), 'w') as stream:
            stream.write('{"reason": "test"}')
        self.config['adversarial_reviewer']['backend'] = 't3'
        self.assertEqual(self.run_runner('--from-result', path), 79)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_usage_errors_exit_64(self):
        self.assertEqual(self.run_runner(head='abc'), USAGE)
        self.config['adversarial_reviewer']['thought_level'] = 'max'
        self.assertEqual(self.run_runner(), USAGE)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_pr_without_linked_issue_still_reviews(self):
        meta = json.loads(self.read('meta'))
        self.write('meta', json.dumps({**meta, 'closingIssuesReferences': []}))
        self.assertEqual(self.run_runner(agy_payload=payload()), CLEAN, self.stderr)
        self.assertIn('no linked issue', json.loads(self.lines('agy-calls.jsonl')[0]['stdin'])['message']['content'])

    # --- the report line: Gemini's findings kept between rounds in the report comment -----

    def test_report_line_round_trips_as_the_next_rounds_prior(self):
        tricky = dict(finding('Bug', 'Blocker'), evidence='`x --> y` and --!> and <!-- z -->')
        self.assertEqual(self.run_runner(agy_payload=payload([tricky])), BLOCKING, self.stderr)
        line = self.out['report_line']
        self.assertTrue(line.startswith('<!-- super-review:adversarial ') and line.endswith(' -->'), line)
        self.assertNotIn('>', line[:-3])
        self.assertNotIn('\n', line)
        report = ('<!-- super-review:report -->\n[reviewer] [report] ❌ bounced · round 1\n\n'
                  '| ID | Owner | Source | Class | Where | Finding | Status |\n' + line + '\n')
        os.remove(os.path.join(self.bin, 'statuses.jsonl'))
        os.remove(os.path.join(self.bin, 'agy-calls.jsonl'))
        code = self.run_runner(prior_text=report, agy_payload=payload(
            [finding('Gap', 'Nit')], [{'id': 'G1', 'verdict': 'fixed', 'evidence': 'calc.py:2 a + b'}]))
        self.assertEqual(code, CLEAN, self.stderr)
        sent = json.loads(self.lines('agy-calls.jsonl')[0]['stdin'])['message']['content']
        self.assertIn('`x --> y` and --!> and <!-- z -->', sent)
        self.assertEqual([f['id'] for f in self.out['findings']], ['G2'])

    def test_gemini_ids_are_never_reused_after_a_fix(self):
        self.assertEqual(self.run_runner(agy_payload=payload([finding('Bug', 'Blocker')])), BLOCKING, self.stderr)
        self.assertEqual([f['id'] for f in self.out['findings']], ['G1'])
        code = self.run_runner(prior_text=self.out['report_line'], agy_payload=payload(
            [], [{'id': 'G1', 'verdict': 'fixed', 'evidence': 'calc.py:2 a + b'}]))
        self.assertEqual(code, CLEAN, self.stderr)
        self.assertEqual(self.out['findings'], [])
        self.assertEqual(self.run_runner(prior_text=self.out['report_line'],
                                         agy_payload=payload([finding('Gap', 'Should-fix')])), BLOCKING, self.stderr)
        self.assertEqual([f['id'] for f in self.out['findings']], ['G2'])

    def test_the_report_lookups_output_is_a_prior_too(self):
        report = {'url': 'https://github.com/acme/app/pull/7#issuecomment-9',
                  'body': '<!-- super-review:report -->\n' + json.dumps('x')[:0]}
        for value in ({}, report):
            with self.subTest(value=value):
                code = self.run_runner(prior=value, agy_payload=payload([finding('Gap', 'Nit')]))
                self.assertEqual(code, CLEAN, self.stderr)
        self.run_runner(agy_payload=payload([finding('Bug', 'Blocker')]))
        code = self.run_runner(prior={'url': report['url'], 'body': 'report\n' + self.out['report_line']},
                               agy_payload=payload([], [{'id': 'G1', 'verdict': 'not fixed', 'evidence': 'a - b'}]))
        self.assertEqual(code, BLOCKING, self.stderr)
        self.assertEqual([f['id'] for f in self.out['findings']], ['G1'])

    def test_a_report_without_the_line_is_a_first_round(self):
        code = self.run_runner(prior_text='<!-- super-review:report -->\nno Adversarial review yet\n',
                               agy_payload=payload([finding('Gap', 'Nit')]))
        self.assertEqual(code, CLEAN, self.stderr)
        self.assertIn('(none: first round)', json.loads(self.lines('agy-calls.jsonl')[0]['stdin'])['message']['content'])
        self.assertEqual(self.out['findings'][0]['id'], 'G1')

    # --- a failed-open round never clears an open Gemini block (story 19) -----------------

    OPEN_BLOCKER = {'id': 'G2', 'class': 'Bug', 'severity': 'Blocker', 'file': 'calc.py', 'line': 2,
                    'claim': 'subtracts', 'evidence': 'a - b'}

    def assert_skipped_blocked(self, code, ids):
        self.assertEqual(code, SKIPPED_BLOCKED, self.stderr)
        status = self.assert_status('failure', 'Adversarial review skipped')
        self.assertIn('still open', status['description'])
        self.assertEqual(self.out['verdict'], 'failed-open')
        self.assertTrue(self.out['reason'])
        self.assertEqual(self.out['open_blockers'], ids)
        self.assertEqual([f['id'] for f in self.out['findings']], ids)
        self.assertTrue(all(f['blocking'] for f in self.out['findings']))
        return status

    def test_a_failed_open_round_with_an_open_blocker_sets_failure(self):
        status = self.assert_skipped_blocked(self.run_runner(prior=[self.OPEN_BLOCKER], agy_mode='denied'), ['G2'])
        self.assertIn('G2', status['description'])

    def test_a_failed_open_result_with_an_open_blocker_sets_failure(self):
        self.assert_skipped_blocked(self.from_result('not json', prior=[self.OPEN_BLOCKER]), ['G2'])

    def test_a_failed_open_round_with_only_non_blocking_priors_still_passes(self):
        prior = [dict(self.OPEN_BLOCKER, id='G1', **{'class': 'Over-engineering', 'severity': 'Should-fix'}),
                 dict(self.OPEN_BLOCKER, severity='Nit'),
                 dict(self.OPEN_BLOCKER, id='G3', severity='Deepening')]
        self.assert_failed_open(self.run_runner(prior=prior, agy_mode='exit'))

    def test_a_stripped_prior_finding_fails_closed(self):
        self.assert_skipped_blocked(self.run_runner(prior=[{'id': 'G4'}], agy_mode='exit'), ['G4'])

    def test_many_open_blockers_keep_the_description_within_140(self):
        prior = [dict(self.OPEN_BLOCKER, id=f'G{n}') for n in range(1, 40)]
        self.assert_skipped_blocked(self.run_runner(prior=prior, agy_mode='exit'), [f'G{n}' for n in range(1, 40)])

    def test_a_failed_open_round_keeps_the_earlier_findings_in_the_report_line(self):
        self.assert_skipped_blocked(self.run_runner(prior=[self.OPEN_BLOCKER], agy_mode='exit'), ['G2'])
        os.remove(os.path.join(self.bin, 'statuses.jsonl'))
        code = self.run_runner(prior_text=self.out['report_line'], agy_payload=payload(
            [], [{'id': 'G2', 'verdict': 'not fixed', 'evidence': 'still a - b'}]))
        self.assertEqual(code, BLOCKING, self.stderr)
        self.assertEqual(self.out['findings'][0]['id'], 'G2')
        # A later Gemini pass that no longer reports it clears it.
        os.remove(os.path.join(self.bin, 'statuses.jsonl'))
        code = self.run_runner(prior_text=self.out['report_line'], agy_payload=payload(
            [], [{'id': 'G2', 'verdict': 'fixed', 'evidence': 'calc.py:2 a + b'}]))
        self.assertEqual(code, CLEAN, self.stderr)
        self.assert_status('success', 'clean')


REQUEST_SCOPE = 'c' * 64


def gh_comment(number, body, second, login='owner', actor='User'):
    at = f'2026-11-30T00:00:{second:02d}Z'
    return {'id': number * 100 + second, 'body': body, 'created_at': at, 'updated_at': at,
            'user': {'login': login, 'type': actor}}


def request_block(head=SHA):
    marker = json.dumps({'head': head, 'pr': 7, 'repo': 'acme/app', 'scope': REQUEST_SCOPE},
                        sort_keys=True, separators=(',', ':'))
    return ('Reason tag: 🙋 needs you — merge policy: a human must approve\napproval-request: ' + marker)


class HumanOverrideTest(RunnerBase):
    """--human-override: the one way the Reviewer sets super-review/adversarial to success itself,
    and only on a trusted `done` replying to the Reviewer's own dispute 🙋 for those G-ids."""

    OVERRIDDEN, REFUSED, HELD = 0, 13, 15

    def setUp(self):
        super().setUp()
        self.pr_head(SHA)

    def pr_head(self, head):
        self.write('approval-pr', json.dumps([{'data': {'repository': {'defaultBranchRef': {'name': 'main'},
            'pullRequest': {'headRefOid': head, 'state': 'OPEN', 'baseRefName': 'main', 'body': '',
                            'closingIssuesReferences': {'pageInfo': {'hasNextPage': False, 'endCursor': None},
                                                        'nodes': []}}}}}]))

    def comments(self, *comments):
        self.write('comments-7', json.dumps([list(comments)]))

    def override(self, *extra, disputed='G1', **kwargs):
        flags = ('--disputed', disputed) if disputed is not None else ()
        return self.run_runner('--human-override', *flags, *extra, **kwargs)

    def dispute_block(self, disputed='G1'):
        """The 🙋 dispute block the Reviewer posts: the marker a refused override prints."""
        saved = self.read('comments-7') if os.path.exists(os.path.join(self.bin, 'comments-7')) else None
        self.comments()
        self.assertEqual(self.override(disputed=disputed), self.REFUSED, self.stderr)
        if saved is not None:
            self.write('comments-7', saved)
        return 'Reason tag: 🙋 needs you — the Reviewer disputes ' + disputed + '\n' + self.out['approval_request']

    def test_a_trusted_done_on_the_dispute_sets_success_human_override(self):
        self.comments(gh_comment(7, self.dispute_block(), 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(), self.OVERRIDDEN, self.stderr)
        status = self.assert_status('success', 'human override')
        self.assertTrue(status['description'].startswith('human override'))
        self.assertEqual(self.out['verdict'], 'human-override')
        self.assertEqual(self.out['approver'], 'owner')
        self.assertEqual(self.out['disputed'], ['G1'])
        self.assertEqual(self.lines('agy-calls.jsonl'), [], 'an override never calls agy')

    def test_no_done_sets_nothing_and_prints_the_dispute_marker(self):
        self.comments(gh_comment(7, self.dispute_block(), 1))
        self.assertEqual(self.override(), self.REFUSED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])
        self.assertEqual(self.out['verdict'], 'override-refused')
        self.assertIn('done', self.out['reason'])
        marker = self.out['approval_request']
        self.assertTrue(marker.startswith('approval-request: '))
        request = json.loads(marker[len('approval-request: '):])
        self.assertEqual((request['repo'], request['pr'], request['head']), ('acme/app', 7, SHA))
        self.assertRegex(request['scope'], r'^[0-9a-f]{64}$')

    def test_a_done_on_another_needs_you_request_on_this_head_sets_nothing(self):
        # A merge-policy, migration or any other 🙋 pinned to this head is not the dispute.
        self.comments(gh_comment(7, request_block(), 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(), self.REFUSED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])
        self.assertIn('approval_request', self.out)

    def test_a_done_on_a_dispute_of_other_g_ids_sets_nothing(self):
        self.comments(gh_comment(7, self.dispute_block('G2'), 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(disputed='G1'), self.REFUSED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_a_dispute_superseded_by_a_newer_needs_you_request_sets_nothing(self):
        self.comments(gh_comment(7, self.dispute_block(), 1), gh_comment(7, request_block(), 2),
                      gh_comment(7, 'done', 3))
        self.assertEqual(self.override(), self.REFUSED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_disputed_ids_are_order_and_duplicate_free(self):
        self.comments(gh_comment(7, self.dispute_block('G10,G2'), 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(disputed='G2, G10,G2'), self.OVERRIDDEN, self.stderr)
        self.assertEqual(self.out['disputed'], ['G2', 'G10'])

    def test_disputed_is_required_and_must_name_g_ids(self):
        for disputed in (None, '', 'X1', 'G1,R3', 'g1'):
            with self.subTest(disputed=disputed):
                self.assertEqual(self.override(disputed=disputed), USAGE, self.stderr)
        self.assertEqual(self.run_runner('--disputed', 'G1', agy_payload=payload()), USAGE)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_a_done_on_a_request_for_an_older_head_sets_nothing(self):
        self.comments(gh_comment(7, request_block(OTHER), 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(), self.REFUSED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_a_done_from_a_bot_or_without_a_request_sets_nothing(self):
        block = self.dispute_block()
        for comments in ([gh_comment(7, block, 1), gh_comment(7, 'done', 2, login='ci', actor='Bot')],
                         [gh_comment(7, 'done', 2)]):
            with self.subTest(comments=comments):
                self.comments(*comments)
                self.assertEqual(self.override(), self.REFUSED, self.stderr)
                self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_a_moved_head_sets_nothing(self):
        self.pr_head(OTHER)
        self.comments(gh_comment(7, request_block(OTHER), 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(), HEAD_MOVED, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_a_halted_run_sets_nothing(self):
        self.comments(gh_comment(7, self.dispute_block(), 1), gh_comment(7, 'done', 2))
        with open(os.path.join(self.dir, 'github-halt.json'), 'w') as stream:
            stream.write('{"reason": "test"}')
        self.assertEqual(self.override(), 79, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl'), [])

    def test_override_takes_no_findings_input(self):
        self.comments(gh_comment(7, self.dispute_block(), 1), gh_comment(7, 'done', 2))
        path = os.path.join(self.dir, 'result.json')
        with open(path, 'w') as stream:
            stream.write(payload())
        self.assertEqual(self.override('--from-result', path), USAGE)
        self.assertEqual(self.override(prior=[]), USAGE)
        self.assertEqual(self.lines('statuses.jsonl'), [])


    # --- a human override holds for its head (#44: no loop back to 🙋) ------------------

    def overridden_after_blocking(self):
        """Round 1 G1 blocking, the dispute done, the override set, then a newer merge-policy 🙋 done."""
        self.assertEqual(self.run_runner(agy_payload=payload([finding()])), BLOCKING, self.stderr)
        report = self.out['report_line']
        block = self.dispute_block()
        self.comments(gh_comment(7, block, 1), gh_comment(7, 'done', 2))
        self.assertEqual(self.override(), self.OVERRIDDEN, self.stderr)
        self.comments(gh_comment(7, block, 1), gh_comment(7, 'done', 2),
                      gh_comment(7, request_block(), 3), gh_comment(7, 'done', 4))
        return report, len(self.lines('agy-calls.jsonl'))

    def assert_held(self, code, report, calls):
        self.assertEqual(code, self.HELD, self.stderr)
        self.assertEqual([s['state'] for s in self.lines('statuses.jsonl')], ['failure', 'success'],
                         'a later round on the overridden head must not write the status')
        self.assertEqual(len(self.lines('agy-calls.jsonl')), calls, 'a held head never calls agy')
        self.assertEqual(self.out['verdict'], 'held')
        self.assertTrue(self.out['status']['description'].startswith('human override'))
        self.assertFalse(self.out['status']['set'])
        self.assertEqual(self.out['report_line'], report, 'the earlier Gemini findings carry over')

    def test_a_later_round_on_the_overridden_head_keeps_the_override(self):
        report, calls = self.overridden_after_blocking()
        code = self.run_runner(prior_text=report, agy_payload=payload([finding(prior_id='G1')]))
        self.assert_held(code, report, calls)

    def test_a_t3_round_on_the_overridden_head_is_held_too(self):
        report, calls = self.overridden_after_blocking()
        self.config['adversarial_reviewer']['backend'] = 't3'
        self.assertEqual(self.run_runner('--print-request', prior_text=report), self.HELD, self.stderr)
        self.assertNotIn('task', self.out)
        path = os.path.join(self.dir, 'result.json')
        with open(path, 'w') as stream:
            stream.write(payload([finding(prior_id='G1')]))
        self.assert_held(self.run_runner('--from-result', path, prior_text=report), report, calls)

    def test_a_newer_runner_result_after_the_override_is_not_held(self):
        report, _ = self.overridden_after_blocking()
        with open(os.path.join(self.bin, 'statuses.jsonl'), 'a') as log:
            log.write(json.dumps({'path': f'repos/acme/app/statuses/{SHA}', 'context': CONTEXT,
                                  'state': 'failure', 'description': '1 blocking: G1 Blocker'}) + '\n')
        self.assertEqual(self.run_runner(prior_text=report, agy_payload=payload([finding(prior_id='G1')])),
                         BLOCKING, self.stderr)

    def test_a_clean_success_is_not_a_hold(self):
        self.assertEqual(self.run_runner(agy_payload=payload()), CLEAN, self.stderr)
        self.assertEqual(self.run_runner(agy_payload=payload([finding()])), BLOCKING, self.stderr)

    def test_a_new_head_needs_a_new_review(self):
        report, calls = self.overridden_after_blocking()
        self.write('heads', OTHER)
        meta = json.loads(self.read('meta'))
        self.write('meta', json.dumps(dict(meta, headRefOid=OTHER)))
        code = self.run_runner(prior_text=report, head=OTHER, agy_payload=payload([finding(prior_id='G1')]))
        self.assertEqual(code, BLOCKING, self.stderr)
        self.assertEqual(self.lines('statuses.jsonl')[-1]['path'], f'repos/acme/app/statuses/{OTHER}')


if __name__ == '__main__':
    unittest.main()
