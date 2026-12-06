"""Offline checks: the Semantic rewrite rules (fork F11, spec ai-core#65) are written where lanes read them.

Run: python3 tests/test_semantic_rewrite_docs.py

Matches key phrases, never whole paragraphs. The behaviour itself is proven by the paid
evals in evals/rewrite-*; tests/test_rewrite_builder_eval.py checks that eval's seed and
graders offline. Nothing here calls GitHub.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
SUPER_BUILD = ROOT / 'skills' / 'super-build' / 'SKILL.md'
REF = ROOT / 'skills' / 'super-board' / 'references'
RUN = REF / 'run.md'
WRITING = REF / 'writing-standard.md'


def flat(text):
    return ' '.join(text.split())


def section(text, heading):
    """One `### ` section: from its heading to the next `### ` or `## ` heading."""
    start = text.index(heading)
    rest = text[start + len(heading):]
    end = re.search(r'\n##+ ', rest)
    return text[start:start + len(heading) + (end.start() if end else len(rest))]


class SuperBuildToolRun(unittest.TestCase):
    """#67: the Builder's clean, sampled run for a Semantic rewrite."""

    def setUp(self):
        self.text = SUPER_BUILD.read_text(encoding='utf-8')
        self.tool_run = flat(section(self.text, '### Tool run (Semantic rewrite)'))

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
        lifecycle = flat(section(self.text, '### Lifecycle (Builder, first pass)'))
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


if __name__ == '__main__':
    unittest.main()
