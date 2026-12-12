"""Offline tests for the merge gate's CI-green check (fork F1, ported from keystone). Stdlib only.

    python3 tests/test_merge_gate_ci.py

The check is on only when the config has `ci_required_checks` (`[]` = on, no named
checks). CI does not run on a draft PR, so its checks report SKIPPED, which GitHub
counts as passing. These cases pin that the gate never reads that as green. Each case builds a
throwaway repo with a bare origin (the green path fetches and merges the base for
real), puts a fake `gh` on PATH that answers from a stubbed check list, and keeps the
halt file and merge lock inside the temp dir. Pending cases run for real and stop at
exit 21 before any git work; green cases run with --dry-run, which stops before the
merge.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import time
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
GATE = os.path.join(ROOT, 'scripts', 'super-board-merge-gate.sh')
BRANCH = 'issue-1-ci-ready'
RUNS_DIR = 'docs/super-board/runs'
REQUIRED = ['deploy-scripts', 'ci (8.5, 1)']

FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
d = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
def out(name):
    sys.stdout.write(open(os.path.join(d, name)).read())
if args[:2] == ['pr', 'merge']:
    sys.exit(0)
if args[:2] == ['pr', 'diff']:
    out('diff'); sys.exit(0)
if args[:2] == ['pr', 'view'] and '--json' in args:
    fields = args[args.index('--json') + 1]
    sha = open(os.path.join(d, 'sha')).read().strip()
    if fields == 'headRefName,headRefOid':
        print(f'issue-1-ci-ready {sha}'); sys.exit(0)
    if fields == 'state,mergeCommit,headRefOid':
        print(json.dumps({'state': 'OPEN', 'mergeCommit': None, 'headRefOid': sha})); sys.exit(0)
    if fields.startswith('labels,files'):
        out('meta'); sys.exit(0)
    if fields == 'headRefOid,statusCheckRollup':
        # Commit statuses belong to one commit: only those set on the head are in its rollup.
        statuses = json.load(open(os.path.join(d, 'statuses'))).get(sha, [])
        rollup = json.load(open(os.path.join(d, 'checks'))) + statuses
        print(json.dumps({'headRefOid': sha, 'statusCheckRollup': rollup}))
        sys.exit(0)
sys.stderr.write('fake gh: unexpected call: ' + ' '.join(args) + '\n')
sys.exit(1)
'''


def check(name, conclusion='SUCCESS', status='COMPLETED', job=1):
    return {'__typename': 'CheckRun', 'name': name, 'workflowName': 'tests', 'status': status,
            'conclusion': conclusion if status == 'COMPLETED' else None,
            'completedAt': '2026-11-19T10:00:00Z' if status == 'COMPLETED' else None,
            'detailsUrl': f'https://github.com/acme/app/actions/runs/1/job/{job}'}


ADVERSARIAL = 'super-review/adversarial'  # legacy, before ADR-0008: still counts as Gemini's pass
GEMINI = 'super-review/adversarial-gemini'
CODEX = 'super-review/adversarial-codex'


def adversarial(state, started='2026-11-19T10:00:00Z', context=ADVERSARIAL):
    # The fields `gh pr view --json statusCheckRollup` gives a commit status (no description).
    return {'__typename': 'StatusContext', 'context': context, 'state': state, 'startedAt': started,
            'targetUrl': 'https://github.com/acme/app/pull/7'}


class GateFixture(unittest.TestCase):
    """Throwaway repo + fake gh; no tests of its own."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.bin = os.path.join(self.dir, 'bin')
        self.repo = os.path.join(self.dir, 'repo')
        os.makedirs(self.bin)
        gh = os.path.join(self.bin, 'gh')
        with open(gh, 'w') as stream:
            stream.write(FAKE_GH)
        os.chmod(gh, 0o755)
        self.git_env = {**os.environ, 'GIT_AUTHOR_NAME': 't', 'GIT_AUTHOR_EMAIL': 't@example.com',
                        'GIT_COMMITTER_NAME': 't', 'GIT_COMMITTER_EMAIL': 't@example.com'}
        origin = os.path.join(self.dir, 'origin.git')
        self.git('init', '--bare', '-q', '-b', 'main', origin, cwd=self.dir)
        self.git('clone', '-q', origin, self.repo, cwd=self.dir)
        self.commit('README.md', 'base\n')
        self.git('push', '-q', 'origin', 'HEAD:main')
        self.git('checkout', '-q', '-b', BRANCH)
        self.sha = self.commit('app.txt', 'change\n')
        self.git('push', '-q', 'origin', BRANCH)
        self.write('sha', self.sha)

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args, cwd=None):
        result = subprocess.run(['git', *args], cwd=cwd or self.repo, env=self.git_env,
                                capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def commit(self, path, text):
        with open(os.path.join(self.repo, path), 'w') as stream:
            stream.write(text)
        self.git('add', path)
        self.git('commit', '-q', '-m', path)
        return self.git('rev-parse', 'HEAD')

    def write(self, name, text):
        with open(os.path.join(self.bin, name), 'w') as stream:
            stream.write(text)

    def gate(self, checks, files=('app/Http/Kernel.php',), required=(), dry_run=False, verify=('git diff --check',),
             runs_dir=RUNS_DIR, adversarial_reviewer=None, statuses=None):
        config = {'base_branch': 'main', 'repo': {'path': self.repo, 'remote': 'https://github.com/acme/app'},
                  'verify_commands': list(verify)}
        if runs_dir is not None:
            config['paths'] = {'runs_dir': runs_dir}
        if required is not None:
            config['ci_required_checks'] = list(required)
        if adversarial_reviewer is not None:
            config['adversarial_reviewer'] = adversarial_reviewer
        config_path = os.path.join(self.dir, 'config.json')
        with open(config_path, 'w') as stream:
            json.dump(config, stream)
        self.write('checks', json.dumps(checks))
        self.write('statuses', json.dumps(statuses or {}))
        self.write('meta', json.dumps({'labels': [], 'files': [{'path': f} for f in files], 'body': '',
                                       'additions': len(files), 'deletions': 0, 'changedFiles': len(files)}))
        self.write('diff', ''.join(f'diff --git a/{f} b/{f}\n--- a/{f}\n+++ b/{f}\n@@ -0,0 +1 @@\n+x\n' for f in files))
        env = {**self.git_env, 'PATH': f'{self.bin}:{os.environ["PATH"]}',
               'SB_GITHUB_HALT_FILE': os.path.join(self.dir, 'github-halt.json'), 'SB_GITHUB_RETRY_DELAY': '0'}
        env.pop('SB_REPO_PATH', None)
        command = ['bash', GATE, '--config', config_path, '--pr', '7', '--expect-head', self.sha, '--lock-timeout', '5']
        if dry_run:
            command.append('--dry-run')
        return subprocess.run(command, capture_output=True, text=True, env=env, timeout=120, cwd=self.repo)

    def assert_pending(self, result, line):
        self.assertEqual(result.returncode, 21, result.stderr)
        self.assertIn(f'ci-pending: {line}', result.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.dir, 'github-halt.json')))

    def assert_green(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('CI green on', result.stderr)
        self.assertNotIn('a real run would exit', result.stderr)
        self.assertEqual(result.stdout.strip(), '')


class MergeGateCiTest(GateFixture):
    def test_all_skipped_without_a_required_list_is_pending(self):
        checks = [check('deploy-scripts', 'SKIPPED', job=1), check('ci', 'SKIPPED', job=2), check('lint', 'SKIPPED', job=3)]
        self.assert_pending(self.gate(checks), 'every check SKIPPED')

    def test_skipped_beside_success_without_a_required_list_is_green(self):
        checks = [check('deploy-scripts', job=1), check('browser', 'SKIPPED', job=2)]
        self.assert_green(self.gate(checks, dry_run=True))

    def test_a_required_check_skipped_is_pending(self):
        checks = [check('deploy-scripts', 'SKIPPED', job=1), check('ci (8.5, 1)', job=2)]
        self.assert_pending(self.gate(checks, required=REQUIRED), 'deploy-scripts (required, skipped)')

    def test_a_required_check_missing_is_pending(self):
        checks = [check('deploy-scripts', job=1), check('browser', 'SKIPPED', job=2)]
        self.assert_pending(self.gate(checks, required=REQUIRED), 'ci (8.5, 1) (required, missing)')

    def test_every_required_check_success_is_green(self):
        checks = [check('deploy-scripts', job=1), check('ci (8.5, 1)', job=2), check('browser', 'SKIPPED', job=3)]
        self.assert_green(self.gate(checks, required=REQUIRED, dry_run=True))

    def test_a_skipped_draft_attempt_superseded_by_a_success_is_green(self):
        draft = check('deploy-scripts', 'SKIPPED', job=1)
        draft['completedAt'] = '2026-11-19T09:00:00Z'
        checks = [draft, check('deploy-scripts', job=5), check('ci (8.5, 1)', job=6)]
        self.assert_green(self.gate(checks, required=REQUIRED, dry_run=True))

    def test_zero_checks_with_only_runs_dir_files_is_green(self):
        files = (f'{RUNS_DIR}/issue-1-qa-v1/desktop.png', f'{RUNS_DIR}/2026-11-19-keystone-api.md')
        self.assert_green(self.gate([], files=files, required=REQUIRED, dry_run=True))

    def test_zero_checks_with_runs_dir_unset_uses_the_merge_policy_default(self):
        # merge-policy reads paths.runs_dir with the default docs/super-board/runs.
        files = ('docs/super-board/runs/issue-1-qa-v1/desktop.png',)
        self.assert_green(self.gate([], files=files, required=REQUIRED, dry_run=True, runs_dir=None))
        self.assert_green(self.gate([], files=files, required=REQUIRED, dry_run=True, runs_dir=''))

    def test_zero_checks_with_other_files_is_pending(self):
        files = (f'{RUNS_DIR}/2026-11-19-keystone-api.md', 'app/Http/Kernel.php')
        self.assert_pending(self.gate([], files=files, required=REQUIRED), 'no checks reported yet')

    def test_zero_checks_beside_a_lookalike_dir_is_pending(self):
        self.assert_pending(self.gate([], files=(f'{RUNS_DIR}-old/notes.md',)), 'no checks reported yet')

    def test_a_running_check_is_still_pending(self):
        checks = [check('deploy-scripts', job=1), check('ci (8.5, 1)', status='IN_PROGRESS', job=2)]
        self.assert_pending(self.gate(checks, required=REQUIRED), 'ci (8.5, 1)')

    def test_a_failed_check_is_still_red_before_pending(self):
        checks = [check('deploy-scripts', 'FAILURE', job=1)]
        result = self.gate(checks, required=REQUIRED)
        self.assertEqual(result.returncode, 20, result.stderr)
        self.assertIn('ci-failed: deploy-scripts (FAILURE)', result.stdout)

    def test_a_startup_failure_cannot_start(self):
        checks = [check('deploy-scripts', 'STARTUP_FAILURE', job=1)]
        result = self.gate(checks, required=REQUIRED)
        self.assertEqual(result.returncode, 22, result.stderr)
        self.assertIn('ci-cannot-start: deploy-scripts', result.stdout)

    def test_no_ci_required_checks_key_skips_the_ci_read(self):
        # Upstream behaviour: without the key the gate never reads the rollup, so a
        # red check does not stop a dry run.
        checks = [check('deploy-scripts', 'FAILURE', job=1)]
        result = self.gate(checks, required=None, dry_run=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('CI green on', result.stderr)
        self.assertNotIn('ci-failed', result.stdout)

    def test_a_failed_verify_keeps_the_full_log(self):
        result = self.gate([check('deploy-scripts', job=1)], dry_run=True, verify=['seq 1 50; false'])
        self.assertEqual(result.returncode, 2, result.stderr)
        kept = os.path.join(self.repo, '.claude', 'super-board', 'inflight', f'gate-7-{self.sha[:7]}.log')
        self.assertIn(f'full verify log kept at {kept}', result.stderr)
        with open(kept) as stream:
            self.assertEqual(stream.read().split(), [str(n) for n in range(1, 51)])

    def test_gate_start_prunes_kept_logs_older_than_14_days(self):
        # Fork F8: kept verify logs are pruned when the gate starts.
        inflight = os.path.join(self.repo, '.claude', 'super-board', 'inflight')
        os.makedirs(inflight)
        old = os.path.join(inflight, 'gate-3-abcdef1.log')
        fresh = os.path.join(inflight, 'gate-4-abcdef2.log')
        other = os.path.join(inflight, 'notes-old.log')
        for path in (old, fresh, other):
            with open(path, 'w') as stream:
                stream.write('x')
        now = time.time()
        os.utime(old, (now - 15 * 86400, now - 15 * 86400))
        os.utime(fresh, (now - 13 * 86400, now - 13 * 86400))
        os.utime(other, (now - 30 * 86400, now - 30 * 86400))
        self.assert_green(self.gate([check('deploy-scripts', job=1)], dry_run=True))
        self.assertFalse(os.path.exists(old))
        self.assertTrue(os.path.exists(fresh))
        self.assertTrue(os.path.exists(other))


class AdversarialGateTest(GateFixture):
    """Fork F16 (ai-core #47, ADR-0005): with `adversarial_reviewer.enabled` the gate
    needs a `super-review/adversarial` success on the pinned head, CI list or not."""
    ON = {'enabled': True}

    def refused(self, result, line):
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertIn(line, result.stdout)
        self.assertIn('run the Adversarial step', result.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.dir, 'github-halt.json')))

    def test_enabled_and_passing_on_the_head_goes_ahead_without_ci_required_checks(self):
        result = self.gate([], required=None, dry_run=True, adversarial_reviewer=self.ON,
                           statuses={self.sha: [adversarial('SUCCESS')]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'Adversarial review passed on {self.sha}', result.stderr)
        self.assertNotIn('a real run would exit', result.stderr)
        self.assertEqual(result.stdout.strip(), '')

    def test_enabled_and_missing_is_refused(self):
        result = self.gate([], required=None, adversarial_reviewer=self.ON)
        self.refused(result, f'adversarial-missing: no {GEMINI} status on {self.sha}')

    def test_enabled_and_pending_is_refused(self):
        result = self.gate([], required=None, adversarial_reviewer=self.ON,
                           statuses={self.sha: [adversarial('PENDING')]})
        self.refused(result, f'adversarial-pending: {ADVERSARIAL} is PENDING on {self.sha}')

    def test_enabled_and_failing_is_refused(self):
        for state in ('FAILURE', 'ERROR'):
            with self.subTest(state=state):
                result = self.gate([], required=None, adversarial_reviewer=self.ON,
                                   statuses={self.sha: [adversarial(state)]})
                self.refused(result, f'adversarial-failed: {ADVERSARIAL} is {state} on {self.sha}')

    def test_a_pass_on_an_older_head_is_refused(self):
        older = self.git('rev-parse', 'HEAD~1')
        result = self.gate([], required=None, adversarial_reviewer=self.ON,
                           statuses={older: [adversarial('SUCCESS')]})
        self.refused(result, f'adversarial-missing: no {GEMINI} status on {self.sha}')

    def test_a_dry_run_only_reports_the_refusal(self):
        result = self.gate([], required=None, dry_run=True, adversarial_reviewer=self.ON)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('adversarial-missing:', result.stdout)
        self.assertIn('dry run: a real run would exit 23 here', result.stderr)

    def test_the_latest_status_wins(self):
        old = adversarial('FAILURE', started='2026-11-19T09:00:00Z')
        result = self.gate([], required=None, dry_run=True, adversarial_reviewer=self.ON,
                           statuses={self.sha: [old, adversarial('SUCCESS')]})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_disabled_ignores_the_status(self):
        for config in ({'enabled': False}, None):
            with self.subTest(config=config):
                result = self.gate([], required=None, dry_run=True, adversarial_reviewer=config,
                                   statuses={self.sha: [adversarial('FAILURE')]})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn('adversarial', result.stdout + result.stderr)

    def test_the_status_is_not_counted_as_ci(self):
        # F1 must not read it: alone it is not "CI green", failed it is not "CI failed".
        result = self.gate([], required=[], adversarial_reviewer=self.ON,
                           statuses={self.sha: [adversarial('SUCCESS')]})
        self.assert_pending(result, 'no checks reported yet')
        result = self.gate([check('deploy-scripts', job=1)], required=[], dry_run=True,
                           adversarial_reviewer={'enabled': False},
                           statuses={self.sha: [adversarial('FAILURE')]})
        self.assert_green(result)
        self.assertIn('(1 check(s))', result.stderr)
        result = self.gate([check('deploy-scripts', job=1)], required=[], adversarial_reviewer=self.ON,
                           statuses={self.sha: [adversarial('FAILURE')]})
        self.refused(result, f'adversarial-failed: {ADVERSARIAL} is FAILURE on {self.sha}')
        self.assertNotIn('ci-failed', result.stdout)


class TwoAdversarialReviewersGateTest(GateFixture):
    """ADR-0008: one status per Adversarial reviewer. Gemini's is super-review/adversarial-gemini
    (the legacy super-review/adversarial counts only while -gemini is missing); with codex.enabled
    the gate also needs super-review/adversarial-codex."""
    ON = AdversarialGateTest.ON
    BOTH = {'enabled': True, 'codex': {'enabled': True}}
    refused = AdversarialGateTest.refused

    def test_gemini_context_passes(self):
        result = self.gate([], required=None, dry_run=True, adversarial_reviewer=self.ON,
                           statuses={self.sha: [adversarial('SUCCESS', context=GEMINI)]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'Adversarial review passed on {self.sha} ({GEMINI})', result.stderr)

    def test_a_legacy_pass_never_masks_a_gemini_failure(self):
        statuses = [adversarial('SUCCESS', started='2026-11-19T11:00:00Z'), adversarial('FAILURE', context=GEMINI)]
        result = self.gate([], required=None, adversarial_reviewer=self.ON, statuses={self.sha: statuses})
        self.refused(result, f'adversarial-failed: {GEMINI} is FAILURE on {self.sha}')

    def test_codex_enabled_needs_its_own_pass(self):
        result = self.gate([], required=None, adversarial_reviewer=self.BOTH,
                           statuses={self.sha: [adversarial('SUCCESS', context=GEMINI)]})
        self.refused(result, f'adversarial-missing: no {CODEX} status on {self.sha}')
        self.assertNotIn(GEMINI, result.stdout)

    def test_both_passing_goes_ahead(self):
        statuses = [adversarial('SUCCESS', context=GEMINI), adversarial('SUCCESS', context=CODEX)]
        result = self.gate([], required=None, dry_run=True, adversarial_reviewer=self.BOTH,
                           statuses={self.sha: statuses})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'({CODEX})', result.stderr)
        self.assertEqual(result.stdout.strip(), '')

    def test_each_failing_reviewer_gets_its_own_line(self):
        statuses = [adversarial('FAILURE', context=GEMINI), adversarial('PENDING', context=CODEX)]
        result = self.gate([], required=None, adversarial_reviewer=self.BOTH, statuses={self.sha: statuses})
        self.refused(result, f'adversarial-failed: {GEMINI} is FAILURE on {self.sha}')
        self.assertIn(f'adversarial-pending: {CODEX} is PENDING on {self.sha}', result.stdout)

    def test_codex_off_ignores_its_status(self):
        statuses = [adversarial('SUCCESS', context=GEMINI), adversarial('FAILURE', context=CODEX)]
        for codex in ({'enabled': False}, None):
            with self.subTest(codex=codex):
                config = {'enabled': True, **({'codex': codex} if codex is not None else {})}
                result = self.gate([], required=None, dry_run=True, adversarial_reviewer=config,
                                   statuses={self.sha: statuses})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(CODEX, result.stdout + result.stderr)

    def test_codex_without_the_master_switch_is_off(self):
        result = self.gate([], required=None, dry_run=True,
                           adversarial_reviewer={'enabled': False, 'codex': {'enabled': True}})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('adversarial', result.stdout + result.stderr)

    def test_no_adversarial_status_is_counted_as_ci(self):
        statuses = [adversarial('FAILURE', context=GEMINI), adversarial('FAILURE', context=CODEX)]
        result = self.gate([check('deploy-scripts', job=1)], required=[], dry_run=True,
                           adversarial_reviewer={'enabled': False}, statuses={self.sha: statuses})
        self.assert_green(result)
        self.assertIn('(1 check(s))', result.stderr)


if __name__ == '__main__':
    unittest.main()
