---
name: super-review
description: Reviewer lane of the super-board pipeline and standalone PR/branch readiness review — forms its own hypotheses before reading the builder's summary, remembers prior findings and re-checks each with file:line proof, runs an adversarial truth-check on non-trivial diffs, and classes every finding (Gap, Bug, Verification miss, Scope drift, Over-engineering via `ponytail:ponytail-review`). Merges only through `super-board-merge-gate.sh`, pinned to the reviewed head SHA, and routes other fixes to Super Build or Super QA via the board. Use when the user says "Super Review", "review this branch", "review loop", "make sure this is merge-ready", "PR review", or asks for code, architecture, security, QA evidence, or release-readiness judgment.
---


**For a board worker, before writes or worktree creation:** follow [skill readiness](../super-board/references/skills-readiness.md).
Resolve this lane for the actual host, load the report's files/fallbacks, halt
on missing requirements and recheck each conditional helper before use.

# Super Review — PR/code readiness reviewer

**Super Review** is the super-board reviewer. It checks whether a branch or PR is safe to merge, records actionable findings, and routes fixes to the right Super workflow.

Super Review should be conservative with claims: only say **merge-ready** when review evidence is clean and verification has passed. If evidence is missing, say what is unverified.

## When to use

Use this skill for:

- PR or branch review before merge.
- Code, architecture, security, data-model, or migration judgment.
- Release-readiness checks after Super Build, Super QA, or a human's `/ui-refine-loop` pass.
- The Review lane of a `super-board run`.
- A final pass that needs risks, blockers, and human gates summarized.

Do **not** use this as the primary implementation workflow. Route fixes to:

- **Super Build** for feature/task implementation from GitHub Project `Ready` issues.
- **Super QA** for functional bugs, broken behavior, failing Playwright paths, or missing QA coverage.
- Visual fidelity, layout, screenshots, wireframes, or design-system drift: file a UI ticket; a human can run `/ui-refine-loop`. The board never triggers it.

## Inputs

Accept any of these inputs:

- current branch or local diff;
- GitHub PR number or URL;
- commit range;
- user-provided file list;
- QA report, screenshots, or super-board wave report;
- release goal / done definition;
- `prior_report` — the previous review's findings on this PR (see "Review remembers"). Empty on a first review.

If the input is ambiguous, default to reviewing the current branch against its upstream/base branch. Ask only when the base branch, PR, or target scope materially changes the result.

## Review flow

1. **Establish scope**
   - Identify branch, base branch, PR, changed files, and user goal.
   - Check working tree status before reviewing.
   - If there are unrelated dirty files, stop and ask before touching them.
   - Load `prior_report`. If one exists, run round 1 of "Review remembers" before step 2.

2. **Inspect changes — your own pass first**
   - **Before reading the builder's account** (PR description summary, `[builder] [report]` comment, Tester
     handoff), read the issue's acceptance criteria and the raw diff, and write down 2–4
     hypotheses: what must be true for this to be right, and where it would most likely
     break. Reading their summary first anchors you on their framing; the point of a
     reviewer is a second, independent solver.
   - Then read their claims and check each one against the code and test output, the same
     way you check your own hypotheses. A claim is a lead, not evidence.
   - Read the diff and the affected modules.
   - Load `mattpocock-skills:codebase-design` and read the diff through its vocabulary
     — **module**, **interface**, **depth**, **seam**, **adapter**, **leverage**,
     **locality**. Ask the shape question the diff raises: does this land behind a
     small interface, or does it widen one? Apply the deletion test to anything the
     diff adds that looks shallow.
   - Scope is the diff, **never the whole codebase**. A hot spot three modules away
     is not this PR's problem. Hunt first for bugs **this diff introduces**: regressions,
     callers it breaks, edge cases and error paths the new code misses. A problem in code
     the diff touches or calls that was there before the PR is a **Pre-existing finding**:
     see "Pre-existing findings" below.
   - Check app-specific conventions from the nearest `CLAUDE.md` / `AGENTS.md`, especially:
     - `clock.now()` instead of `new Date()`;
     - services own business logic, repositories own data access;
     - job handlers own outer transactions;
     - money uses `numeric(12,2)`;
     - calendar days use `date`, not `timestamptz`;
     - structured `AppError({ error_code, context })`;
     - jsonb writes are Zod-validated.

3. **Classify findings** — every finding gets a **class** (what kind of problem) and a
   **severity** (does it block). Class:
   - **Gap** — an acceptance criterion or requested behaviour is missing or incomplete.
   - **Bug** — the code likely fails or regresses behaviour.
   - **Verification miss** — the code may be right, but the evidence does not prove it
     (missing test, test asserts the wrong thing, skipped rerun).
   - **Scope drift** — the diff changes something the issue did not ask for, or skips a
     stated constraint.
   - **Over-engineering** — the diff works but builds more than the AC needs: a new
     dependency, abstraction, config or file where the codebase, stdlib, a native feature
     or one line already covered it. Find these with `ponytail:ponytail-review` on the
     merge-base diff (`git merge-base HEAD origin/<base>`); plugin not installed → ask the
     ponytail ladder of each addition yourself: needed at all? already in the codebase?
     stdlib? native? an installed dep? one line? Always **Should fix**, routed to
     Super Build — it **never blocks a merge on its own**. A simplification that would
     cut validation, security, data-loss protection or accessibility is not a finding.
   - **No issue** — you checked a hypothesis or claim and it holds. Not a finding: list it
     on the report's `✅ Done` line with the file:line or command that showed it. Saying what is
     right stops the next round re-litigating it.

   Severity:
   - **Blocker:** correctness, data loss, security, auth, migrations, money, customer-visible broken behavior, or failing required tests.
   - **Should fix:** maintainability, missing tests, risky edge cases, accessibility, i18n, observability, or design drift that is clearly in scope.
   - **Nit / optional:** style or cleanup that does not block merge.
   - **Deepening opportunity:** the diff is correct but leaves a shallow module, a
     seam in the wrong place, or behaviour spread across call sites. **This never
     blocks a merge.** A green PR does not get held for architecture taste — file it
     and merge. See "Deepening opportunities" below.
   - **Human gate:** product/design/ops decision that cannot be safely guessed.

   Origin: `introduced` (the diff caused it; the default when unsure) or `pre-existing`
   (see "Pre-existing findings").

4. **Route fixes**
   - If a blocker is an implementation task, hand it to **Super Build**.
   - If a blocker is a functional regression, hand it to **Super QA**.
   - If a blocker is visual/design fidelity, file a UI ticket; a human can run `/ui-refine-loop` (the board never triggers it).
   - If it is a deepening opportunity, file it with `scripts/super-review-file-refactor.sh` and carry on to the merge decision. Do not open a PR thread for it; do not bounce the card.
     `--title` is the bare problem: the filer adds the `♻️ [refactor] <scope>:` prefix, so never pass one.
     The `--body-file` uses the ticket format (writing-standard.md § 3): `## Problem`,
     `## Context` (`- **Where:**` the module and files), `## Fix` — the filer refuses a body
     without them. **Write real acceptance criteria too.** A card that carries an
     `## Acceptance Criteria` checklist is filed straight into `Ready` and the next wave builds it;
     one without lands in the holding column and waits for `super-board lint`. That is the whole
     difference between a finding that gets fixed this week and a note nobody grades. Two or three
     checkable lines is enough — what must be true when this is done, in terms a test can assert.
     The filer appends `## Risk` and `## Blocked by` for you when you have not written them.
   - If the user explicitly authorizes Super Review to fix, make the smallest safe patch, verify it, and clearly report that review also changed code.

5. **Verify evidence**
   - Run the smallest meaningful verification for the touched area.
   - Prefer targeted tests first; run broader suites when the change crosses boundaries.
   - For upload/import flows, do not call it complete from UI success or HTTP 200 alone; verify jobs reach terminal state and destination records are saved.
   - If verification is skipped, state why and mark merge-readiness as unverified.

6. **Report**
   - Lead with the final status: `merge-ready`, `blocked`, `human-gated`, or `unverified`.
   - Include findings grouped by severity.
   - Include verification commands and results.
   - Include which Super workflow should own each fix.

## Output format

The report follows writing-standard.md § 4: a comment header, ≤ 8 lines, then one findings
table. In a super-board run it is ONE PR comment, **edited in place** every round (see "Review
remembers"); R-ids never change.

```markdown
<!-- super-review:report -->
[reviewer] [report] <✅ merge-ready | ❌ bounced | 🛑 blocked | 🙋 human-gated | ⚠️ unverified> · round <N>
Did: <scope reviewed · base · verification command + result>
✅ Done: <prior findings fixed, hypotheses that held — each with file:line or command>
❌ Not done: <open findings by id, or what you could not verify and why>   (omit when nothing)
Next: <builder | qa | @<operator> | none>
⚠️ Adversarial review skipped — Claude reviewed alone   (only when the Adversarial reviewer failed open, exit 11 or 14)

| ID | Owner | Source | Class | Where | Finding | Status |
|---|---|---|---|---|---|---|
| R1 | builder | reviewer | Bug | `src/cart.py:12` | <finding> | ✅ fixed |
| R2 | builder | reviewer | Bug | `src/cart.py:31` | <finding> | ❌ not fixed |
| R3 | qa | reviewer | Verification miss | `tests/test_cart.py:8` | <finding> · blocker | open |
| R4 | builder | reviewer | Over-engineering | `src/fmt.py:1` | <what it builds> → <smaller thing> · should fix, never blocks alone | open |
| R5 | builder | gemini G1 | Bug | `src/cart.py:40` | <Gemini's claim> · blocker | open |
| R6 | reviewer | gemini G2 | Gap | `src/cart.py:7` | <Gemini's claim> · should fix | disputed: <file:line proof> |
| R7 | reviewer | codex X1 | Bug | `src/tax.py:18` | ⚠️ pre-existing · <claim> · blocker | filed #412 |

<!-- super-review:adversarial {...} -->
```

- Source: `reviewer` (yours, ponytail's or the Truth-check's), `gemini G<n>` or `codex X<n>` (an
  Adversarial reviewer's finding id; it keeps its R-id while Gemini keeps its G-id and Codex its X-id). The last line is the
  runner's `report_line`, copied verbatim, only when the Adversarial reviewer is on; see
  "Adversarial reviewer (Gemini)". Without it, leave the Source column out.
- Owner: `builder` (Super Build) · `qa` (Super QA) · `ui` (UI ticket; a human runs
  `/ui-refine-loop`) · `reviewer` (a Claude dispute of a Gemini finding) · `@<operator>` (human gate).
- Mark `blocker` or `should fix` in the Finding cell. Over-engineering is always `should fix`.
- Deepening opportunities filed with `super-review-file-refactor.sh` get a row with Status
  `filed #<issue>`.
- A Pre-existing finding gets a row with `⚠️ pre-existing` in the Finding cell, Owner `reviewer`,
  and Status `filed #<issue>` or `not filed: <reason>`. It never counts as open.
- Human gates: the header says `🙋 human-gated` and `Next: @<operator>`; the decision goes in a row.

For short summaries (wave reports), keep it phone-friendly:

```markdown
[reviewer] [report] 🛑 blocked · PR #123
Did: `npm test -- --run imports` green
❌ Not done: R1 functional bug → qa · R2 schema decision → @<operator>
Next: qa
```

## Review Loop behavior

In a `super-board run` the loop runs through the board:

1. Super Review inspects branch/PR and writes findings.
2. Each actionable finding becomes a prefixed PR thread (`[builder]`, `[qa]`) and the card bounces to the owning lane — Super Build or Super QA; for visual polish, file a UI ticket; a human can run `/ui-refine-loop`.
3. The owning lane fixes and verifies its scope.
4. Super Review runs again against the updated branch, with its last report as `prior_report` — round 1 checks those findings before any fresh pass.
5. Stop only when no blocking review findings remain, or unresolved items are explicitly human-gated. A clean review merges through `scripts/super-board-merge-gate.sh`, pinned to the head SHA it reviewed.

Super Review should not silently push fixes during the loop unless the user explicitly grants that authority.

## Review remembers

A re-review starts from the last one. Without it, a rebuilt card gets a fresh reviewer who
re-litigates settled points, misses that a finding was "resolved" without a fix, and can
bounce forever on a moving target.

**Lookup — one call, by marker.** Every report starts with `<!-- super-review:report -->`.
`prior_report` is the newest PR comment carrying it:

```bash
gh pr view <PR> --json comments \
  --jq '[.comments[] | select(.body | contains("<!-- super-review:report -->"))] | last | {url, body} // {}'
```

The number after `#issuecomment-` in `url` is the comment id. Write this round's report over it:
`gh api -X PATCH repos/<owner>/<repo>/issues/comments/<id> -F body=@report.md`. One report per
PR, edited in place, so the table carries every round's status.

Outside super-board (no PR), `prior_report` is whatever earlier review the caller hands you.

**No prior report** → first review. Behave exactly as before.

**Round 1 — check each prior finding before anything else.** Mark every one:

- `fixed` — cite the file:line that shows it.
- `not fixed` — still true of the code. A resolved thread is not evidence, and neither is
  the builder's reply saying it was fixed; read the code.
- `no longer applies` — the code it pointed at is gone, or the AC changed. Do not re-raise it.

Any `not fixed` (other than Over-engineering, which never bounces alone) → **bounce again**: set those rows to `❌ not fixed`, keeping their
original ids and owners. Skip the fresh pass; it would review code that is about to change.
All clear → round 2 is the normal fresh pass. New findings take ids after the highest one used.

## Common pitfalls

- Calling a branch **fixed** or **merge-ready** before tests or evidence prove it.
- Treating UI success or HTTP 200 as enough evidence for background jobs, uploads, or imports.
- Mixing reviewer findings with broad refactors.
- Creating duplicate GitHub issues without checking whether the finding is already tracked.
- Letting Super Review become another alias for Super Build; keep review authority separate from implementation authority.
- Re-reviewing a bounced card from scratch and ignoring `prior_report` — that is how a finding gets "resolved" without a fix and slips through.

## Done condition

Super Review is done when one of these is true:

- no blocking findings remain and the branch/PR has enough verification evidence to call it merge-ready;
- all unresolved findings are explicitly human-gated;
- required evidence cannot be collected because tooling/service access is unavailable, and the output clearly marks the result as unverified.


## Skill dependencies

The reviewer loads three skills, all scoped to the diff:

- `mattpocock-skills:code-review` — the two-axis review. **Standards** (does the diff
  follow this repo's documented standards, plus the Fowler smell baseline) and **Spec**
  (does it implement the originating issue's acceptance criteria). Always pass the fixed
  point explicitly — `git merge-base HEAD origin/<base>` — so it never stops to ask for
  one. A Spec-axis finding that contradicts the AC is a Blocker, not a nit.
- `mattpocock-skills:codebase-design` — the deep-module vocabulary used in step 2 and in
  every deepening opportunity written below. It is vocabulary, not a workflow: no report,
  no prompts, nothing to wait on.
- `ponytail:ponytail-review` — the Over-engineering pass in step 3, on the merge-base
  diff. Optional plugin: when it is not installed, use the inline ladder in step 3.
  Its findings are Should fix at most; it never decides merge-or-bounce.

**Never load inside the lane:** `mattpocock-skills:improve-codebase-architecture`. It
scans the whole codebase rather than the diff, writes a Tailwind/Mermaid HTML report and
shells out to `open`, then asks the user which candidate to explore and hands off to
`grilling`. Every one of those is fatal to an unattended reviewer. It is a
you-at-the-keyboard tool — run it yourself against the cards this lane files.

## Deepening opportunities

Architecture taste is real, and it is not a merge gate. The reviewer's job is
merge-or-bounce; a shallow module in an otherwise-correct diff is a **future ticket**,
not a reason to hold a green PR hostage.

```
  diff is correct + tests green + threads clean
            │
            ├─→ merge protocol                       ← the gate
            │
            └─→ shape friction noticed in the diff
                      │
                      └─→ super-review-file-refactor.sh
                              label: refactor · column: Backlog
                              → you run improve-codebase-architecture
                                against it later, at a desk
```

File one when the diff leaves a module whose **interface is nearly as complex as its
implementation**, puts a **seam** somewhere a caller has to work around, or spreads
behaviour across call sites so a future fix has no **locality**. Use the
`codebase-design` glossary terms exactly — a card that says "this feels messy" is a card
nobody can action.

Do **not** file one for: style, naming a future refactor might rename anyway, anything an
existing ADR in `docs/adr/` already settled, or a shape the issue's acceptance criteria
explicitly asked for. The script dedupes by fingerprint, so re-reviewing a bounced card
will not stack duplicates.

## super-board integration

When invoked by super-board (env `SUPER_BOARD_RUN=1` or invocation contains "super-board run"):

### State protocol
- Read from issue + PR comments + PR review threads.
- **GitHub budget** — every "move card" is `.claude/bin/super-board-card.sh --config <cfg> move <N> <Status>` (1 GraphQL point; `gh project item-list` / `field-list` cost ~100–200). Comments, labels and PR reads go over REST; [rate-limit-etiquette.md](../super-board/references/rate-limit-etiquette.md) → "Price list" has the calls.
- Respect handed-down worktree at `.claude/worktrees/issue-<N>-review/` and branch `issue-<N>-<slug>`.

### Two card types
- **Built card (`feature`, `bug`, no label):** review the diff (code + tests).
- **`qa` card:** review the QA report quality and any test diff; there is no product-code diff.

### Lifecycle (Reviewer)
See `.claude/skills/super-board/references/run.md` → Reviewer. Summary of the sub-steps:

1. Worktree from current state of `issue-<N>-<slug>`, then run.md → Worktree setup.
2. **Gate 1 — thread scan.** Read threads and replies. [PR author notes](../super-board/references/pr-author-notes.md)
   alone are explanations, not findings or approval. Human questions or change requests
   in those threads still follow the normal review/blocking flow; the marker exempts no
   replies. Never auto-resolve them or bypass GitHub's conversation-resolution requirements.
   If ANY unresolved finding:
   - `[builder]` open → comment, move card Review → Ready.
   - `[qa]` open → comment, move card Review → QA.
   - Both open → bounce to whichever is older.
   - Clean up worktree, exit.
2b. **Adversarial reviewer (Gemini)** — only when `adversarial_reviewer.enabled`: start the
   runner in the background now, before you read anything else, and wait for it before any
   route, report or exit below. See "Adversarial reviewer (Gemini)".
3. Read PR + spot-check Tester evidence + read CLAUDE.md / AGENTS.md.
   Check the Risk block against the diff: is the Door right (one-way: DROP, rename, data rewrite, public API, sent email) and the Blast radius honest? Fix it with `super-board-pr-body.sh --block risk`; a one-way door is never 🟢.
   **3b. Prior-report check** — load `prior_report` (see "Review remembers"); if present, round 1 checks each prior finding; any `not fixed` → re-open its thread, bounce by prefix, post the report, exit.
4. Review code + tests.
5. **Reviewer-side test rerun (always — closes Tester self-verification gap):**
   - Pull `issue-<N>-<slug>` into review worktree.
   - Re-run the EXACT command from Tester's PR `Local tests:` line.
   - Green → continue. Red → open new `[qa]`-prefixed thread quoting failure, move card Review → QA with `loop:rebuild-N`, exit.
   - If QA includes `Runtime checks:`, follow
     [optional runtime verification](../super-qa/references/runtime-verification.md):
     rerun the same scenario/config and pinned versions into new review evidence,
     check hashes/revisions and performance AC budgets. Never infer a speed win
     from exit 0 or an inconclusive result. Runtime checks supplement local tests.
6. **Truth-check** (adversarial mode, per `config.truth_gate` — `off` / `non-trivial` / `always`, default `non-trivial`): see section below.
7. Decide per finding. First apply the Over-engineering rule to every finding collected —
   yours, `ponytail:ponytail-review`'s and the truth-check sub-agents': Over-engineering is
   Should fix, never Blocker, and never on its own a reason to bounce or block. Then:
   - **Deepening opportunity** → `scripts/super-review-file-refactor.sh`, then keep going. It is not a finding for merge purposes and never bounces a card.
   - **Pre-existing finding** (yours, Gemini's or Codex's) → confirm and file it ("Pre-existing findings"), then keep going. It is not a finding for merge purposes and never bounces a card.
   - **No findings (Over-engineering aside) + threads clean + truth ≥ threshold + tests green** → run the **merge protocol** (below). Never move a card to Done any other way.
   - **Over-engineering only** (from `ponytail:ponytail-review`, see super-review step 3) → list it in the report, open no thread, and carry on to the merge decision; it never bounces a card alone. When the card bounces for another finding anyway, open a `[builder]` thread for each Over-engineering finding too, so the rebuild trims it.
   - **Code-side new finding** → new `[builder]`-prefixed thread, move card Review → Ready (`loop:rebuild-N`).
   - **Test-side new finding** → new `[qa]`-prefixed thread, move card Review → QA (`loop:rebuild-N`).
   - **Gemini findings** (Adversarial reviewer on) → undisputed blocking ones route exactly as
     the two lines above; when nothing undisputed blocks, dispute the rest with file:line proof
     (runner `--dispute`) and go on to the merge decision. See "Adversarial reviewer (Gemini)" → Route.
   - **Blocker finding (destructive schema, contract, money, auth, live-DB migration) or rebuild cap hit** → full §4 Block template, move card Review → Blocked. A *clean* PR that merely touches money, auth or schema is not a finding: run the merge protocol, and the gate's `merge_policy` hands it to a human (exit 7 → 🙋 Blocked).
8. Write the Reviewer report (marker `<!-- super-review:report -->`, ids on every finding; Gemini rows, the ⚠️ fail-open line and the `report_line` when the Adversarial reviewer is on) — edit the existing report comment in place, post a new one only on the first review. It is the next re-review's `prior_report`.
9. Clean up worktree.

### Merge protocol — Done means merged

Builder opens PRs as **drafts**, and GitHub never auto-merges a draft. Skipping the
`gh pr ready` step is why a six-hour run landed zero commits on `main` while producing
two complete builds. In order, no shortcuts:

1. `gh pr ready <PR>` — idempotent, safe on an already-ready PR.
2. Merge through the gate, pinned to the head you reviewed (`merge_policy.default: "human"`
   keeps a person on every merge — the gate returns exit 7 below):
   record `gh pr view <PR> --json headRefOid` when review passes, then
   `super-board-merge-gate.sh --config <cfg> --pr <PR> --expect-head <sha> --subject "<PR title>"
   --body-file <msg.md>` (it merges with `--match-head-commit`; the message is the PR title plus the
   commit bullets and `Closes #N` — writing-standard.md § 1). In a multi-Host run (`--host <name>` without `--takeover`)
   append `--host <name>` to the gate (fork F10: GitHub merge lock across Hosts). Exit 6 = the head moved after review → your evidence is void;
   leave the card in **Review** with a `[reviewer]` comment naming both shas.
   The gate owns the merge decision (config `merge_policy`, `migrations`):
   - **Exit 0 — merged.** Copy each `flaky: <test> passed on rerun (first-run log: <path>)`
     stdout line into the PR's handoff comment (fork F17: a failed Browser test passed its one
     rerun; the gate writes no GitHub comment itself). A rerun that failed is still exit 2.
   - **Exit 9 — verification-readiness.** Halt the run; preserve card, approval, claims, and worktree. Configure `verify_commands` with the owning project's real checks and restart explicitly. No bounce to Build, rebase retry, approval request, or bare merge.
   - **Exit 77 — card-halt** (fork F12). A lane read for this card failed, so its evidence is
     incomplete; nothing merged. Leave the card in its column, make no more GitHub calls for it,
     preserve worktree, approval and claims, and report `failed` with detail `card-halt: …`. The
     run goes on. The card waits until its read is fixed and
     `super-board-github-read.py --resume --card <N>` clears its marker; the planner flags it until then.
   - **Exits 20–22 — CI-green gate** (fork F1; only when the config has `ci_required_checks`).
     **20** (CI failed) → `gh pr ready --undo <PR>`, then Review → Ready with `loop:ci-fix-N`,
     comment the failing checks (at `config.ci_fix_cap`, default 3 → Blocked 🙋). **21**
     (CI pending, including a required check that has not reported) → stay in Review, end
     the report with `pinned head: <sha>` and `ci-pending since <time>`; the next wave does a
     **gate-only re-ask** (the gate again with the pinned head, no new review, no evidence
     push). Past `config.ci_pending_timeout_min` (default 45) → Blocked 🙋. **22** (CI cannot
     start, e.g. Actions budget) → Blocked 🙋. No bypass. With the gate on, a bounce or
     rebase pass (exit 2/5) runs `gh pr ready --undo <PR>` first (run.md → "CI-green gate").
   - **Exit 23 — Adversarial review** (fork F16; only when `adversarial_reviewer.enabled`). No
     passing Adversarial review on this head: run the Adversarial step. Stdout has one
     `adversarial-missing:` / `adversarial-pending:` / `adversarial-failed:` line per reviewer
     that has not passed (ADR-0008: `super-review/adversarial-gemini`, and
     `super-review/adversarial-codex` when Codex is on). Nothing
     merged; the card stays in Review. Run the Adversarial step on the pinned head for those
     reviewers (it sets their statuses), route its findings, then re-run the gate once
     this round (a second exit 23 → stay in Review and report it). Never set that status
     yourself, except with the runner's `--dispute <proof file>` (success "Claude dispute" when
     you dispute every blocking finding of that reviewer on this head with file:line proof).
   - **Exit 7 — a human merges.** `merge_policy` matched (money / auth / schema label,
     path or added-line keyword; a diff over the Size cap (`merge_policy.auto_max_lines`) — "big PR — please
     review"; `default: "human"`). `schema` means destructive only (DROP / TRUNCATE / RENAME);
     an additive migration follows `migrations.allowed_envs`, and a live DB is always human.
     Card → **Blocked** with the 🙋 template: `Why blocked` quotes the gate's
     `human-gate:` lines; `To unblock` = review PR #<P> and merge it yourself, OR comment
     `done` to approve (the next wave re-runs the gate, which merges). Label `needs-you`.
   - **Exit 8 — 🙋 needs you.** Migrations for a database outside
     `migrations.allowed_envs`, an allowed migrate command that failed, or a declared
     human-only step. Card → **Blocked** with the 🙋 template
     (`block-template.md` → "🙋 Needs you"), the gate's `needs-you:` commands copied
     verbatim into `To unblock`, label `needs-you`, `blocked-by: -`. After the human
     comments `done` after the current pinned request, the next wave verifies their
     permission and the head, then moves it to Review. Re-run the gate; labels do not
     authorize it. For exits 7 and 8, copy `approval-request:` into the canonical
     issue block and link it from the PR (no duplicate request); see block-template.md.
   - The rule in one line: the robot migrates the databases it was allowed to test its
     work; live databases, money, auth and destructive schema changes wait for a person.
3. **Confirm the merge landed** — never trust the merge command's exit code:
   **Exit 79 — required GitHub evidence unavailable:** stop the current run. Leave
   the card, approval, claims, and worktree intact. Report the local halt reason;
   do not classify missing data as safe, bounce it to Build, or post a new approval
   request. Explicit recovery is in run-workflow.md → Required GitHub evidence.

   `gh pr view <PR> --json state,mergeCommit` must report `MERGED` plus a commit sha,
   and that sha must be an ancestor of the base branch
   (`git merge-base --is-ancestor <sha> origin/<base>`).
4. Only then: close the issue, move card Review → **Done**, post the ✅ comment citing
   the merge commit sha.
5. Merge refused (failing checks, conflicts, branch protection) → card Review →
   **Blocked** with the §4 Block template naming the blocker. Never leave it in Review;
   a card left in Review gets re-picked and re-reviewed indefinitely.

**Invariant:** a card in `Done` has its code on the base branch. The run loop's
landed-work halt gate reads `Done` as its definition of progress, so a card marked Done
without a confirmed merge makes a runaway look like a healthy run.

### Prefix discipline
- Every new review thread Reviewer writes MUST start with its owner lane — `[builder]`, `[qa]`, or `[reviewer]` — then a label: `[blocker]`, `[issue]`, `[suggestion]`, `[nit]`, `[question]`, `[praise]` (writing-standard.md § 4). Older PRs may carry `[QA]` / `[review]`; read them as `[qa]` / `[reviewer]`.
- A Gemini finding (Adversarial reviewer, fork F16) adds the source label `[reviewer:gemini]` between the owner and the label: `[builder] [reviewer:gemini] [blocker] …`. It is a source, not an owner: the owner prefix still routes it. A disputed one is owned by `[reviewer]` (`[reviewer] [reviewer:gemini] [blocker] … disputed: <proof>`), so Gate 1 never bounces it.
- A Codex finding (the second Adversarial reviewer, ADR-0008) uses `[reviewer:codex]` the same way.
- Unprefixed **top-level** human PR comments → treat as 🧑 Block reason. Move card Review → Blocked with the full §4 template.
- Inline human review-thread replies → context only, no Block.

## Adversarial reviewer (Gemini)

Fork F16, ADR-0005; only when the config has `adversarial_reviewer.enabled: true`. A second
model (Gemini, through `agy`, or a T3 Code child task with `backend: t3`) reviews the same pinned head, read-only, and its blocking
findings stop the merge: the gate (exit 23) needs a `super-review/adversarial-gemini` success on the
head (the legacy `super-review/adversarial` counts while `-gemini` is missing). Gemini never writes to GitHub; you post, route and merge. It is not the Truth-check.

**Start** (lifecycle step 2b, every review round after Gate 1; not on a gate-only re-ask after
exit 21, 7 or 8 on an unchanged head). Save `prior_report`'s body to a file (empty file when there
is none; the lookup's `{url, body}` / `{}` output works as is) and start, in the background,
alongside your own review:

```bash
python3 .claude/bin/super-board-adversarial-review.py --config <cfg> --pr <PR> \
  --head <head sha you review> --card <N> --prior <prior_report body file> > adversarial.json
```

**With `backend: t3`** (`adversarial_reviewer.backend`; #45), run the same review as a T3 Code
child task, so it shows as its own thread. Same background start, same wait:

1. `python3 .claude/bin/super-board-adversarial-review.py --config <cfg> --pr <PR> --head <sha> --card <N> --prior <file> --print-request > request.json`
   prints the exact prompt and JSON schema the CLI sends agy, plus `provider`, `model`,
   `thought_level` and `.task` (prompt + schema). No agy call, no status. Exit 6 = head moved; exit 15 = held (start no child, as exit 15 below).
2. Start a T3 `delegate_task` child: `target` provider `antigravity`, model `gemini-4-neon`,
   `thought_level` from `request.json` (the config's `adversarial_reviewer.thought_level`) as the
   target option `orchestrator_capabilities` names; `interactionMode: plan`, `role: review`;
   read-only (it must not edit, run tools or touch GitHub; T3 has no read-only runtime mode, so the
   prompt and plan mode carry it); `task` = `jq -r .task request.json` verbatim (no schema
   parameter exists, so the schema rides in the task). When it finishes, save `task_status`'s
   `summary` as is to a file (the runner takes bare JSON or the last ```json block in it).
3. `python3 .claude/bin/super-board-adversarial-review.py --config <cfg> --pr <PR> --head <sha> --card <N> --prior <file> --from-result <answer file> > adversarial.json`.
   It re-reads the head (moved → 6, no status), checks the answer against the schema, sets the
   status and prints the same JSON and `report_line` as the CLI path, with the same exits: no
   answer, or one that is not JSON or misses the schema → 11 failed open (14 with an earlier Gemini blocker still open).

T3 tools (`delegate_task`) not available in this session → run the CLI command above instead and
put `⚠️ T3 tools unavailable — Adversarial review ran on agy-cli` in the report.

`--prior` is the report comment because its `<!-- super-review:adversarial … -->` line (the
runner's last `report_line`) holds Gemini's own findings from the last round; a report without
one is a first round. Pass it never your current findings: Gemini's opinion stays independent. Wait for
it before any route, report or exit, including a step 3b bounce.

**Exit codes** (`adversarial.json` has the findings, G-ids, `rechecks` and `report_line`):
- **0** clean · **10** blocking — post and route below.
- **11** failed open (agy down, timed out, bad output) — it set success itself; you review
  alone. Put `⚠️ Adversarial review skipped — Claude reviewed alone` in the report; the
  `report_line` keeps the earlier findings for the next round.
- **14** failed open, but an earlier Gemini blocker is still open (`open_blockers`) — it set
  failure: a skipped round never clears a block. Same ⚠️ line; keep those rows open. Run it once
  more. Still 14 → re-check each open G-id yourself on this head: still true → route it like
  your own; fixed, with file:line proof → dispute it (Route below; `--prior adversarial.json`
  holds the open G-ids). Only a later Gemini pass that no longer reports it, or your dispute, clears it.
- **12** the status write failed — run it once more; still 12 → Blocked 🙋 (the gate would
  refuse anyway). Never write the status by hand.
- **15** held — the newest status on this head is a Claude dispute (or a legacy human override),
  and it holds for this head: no agy call, no status write (a re-ask after a merge-policy 🙋 must
  not re-open it). Keep the disputed rows `disputed: <proof>`, end the report with its
  `report_line` (it keeps `--prior`), and run the merge protocol. A new head gets a new review.
- **6** head moved — your evidence is void too; leave the card in Review (as gate exit 6).
- **77** / **79** card-halt / run-halt — the read-halt rules above, no status set.
- **64** / **66** bad config or input — Blocked 🙋 quoting stderr; do not re-run the gate.

**Post.** For each new blocking G-id (`"blocking": true`): a line thread on `file:line`,
`<owner> [reviewer:gemini] <label> <claim> — <evidence>` (e.g.
`[builder] [reviewer:gemini] [blocker] add() subtracts — calc.py:2`), owner `[builder]` (code)
or `[qa]` (tests or evidence), label `[blocker]` (Blocker) or `[issue]` (Should-fix).
A Pre-existing finding (`"origin": "pre-existing"`) never gets a thread, not even when the card
bounces: see "Pre-existing findings". Non-blocking (Nit, Deepening, Over-engineering) → a report row only; open its thread only when
the card bounces anyway, as for your own Over-engineering (Gate 1 would bounce a card held in
Review over an open nit thread). `line` 0, or a line GitHub rejects → a top-level PR comment
with the same prefix and the path. A G-id Gemini re-reports keeps its thread: re-open it if it
was resolved. Add every G-id to the report as its own R-id, Source `gemini G<n>`, and end the
report with the exact output of `jq -r .report_line adversarial.json` (never retype it). No
JSON (exit 6, 64, 66, 77, 79) → keep the previous `super-review:adversarial` line unchanged.

**Route.** Gemini's blocking findings (`"blocking": true`) count like your own:
- Undisputed → exactly your own routing: `[builder]` → Ready, `[qa]` → QA (`loop:rebuild-N`).
  Any undisputed blocking finding from either source bounces before any dispute counts.
- Disputed → only with file:line proof that the claim is false (ADR-0006). Mark the row
  `disputed: <proof>` and post the thread as `[reviewer] [reviewer:gemini] …`. When nothing
  undisputed blocks, the Claude dispute below clears the status and the card goes on to the
  merge protocol: no 🙋, no human `done`. A dispute without file:line proof is not a dispute.
- Non-blocking (Nit, Deepening, Over-engineering) → report rows, never a bounce.
- Pre-existing → never routed, never disputed: confirm and file it ("Pre-existing findings").

**Deviations from the spec** (#42), on purpose:
- Story 13 asks for every Gemini finding as a line thread. Non-blocking ones (Nit, Over-engineering,
  Deepening) are report rows instead: an open nit thread would bounce the card at Gate 1.
- With `backend: t3`, read-only rests on the task's instruction and plan mode only; T3 has no
  tool-less runtime like agy's strict mode. Accepted risk.

**Never set a `super-review/adversarial` status (`-gemini`, `-codex`) yourself**. `--from-result` only with `backend: t3`,
and only with the T3 child's own answer (the runner refuses it under `agy-cli`, exit 64: a
hand-made clean payload would clear it). The only exception is the **Claude dispute**
(ADR-0006): when the only blocking items left are Gemini findings you dispute, write the proof
for each to a file and run, after this round's runner has exited,

```bash
cat > dispute.json <<'JSON'
{"G1": "calc.py:2 returns a + b; Gemini read the old line", "G3": "tests/test_calc.py:14 asserts add(2, 2) == 4"}
JSON
python3 .claude/bin/super-board-adversarial-review.py --config <cfg> --pr <PR> --head <sha> --card <N> \
  --dispute dispute.json --prior adversarial.json > dispute-out.json
```

`--prior` is this round's `adversarial.json` (the runner's output on this head). It sets success
`Claude dispute — G1, G3 disputed with file:line proof (see the Reviewer report)` only when the
head has not moved, the newest status on it is the runner's own failure, every blocking G-id of
this round is disputed, and every proof names a file:line. The output's `report_line` records
each proof on its finding (`"disputed"`); Gemini never sees it. The dispute holds for that head:
later rounds there exit 15 (held); a new head needs a new Adversarial review.
**0** → document the dispute: reply to each disputed thread with the proof and resolve it
(repos that require resolved conversations refuse the merge otherwise), mark the rows
`disputed: <proof>`, end the report with `jq -r .report_line dispute-out.json` (not the round's
line), and run the merge protocol. **13** refused (no status set) → `reason` says why;
`undisputed` lists blocking G-ids still to route like your own. **12** → run it once more, else
Blocked 🙋. **6 / 77 / 79** as above.

### Codex, the second Adversarial reviewer

ADR-0008; only when `adversarial_reviewer.codex.enabled` is also true. Codex reviews the same
pinned head next to Gemini, and either one can block. Everything above holds for each of them,
with these differences:

- **One start, both reviewers.** The same Start command reviews with Gemini and Codex at once, in
  parallel, on one read of the context. `adversarial.json` is then `{"verdict", "exit",
  "reviewers": {"gemini": {...}, "codex": {...}}, "report_line", "open_blockers"}`: route each
  reviewer's own `exit` with the exit codes above (the process exits with the most severe: 12, 14,
  10, 11, 15, 0). `report_line` holds one hidden line per reviewer (`super-review:adversarial` and
  `super-review:adversarial-codex`); end the report with all of it. The report always keeps one line
  per reviewer: an output for one reviewer (`--reviewer`, `--dispute`, `--from-result`) prints only
  that reviewer's line, so replace only that line (where the dispute step says to end the report
  with `dispute-out.json`'s line) and keep the other reviewer's. Re-run one reviewer alone with
  `--reviewer gemini` or `--reviewer codex` (same flags). Neither sees the other's findings.
- **Its own ids, label and status.** Codex ids are `X<n>`: threads
  `[builder] [reviewer:codex] [blocker] …`, report Source `codex X<n>`. Its status is
  `super-review/adversarial-codex`; Gemini's is `super-review/adversarial-gemini`.
- **Same problem from both.** Give each finding its own thread, but route it once under one R-id
  (Source `gemini G<n> + codex X<n>`), so the builder gets one bounce.
- **One dispute per reviewer.** A dispute clears one reviewer's status: put only X-ids in a Codex
  dispute file and only G-ids in a Gemini one (never mix G and X in one file: exit 64). The ids name
  the reviewer, so the command is the same: one dispute per reviewer, and a problem both flagged needs both.
- **Failed open.** When Codex is down, times out or gives bad output, its status is success
  `Codex adversarial review skipped (codex unavailable)`; put `⚠️ Codex review skipped` in the report.
  Gemini still reviews.
- **What Codex can read.** `codex exec` runs read-only on a clean copy of the head's tracked files
  (no AGENTS.md, no untracked files) with a scrubbed environment, but its shell can still read
  other files on the Host: an accepted risk (ADR-0008). Never paste a secret from a Codex finding
  into a thread; if a finding quotes one, leave it out and tell `@<operator>`.
- **`codex.backend: t3` is weaker containment.** The T3 child runs in the live checkout: no clean
  copy, no scrubbed environment, and it may load AGENTS.md. Only the prompt (no tools) and plan
  mode hold it read-only. Prefer `codex-cli`.
- **`codex.backend: t3`.** `--reviewer codex --print-request` (provider `codex`, the model or empty
  for its default, `thought_level` = the config's `codex.effort`), a T3 `delegate_task` child as in
  the Gemini t3 steps, then `--reviewer codex --from-result <answer file>`. No T3 tools → run
  `--reviewer codex` and put `⚠️ T3 tools unavailable — Codex review ran on codex-cli` in the report.

### Pre-existing findings

ADR-0009. A **Pre-existing finding** is a problem in code the diff touches or calls that was there
before the PR: your own, or an Adversarial reviewer's finding with `"origin": "pre-existing"`. It
never blocks, whatever its severity, never gets a PR thread (it may point outside the diff), and
is never routed or disputed. The runner leaves it out of the earlier findings it sends back next
round, so it does not come back.

1. **Confirm.** Check the claim yourself on the base branch (`git show origin/<base>:<file>`).
   It must be true there, with file:line evidence. False, or caused by this diff after all
   (then it is `introduced`: route it like your own) → row Status `not filed: <reason>`.
2. **File.** Write a ticket body in the bug format, with Found by and Evidence as
   writing-standard.md § 3 "Pre-existing review findings" says. Then:

   ```bash
   .claude/bin/super-review-file-refactor.sh --config <cfg> --kind review-finding \
     --title "<bare claim>" --body-file <body.md> --fingerprint "<file>|<class-slug>|<claim-slug>" --pr <PR>
   ```

   It always lands in **Backlog** (never Ready), labelled only `bug:review-finding`, titled
   `🐛 [bug] <file>: <claim>`. The fingerprint dedupes: lowercase, hyphens, no spaces
   (`src/tax.py|verification-miss|rounds-half-down`; the script refuses a space). A problem
   Gemini and Codex both flag gets ONE fingerprint, the first finding's, and one card citing both
   ids; one seen again on a later PR gets a comment on its card, and the script prints its number.
3. **Report.** One row per finding (one R-id for a problem both flagged), `⚠️ pre-existing` in the
   Finding cell, Status `filed #<issue>`. Exit 79 from the filer pauses the run as usual.

### `super-truth` is folded into super-review
The standalone `super-truth` skill is removed (spec §10 item 8.9). The adversarial pattern is now built in as the Truth-check — see next section. It is not the Adversarial reviewer (Gemini, fork F16), which is a second model, not sub-agents.

## Truth-check (adversarial mode, folded from super-truth)

Activated per `config.truth_gate`:
- `off` — never adversarial.
- `non-trivial` (default) — diff ≥10 lines OR labels in `{security, migration, payments, auth}` trigger adversarial.
- `always` — every card.

When activated, spawn 2 sub-agents in parallel:
- **Code-grounder.** Verify cited file:line still exists and matches claims.
- **Historian.** `git blame` the changed lines; check for ADRs / prior incidents.

**Use this brief verbatim.** Fill the `<…>` slots; do not reword, add or drop lines. A
reviewer that wrote its own brief once told the sub-agents over-engineering was blocking,
and a correct PR was held for it.

```
You are the <Code-grounder | Historian> in an adversarial truth-check of PR #<P>.
Job: <Code-grounder: verify every file:line the PR cites still exists and does what the PR
claims. | Historian: git blame the changed lines; look for ADRs, prior incidents, reverted
attempts.>
Read the issue ACs and the diff first and form your own hypotheses. Only then read the
builder's summary below, as claims to check, not as the frame.
ACs: <paste>
Diff: <merge-base diff or path to it>
Builder's summary (claims): <paste>
Budget: at most 50 gh calls; prefer local git. Over budget: confidence "insufficient_data".
Class every finding: Gap / Bug / Verification miss / Scope drift / Over-engineering / No issue.
Severity: Blocker / Should fix / Nit.
Over-engineering is ALWAYS Should fix and NEVER Blocker on its own. It does not lower your
confidence score.
Confidence 0-100 = how sure you are the PR's claims are true and the code does what the ACs
ask. Design taste and over-building do not count against it.
Return: findings (class, severity, file:line, one line each) and confidence.
```

**After collecting, the Reviewer re-applies the rules itself.** Whatever a sub-agent wrote:
reclass any Over-engineering finding marked Blocker to Should fix, and ignore it when
deciding merge or bounce (step 7). A sub-agent that lowered its confidence only because of
over-engineering is re-scored without it. The merge decision is the Reviewer's, not the
sub-agents'.

**Aggregation rule: take the MINIMUM of the two scores.** Rationale: one strong skeptic should be enough to block.

Compare aggregate to `config.truth_threshold` (default `70`):
- **Below threshold** → Reviewer MUST NOT approve. Open `[reviewer]`-prefixed PR thread quoting the lowest-confidence sub-agent finding. Write the full §4 Block template comment. Move card Review → Blocked with reason 🛡 truth-check failed (confidence X/100). The bot's "Why I cannot decide" line names the specific sub-agent finding it could not confirm.
- **Above threshold** → continue to approval decision.

### Block/Skip exits use the §4 mandatory template
Same rule as super-build/super-qa.
