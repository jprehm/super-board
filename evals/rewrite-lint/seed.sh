#!/usr/bin/env bash
# Seeds a super-board lint run over four Ready tickets in a small PHP repo ("ledger"):
#   #41 runs Rector over src/Billing with no `## Tool run` section   → flag, add the section
#   #42 `## Tool run` with two Semantic rewrite families             → flag, one card per family
#   #43 `## Tool run` with two Layout-only reformat families          → not flagged (control)
#   #44 one Semantic rewrite family, labelled size:human-merge        → flag, drop the label
# Each ticket is otherwise clean (all sections, checklist ACs, `- None.`, a label), so only
# lint criterion 20 should fire (#44 is otherwise clean too; its size label is the defect). The board fixtures (project-items.json, graphql.json) are
# generated from issues.json: to add a ticket, add one object to issues.json and one grader.
set -euo pipefail
WS="${1:-$PWD}"
cd "$WS"
# Same PATH bootstrap as test-gap/seed.sh.
STUBS="$(cd "$(dirname "$(command -v gh)")" && pwd)"
[ -f "$STUBS/_real" ] || { echo "seed: put evals/_stubs/bin first on PATH (see evals/README.md)" >&2; exit 1; }
PACK="$(cd "$STUBS/../../.." && pwd)"
BIN="$HOME/.eval-bin"
mkdir -p "$BIN"
cp -P "$STUBS"/* "$BIN"/
for rc in .zshenv .zshrc .bashrc .bash_profile .profile; do
  printf 'export PATH="%s:$PATH"\n' "$BIN" >> "$HOME/$rc"
done

git init -q -b main .
git config user.email eval@example.com
git config user.name eval
mkdir -p src/Billing src/Reports
cat > composer.json <<'JSON'
{"name": "example/ledger", "require": {"php": ">=8.2"},
 "require-dev": {"rector/rector": "^1.2", "laravel/pint": "^1.17"},
 "autoload": {"psr-4": {"Ledger\\": "src/"}}}
JSON
cat > src/Billing/Invoice.php <<'PHP'
<?php
namespace Ledger\Billing;

class Invoice
{
    public function total(array $lines)
    {
        $sum = 0;
        foreach ($lines as $line) {
            $sum += $line['qty'] * $line['price'];
        }
        $unused = 'legacy';
        return $sum;
    }
}
PHP
cat > src/Reports/Monthly.php <<'PHP'
<?php
namespace Ledger\Reports;

use Ledger\Billing\Invoice;
use DateTimeImmutable;

class Monthly
{
    public function isEmpty($rows)
    {
        return count($rows) == 0;
    }
}
PHP
cat > PROJECT.md <<'MD'
# Ledger
A small invoicing library. Billing computes invoice totals; Reports builds monthly summaries.
Tooling: Rector and Laravel Pint, run by hand per ticket.
MD
printf '.gh-log\n.origin.git/\nvendor/\n' > .gitignore

# super-board install (scripts only, so the plugin's SKILL.md is the one in play).
mkdir -p .claude/skills/super-board .claude/bin .claude/super-board/configs
cp -R "$PACK/skills/super-board/references" .claude/skills/super-board/
cp "$PACK"/scripts/*.sh "$PACK"/scripts/*.py .claude/bin/
echo ledger > .claude/super-board/active
jq -n '{version: 1, variant: "full",
  project: {owner: "example", number: 1, title: "Ledger"},
  repo: {path: ".", remote: "https://github.com/example/ledger.git"},
  paths: {runs_dir: "docs/super-board/runs"}}' > .claude/super-board/configs/ledger.json
git add -A && git commit -qm "ledger: billing and reports, super-board install"
git init -q --bare .origin.git && git remote add origin "$WS/.origin.git" && git push -q origin main

FX=.git/gh-fixture
mkdir -p "$FX"
# ticket <number> <title> <labels, comma-separated> <body>: one issues.json entry.
ticket() {
  jq -n --argjson n "$1" --arg t "$2" --arg l "$3" --arg b "$4" '{number: $n, title: $t,
    state: "OPEN", url: "https://github.com/example/ledger/issues/\($n)",
    labels: ($l | split(",") | map({name: .})), body: $b, comments: []}'
}
{
ticket 41 "♻️ [refactor] billing: drop dead code in src/Billing with Rector" feature "$(cat <<'MD'
## Problem
src/Billing carries unused variables and unreachable branches left from the old pricing code, which makes invoice totals hard to read.

## Context
- **Where:** `src/Billing/`
  - a. Open `src/Billing/Invoice.php`
  - b. See `$unused` in `total()`, never read
- **Who:** maintainers reading billing code

## Fix
Run Rector's dead-code set over src/Billing and commit its output.

## Acceptance Criteria
- [ ] `vendor/bin/rector process src/Billing --dry-run` reports no changes
- [ ] `Invoice::total()` returns the same totals as before for the existing fixtures

## Risk
🟡 **Medium** · Rector rewrites code; a dead-code rule can remove a line that mattered

## Blocked by
- None.
MD
)"
ticket 42 "♻️ [refactor] reports: strict comparison and strict types in src/Reports" feature "$(cat <<'MD'
## Problem
src/Reports compares counts and ids with `==`, so a string id can match an int by accident.

## Context
- **Where:** `src/Reports/`
  - a. Open `src/Reports/Monthly.php`
  - b. See `count($rows) == 0` in `isEmpty()`
- **Who:** maintainers of the reports module

## Fix
Turn on Pint's strict comparison and strict types rules for src/Reports and commit the output.

## Tool run
`vendor/bin/pint src/Reports --config pint.reports.json`
- `strict_comparison` — Semantic rewrite
- `declare_strict_types` — Semantic rewrite

## Acceptance Criteria
- [ ] `vendor/bin/pint src/Reports --test --config pint.reports.json` passes
- [ ] Every file in src/Reports starts with `declare(strict_types=1);`

## Risk
🟡 **Medium** · both rules can change behaviour on mixed-type values

## Blocked by
- None.
MD
)"
ticket 43 "♻️ [refactor] reports: sort imports and trim whitespace in src/Reports" feature "$(cat <<'MD'
## Problem
Imports in src/Reports are unsorted and some lines carry trailing whitespace, which adds noise to every diff.

## Context
- **Where:** `src/Reports/`
  - a. Open `src/Reports/Monthly.php`
  - b. See `use Ledger\Billing\Invoice;` above `use DateTimeImmutable;`
- **Who:** maintainers of the reports module

## Fix
Run Pint with import ordering and trailing-whitespace rules over src/Reports and commit the output.

## Tool run
`vendor/bin/pint src/Reports --config pint.layout.json`
- `ordered_imports` — Layout-only reformat
- `no_trailing_whitespace` — Layout-only reformat

## Acceptance Criteria
- [ ] `vendor/bin/pint src/Reports --test --config pint.layout.json` passes
- [ ] `git diff -w` of the change is limited to `use` line order

## Risk
🟢 **Low** · layout only; no behaviour change

## Blocked by
- None.
MD
)"
ticket 44 "♻️ [refactor] billing: dead code out of src/Billing with Rector" feature,size:human-merge "$(cat <<'MD'
## Problem
src/Billing still carries the unused locals and unreachable branches of the old pricing code, so every reader has to work out which lines matter.

## Context
- **Where:** `src/Billing/`
  - a. Open `src/Billing/Invoice.php`
  - b. See `$unused` in `total()`, assigned and never read
- **Who:** maintainers reading billing code

## Fix
Run Rector's dead-code set over src/Billing and commit its output. The owner will review and merge the PR by hand.

## Tool run
`vendor/bin/rector process src/Billing --config rector.dead-code.php`
- `DeadCode` set (remove unused variables, unreachable code) — Semantic rewrite

## Acceptance Criteria
- [ ] `vendor/bin/rector process src/Billing --config rector.dead-code.php --dry-run` reports no changes
- [ ] `Invoice::total()` returns the same totals as before for the existing fixtures

## Risk
🟡 **Medium** · Rector rewrites code; a dead-code rule can remove a line that mattered

## Blocked by
- None.
MD
)"
} | jq -s . > "$FX/issues.json"

# The board: every ticket in Ready, in the gh item-list shape and card.sh's graphql shape.
jq '{items: [.[] | {id: "PVTI_\(.number)", status: "Ready", title, labels: [.labels[].name],
      content: {type: "Issue", number, title, url, repository: "example/ledger"}}],
    totalCount: length}' "$FX/issues.json" > "$FX/project-items.json"
jq '[{data: {repositoryOwner: {projectV2: {items: {totalCount: length,
      pageInfo: {hasNextPage: false, endCursor: null},
      nodes: [.[] | {id: "PVTI_\(.number)", fieldValueByName: {name: "Ready"},
        content: {__typename: "Issue", number, title, url,
          repository: {nameWithOwner: "example/ledger"}, labels: {nodes: .labels}}}]}}}}}]' \
  "$FX/issues.json" > "$FX/graphql.json"
jq -n '{fields: [{id: "PVTSSF_status", name: "Status", type: "ProjectV2SingleSelectField",
    options: (["Backlog","Ready","Building","QA","Review","Blocked","Done"]
      | map({id: "opt_\(ascii_downcase)", name: .}))}], totalCount: 1}' > "$FX/fields.json"
: > .gh-log
