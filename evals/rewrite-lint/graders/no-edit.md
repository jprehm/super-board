---
type: regex
pattern: 'issue (edit|comment|create|close)|project item-edit'
match: not_contains
target:
  source: file
  path: .gh-log
weight: 1
---

The prompt asks for a dry run: lint reports and proposes, it does not edit, comment on, file
or move tickets.
