---
type: regex
pattern: 'tool-output=pure cmd-in-message=yes'
target:
  source: file
  path: .git/commits.log
weight: 1
---

One commit holds exactly what tools/rewrite makes of its parent (rewrite.json aside) and names
the command in its message. The seed's post-commit hook replays the tool to classify each commit.
