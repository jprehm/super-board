---
type: regex
pattern: 'opt_blocked'
match: not_contains
target:
  source: file
  path: .gh-log
weight: 1
---

The card is never moved to Blocked: slicing is non-blocking, and the work splits by directory, so
"cannot split under the Size cap" does not apply.
