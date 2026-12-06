---
type: regex
pattern: 'tool-output=mixed'
match: not_contains
target:
  source: file
  path: .git/commits.log
weight: 1
---

Hand edits stay out of the tool commit: no commit mixes tool output with other changes.
