"""Offline checks: the Adversarial review gate (fork F16, exit 23) is written down where lanes read it.

Run: python3 tests/test_adversarial_gate_docs.py

The gate's behaviour is tested in test_merge_gate_ci.py (AdversarialGateTest). These
tests pin the config block's defaults and the exit-23 routing prose a Reviewer follows,
in every place the other gate exits are documented. Nothing here calls GitHub.
"""
from pathlib import Path
import json
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCHEMA = ROOT / 'skills' / 'super-board' / 'references' / 'config-schema.json'
GATE = ROOT / 'scripts' / 'super-board-merge-gate.sh'
SUPER_REVIEW = ROOT / 'skills' / 'super-review' / 'SKILL.md'
RUN = ROOT / 'skills' / 'super-board' / 'references' / 'run.md'
WAVE = ROOT / 'workflows' / 'super-board-wave.js'
ROUTE = 'run the Adversarial step'


def flat(text):
    return ' '.join(text.split())


class ConfigSchemaHasTheBlock(unittest.TestCase):
    def test_adversarial_reviewer_defaults(self):
        lines = [line for line in SCHEMA.read_text().splitlines() if not line.lstrip().startswith('//')]
        config = json.loads('\n'.join(lines))
        self.assertEqual(config['adversarial_reviewer'], {
            'enabled': False, 'backend': 'agy-cli', 'model': 'Gemini 4 Neon',
            'thought_level': 'high', 'timeout': '20m'})

    def test_comment_names_the_choices_and_the_exit(self):
        text = SCHEMA.read_text()
        block = flat(text[:text.index('"adversarial_reviewer"')].rsplit('\n\n', 1)[1])
        for word in ('agy-cli', 't3', 'low', 'medium', 'xhigh', 'super-review/adversarial', '23'):
            with self.subTest(word=word):
                self.assertIn(word, block)


class Exit23IsDocumented(unittest.TestCase):
    def test_gate_header_lists_23(self):
        header = flat(GATE.read_text().split('set -', 1)[0])
        self.assertRegex(header, r'# 23 no passing Adversarial review on this head')
        self.assertIn(ROUTE, header)

    def test_super_review_routes_23(self):
        match = re.search(r'- \*\*Exit 23 — Adversarial review\*\*(.*?)(?=\n\s*- \*\*Exit|\n\n)',
                          SUPER_REVIEW.read_text(), re.S)
        self.assertTrue(match, 'no exit 23 entry in super-review')
        route = flat(match.group(0))
        self.assertIn(ROUTE, route)
        self.assertIn('Review', route)

    def test_run_md_routes_23(self):
        match = re.search(r'\n\s*23 → (.*?)(?=\n\s*\d+ →|\n\s*→|\n\n)', RUN.read_text(), re.S)
        self.assertTrue(match, 'no 23 → entry in run.md')
        self.assertIn(ROUTE, flat(match.group(0)))

    def test_wave_review_prompt_routes_23(self):
        self.assertRegex(WAVE.read_text(), r'Exit 23 = no passing Adversarial review on this head: ' + ROUTE)


if __name__ == '__main__':
    unittest.main()
