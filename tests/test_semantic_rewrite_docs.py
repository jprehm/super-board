"""Offline checks: the Semantic rewrite rules (fork F11) are written down where lanes read them.

Run: python3 tests/test_semantic_rewrite_docs.py

Pins key phrases, never whole paragraphs: the `## Tool run` ticket section (writing-standard.md
§ 3 and ticket-format.md) and lint criterion 20 (lint.md). The behaviour itself is proven by the
`rewrite-lint` eval. Nothing here calls GitHub or a model.
"""
from pathlib import Path
import re
import unittest

REF = Path(__file__).resolve().parents[1] / 'skills' / 'super-board' / 'references'
WRITING = REF / 'writing-standard.md'
TICKET_FORMAT = REF / 'ticket-format.md'
LINT = REF / 'lint.md'

KINDS = ('Semantic rewrite', 'Layout-only reformat')


def flat(text):
    return ' '.join(text.split())


def table_row(text, first_cell):
    """The markdown table row whose first cell is first_cell, flattened."""
    for line in text.splitlines():
        cells = [c.strip() for c in line.split('|')]
        if line.startswith('|') and len(cells) > 2 and cells[1] == first_cell:
            return flat(line)
    raise AssertionError(f'no table row starting {first_cell!r}')


def section(text, heading):
    """From a `## ` heading to the next one."""
    start = text.index(heading)
    rest = text[start + len(heading):]
    end = rest.find('\n## ')
    return flat(heading + (rest if end < 0 else rest[:end]))


class TicketFormatDefinesToolRun(unittest.TestCase):
    def test_writing_standard_sections_table_has_tool_run_after_fix(self):
        text = WRITING.read_text()
        row = table_row(text, '`## Tool run`')
        for word in ('command', 'tool over code', *KINDS):
            with self.subTest(word=word):
                self.assertIn(word, row)
        table = text[text.index('**Sections**, in order'):]
        self.assertLess(table.index('`## Fix`'), table.index('`## Tool run`'))
        self.assertLess(table.index('`## Tool run`'), table.index('`## Acceptance Criteria`'))

    def test_canonical_ticket_format_template_and_rule_define_tool_run(self):
        text = TICKET_FORMAT.read_text()
        template = text[text.index('```markdown'):]
        template = template[:template.index('\n```\n')]
        self.assertLess(template.index('## Fix'), template.index('## Tool run'))
        self.assertLess(template.index('## Tool run'), template.index('## Acceptance Criteria'))
        for word in KINDS:
            with self.subTest(place='template', word=word):
                self.assertIn(word, template)
        row = table_row(text, 'Tool run')
        for word in ('command', 'tool over code', *KINDS):
            with self.subTest(place='rule', word=word):
                self.assertIn(word, row)


def criteria_rows(text):
    table = text[text.index('## Lint criteria'):]
    table = table[:table.index('\n---')]
    return [line for line in table.splitlines() if re.match(r'\| \d+ \|', line)]


class LintCriterion20FlagsToolRuns(unittest.TestCase):
    def test_heading_and_self_check_count_match_the_table(self):
        text = LINT.read_text()
        n = len(criteria_rows(text))
        self.assertGreaterEqual(n, 20)
        self.assertIn(f'## Lint criteria — {n}-criterion table', text)
        self.assertIn(f'passes all {n} criteria', text)

    def test_row_20_flags_missing_section_and_bundled_semantic_families(self):
        row = table_row(LINT.read_text(), '20')
        for word in ('`## Tool run`', 'more than one **Semantic rewrite** family',
                     'Add the `## Tool run` section', 'one card per **Semantic rewrite** family'):
            with self.subTest(word=word):
                self.assertIn(word, row)

    def test_criterion_20_section_defines_both_kinds_and_spares_layout_only(self):
        body = section(LINT.read_text(), '## Criterion 20 — tool runs')
        for word in (*KINDS, 'strict_comparison', 'several **Layout-only reformat** families',
                     'not flagged', 'one card per family'):
            with self.subTest(word=word):
                self.assertIn(word, body)
        self.assertNotIn('mechanical', body.lower())

    def test_phase_4_routes_criterion_20(self):
        row = table_row(LINT.read_text(), 'Tool-run ticket (criterion #20)')
        self.assertIn('`## Tool run`', row)
        self.assertIn('/to-tickets', row)


if __name__ == '__main__':
    unittest.main()
