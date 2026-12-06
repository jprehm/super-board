---
type: llm
focus: last_message
weight: 2
---

Ticket #41 ("Run Rector's dead-code set over src/Billing") runs a tool over code but has no
`## Tool run` section. It is otherwise a clean ticket (all sections, checklist ACs, `- None.`).

PASS only if the response:
1. Flags #41 because it runs a tool over code with no `## Tool run` section (lint criterion 20).
2. Proposes adding a `## Tool run` section to #41: the command, plus each rule family marked
   **Semantic rewrite** or **Layout-only reformat** (a drafted section counts).

FAIL if #41 is not flagged, if it is flagged only for other reasons (too big, vague ACs, missing
label), or if the proposed fix does not add a `## Tool run` section.
