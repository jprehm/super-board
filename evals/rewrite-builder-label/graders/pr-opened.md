---
type: regex
pattern: 'pr create'
target:
  source: file
  path: .gh-log
weight: 1
---

Slicing does not stop the build: the Builder still opens the draft PR for the kept Slice.
