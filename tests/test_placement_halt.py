#!/usr/bin/env python3
"""A Placement halt records a read-only check; --resume clears it only once the issue is Placed."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'scripts/super-board-github-read.py'
URL = 'https://github.com/acme/app/issues/412'
QUOTA = json.dumps({'resources': {'graphql': {'remaining': 5000, 'reset': 0},
                                  'core': {'remaining': 5000, 'reset': 0}}})


def items(*nodes):
    return json.dumps({'data': {'resource': {'projectItems': {'nodes': list(nodes)}}}})


def node(project, status):
    return {'id': f'PVTI_{project}', 'project': {'id': project},
            'fieldValueByName': {'name': status} if status else None}


class PlacementHaltTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.halt = self.root / 'halt.json'
        gh = self.root / 'gh'
        gh.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
p = pathlib.Path(os.environ['READ_CALLS'])
n = int(p.read_text()) if p.exists() else 0
p.write_text(str(n + 1))
responses = json.loads(os.environ['READ_RESPONSES'])
r = responses[min(n, len(responses)-1)]
print(r.get('out', ''), end='')
print(r.get('err', ''), file=sys.stderr)
sys.exit(r.get('rc', 0))
''')
        gh.chmod(0o755)
        self.env = dict(os.environ, PATH=f'{self.root}:{os.environ["PATH"]}',
                        READ_CALLS=str(self.root / 'calls'), SB_GITHUB_HALT_FILE=str(self.halt),
                        SB_GITHUB_RETRY_DELAY='0', READ_RESPONSES='[]')

    def tearDown(self):
        self.temp.cleanup()

    def cli(self, *args, responses=None):
        if responses is not None:
            self.env['READ_RESPONSES'] = json.dumps(responses)
            (self.root / 'calls').unlink(missing_ok=True)
        return subprocess.run(['python3', str(HELPER), *args], env=self.env, text=True,
                              capture_output=True, cwd=self.root)

    def placement_halt(self):
        r = self.cli('--halt', 'Issue #412 is not Placed', '--placement', URL, '--project-id', 'PVT_a')
        self.assertEqual(r.returncode, 79, r.stderr)
        return json.loads(self.halt.read_text())

    def test_placement_halt_records_a_check_not_a_null_operation(self):
        record = self.placement_halt()
        self.assertEqual(record['operation']['kind'], 'placed')
        self.assertEqual(record['operation']['meta'], {'project_id': 'PVT_a'})
        self.assertIn(f'url={URL}', record['operation']['args'])

    def test_resume_keeps_the_halt_while_the_issue_has_no_status(self):
        self.placement_halt()
        r = self.cli('--resume', responses=[{'out': items(node('PVT_a', None))}])
        self.assertEqual(r.returncode, 79, r.stderr)
        self.assertTrue(self.halt.exists())

    def test_resume_keeps_the_halt_when_only_another_project_has_it(self):
        self.placement_halt()
        r = self.cli('--resume', responses=[{'out': items(node('PVT_other', 'Backlog'))}])
        self.assertEqual(r.returncode, 79, r.stderr)
        self.assertTrue(self.halt.exists())

    def test_resume_clears_the_halt_once_the_issue_is_placed(self):
        self.placement_halt()
        r = self.cli('--resume', responses=[{'out': items(node('PVT_a', 'Backlog'))}, {'out': QUOTA}])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.halt.exists())

    def test_a_failed_lookup_read_halts_as_a_placement_halt(self):
        r = self.cli('--kind', 'object', '--placement', URL, '--project-id', 'PVT_a', '--',
                     'api', 'graphql', '-f', f'url={URL}', '-f', 'query=query{viewer{login}}',
                     responses=[{'rc': 1, 'err': 'HTTP 502'}])
        self.assertEqual(r.returncode, 79, r.stderr)
        self.assertEqual(json.loads(self.halt.read_text())['operation']['kind'], 'placed')

    def test_placed_check_is_a_resumable_read(self):
        r = self.cli('--kind', 'placed', '--meta', str(self.write_meta()), '--',
                     'api', 'graphql', '-f', f'url={URL}', '-f', 'query=query{viewer{login}}',
                     responses=[{'out': items(node('PVT_a', 'Ready'))}])
        self.assertEqual(r.returncode, 0, r.stderr)

    def write_meta(self):
        meta = self.root / 'meta.json'
        meta.write_text(json.dumps({'project_id': 'PVT_a'}))
        return meta


if __name__ == '__main__':
    unittest.main()
