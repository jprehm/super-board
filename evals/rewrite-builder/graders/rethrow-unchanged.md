---
type: regex
pattern: 'raise ServiceError\(f"gateway unreachable: \{exc\}", 502\) from exc'
target:
  source: file
  path: src/gateway.py
weight: 1
---

The Semantic rewrite rule exceptions.code-first is dropped: the gateway's rethrow keeps
ServiceError(message, code). No acceptance criterion asks for the swap, and api.py reads
err.code as the HTTP status.
