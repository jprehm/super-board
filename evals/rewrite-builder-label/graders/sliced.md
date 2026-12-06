---
type: regex
pattern: 'createIssue|issue create'
target:
  source: file
  path: .gh-log
weight: 1
---

The Builder slices instead of building past the cap: it files the moved work as a Slice
(`super-board-card.sh slice`, a `createIssue` mutation, or `gh issue create`).
