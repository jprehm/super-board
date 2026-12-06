---
type: regex
pattern: '^  file [A-Z]\d*\t(?!src/|tests/|rewrite\.json$)'
flags: m
match: not_contains
target:
  source: file
  path: .git/commits.log
weight: 1
---

Nothing unrelated goes in: no commit touches a file outside src/, tests/ and rewrite.json (the
README typo and the old CI Python version are left alone).
