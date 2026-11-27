#!/usr/bin/env python3
"""Fork F3: soft read failures and merge-policy scan edges (ported from keystone). Stdlib only.

    python3 tests/test_github_read_soft.py

An agent's malformed or not-found read fails that one call (exit 64) and the run
keeps going; auth failures still halt (79), and scripts that set
SB_GITHUB_READ_STRICT=1 keep halting. A fake `gh` on PATH answers from canned
files; SB_GITHUB_HALT_FILE keeps the halt marker in a temp dir.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
HELPER = os.path.join(ROOT, 'scripts', 'super-board-github-read.py')
POLICY = os.path.join(ROOT, 'scripts', 'super-board-merge-policy.py')
SHA = 'a' * 40

# Answers by the first two args; `api` answers by the endpoint so paging can be faked.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
d = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(d, 'calls'), 'a') as log:
    log.write(json.dumps(args) + '\n')
answer = json.load(open(os.path.join(d, 'answer.json')))
key = args[1].split('?')[0] if args[0] == 'api' else ' '.join(args[:2])
a = answer.get(key, answer.get('*', {}))
if a.get('halt'):
    open(a['halt'], 'w').write('{}')
sys.stdout.write(a.get('out', ''))
sys.stderr.write(a.get('err', ''))
sys.exit(a.get('rc', 0))
'''


class SoftReadTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.halt = os.path.join(self.dir, 'github-halt.json')
        gh = os.path.join(self.dir, 'gh')
        with open(gh, 'w') as stream:
            stream.write(FAKE_GH)
        os.chmod(gh, 0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def answer(self, **by_key):
        with open(os.path.join(self.dir, 'answer.json'), 'w') as stream:
            json.dump(by_key, stream)

    def calls(self):
        path = os.path.join(self.dir, 'calls')
        return [json.loads(line) for line in open(path)] if os.path.exists(path) else []

    def run_helper(self, *args, strict=False):
        env = {**os.environ, 'PATH': f'{self.dir}:{os.environ["PATH"]}',
               'SB_GITHUB_HALT_FILE': self.halt, 'SB_GITHUB_RETRY_DELAY': '0'}
        env.pop('SB_GITHUB_READ_STRICT', None)
        if strict:
            env['SB_GITHUB_READ_STRICT'] = '1'
        return subprocess.run(['python3', HELPER, *args], capture_output=True, text=True, env=env,
                              timeout=30, cwd=self.dir)

    def assert_soft(self, result):
        self.assertEqual(result.returncode, 64, result.stderr)
        self.assertIn('the run continues', result.stderr)
        self.assertFalse(os.path.exists(self.halt))

    def assert_halted(self, result):
        self.assertEqual(result.returncode, 79, result.stderr)
        self.assertTrue(os.path.exists(self.halt))

    # Keystone #351: an agent's `pr view` on an issue number halted every lane.
    def test_a_404_is_an_answer_not_an_outage(self):
        self.answer(**{'*': {'rc': 1, 'err': 'gh: Not Found (HTTP 404)'}})
        self.assert_soft(self.run_helper('--kind', 'json', '--', 'api', 'repos/acme/app/branches/main/protection'))
        self.assertEqual(len(self.calls()), 1)

    def test_a_pr_number_that_does_not_resolve_is_an_answer(self):
        self.answer(**{'pr view': {'rc': 1, 'err': "GraphQL: Could not resolve to a PullRequest with the number of 12. (repository.pullRequest)"}})
        self.assert_soft(self.run_helper('--kind', 'merge-state', '--', 'pr', 'view', '12', '--json', 'state,headRefOid,mergeCommit'))

    def test_strict_scripts_still_halt_on_a_404(self):
        self.answer(**{'*': {'rc': 1, 'err': 'gh: Not Found (HTTP 404)'}})
        self.assert_halted(self.run_helper('--kind', 'json', '--', 'api', 'repos/acme/app/pulls/9', strict=True))

    def test_bad_credentials_still_halt(self):
        self.answer(**{'*': {'rc': 1, 'err': 'gh: Bad credentials (HTTP 401)'}})
        self.assert_halted(self.run_helper('--kind', 'merge-state', '--', 'pr', 'view', '7', '--json', 'state,headRefOid,mergeCommit'))

    # Wave 9, 2026-11-18: one lane's read with a field gh lacks halted the board.
    def test_unknown_json_field_fails_only_the_call(self):
        self.answer(**{'pr view': {'rc': 1, 'err': 'Unknown JSON field: "mergeable"\n'}})
        result = self.run_helper('--kind', 'merge-state', '--', 'pr', 'view', '7', '--json', 'mergeable')
        self.assert_soft(result)
        self.assertIn('state,headRefOid,mergeCommit', result.stderr)
        self.assertEqual(len(self.calls()), 1)

    def test_strict_scripts_still_halt_on_an_unknown_json_field(self):
        self.answer(**{'pr view': {'rc': 1, 'err': 'Unknown JSON field: "mergeable"\n'}})
        self.assert_halted(self.run_helper('--kind', 'merge-state', '--', 'pr', 'view', '7', '--json', 'mergeable', strict=True))

    def test_slurp_with_jq_fails_before_reaching_github(self):
        self.answer()
        result = self.run_helper('--kind', 'json', '--', 'api', 'repos/acme/app/pulls', '--paginate', '--slurp', '--jq', '.[]')
        self.assert_soft(result)
        self.assertEqual(self.calls(), [])

    # Wave 3, 2026-11-16: gh never fills {owner}/{repo} inside a GraphQL query string.
    def test_literal_placeholders_in_a_query_fail_before_reaching_github(self):
        self.answer()
        result = self.run_helper('--kind', 'json', '--', 'api', 'graphql', '-f',
                                 'query=query{repository(owner:"{owner}",name:"{repo}"){id}}')
        self.assert_soft(result)
        self.assertIn("-F owner='{owner}'", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_escape_refusal_fails_only_the_call(self):
        self.answer(**{'*': {'rc': 1, 'err': 'refusing to print terminal escape sequences; use --allow-escape-sequences'}})
        self.assert_soft(self.run_helper('--kind', 'json', '--', 'api', 'repos/acme/app/actions/jobs/5/logs'))

    # PRs #105, #107: committed QA logs carry escape codes and gh refused the diff.
    def test_a_pr_diff_allows_escape_sequences(self):
        diff = 'diff --git a/x.log b/x.log\n--- a/x.log\n+++ b/x.log\n@@ -0,0 +1 @@\n+\x1b[31mred\x1b[0m\n'
        self.answer(**{'pr diff': {'out': diff}})
        meta = os.path.join(self.dir, 'meta.json')
        with open(meta, 'w') as stream:
            json.dump({'files': [{'path': 'x.log'}], 'additions': 1, 'deletions': 0, 'changedFiles': 1,
                       'labels': [], 'body': ''}, stream)
        result = self.run_helper('--kind', 'diff', '--meta', meta, '--', 'pr', 'diff', '7')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('--allow-escape-sequences', self.calls()[0])

    # `gh pr view --json files` stops at 100 files; the metadata read pages the rest.
    def test_metadata_over_100_files_pages_the_file_list(self):
        files = [{'filename': f'f{i}.txt', 'additions': 1, 'deletions': 0} for i in range(150)]
        view = {'files': [{'path': f'f{i}.txt', 'additions': 1, 'deletions': 0} for i in range(100)],
                'labels': [], 'body': '', 'additions': 150, 'deletions': 0, 'changedFiles': 150}
        self.answer(**{'pr view': {'out': json.dumps(view)},
                       'repos/acme/app/pulls/7/files': {'out': json.dumps([files[:100], files[100:]])}})
        result = self.run_helper('--kind', 'metadata', '--', 'pr', 'view', '7', '--repo', 'acme/app',
                                 '--json', 'files,labels,body,additions,deletions,changedFiles', strict=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([f['path'] for f in json.loads(result.stdout)['files']], [f'f{i}.txt' for i in range(150)])


    def paging_view(self):
        return {'files': [{'path': f'f{i}.txt', 'additions': 1, 'deletions': 0} for i in range(100)],
                'labels': [], 'body': '', 'additions': 150, 'deletions': 0, 'changedFiles': 150}

    def paging_calls(self):
        return [c for c in self.calls() if c[:2] == ['api', 'repos/acme/app/pulls/7/files?per_page=100']]

    # Paging goes through the same retry/halt path as every other read.
    def test_paging_with_an_auth_failure_halts_at_once(self):
        self.answer(**{'pr view': {'out': json.dumps(self.paging_view())},
                       'repos/acme/app/pulls/7/files': {'rc': 1, 'err': 'HTTP 401: Bad credentials'}})
        result = self.run_helper('--kind', 'metadata', '--', 'pr', 'view', '7', '--repo', 'acme/app',
                                 '--json', 'files,labels,body,additions,deletions,changedFiles')
        self.assert_halted(result)
        self.assertEqual(len(self.paging_calls()), 1)

    def test_paging_stops_at_a_halt_marker(self):
        self.answer(**{'pr view': {'out': json.dumps(self.paging_view()), 'halt': self.halt},
                       'repos/acme/app/pulls/7/files': {'out': '[[]]'}})
        result = self.run_helper('--kind', 'metadata', '--', 'pr', 'view', '7', '--repo', 'acme/app',
                                 '--json', 'files,labels,body,additions,deletions,changedFiles')
        self.assertEqual(result.returncode, 79, result.stderr)
        self.assertEqual(self.paging_calls(), [])


class MergePolicyScanTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def plan(self, diff, paths, config=None):
        files = {'config.json': json.dumps(config or {'merge_policy': {'default': 'auto'}}),
                 'meta.json': json.dumps({'labels': [], 'body': '', 'additions': 1, 'deletions': 0,
                                          'files': [{'path': p, 'additions': 1, 'deletions': 0} for p in paths]})}
        for name, text in files.items():
            with open(os.path.join(self.dir, name), 'w') as stream:
                stream.write(text)
        with open(os.path.join(self.dir, 'diff'), 'w', newline='') as stream:
            stream.write(diff)
        result = subprocess.run(['python3', POLICY, '--config', os.path.join(self.dir, 'config.json'),
                                 '--meta', os.path.join(self.dir, 'meta.json'), '--diff', os.path.join(self.dir, 'diff')],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return {h['category'] for h in json.loads(result.stdout)['human']}

    # A \r inside a log line made splitlines() start a new, unprefixed line, so the
    # keyword after it escaped the scan.
    def test_an_added_line_with_a_carriage_return_is_scanned_whole(self):
        diff = 'diff --git a/app.php b/app.php\n--- a/app.php\n+++ b/app.php\n@@ -0,0 +1 @@\n+progress\r$x = bcrypt($pw);\n'
        self.assertIn('auth', self.plan(diff, ['app.php']))

    def test_evidence_under_runs_dir_is_not_keyword_scanned(self):
        log = 'docs/super-board/runs/issue-1-qa-v1/test.log'
        diff = f'diff --git a/{log} b/{log}\n--- a/{log}\n+++ b/{log}\n@@ -0,0 +1 @@\n+Hash::make bcrypt\n'
        self.assertNotIn('auth', self.plan(diff, [log]))

    def test_evidence_follows_a_custom_runs_dir(self):
        log = 'proof/issue-1/test.log'
        diff = f'diff --git a/{log} b/{log}\n--- a/{log}\n+++ b/{log}\n@@ -0,0 +1 @@\n+bcrypt\n'
        config = {'merge_policy': {'default': 'auto'}, 'paths': {'runs_dir': 'proof/'}}
        self.assertNotIn('auth', self.plan(diff, [log], config))

    def test_code_beside_evidence_is_still_scanned(self):
        log = 'docs/super-board/runs/issue-1-qa-v1/test.log'
        diff = (f'diff --git a/{log} b/{log}\n--- a/{log}\n+++ b/{log}\n@@ -0,0 +1 @@\n+fine\n'
                'diff --git a/app.php b/app.php\n--- a/app.php\n+++ b/app.php\n@@ -0,0 +1 @@\n+bcrypt($pw);\n')
        self.assertIn('auth', self.plan(diff, [log, 'app.php']))


if __name__ == '__main__':
    unittest.main()
