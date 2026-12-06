"""Offline checks: card-sizing prose (fork F11) is written down where lanes read it.

Run: python3 tests/test_card_sizing_docs.py

Ticket #60: every rule, template and ticket-format row quotes the Size cap by reference
(`merge_policy.auto_max_lines`), never as a number. Onboarding alone keeps 400, as the
default value it offers. Nothing here calls GitHub.
"""
from pathlib import Path
import re
import unittest

SKILLS = Path(__file__).resolve().parents[1] / 'skills'
REFS = SKILLS / 'super-board' / 'references'
CAP_REF = 'the Size cap (`merge_policy.auto_max_lines`)'


def flat(text):
    return ' '.join(text.split())


def line_with(path, anchor):
    """The one line of `path` holding `anchor`, whitespace-flattened."""
    hits = [line for line in path.read_text().splitlines() if anchor in line]
    assert len(hits) == 1, f'{path.name}: expected one line with {anchor!r}, got {len(hits)}'
    return flat(hits[0])


def block_from(path, anchor, size=400):
    """`size` characters of `path` from `anchor`, whitespace-flattened."""
    text = flat(path.read_text())
    return text[text.index(anchor):][:size]


class SizeCapQuotedByReference(unittest.TestCase):
    def test_no_400_in_super_board_or_super_build_prose_except_onboarding(self):
        hits = []
        for skill in ('super-board', 'super-build', 'super-review'):
            for path in sorted((SKILLS / skill).rglob('*.md')):
                for n, line in enumerate(path.read_text().splitlines(), 1):
                    if re.search(r'(?<!\d)400(?!\d)', line):
                        hits.append(f'{path.relative_to(SKILLS)}:{n}')
        self.assertEqual([h for h in hits if not h.startswith('super-board/references/onboard.md:')], [])

    def test_onboarding_still_offers_400_as_the_default(self):
        self.assertIn('auto_max_lines 400', (REFS / 'onboard.md').read_text())

    def test_each_place_that_quotes_the_cap_names_the_config_key(self):
        places = {
            'lint table row 15': line_with(REFS / 'lint.md', '| 15 | Too big'),
            'lint criterion 15 section': block_from(REFS / 'lint.md', '## Criterion 15'),
            'run pre-flight question 5': line_with(REFS / 'run.md', '| 5 | Too big? |'),
            'run Builder step 4': block_from(REFS / 'run.md', '4. Implement smallest safe change', 200),
            'super-build Keep each PR small': block_from(SKILLS / 'super-build' / 'SKILL.md',
                                                         '### Keep each PR small', 200),
            'super-review Exit 7': block_from(SKILLS / 'super-review' / 'SKILL.md',
                                              '- **Exit 7 —', 400),
            'ticket-format Size row': line_with(REFS / 'ticket-format.md', '| Size |'),
            'AGENTS.md block Merge row': line_with(REFS / 'agents-md-block.md', '| Merge |'),
        }
        for name, text in places.items():
            with self.subTest(place=name):
                self.assertIn(CAP_REF, text)


if __name__ == '__main__':
    unittest.main()
