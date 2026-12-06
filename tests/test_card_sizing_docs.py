"""Offline checks: card-sizing prose (fork F11) is written down where lanes read it.

Run: python3 tests/test_card_sizing_docs.py

Ticket #60: every rule, template and ticket-format row quotes the Size cap by reference
(`merge_policy.auto_max_lines`), never as a number. Onboarding alone keeps 400, as the
default value it offers. Nothing here calls GitHub.

Ticket #62: only the `size:human-merge` label (a Planned human merge) lets the Builder build
past the Size cap; lint criterion 15 offers it or a split, and sizes ports and moves as
additions plus deletions; onboarding creates the label.

Ticket #63: a first build aims for 80% of the Size cap (Headroom). Crossing it, the Builder
keeps its Slice, files the moved criteria as Backlog sub-issues with `super-board-card.sh slice`,
comments what moved, narrows the card and moves it to QA, never Blocked. Rebuilds never slice.

Ticket #64: pre-flight never holds a card for size. A card judged over the cap proceeds with
the manifest-row note "expected over the cap, so the Builder will slice"; a `size:human-merge`
card gets no note. Lint criterion 15 still splits.

Review fixes: a Slice is gated only by the move to Ready (its `## Blocked by` is `- None.`); the
Builder files Slices with the card verb because the lane is non-interactive; run.md step 4 is
lettered sub-lines with no arrows; the ticket-format Size row matches lint 15.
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


SLICE_CALL = '.claude/bin/super-board-card.sh --config <cfg> slice'


class SliceAnOversizedCard(unittest.TestCase):
    def places(self):
        return {
            'super-build Keep each PR small': section(SKILLS / 'super-build' / 'SKILL.md',
                                                      '### Keep each PR small'),
            'run Builder step 4': between(REFS / 'run.md', '4. Implement smallest safe change', '5. Commit + push'),
        }

    def test_first_build_slices_at_80_percent_and_goes_to_qa_not_blocked(self):
        for name, text in self.places().items():
            for phrase in ('80%', 'cap is 0', SLICE_CALL, 'Split from #', '`[epic]`', 'Backlog',
                           'QA', 'what moved', 'No criterion is dropped', 'unsplittable', 'between 80% and 100%',
                           LABEL, 'not sliced'):
                with self.subTest(place=name, phrase=phrase):
                    self.assertIn(phrase, text)
            for stale in ('do not push on', 'propose the split', 'split proposed'):
                with self.subTest(place=name, stale=stale):
                    self.assertNotIn(stale, text)

    def test_slices_are_filed_before_the_card_is_narrowed(self):
        for name, text in self.places().items():
            with self.subTest(place=name):
                self.assertLess(text.index(SLICE_CALL), text.index('Acceptance Criteria'))

    def test_first_pass_lifecycle_points_at_the_slice_rule(self):
        step = between(SKILLS / 'super-build' / 'SKILL.md', '4. Implement smallest safe change', '5. Commit + push')
        for phrase in ('80%', 'slice'):
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, step)

    def test_rebuilds_never_slice(self):
        places = {
            'super-build rebuild': section(SKILLS / 'super-build' / 'SKILL.md', '### Lifecycle (Builder, rebuild)'),
            'run rebuild': section(REFS / 'run.md', '### Builder (rebuild)'),
        }
        for name, text in places.items():
            with self.subTest(place=name):
                self.assertNotIn(' slice', text)

    def test_price_list_names_the_slice_verb(self):
        self.assertIn('super-board-card.sh slice', (REFS / 'rate-limit-etiquette.md').read_text())


OVER_CAP_NOTE = 'expected over the cap, so the Builder will slice'


class PreflightNeverHoldsForSize(unittest.TestCase):
    def preflight(self):
        return section(REFS / 'run.md', '### Builder pre-flight')

    def test_no_too_big_hold_and_the_other_holds_remain(self):
        text = self.preflight()
        self.assertNotIn('`hold` — too big', text)
        for row in ('`hold` — done', '`hold` — in progress', '`hold` — unclear'):
            with self.subTest(row=row):
                self.assertIn(row, text)

    def test_question_5_proceeds_with_the_manifest_note(self):
        q5 = line_with(REFS / 'run.md', '| 5 | Too big? |')
        self.assertIn('never a hold', q5)
        self.assertIn(OVER_CAP_NOTE, q5)
        row = line_with(REFS / 'run.md', '| `proceed` — over the cap |')
        for word in (OVER_CAP_NOTE, 'manifest row', '`size:human-merge`'):
            with self.subTest(word=word):
                self.assertIn(word, row)
        self.assertIn('never into a `hold` for size', self.preflight())

    def test_the_manifest_row_carries_the_note(self):
        row = line_with(REFS / 'run-workflow.md', '| #N | <lanesRun> |')
        self.assertIn('<note>', row)

    def test_lint_criterion_15_still_splits(self):
        self.assertIn('/to-tickets', line_with(REFS / 'lint.md', '| 15 | Too big'))
        self.assertIn('/to-tickets', section(REFS / 'lint.md', '## Criterion 15'))


class ReviewFixes(unittest.TestCase):
    def keep(self):
        return section(SKILLS / 'super-build' / 'SKILL.md', '### Keep each PR small')

    def test_a_slice_is_not_blocked_by_its_card(self):
        self.assertNotIn('`## Blocked by` naming', self.keep())
        self.assertIn('`## Blocked by` is `- None.`', self.keep())

    def test_super_build_says_why_it_files_with_the_card_verb(self):
        self.assertIn('rather than through interactive `/to-tickets`', self.keep())
        self.assertIn('unattended', self.keep())

    def test_super_build_slices_on_over_target(self):
        self.assertIn('`over_target`', self.keep())

    def test_ticket_format_size_row_matches_lint_15(self):
        row = line_with(REFS / 'ticket-format.md', '| Size |')
        self.assertNotIn('bigger →', row)
        for word in ('/to-tickets', LABEL, "owner's approval", 'Semantic rewrite'):
            with self.subTest(word=word):
                self.assertIn(word, row)

    def test_run_step_4_is_lettered_without_arrows(self):
        text = (REFS / 'run.md').read_text()
        step = text[text.index('4. Implement smallest safe change'):text.index('5. Commit + push')]
        letters = [line.strip()[:2] for line in step.splitlines() if re.match(r'\s+[a-e]\. ', line)]
        self.assertEqual(letters, ['a.', 'b.', 'c.', 'd.', 'e.'])
        body = step.split('\n', 1)[1]  # the first line may point at super-build's section
        self.assertNotIn('→', body.split('\n', 1)[1])
        flat_step = flat(step)
        order = ['80%', 'slice and carry on', 'not sliced', 'Blocked ❓', 'only when the card carries']
        self.assertEqual(sorted(order, key=flat_step.index), order)

    def test_run_workflow_preflight_summary_mentions_the_size_note(self):
        text = flat((REFS / 'run-workflow.md').read_text())
        pre = text[text.index('**Builder pre-flight.**'):][:1200]
        self.assertIn(OVER_CAP_NOTE, pre)
        self.assertIn('never a hold', pre)

    def test_price_list_counts_the_cold_cache_read_for_slice(self):
        row = line_with(REFS / 'rate-limit-etiquette.md', '| `super-board-card.sh slice` |')
        self.assertIn('`load_ids` on a cold cache', row)


if __name__ == '__main__':
    unittest.main()
