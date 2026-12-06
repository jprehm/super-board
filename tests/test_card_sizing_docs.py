"""Offline checks: card-sizing prose (fork F11) is written down where lanes read it.

Run: python3 tests/test_card_sizing_docs.py

Ticket #60: every rule, template and ticket-format row quotes the Size cap by reference
(`merge_policy.auto_max_lines`), never as a number. Onboarding alone keeps 400, as the
default value it offers. Nothing here calls GitHub.

Ticket #62: only the `size:human-merge` label (a Planned human merge) lets the Builder build
past the Size cap; lint criterion 15 offers it or a split, and sizes ports and moves as
additions plus deletions; onboarding creates the label.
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


LABEL = '`size:human-merge`'
BUILDER_RULE = 'only when the card carries the `size:human-merge` label'


def section(path, heading):
    """From `heading` to the next same-level heading, whitespace-flattened."""
    text = path.read_text()
    text = text[text.index(heading):]
    level = heading.split(' ')[0]
    end = text.find(f'\n{level} ', len(heading))
    return flat(text if end < 0 else text[:end])


def between(path, start, end):
    """From `start` up to `end`, whitespace-flattened."""
    text = flat(path.read_text())
    text = text[text.index(start):]
    return text[:text.index(end)]


class PlannedHumanMergeLabel(unittest.TestCase):
    def test_builder_builds_past_the_cap_only_with_the_label_never_on_prose(self):
        places = {
            'super-build Keep each PR small': section(SKILLS / 'super-build' / 'SKILL.md',
                                                      '### Keep each PR small'),
            'run Builder step 4': between(REFS / 'run.md', '4. Implement smallest safe change', '5. Commit + push'),
        }
        for name, text in places.items():
            with self.subTest(place=name):
                self.assertIn(BUILDER_RULE, text)
                self.assertIn('"a human merges"', text)
        keep = places['super-build Keep each PR small']
        for word in ('Risk line', 'comment', 'does not count'):
            with self.subTest(word=word):
                self.assertIn(word, keep)

    def test_lint_criterion_15_offers_a_split_or_the_label_with_owner_approval(self):
        places = {
            'lint table row 15': line_with(REFS / 'lint.md', '| 15 | Too big'),
            'lint criterion 15 section': section(REFS / 'lint.md', '## Criterion 15'),
            'lint Phase 4 routing row': line_with(REFS / 'lint.md', '| Ticket too big (criterion #15) |'),
        }
        for name, text in places.items():
            with self.subTest(place=name):
                self.assertIn('/to-tickets', text)
                self.assertIn(LABEL, text)
                self.assertIn("owner's approval", text)
        self.assertIn('only after the owner approves', places['lint criterion 15 section'])
        self.assertIn('already carries `size:human-merge` is not held', places['lint criterion 15 section'])

    def test_lint_criterion_15_sizes_a_port_or_move_as_additions_plus_deletions(self):
        text = section(REFS / 'lint.md', '## Criterion 15')
        for phrase in ('port or move', 'additions plus deletions', 'Worked example',
                       '450 deleted + 450 added = 900 changed lines'):
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, text)

    def test_onboarding_names_the_label_it_creates(self):
        onboard = REFS / 'onboard.md'
        for anchor in ('│ Labels: feature', 'Reuse → board-migrate', '`gh label list` has'):
            with self.subTest(anchor=anchor):
                self.assertIn('size:human-merge', block_from(onboard, anchor, 200))


if __name__ == '__main__':
    unittest.main()
