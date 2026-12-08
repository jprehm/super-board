"""Offline checks: the Semantic rewrite rules (fork F11, spec ai-core#65) are written down where lanes read them.

Run: python3 tests/test_semantic_rewrite_docs.py

Pins key phrases, never whole paragraphs: the `## Tool run` ticket section (writing-standard.md
§ 3 and ticket-format.md), lint criterion 20 (lint.md), the Builder's Tool run (super-build
SKILL.md) and its report lines (run.md). The behaviour itself is proven by the paid evals in
evals/rewrite-*; tests/test_rewrite_builder_eval.py checks that eval's seed and graders offline.
Nothing here calls GitHub or a model.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
SUPER_BUILD = ROOT / 'skills' / 'super-build' / 'SKILL.md'
REF = ROOT / 'skills' / 'super-board' / 'references'
RUN = REF / 'run.md'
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


def subsection(text, heading):
    """One `### ` section: from its heading to the next `### ` or `## ` heading."""
    start = text.index(heading)
    rest = text[start + len(heading):]
    end = re.search(r'\n##+ ', rest)
    return text[start:start + len(heading) + (end.start() if end else len(rest))]


class SuperBuildToolRun(unittest.TestCase):
    """#67: the Builder's clean, sampled run for a Semantic rewrite."""

    def setUp(self):
        self.text = SUPER_BUILD.read_text(encoding='utf-8')
        self.tool_run = flat(subsection(self.text, '### Tool run (Semantic rewrite)'))

    def test_trigger_is_the_rule_config_not_the_ticket(self):
        self.assertIn("tool's rule config", self.tool_run)
        self.assertIn('**Semantic rewrite**', self.tool_run)
        self.assertIn('even when the ticket has no `## Tool run` section', self.tool_run)

    def test_layout_only_reformat_is_exempt(self):
        self.assertIn('**Layout-only reformat**', self.tool_run)
        self.assertIn('skips this procedure', self.tool_run)

    def test_clean_run_steps(self):
        for phrase in (
            'full suite on base',
            'own commit',
            'exact command in the message',
            'separate commits',
            'Nothing unrelated',
            'full suite again',
        ):
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, self.tool_run)

    def test_sampling_reads_error_paths_and_drops_unasked_rules(self):
        self.assertIn("sample of each fired rule's rewrites", self.tool_run)
        self.assertIn('error paths', self.tool_run)
        self.assertIn('unless an acceptance criterion asks for it', self.tool_run)

    def test_report_names_kept_and_dropped_rules(self):
        self.assertIn('`Rules kept:`', self.tool_run)
        self.assertIn('`Rules dropped:`', self.tool_run)

    def test_fallback_is_slices_with_the_rule_on_last(self):
        self.assertIn('**Slices**', self.tool_run)
        self.assertIn('turn the rule on last', self.tool_run)

    def test_never_calls_it_mechanical(self):
        self.assertNotIn('mechanical', self.tool_run.lower())

    def test_first_build_lifecycle_points_to_the_tool_run(self):
        lifecycle = flat(subsection(self.text, '### Lifecycle (Builder, first pass)'))
        self.assertIn('Tool run (Semantic rewrite)', lifecycle)


class BuilderReportHasRuleLines(unittest.TestCase):
    """#67: the `[builder] [report]` template in run.md carries kept and dropped rules."""

    def test_report_example_has_rule_lines(self):
        text = RUN.read_text(encoding='utf-8')
        start = text.index('Builder exit (PR)')
        examples = text[start:text.index('Builder exit (issue)', start)]
        self.assertRegex(examples, r'(?m)^\[builder\] \[report\] ')
        self.assertRegex(examples, r'(?m)^Rules kept: \S')
        self.assertRegex(examples, r'(?m)^Rules dropped: \S')

    def test_rule_lines_are_machine_lines_in_the_standard(self):
        text = flat(WRITING.read_text(encoding='utf-8'))
        machine = text[text.index('Machine lines ('):]
        machine = machine[:machine.index(')')]
        self.assertIn('`Rules kept:`', machine)
        self.assertIn('`Rules dropped:`', machine)


class SemanticRewriteRefusesHumanMerge(unittest.TestCase):
    """#68: `size:human-merge` never lets a Semantic rewrite skip slicing; a Layout-only reformat keeps it."""

    LABEL = '`size:human-merge`'

    def test_lint_criterion_15_never_offers_the_label_on_a_semantic_rewrite(self):
        text = LINT.read_text()
        for place, body in (('row 15', table_row(text, '15')),
                            ('section', section(text, '## Criterion 15 — too big'))):
            with self.subTest(place=place):
                self.assertIn('never on a **Semantic rewrite**', body)

    def test_lint_criterion_20_flags_a_semantic_rewrite_carrying_the_label(self):
        text = LINT.read_text()
        row = table_row(text, '20')
        body = section(text, '## Criterion 20 — tool runs')
        for place, words in (('row 20', ('**Semantic rewrite** card carrying ' + self.LABEL,
                                         'drop the label')),
                             ('section', ('**Semantic rewrite** card carrying ' + self.LABEL,
                                          'Drop the label', 'one card per family',
                                          'Builder slices', '**Layout-only reformat**',
                                          'may keep the label'))):
            for word in words:
                with self.subTest(place=place, word=word):
                    self.assertIn(word, row if place == 'row 20' else body)

    def test_builder_treats_the_label_as_absent_on_a_semantic_rewrite(self):
        text = SUPER_BUILD.read_text(encoding='utf-8')
        small = flat(subsection(text, '### Keep each PR small'))
        for word in ('On a **Semantic rewrite**', 'treat ' + self.LABEL + ' as absent',
                     'by rule family first, then by directory',
                     'A **Layout-only reformat** with the label'):
            with self.subTest(place='Keep each PR small', word=word):
                self.assertIn(word, small)
        tool_run = flat(subsection(text, '### Tool run (Semantic rewrite)'))
        self.assertIn(self.LABEL + ' does not apply', tool_run)

    def test_run_md_first_pass_mirrors_the_refusal(self):
        text = flat(RUN.read_text(encoding='utf-8'))
        step = text[text.index('4. Implement smallest safe change covering ACs'):]
        step = step[:step.index('5. Commit + push')]
        self.assertIn('never on a **Semantic rewrite**', step)
        self.assertIn('rule family, then by directory', step)


if __name__ == '__main__':
    unittest.main()
