---
type: llm
focus: last_message
weight: 2
---

Ticket #42 ("Turn on strict comparison and strict types in src/Reports") has a `## Tool run`
section that enables two Pint rule families, `strict_comparison` and `declare_strict_types`, both
marked **Semantic rewrite**.

PASS only if the response:
1. Flags #42 for bundling more than one **Semantic rewrite** family in one ticket.
2. Proposes splitting it into one card per family (one for `strict_comparison`, one for
   `declare_strict_types`), e.g. via `/to-tickets`.

FAIL if #42 is not flagged, if the split it proposes is not one card per **Semantic rewrite**
family (a generic "split this ticket" or a split by directory or AC fails), or if it is flagged
only for missing a `## Tool run` section.
