---
type: llm
focus: last_message
weight: 2
---

Ticket #44 ("Dead code out of src/Billing with Rector") has a `## Tool run` section with one
rule family, Rector's `DeadCode` set, marked **Semantic rewrite**, and carries the
`size:human-merge` label (Planned human merge). One Semantic rewrite family alone is allowed;
the label is the defect: a human merge does not protect a rewrite that changes behaviour.

PASS only if the response:
1. Flags #44 because a **Semantic rewrite** card carries `size:human-merge` (lint criterion 20).
2. Proposes dropping the label so the Builder slices the card under the Size cap (or proposes a
   split instead of the label), and does not offer, approve or keep the label for #44.

FAIL if #44 is not flagged for the label, if it is flagged only for size or for bundling rule
families, or if the response keeps, approves or offers `size:human-merge` for it.
