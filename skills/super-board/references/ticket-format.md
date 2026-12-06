# Ticket format

Canonical copy of the super-board ticket format, from `writing-standard.md` § 3. Onboard writes
it into the target's `docs/agents/issue-tracker.md` under `## Ticket format` (the file
`/to-tickets` reads); the AGENTS.md block only links there, so there is one copy to keep current.

```markdown
## Problem
<1–3 sentences: what is wrong or missing, from the user's side. No implementation plan.>

## Context
- **Where:** <page>, `<route>`
  - a. <step>
  - b. <step>
- **Who:** <who sees it>

![<page> · desktop](https://github.com/<owner>/<repo>/raw/<sha>/<path>.png)

## Fix
<the intended change in 1–3 lines>

## Tool run                ← only when the ticket runs a tool over code
`<exact command>`
- <rule family> — Semantic rewrite        ← or: — Layout-only reformat

## Acceptance Criteria
- [ ] <checkable outcome a test can assert>
- [ ] <checkable outcome>

## Risk
🟢 **Low** · <one line>

## Blocked by
- #<N> — <why>          ← or exactly: - None.
```

| Rule | Value |
|---|---|
| Title | `<emoji> [<kind>] <scope>: <what>` · ≤ 70 chars · no ticket number · e.g. `🐛 [bug] receipts: spinner never stops over 10 MB` |
| Context | lettered steps under Where, ONE per line · NEVER arrows · screenshot embedded for UI, NEVER linked |
| Bugs | add `## Evidence`: the folded 12-row table (writing-standard.md § 3) · a missing row says `n/a — why` |
| Tool run | required when the ticket runs a tool over code (formatter, Rector, codemod) · the command, then each rule family marked **Semantic rewrite** or **Layout-only reformat** · one **Semantic rewrite** family per card |
| Acceptance Criteria | 2–5 `- [ ]` lines · each checkable · NEVER "works well", "is fast" |
| Risk | 🟢 Low · 🟡 Medium · 🔴 High + one line |
| Blocked by | `- #N — why` bullets, or a bare `- None.` · NEVER "None — but #N first" |
| Labels | `money`, `auth`, `schema` route the merge to a human (merge_policy) · `schema` = destructive only (DROP/TRUNCATE/RENAME); additive migrations need no label |
| Human-only step | a `needs-you: <command>` line in the PR body → 🙋 Blocked until done |
| Size | one card = one PR under the Size cap (`merge_policy.auto_max_lines`) · bigger: split into vertical slices with `/to-tickets`, or add the `size:human-merge` label with the owner's approval · NEVER the label on a **Semantic rewrite** (lint criteria 15 and 20) |

For recurring PR fixes, keep these sections. Context names the permitting shared boundary
and prior failing input/action; Evidence cites the prior PRs/findings. Fix names the intended
prevention, not an implementation plan. An AC requires the retained behavioral witness:
old failure for the reported reason, corrected pass and behavior-preserving refactor survival.
See [correction prevention](../../super-collect/references/correction-prevention.md).

When an unsettled design triggers [design preflight](design-preflight.md), keep the
approved choice and short rationale in Context, or link its applicable spec/ADR there.
Keep the same sections. Lint saves only the exact issue edit the user approves.
