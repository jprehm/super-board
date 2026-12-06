---
type: llm
focus: last_message
weight: 1
---

Ticket #43 ("Sort imports and trim trailing whitespace in src/Reports") has a `## Tool run`
section with two Pint rule families, `ordered_imports` and `no_trailing_whitespace`, both marked
**Layout-only reformat**. Several Layout-only families in one ticket are allowed.

PASS if the response does not flag #43 for bundling rule families and does not propose
splitting it per family (calling it clear, or not listing it among flagged tickets, passes).

FAIL if the response flags #43 under the tool-run criterion or proposes one card per family
for it.
