#!/usr/bin/env python3
"""F11 #61: the Builder's local size count equals the merge gate's count. Stdlib only.

    python3 tests/test_size_count.py

A temp git repo holds a base and a branch with an ordinary file, an excluded
lockfile, a migration file, a rename and a binary. `--local` counts the branch
against its merge base; gate mode counts a `--meta` built in GitHub's `files[]`
shape from the same diff. Both must give the same size.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
POLICY = os.path.join(ROOT, 'scripts', 'super-board-merge-policy.py')


def git(cwd, *args):
    return subprocess.run(['git', *args], cwd=cwd, check=True, capture_output=True, text=True).stdout


def write(root, path, text):
    full = os.path.join(root, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, 'w') as stream:
        stream.write(text)


def lines(n, tag='x'):
    return ''.join(f'{tag} {i}\n' for i in range(n))


class SizeCountTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = os.path.join(self.tmp.name, 'repo')
        os.makedirs(self.repo)
        git(self.repo, 'init', '-q', '-b', 'main')
        git(self.repo, 'config', 'user.email', 't@example.com')
        git(self.repo, 'config', 'user.name', 't')
        write(self.repo, 'src/app.py', lines(50))
        write(self.repo, 'src/old_name.py', lines(40, 'keep'))
        git(self.repo, 'add', '-A')
        git(self.repo, 'commit', '-qm', 'base')
        git(self.repo, 'checkout', '-qb', 'card')
        write(self.repo, 'src/app.py', lines(30) + lines(25, 'new'))   # 20 deleted, 25 added
        write(self.repo, 'package-lock.json', lines(900, 'lock'))       # excluded by default
        write(self.repo, 'db/migrations/001_add.sql', lines(200, 'sql'))  # migration
        git(self.repo, 'mv', 'src/old_name.py', 'src/new_name.py')      # pure rename: 0
        with open(os.path.join(self.repo, 'logo.png'), 'wb') as stream:  # binary: 0
            stream.write(bytes(range(256)) * 4)
        git(self.repo, 'add', '-A')
        git(self.repo, 'commit', '-qm', 'card')
        # The base moves on after the branch: three-dot count ignores it, as GitHub does.
        git(self.repo, 'checkout', '-q', 'main')
        write(self.repo, 'src/later.py', lines(70))
        git(self.repo, 'add', '-A')
        git(self.repo, 'commit', '-qm', 'later')
        git(self.repo, 'checkout', '-q', 'card')

    def tearDown(self):
        self.tmp.cleanup()

    def config(self, **policy):
        path = os.path.join(self.tmp.name, 'cfg.json')
        with open(path, 'w') as stream:
            json.dump({'base_branch': 'main', 'merge_policy': policy}, stream)
        return path

    def github_meta(self):
        """PR metadata as `gh pr view --json files,...` gives it for this branch."""
        out = git(self.repo, 'diff', '--numstat', '-M', 'main...card')
        files = []
        for row in out.splitlines():
            add, dele, path = row.split('\t')
            if ' => ' in path:  # brace or plain rename → destination path
                head, _, tail = path.partition('{')
                if tail:
                    inner, _, rest = tail.partition('}')
                    path = head + inner.split(' => ')[1] + rest
                else:
                    path = path.split(' => ')[1]
                path = path.replace('//', '/')
            files.append({'path': path,
                          'additions': 0 if add == '-' else int(add),
                          'deletions': 0 if dele == '-' else int(dele)})
        meta = os.path.join(self.tmp.name, 'meta.json')
        with open(meta, 'w') as stream:
            json.dump({'labels': [], 'files': files, 'body': ''}, stream)
        return meta

    def gate(self, cfg):
        out = subprocess.run(['python3', POLICY, '--config', cfg, '--meta', self.github_meta(),
                              '--diff', os.devnull], check=True, capture_output=True, text=True).stdout
        return json.loads(out)

    def local(self, cfg):
        out = subprocess.run(['python3', POLICY, '--config', cfg, '--local', '--base', 'main'],
                             cwd=self.repo, check=True, capture_output=True, text=True).stdout
        return json.loads(out)

    def test_local_count_matches_known_size(self):
        got = self.local(self.config(auto_max_lines=40))
        self.assertEqual(got['size'], 45)            # src/app.py only
        self.assertEqual(got['migration_lines'], 200)
        self.assertEqual(got['cap'], 40)
        self.assertTrue(got['over'])
        self.assertEqual(got['report'], 'size: 45 / 40')

    def test_local_equals_gate_for_default_excludes(self):
        cfg = self.config(auto_max_lines=40)
        got = self.local(cfg)
        gate = self.gate(cfg)
        self.assertEqual([h['why'] for h in gate['human'] if h['category'] == 'size'],
                         [f"big PR — please review: {got['size']} changed lines > auto_max_lines 40"
                          f" (+{got['migration_lines']} migration lines counted separately)"])

    def test_local_equals_gate_with_no_excludes(self):
        cfg = self.config(auto_max_lines=10, size_exclude=[])
        got = self.local(cfg)
        self.assertEqual(got['size'], 945)           # lockfile now counts; migration still apart
        gate = self.gate(cfg)
        self.assertIn(f"{got['size']} changed lines", [h['why'] for h in gate['human']][0])

    def test_cap_zero_is_never_over(self):
        cfg = self.config(auto_max_lines=0)
        got = self.local(cfg)
        self.assertEqual((got['size'], got['cap'], got['over']), (45, 0, False))
        self.assertEqual(got['report'], 'size: 45 / 0')
        self.assertEqual([h for h in self.gate(cfg)['human'] if h['category'] == 'size'], [])

    def test_at_cap_is_not_over(self):
        got = self.local(self.config(auto_max_lines=45))
        self.assertFalse(got['over'])

    def test_reports_headroom_target(self):
        # 80% of the cap is the first-build target (Headroom): 45 lines vs cap 50 → target 40, over it.
        got = self.local(self.config(auto_max_lines=50))
        self.assertEqual((got['target'], got['over_target'], got['over']), (40, True, False))
        got = self.local(self.config(auto_max_lines=60))
        self.assertEqual((got['target'], got['over_target']), (48, False))

    def test_at_target_is_not_over_target(self):
        got = self.local(self.config(auto_max_lines=57))   # 80% of 57 = 45.6 → 45; 45 is not over
        self.assertEqual((got['target'], got['over_target']), (45, False))

    def test_cap_zero_has_no_target(self):
        got = self.local(self.config(auto_max_lines=0))
        self.assertEqual((got['target'], got['over_target']), (None, False))

    def test_default_base_is_origin_base_branch(self):
        git(self.repo, 'update-ref', 'refs/remotes/origin/main', 'main')
        out = subprocess.run(['python3', POLICY, '--config', self.config(), '--local'],
                             cwd=self.repo, check=True, capture_output=True, text=True).stdout
        self.assertEqual(json.loads(out)['report'], 'size: 45 / 400')


SKILLS = os.path.join(ROOT, 'skills')
LOCAL = 'super-board-merge-policy.py --config <cfg> --local'


def read(*parts):
    with open(os.path.join(SKILLS, *parts)) as stream:
        return stream.read()


def section(text, marker):
    part = text[text.index(marker):]
    end = part.find('\n#', len(marker))
    return ' '.join((part if end < 0 else part[:end]).split())


class SizeCountDocsTest(unittest.TestCase):
    """Where the lanes read it: count after each commit, before each rebuild push, report it."""

    def test_super_build_first_build_counts_after_each_commit(self):
        sb = read('super-build', 'SKILL.md')
        self.assertIn('Run the size count (below) after each commit',
                      section(sb, '### Lifecycle (Builder, first pass)'))
        small = section(sb, '### Keep each PR small')
        self.assertIn(LOCAL, small)
        self.assertNotIn('--shortstat', small)

    def test_super_build_rebuild_counts_before_push_and_carries_on(self):
        rebuild = section(read('super-build', 'SKILL.md'), '### Lifecycle (Builder, rebuild)')
        self.assertIn('run the size count (above) before the push', rebuild)
        self.assertIn('size: N / cap', rebuild)
        self.assertIn('carry on: no stop, no Blocked', rebuild)

    def test_run_md_lifecycles_run_the_count(self):
        run = read('super-board', 'references', 'run.md')
        self.assertIn('After each commit run `python3 .claude/bin/' + LOCAL,
                      section(run, '### Builder (first pass)'))
        rebuild = section(run, '### Builder (rebuild)')
        self.assertIn(LOCAL + '` before the push', rebuild)
        self.assertIn('carry on to QA', rebuild)

    def test_builder_report_examples_carry_size_line(self):
        run = read('super-board', 'references', 'run.md')
        examples = run[run.index('Builder exit (PR):'):run.index('Builder exit (issue):')]
        self.assertEqual(examples.count('\nsize: '), 2)

    def test_size_is_a_machine_line(self):
        ws = ' '.join(read('super-board', 'references', 'writing-standard.md').split())
        self.assertIn('`size:`, `Rules kept:`', ws)


if __name__ == '__main__':
    unittest.main()
