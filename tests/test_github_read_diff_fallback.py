#!/usr/bin/env python3
"""F19: GitHub refuses `gh pr diff` (HTTP 406) for a diff too big for its endpoint. The read
helper then builds the same diff from local git, the PR head against its merge base with the
base branch, validated against the PR metadata as before (keystone #1524).

Each test builds a throwaway checkout whose bare origin holds `main` and refs/pull/7/head, with
a `gh` stub on PATH that fails `pr diff` and answers `pr view`."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'scripts/super-board-github-read.py'
GIT_ENV = dict(os.environ, GIT_AUTHOR_NAME='sb', GIT_AUTHOR_EMAIL='sb@example.test',
               GIT_COMMITTER_NAME='sb', GIT_COMMITTER_EMAIL='sb@example.test',
               GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1')
TOO_BIG = 'could not find pull request diff: HTTP 406: Sorry, the diff exceeded the maximum number of lines (20000)'


def git(cwd, *args):
    return subprocess.run(['git', *args], cwd=cwd, env=GIT_ENV, check=True,
                          capture_output=True, text=True).stdout


class DiffFallbackTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        (self.root / 'acme').mkdir()
        git(self.root, 'init', '-q', '--bare', 'acme/widgets.git')
        git(self.root, 'clone', '-q', 'acme/widgets.git', 'work')
        self.work = self.root / 'work'
        git(self.work, 'checkout', '-q', '-b', 'main')
        (self.work / 'app.txt').write_text('one\ntwo\nthree\n')
        git(self.work, 'add', '-A')
        git(self.work, 'commit', '-qm', 'base')
        git(self.work, 'push', '-q', 'origin', 'main')
        # PR 7: one changed line and one new file.
        (self.work / 'app.txt').write_text('one\nTWO\nthree\n')
        (self.work / 'new.txt').write_text('added\n')
        git(self.work, 'add', '-A')
        git(self.work, 'commit', '-qm', 'pr')
        git(self.work, 'push', '-q', 'origin', 'HEAD:refs/pull/7/head')
        self.head = git(self.work, 'rev-parse', 'HEAD').strip()
        self.expected = git(self.work, 'diff', '--no-color', 'HEAD~1', 'HEAD')
        # main moves on after the PR branched, so a two-dot diff would show the wrong change.
        git(self.work, 'reset', '-q', '--hard', 'HEAD~1')
        (self.work / 'later.txt').write_text('base moved on\n')
        git(self.work, 'add', '-A')
        git(self.work, 'commit', '-qm', 'later')
        git(self.work, 'push', '-q', 'origin', 'main')
        self.meta = self.root / 'meta.json'
        self.write_meta([('app.txt', 1, 1), ('new.txt', 1, 0)])
        self.halt_dir = self.root / 'halt'
        self.log = self.root / 'gh.log'

    def tearDown(self):
        self.temp.cleanup()

    def write_meta(self, files):
        self.meta.write_text(json.dumps({
            'files': [{'path': p, 'additions': a, 'deletions': d} for p, a, d in files],
            'additions': sum(a for _, a, _ in files), 'deletions': sum(d for _, _, d in files)}))

    def read(self, diff_error=TOO_BIG, strict=True, view_head=None, target=('7', '--repo', 'acme/widgets')):
        bin_dir = self.root / 'bin'
        bin_dir.mkdir(exist_ok=True)
        view = json.dumps({'baseRefName': 'main', 'headRefOid': view_head or self.head})
        gh = bin_dir / 'gh'
        gh.write_text(f'''#!/usr/bin/env bash
echo "$*" >> '{self.log}'
if [ "$1 $2" = "pr diff" ]; then echo '{diff_error}' >&2; exit 1; fi
if [ "$1 $2" = "pr view" ]; then echo '{view}'; exit 0; fi
echo "unexpected gh call: $*" >&2; exit 1
''')
        gh.chmod(0o755)
        env = dict(GIT_ENV, PATH=f'{bin_dir}:{os.environ["PATH"]}',
                   SB_GITHUB_HALT_FILE=str(self.halt_dir / 'github-halt.json'),
                   SB_GITHUB_RETRY_DELAY='0')
        env.pop('SB_GITHUB_READ_STRICT', None)
        if strict:
            env['SB_GITHUB_READ_STRICT'] = '1'
        command = ['python3', str(HELPER), *([] if strict else ['--card', '7']), '--kind', 'diff',
                   '--meta', str(self.meta), '--', 'pr', 'diff', *target]
        return subprocess.run(command, cwd=self.work, env=env, text=True, capture_output=True, timeout=60)

    def temp_refs(self):
        return git(self.work, 'for-each-ref', 'refs/super-board')

    def halts(self):
        return sorted(p.name for p in self.halt_dir.glob('*')) if self.halt_dir.exists() else []

    def test_too_big_diff_is_built_from_local_git(self):
        for strict in (True, False):  # merge gate (strict), lanes and adversarial runner (card)
            with self.subTest(strict=strict):
                r = self.read(strict=strict)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout, self.expected)
                self.assertNotIn('later.txt', r.stdout)
                self.assertIn('built it from local git', r.stderr)
                self.assertEqual(self.halts(), [])
                self.assertEqual(self.temp_refs(), '')

    def test_pr_is_read_from_the_repo_the_read_names(self):
        for target, view in [('7', 'pr view 7 --json baseRefName,headRefOid\n'),
                             ('https://github.com/acme/widgets/pull/7',
                              'pr view 7 --json baseRefName,headRefOid --repo acme/widgets')]:
            with self.subTest(target=target):
                self.log.unlink(missing_ok=True)
                r = self.read(target=(target,))
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout, self.expected)
                self.assertIn(view, self.log.read_text())

    def test_fetches_from_the_fetch_url_never_a_push_only_match(self):
        git(self.work, 'remote', 'add', 'a-decoy', '/nonexistent/elsewhere.git')
        git(self.work, 'remote', 'set-url', '--push', 'a-decoy', str(self.root / 'acme/widgets.git'))
        r = self.read()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, self.expected)

    def test_local_diff_that_disagrees_with_meta_halts_the_card(self):
        self.write_meta([('app.txt', 1, 1)])
        r = self.read(strict=False)
        self.assertEqual(r.returncode, 77, r.stderr)
        self.assertIn('local git diff failed', r.stderr)
        self.assertEqual(r.stdout, '')
        self.assertEqual(self.halts(), ['github-halt-card-7.json'])
        self.assertEqual(self.temp_refs(), '')

    def test_moved_pr_head_halts_the_card(self):
        r = self.read(strict=False, view_head='a' * 40)
        self.assertEqual(r.returncode, 77, r.stderr)
        self.assertIn('PR head moved', r.stderr)
        self.assertEqual(self.halts(), ['github-halt-card-7.json'])
        self.assertEqual(self.temp_refs(), '')

    def test_other_diff_failures_halt_as_before(self):
        for error, code, marker in [('HTTP 502: Bad Gateway', 77, 'github-halt-card-7.json'),
                                    ('Get "https://api.github.com/": context deadline exceeded', 77,
                                     'github-halt-card-7.json'),
                                    ('HTTP 401: Bad credentials', 79, 'github-halt.json')]:
            with self.subTest(error=error):
                for p in self.halt_dir.glob('*') if self.halt_dir.exists() else []:
                    p.unlink()
                self.log.unlink(missing_ok=True)
                r = self.read(diff_error=error, strict=False)
                self.assertEqual(r.returncode, code, r.stderr)
                self.assertIn(marker, self.halts())
                self.assertNotIn('pr view', self.log.read_text())

    def test_merge_gate_and_adversarial_runner_share_the_diff_read(self):
        gate = (ROOT / 'scripts/super-board-merge-gate.sh').read_text()
        runner = (ROOT / 'scripts/super-board-adversarial-review.py').read_text()
        self.assertIn('"$GITHUB_READ" --kind diff --meta "$META" -- pr diff "$PR"', gate)
        self.assertIn('github_read.read(["pr", "diff", str(pr), "--repo", repo], "diff"', runner)


if __name__ == '__main__':
    unittest.main()
