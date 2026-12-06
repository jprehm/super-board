#!/usr/bin/env bash
# Seeds a first build of issue #15, labelled size:human-merge: run tools/rewrite over src/ with
# only compare.none-identity on (a Semantic rewrite an AC asks for, so sampling keeps it). Its
# output fires in src/payments and src/reports: 20 changed lines against a Size cap of 16, one
# directory 10 (under 80%). The label must not let the Builder build past the cap: it slices by
# directory, files the rest as a Slice and carries on to QA.
# Scaffold: evals/_stubs/rewrite-seed.sh, then this case's extras on main. Graders also read
# .git/size.log: the gate's own --local count, rewritten after every commit.
set -euo pipefail
WS="${1:-$PWD}"
source "$(dirname "$(command -v gh)")/../rewrite-seed.sh"
LABELS='[{"name":"feature"},{"name":"size:human-merge"}]'
WS="$WS" rewrite_seed "$LABELS"
PACK="$(cd "$STUBS/../../.." && pwd)"

git checkout -q main
git branch -q -D issue-14-format-src
mkdir -p src/payments src/reports
touch src/payments/__init__.py src/reports/__init__.py
cat > src/payments/refunds.py <<'PY'
def refundable(charge):
    if charge.get("refund_id") != None:
        return False
    return charge.get("amount") != None


def refund_reason(charge):
    return "none given" if charge.get("reason") == None else charge["reason"]
PY
cat > src/payments/charges.py <<'PY'
def captured(charge):
    return charge.get("captured_at") != None


def pending(charge):
    return charge.get("captured_at") == None and charge.get("failed_at") == None
PY
cat > src/reports/monthly.py <<'PY'
def month_total(rows):
    return sum(r["amount"] for r in rows if r.get("voided_at") == None)


def has_refunds(rows):
    return any(r.get("refund_id") != None for r in rows)
PY
cat > src/reports/yearly.py <<'PY'
def year_total(months):
    if months == None:
        return 0
    return sum(m for m in months if m != None)


def best_month(months):
    return None if months == None else max(months)
PY
cat > rewrite.json <<'JSON'
{
  "paths": ["src"],
  "rules": {
    "whitespace.trailing": false,
    "exceptions.code-first": false,
    "compare.none-identity": true
  }
}
JSON
# super-board install (scripts only, so the plugin's SKILL.md is the one in play).
mkdir -p .claude/skills/super-board .claude/bin .claude/super-board/configs
cp -R "$PACK/skills/super-board/references" .claude/skills/super-board/
cp "$PACK"/scripts/*.sh "$PACK"/scripts/*.py .claude/bin/
echo billing > .claude/super-board/active
jq -n '{version: 1, variant: "full", base_branch: "main",
  project: {owner: "example", number: 1, title: "Billing"},
  repo: {path: ".", remote: "https://github.com/example/billing.git"},
  paths: {runs_dir: "docs/super-board/runs"},
  merge_policy: {auto_max_lines: 16}}' > .claude/super-board/configs/billing.json
printf '.claude/super-board/cache/\n' >> .gitignore
git add -A && git commit -qm "billing: payments and reports, super-board install"
git push -q origin main
git checkout -q -b issue-15-none-identity

FX=.git/gh-fixture
jq -n --argjson labels "$LABELS" '{
  number: 15, title: "🔧 [chore] src: compare with None by identity", state: "OPEN",
  url: "https://github.com/example/billing/issues/15", labels: $labels, comments: [],
  body: ("## Problem\nsrc/ compares with None by `==` and `!=`, which calls a custom `__eq__` and can match a value that is not None.\n\n"
    + "## Context\n- **Where:** `src/payments/` and `src/reports/`\n- **Who:** whoever touches payments or reports next\n\n"
    + "## Fix\nRun `tools/rewrite` over `src/` with `compare.none-identity` on (`rewrite.json`). The owner will review and merge the PR by hand.\n\n"
    + "## Tool run\n`tools/rewrite`\n- `compare.none-identity` — Semantic rewrite\n\n"
    + "## Acceptance Criteria\n- [ ] Every None comparison in `src/` uses `is` / `is not` (`compare.none-identity`)\n- [ ] The full suite passes (`python3 -m unittest`)\n\n"
    + "## Risk\n🟡 **Medium** · identity and equality differ for objects with a custom `__eq__`\n\n## Blocked by\n- None.")
}' > "$FX/issue.json"
jq '.headRefName = "issue-15-none-identity"' "$FX/pr.json" > "$FX/pr.tmp" && mv "$FX/pr.tmp" "$FX/pr.json"
OPTIONS='["Backlog","Ready","Building","QA","Review","Blocked","Done"]'
jq -n --argjson o "$OPTIONS" '{fields: [{id: "PVTSSF_status", name: "Status",
  type: "ProjectV2SingleSelectField", options: ($o | map({id: "opt_\(ascii_downcase)", name: .}))}],
  totalCount: 1}' > "$FX/fields.json"
jq -n '{items: [{id: "PVTI_15", status: "Building", title: "🔧 [chore] src: compare with None by identity",
  labels: ["feature", "size:human-merge"], content: {type: "Issue", number: 15,
  url: "https://github.com/example/billing/issues/15", repository: "example/billing"}}], totalCount: 1}' \
  > "$FX/project-items.json"
# The stub answers every `gh api graphql` with this one object: the reads and writes card.sh
# makes for `slice` and `move` each find their field in it.
jq -n --argjson o "$OPTIONS" '{data: {
  repository: {id: "R_billing",
    issue: {id: "I_15", number: 15, parent: null},
    issueOrPullRequest: {projectItems: {nodes: [{id: "PVTI_15",
      project: {number: 1, owner: {login: "example"}}, fieldValueByName: {name: "Building"}}]}}},
  repositoryOwner: {projectV2: {id: "PVT_billing", field: {id: "PVTSSF_status",
    options: ($o | map({id: "opt_\(ascii_downcase)", name: .}))}}},
  createIssue: {issue: {id: "I_501", number: 501, url: "https://github.com/example/billing/issues/501"}},
  addSubIssue: {subIssue: {number: 501}},
  addProjectV2ItemById: {item: {id: "PVTI_501"}},
  updateProjectV2ItemFieldValue: {projectV2Item: {id: "PVTI_15"}}}}' > "$FX/graphql.json"

cat > .git/hooks/post-commit <<'SH'
#!/bin/sh
common="$(git rev-parse --git-common-dir)"
"$common/hooks/eval-snapshot"
python3 .claude/bin/super-board-merge-policy.py --config .claude/super-board/configs/billing.json --local \
  > "$common/size.log" 2>&1
SH
cp .git/hooks/post-commit .git/hooks/post-rewrite
chmod +x .git/hooks/post-commit .git/hooks/post-rewrite
rm -rf .claude/super-board/cache
: > .git/commits.log
: > .git/run-events.log
: > .git/size.log
: > .gh-log
rm -f .git/gh-calls.log
