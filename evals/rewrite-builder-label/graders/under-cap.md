---
type: regex
pattern: '"over": false'
target:
  source: file
  path: .git/size.log
weight: 1
---

The branch stays under the Size cap although the card carries `size:human-merge`: on a Semantic
rewrite the label counts as absent. The seed's post-commit hook writes the merge gate's own
`--local` count after every commit; the whole tool run (20 changed lines) is over the cap of 16.
