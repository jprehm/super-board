"""Offline checks: every writer and reader of the run manifest uses the Host-local path.

Run: python3 tests/test_run_manifest_location.py

Several Hosts can run the same board (multi-host). A manifest under the committed
`docs/super-board/runs/` made every Host append to one tracked file, which conflicted on
commit and lost rows on discard. The manifest now lives in per-machine state,
`.claude/super-board/runs/<date>-<slug>.md`. QA evidence stays under `docs/super-board/runs/`.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
REFS = ROOT / 'skills' / 'super-board' / 'references'
LOCAL = '.claude/super-board/runs'
# A manifest under the committed runs dir: a dated `<date>-<slug>.md` file, in prose or a script.
COMMITTED_MANIFEST = re.compile(
    r'docs/super-board/runs/(?:<date>|<YYYY-MM-DD>|\$\{RUN_DATE\})-(?:<slug>|\$\{CONFIG_SLUG\})\.md')

FILES = [
    REFS / 'run-workflow.md',
    REFS / 'run.md',
    REFS / 'status.md',
    ROOT / 'scripts' / 'super-board-run.sh',
    ROOT / 'scripts' / 'super-board-stop.sh',
]


class ManifestIsHostLocal(unittest.TestCase):
    def test_no_file_names_the_committed_manifest_path(self):
        for path in FILES:
            with self.subTest(path=path.name):
                self.assertIsNone(COMMITTED_MANIFEST.search(path.read_text()))

    def test_every_file_names_the_host_local_path(self):
        for path in FILES:
            with self.subTest(path=path.name):
                self.assertIn(LOCAL, path.read_text())

    def test_onboard_ignores_the_manifest_folder(self):
        self.assertIn('migrations/, runs/, upgrade.json', (REFS / 'onboard.md').read_text())

    def test_writers_make_the_folder_ignore_itself(self):
        run_sh = (ROOT / 'scripts' / 'super-board-run.sh').read_text()
        self.assertIn("printf '*\\n'", run_sh)
        self.assertIn('/.gitignore', run_sh)
        self.assertIn('a `.gitignore` holding `*`', (REFS / 'run-workflow.md').read_text())

    def test_status_labels_recent_events_as_this_host(self):
        self.assertIn('▎Recent  (last 5 manifest events, this Host)', (REFS / 'status.md').read_text())

    def test_qa_evidence_stays_under_the_committed_runs_dir(self):
        self.assertIn('docs/super-board/runs/issue-<N>-qa-v<N>/', (REFS / 'run.md').read_text())


if __name__ == '__main__':
    unittest.main()
