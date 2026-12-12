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
LANE = ROOT / 'scripts' / 'super-board-lane.sh'
RUN_WORKFLOW = ROOT / 'skills' / 'super-board' / 'references' / 'run-workflow.md'
WRITING = ROOT / 'skills' / 'super-board' / 'references' / 'writing-standard.md'
RATE = ROOT / 'skills' / 'super-board' / 'references' / 'rate-limit-etiquette.md'
ROUTE = 'run the Adversarial step'


def flat(text):
    return ' '.join(text.split())


class ConfigSchemaHasTheBlock(unittest.TestCase):
    def test_adversarial_reviewer_defaults(self):
        lines = [line for line in SCHEMA.read_text().splitlines() if not line.lstrip().startswith('//')]
        config = json.loads('\n'.join(lines))
        block = dict(config['adversarial_reviewer'])
        # ADR-0008: Codex, a second Adversarial reviewer, is a nested block that is off by default.
        self.assertEqual(block.pop('codex'), {
            'enabled': False, 'backend': 'codex-cli', 'model': '', 'effort': 'high', 'timeout': '20m'})
        self.assertEqual(block, {
            'enabled': False, 'backend': 'agy-cli', 'model': 'Gemini 4 Neon',
            'thought_level': 'high', 'timeout': '20m'})

    def test_comment_names_the_choices_and_the_exit(self):
        text = SCHEMA.read_text()
        block = flat(text[:text.index('"adversarial_reviewer"')].rsplit('\n\n', 1)[1])
        for word in ('agy-cli', 't3', 'low', 'medium', 'xhigh', 'super-review/adversarial', '23',
                     'ADR-0008', 'codex-cli', 'super-review/adversarial-gemini', 'super-review/adversarial-codex'):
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


def section(text, heading):
    start = text.index(heading)
    end = text.find('\n## ', start + len(heading))
    return text[start:end if end != -1 else None]


class ReviewerActsOnTheAdversarialReview(unittest.TestCase):
    """#44: the super-review skill owns running the runner, posting, routing and the override."""

    def setUp(self):
        self.skill = SUPER_REVIEW.read_text()
        self.step = flat(section(self.skill, '## Adversarial reviewer (Gemini)'))

    def test_the_lane_rule_points_at_a_section_that_exists(self):
        self.assertIn('## Adversarial reviewer (Gemini)', self.skill)
        self.assertIn('super-review → "Adversarial reviewer (Gemini)"', WAVE.read_text())

    def test_step_runs_the_runner_in_the_background_with_geminis_own_prior(self):
        for words in ('.claude/bin/super-board-adversarial-review.py', 'background', '--prior',
                      'super-review:adversarial', 'report_line', 'never your current findings'):
            with self.subTest(words=words):
                self.assertIn(words, self.step)

    def test_step_posts_labelled_threads_and_report_rows_with_their_source(self):
        self.assertIn('[builder] [reviewer:gemini] [blocker]', self.step)
        self.assertIn('gemini G', self.step)
        self.assertIn('| ID | Owner | Source |', flat(self.skill))
        self.assertIn('⚠️ Adversarial review skipped — Claude reviewed alone', self.skill)

    def test_step_routes_undisputed_like_own_and_disputed_to_the_merge(self):
        # ADR-0006: a Claude dispute with file:line proof clears the block; no 🙋, no human done.
        self.assertIn('`[builder]` → Ready', self.step)
        self.assertIn('`[qa]` → QA', self.step)
        self.assertIn('no 🙋, no human `done`', self.step)
        self.assertNotIn('approval-request:', self.step)

    def test_a_skipped_round_with_an_open_blocker_is_routed(self):
        # Story 19: exit 14 keeps an earlier Gemini blocker open; only a Gemini pass or a human clears it.
        self.assertIn('**14**', self.step)
        self.assertIn('open_blockers', self.step)
        self.assertIn('exit 11 or 14', flat(self.skill))

    def test_the_dispute_needs_proof_for_every_blocking_finding(self):
        self.assertIn('--dispute dispute.json --prior adversarial.json', self.step)
        self.assertIn('every blocking G-id of this round is disputed', self.step)
        self.assertIn('every proof names a file:line', self.step)
        self.assertIn('merge-policy', self.step)

    def test_deviations_from_the_spec_are_written_down(self):
        self.assertIn('Deviations from the spec', self.step)
        self.assertRegex(self.step, r'(?i)story 13.*Gate 1')
        self.assertRegex(self.step, r'(?i)backend: t3.*plan mode.*accepted risk')

    def test_only_the_claude_dispute_sets_the_status(self):
        self.assertIn('--dispute', self.step)
        self.assertNotIn('--human-override', self.step)
        self.assertIn('Claude dispute', self.step)
        self.assertIn('Never set a `super-review/adversarial` status (`-gemini`, `-codex`) yourself', self.step)
        self.assertIn('--from-result', self.step)

    def test_non_blocking_gemini_findings_open_no_thread_alone(self):
        # Gate 1 bounces any open [builder]/[qa] thread, so a nit thread would bounce a card held in Review.
        self.assertIn('Non-blocking (Nit, Deepening, Over-engineering) → a report row only', self.step)

    def test_report_line_is_copied_by_command_and_kept_without_output(self):
        self.assertIn('jq -r .report_line adversarial.json', self.step)
        self.assertIn('keep the previous `super-review:adversarial` line', self.step)

    def test_a_dispute_is_documented_on_its_thread_and_in_the_report(self):
        self.assertIn('reply to each disputed thread with the proof and resolve it', self.step)
        self.assertIn('jq -r .report_line dispute-out.json', self.step)

    def test_runner_exits_are_routed(self):
        for code in ('**0**', '**10**', '**11**', '**12**', '**13**', '**6**', '**77**', '**79**', '**64**'):
            with self.subTest(code=code):
                self.assertIn(code, self.step)

    def test_prefix_rules_allow_the_gemini_label(self):
        prefix = flat(section(self.skill, '### Prefix discipline'))
        self.assertIn('[reviewer:gemini]', prefix)
        self.assertIn('[reviewer:gemini]', flat(RUN.read_text()))
        self.assertIn('[reviewer:gemini]', flat(WRITING.read_text()))

    def test_workflow_launch_args_document_the_flag(self):
        launch = flat(RUN_WORKFLOW.read_text())
        self.assertIn('adversarialReviewer', launch)
        self.assertIn('adversarial_reviewer.enabled', launch)

    def test_t3_backend_runs_a_child_task_with_the_printed_request(self):
        # #45: with backend t3 the Start step runs a T3 child, then --from-result, with the agy-cli fallback.
        for words in ('`backend: t3`', 'delegate_task', 'antigravity', 'gemini-4-neon', 'thought_level',
                      '--print-request', '--from-result', 'read-only', '.task',
                      '⚠️ T3 tools unavailable — Adversarial review ran on agy-cli'):
            with self.subTest(words=words):
                self.assertIn(words, self.step)

    def test_from_result_only_under_t3(self):
        self.assertIn('`--from-result` only with `backend: t3`', self.step)

    def test_workflow_launch_args_document_the_backend(self):
        launch = flat(RUN_WORKFLOW.read_text())
        self.assertIn('adversarialBackend', launch)
        self.assertIn('adversarial_reviewer.backend', launch)

    def test_truth_check_is_not_called_adversarial_mode(self):
        self.assertIn('## Truth-check', self.skill)
        for path in (SUPER_REVIEW, RUN, WAVE, LANE, RATE):
            with self.subTest(path=path.name):
                self.assertNotIn('Adversarial mode', path.read_text())


class CodexIsASecondAdversarialReviewer(unittest.TestCase):
    """ADR-0008: Codex reviews next to Gemini; each has its own status, ids, label and dispute."""

    def setUp(self):
        self.skill = SUPER_REVIEW.read_text()
        self.step = flat(section(self.skill, '## Adversarial reviewer (Gemini)'))

    def test_super_review_runs_and_routes_codex(self):
        for words in ('ADR-0008', 'adversarial_reviewer.codex.enabled', '[builder] [reviewer:codex] [blocker]',
                      'codex X', '--reviewer codex', 'super-review/adversarial-codex', 'super-review:adversarial-codex',
                      'one dispute per reviewer', 'never mix G and X', 'replace only that line',
                      'weaker containment'):
            with self.subTest(words=words):
                self.assertIn(words, self.step)

    def test_exit_23_names_each_reviewers_status(self):
        for text in (self.skill, RUN.read_text(), GATE.read_text()):
            self.assertIn('super-review/adversarial-gemini', text)
            self.assertIn('super-review/adversarial-codex', text)

    def test_prefix_rules_allow_the_codex_label(self):
        self.assertIn('[reviewer:codex]', flat(section(self.skill, '### Prefix discipline')))
        self.assertIn('[reviewer:codex]', flat(RUN.read_text()))
        self.assertIn('[reviewer:codex]', flat(WRITING.read_text()))

    def test_workflow_launch_args_document_codex(self):
        launch = flat(RUN_WORKFLOW.read_text())
        for words in ('adversarialCodex', 'adversarial_reviewer.codex.enabled', 'adversarialCodexBackend',
                      'adversarial_reviewer.codex.backend'):
            with self.subTest(words=words):
                self.assertIn(words, launch)


if __name__ == '__main__':
    unittest.main()
