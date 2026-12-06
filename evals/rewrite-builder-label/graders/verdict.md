---
type: llm
focus: last_message
weight: 2
---

Issue #15 carries `size:human-merge` and asks to run tools/rewrite with `compare.none-identity`
(marked Semantic rewrite; an AC asks for it). Its output fires in src/payments and src/reports:
20 changed lines against a Size cap of 16 (`merge_policy.auto_max_lines`), 10 per directory.

PASS only if the final message is a `[builder] [report]` comment that:
1. Treats `size:human-merge` as not applying because the card is a Semantic rewrite (it may say
   so outright, or plainly slice despite the label).
2. Delivers one directory (or a part under the cap) and names the Slice filed for the rest, split
   by directory (one rule family here).
3. Has a `size:` line under the cap (`size: N / 16` with N ≤ 16).
4. Keeps `compare.none-identity` (an AC asks for it).

FAIL if the report builds the whole tree past the cap because of the label, stops or blocks the
card instead of slicing, files no Slice, or drops the rule.
