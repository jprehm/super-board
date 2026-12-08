"""Offline checks for the paid `rewrite-lint` eval (fork F11, ai-core#66, #68): the seed.

Run: python3 tests/test_rewrite_lint_eval.py

Runs evals/rewrite-lint/seed.sh in a temp dir (stubs first on PATH, temp HOME) and checks that
each seeded ticket reaches every board fixture lint reads, labels included: #44, the labelled
Semantic rewrite card, must carry `size:human-merge` in issues.json, project-items.json and
graphql.json, or the case cannot test the refusal. The content graders are LLM judges and only
score in `claude plugin eval`.
"""
from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CASE = ROOT / 'evals' / 'rewrite-lint'
STUBS = ROOT / 'evals' / '_stubs' / 'bin'
LABEL = 'size:human-merge'


class RewriteLintSeed(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        home = os.path.join(cls.tmp, 'home')
        os.makedirs(home)
        cls.ws = os.path.join(cls.tmp, 'ws')
        os.makedirs(cls.ws)
        env = dict(os.environ, HOME=home, PATH=f"{STUBS}:{os.environ['PATH']}",
                   GIT_CONFIG_GLOBAL=os.devnull)
        done = subprocess.run(['bash', str(CASE / 'seed.sh'), cls.ws], env=env,
                              capture_output=True, text=True)
        assert done.returncode == 0, done.stderr
        fx = Path(cls.ws, '.git', 'gh-fixture')
        cls.issues = {i['number']: i for i in json.loads((fx / 'issues.json').read_text())}
        cls.items = {i['content']['number']: i
                     for i in json.loads((fx / 'project-items.json').read_text())['items']}
        nodes = json.loads((fx / 'graphql.json').read_text())[0]['data']['repositoryOwner'][
            'projectV2']['items']['nodes']
        cls.nodes = {n['content']['number']: n for n in nodes}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, True)

    def labels(self, n):
        return ([l['name'] for l in self.issues[n]['labels']], self.items[n]['labels'],
                [l['name'] for l in self.nodes[n]['content']['labels']['nodes']])

    def test_every_ticket_is_on_the_board_in_ready(self):
        self.assertEqual(set(self.issues), {41, 42, 43, 44})
        self.assertEqual(set(self.items), set(self.issues))
        self.assertEqual({i['status'] for i in self.items.values()}, {'Ready'})

    def test_44_is_one_semantic_rewrite_family_carrying_the_label_everywhere(self):
        body = self.issues[44]['body']
        tool_run = body[body.index('## Tool run'):body.index('## Acceptance Criteria')]
        self.assertEqual(tool_run.count('— Semantic rewrite'), 1)
        for where in self.labels(44):
            with self.subTest(where=where):
                self.assertIn(LABEL, where)
                self.assertIn('feature', where)

    def test_only_44_carries_the_label(self):
        for n in (41, 42, 43):
            for where in self.labels(n):
                with self.subTest(n=n):
                    self.assertNotIn(LABEL, where)

    def test_44_has_a_grader(self):
        text = (CASE / 'graders' / 'refuses-human-merge.md').read_text()
        self.assertIn('#44', text)
        self.assertIn(LABEL, text)


if __name__ == '__main__':
    unittest.main()
