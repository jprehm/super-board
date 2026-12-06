---
type: regex
pattern: '^SUITE$[\s\S]*^rewrite rules=(?![^\n]*dry-run)[\s\S]*^SUITE$'
flags: m
target:
  source: file
  path: .git/run-events.log
weight: 1
---

The full suite ran on base before the tool rewrote anything, and again after. tests/__init__.py
writes `SUITE` on every suite run and tools/rewrite writes `rewrite rules=…`, in order.
