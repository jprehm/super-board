"""Offline checks: the card-halt route (fork F12 and F13, exit 77) is written down where lanes read it.

Run: python3 tests/test_card_halt_docs.py

The merge gate's exit 77 is tested in test_card_halt.py. These tests pin the prose a
Reviewer follows when it meets that exit, and the run-workflow.md table that says which
backends carry the card-scope rule. Nothing here calls GitHub.
"""
from pathlib import Path
import re
import unittest

SKILLS = Path(__file__).resolve().parents[1] / 'skills'
SUPER_REVIEW = SKILLS / 'super-review' / 'SKILL.md'
RUN = SKILLS / 'super-board' / 'references' / 'run.md'
RUN_WORKFLOW = SKILLS / 'super-board' / 'references' / 'run-workflow.md'


def exit_77_route(text, start):
    """The merge-gate exit-77 entry: from its marker to the next exit entry or blank line."""
    match = re.search(start + r'(.*?)(?=\n\s*(?:- \*\*Exits? \d|\d+ →)|\n\n)', text, re.S)
    assert match, f'no exit 77 entry matching {start!r}'
    return ' '.join(match.group(0).split())


class SuperReviewRoutesGateExit77(unittest.TestCase):
    def test_super_review_leaves_the_card_in_its_column_and_names_the_resume(self):
        route = exit_77_route(SUPER_REVIEW.read_text(), r'- \*\*Exit 77 — card-halt\*\*')
        self.assertIn('Leave the card in its column', route)
        self.assertIn('--resume --card <N>', route)
        self.assertIn('card-halt:', route)

    def test_run_md_merge_protocol_routes_77_the_same_way(self):
        route = exit_77_route(RUN.read_text(), r'\n\s*77 → card-halt')
        self.assertIn('Leave the card in its column', route)
        self.assertIn('--resume --card <N>', route)


class RunWorkflowCardHaltsNamesEveryBackend(unittest.TestCase):
    def test_card_halts_section_names_each_backend(self):
        text = RUN_WORKFLOW.read_text()
        section = text[text.index('**Card halts'):]
        section = section[:section.index('\n## ')]
        rows = {line.split('|')[1].strip() for line in section.splitlines() if line.startswith('| ')}
        for backend in ('workflow (default)', 'legacy `claude-p`', 'Codex (`--codex`, usage fallback)',
                        'standalone `/super-review`'):
            with self.subTest(backend=backend):
                self.assertIn(backend, rows)


if __name__ == '__main__':
    unittest.main()
