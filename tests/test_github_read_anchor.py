#!/usr/bin/env python3
"""Fork F17 (keystone #1245): the read helper run from outside a git checkout. Stdlib only.

    python3 tests/test_github_read_anchor.py

A lane ran the helper from its temp folder: gh could not find the repo, three
retries card-halted the card, and the marker landed in the temp folder where the
planner never looks. The helper now falls back to the checkout it lives in, and gh
refusing for lack of a repository fails that one call (exit 64).
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'scripts/super-board-github-read.py'
ISSUE = ['--kind', 'issue', '--', 'issue', 'view', '808', '--json', 'number,title,body']
ISSUE_JSON = json.dumps({'number': 808, 'title': 'card', 'body': 'body'})
NO_REPO = 'failed to run git: fatal: not a git repository (or any of the parent directories): .git'

# Records each call's working folder; answers from GH_ANSWER.
FAKE_GH = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['GH_CALLS'], 'a') as log:
    log.write(os.getcwd() + '\\n')
answer = json.loads(os.environ['GH_ANSWER'])
sys.stdout.write(answer.get('out', ''))
sys.stderr.write(answer.get('err', ''))
sys.exit(answer.get('rc', 0))
'''


class OutsideCheckoutTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name).resolve()
        self.main = base / 'project'
        self.main.mkdir()
        subprocess.run(['git', 'init', '-q', str(self.main)], check=True)
        # Installed the way install.sh links it: .claude/bin -> .agents/bin.
        (self.main / '.agents/bin').mkdir(parents=True)
        shutil.copy(HELPER, self.main / '.agents/bin/super-board-github-read.py')
        (self.main / '.claude/bin').mkdir(parents=True)
        self.helper = self.main / '.claude/bin/super-board-github-read.py'
        self.helper.symlink_to('../../.agents/bin/super-board-github-read.py')
        self.lane = base / 'sb-issue-808-review.x'
        self.lane.mkdir()
        bindir = base / 'bin'
        bindir.mkdir()
        (bindir / 'gh').write_text(FAKE_GH)
        (bindir / 'gh').chmod(0o755)
        self.calls = base / 'calls'
        self.env = {k: v for k, v in os.environ.items()
                    if k not in ('SB_GITHUB_HALT_FILE', 'SB_REPO_PATH', 'SB_GITHUB_READ_STRICT')}
        self.env.update(PATH=f'{bindir}:{os.environ["PATH"]}', GH_CALLS=str(self.calls),
                        SB_GITHUB_RETRY_DELAY='0', GIT_CEILING_DIRECTORIES=str(base))

    def tearDown(self):
        self.tmp.cleanup()

    def run_helper(self, answer, *args):
        self.env['GH_ANSWER'] = json.dumps(answer)
        return subprocess.run(['python3', str(self.helper), *args], env=self.env, cwd=self.lane,
                              text=True, capture_output=True)

    def gh_folders(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_read_runs_gh_in_the_helpers_checkout(self):
        result = self.run_helper({'out': ISSUE_JSON}, '--card', '808', *ISSUE)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.gh_folders(), [str(self.main)])

    def test_card_halt_marker_lands_where_the_planner_looks(self):
        result = self.run_helper({'rc': 1, 'err': 'HTTP 502'}, '--card', '808', *ISSUE)
        self.assertEqual(result.returncode, 77, result.stderr)
        self.assertTrue((self.main / '.claude/super-board/github-halt-card-808.json').exists())
        self.assertFalse((self.lane / '.claude').exists())
        self.assertEqual(self.run_helper({}, '--check', '--card', '808').returncode, 77)

    def test_no_repository_fails_one_call_without_retry_or_marker(self):
        result = self.run_helper({'rc': 1, 'err': NO_REPO}, '--card', '808', *ISSUE)
        self.assertEqual(result.returncode, 64, result.stderr)
        self.assertIn('--repo', result.stderr)
        self.assertEqual(len(self.gh_folders()), 1)
        self.assertEqual(list(self.main.glob('.claude/super-board/github-halt*.json')), [])
        self.assertFalse((self.lane / '.claude').exists())


if __name__ == '__main__':
    unittest.main()
