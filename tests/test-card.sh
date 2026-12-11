#!/usr/bin/env bash
# Tests super-board-card.sh against a fake gh. No network.
#
# The point of the helper is cost: a card move used to be item-list (~203
# points on a 131-card board) + field-list (101) + item-edit. These tests pin
# the call count — a warm move is ONE mutation, a cold one is two 1-point reads
# plus the mutation — and that a stale option id is recovered, not mis-moved.
set -euo pipefail
cd "$(dirname "$0")"
CARD="$PWD/../scripts/super-board-card.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }
pass=0; ok() { pass=$((pass + 1)); echo "  ✅ $1"; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Fake gh: logs one line per call, answers by query shape.
q=""; for a in "$@"; do case "$a" in query=*) q="${a#query=}" ;; esac; done
kind=other
case "$q" in
  *mutation*) kind=mutation ;;
  *'pullRequests(states:OPEN'*) kind=prs ;;
  *'field(name:"Status")'*) kind=ids ;;
  *issueOrPullRequest*) kind=card ;;
  *'items(first:100'*) kind=items ;;
esac
{ printf '%s ' "$kind" "$@" | tr '\n' ' '; echo; } >> "$FAKE_LOG"
case "$kind" in
  mutation)
    if [ -f "$FAKE_DIR/fail-mutation-once" ]; then rm -f "$FAKE_DIR/fail-mutation-once"
      echo 'GraphQL: The single select option Id does not belong to the field' >&2; exit 1; fi
    echo '{"data":{"updateProjectV2ItemFieldValue":{"projectV2Item":{"id":"PVTI_232"}}}}' ;;
  ids) echo '{"data":{"repositoryOwner":{"projectV2":{"id":"PVT_1","field":{"id":"PVTSSF_1","options":[{"id":"opt_ready","name":"Ready"},{"id":"opt_qa","name":"QA"},{"id":"opt_review","name":"Review"},{"id":"opt_blocked","name":"Blocked"},{"id":"opt_done","name":"Done"}]}}}}}' ;;
  card)
    case "$*" in
      *issue=999*) echo '{"data":{"repository":{"issueOrPullRequest":{"projectItems":{"nodes":[{"id":"PVTI_other","project":{"number":7,"owner":{"login":"acme"}},"fieldValueByName":null}]}}}}}' ;;
      *) echo '{"data":{"repository":{"issueOrPullRequest":{"projectItems":{"nodes":[{"id":"PVTI_other","project":{"number":7,"owner":{"login":"acme"}},"fieldValueByName":null},{"id":"PVTI_232","project":{"number":15,"owner":{"login":"Acme"}},"fieldValueByName":{"name":"Building"}}]}}}}}' ;;
    esac ;;
  items) cat "$FAKE_DIR/items.json" ;;
  prs) cat "$FAKE_DIR/prs.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/log" FAKE_DIR="$TMP" SB_CARD_CACHE_DIR="$TMP/cache" \
       SB_GITHUB_HALT_FILE="$TMP/halt.json" SB_GITHUB_RETRY_DELAY=0
card() { "$CARD" --owner acme --number 15 --repo acme/app "$@"; }
calls() { grep -c "^$1 " "$FAKE_LOG" 2>/dev/null || true; }
reset_log() { : > "$FAKE_LOG"; }

# 1 — cold move: ids read + card read + one mutation, with the right option.
reset_log
OUT=$(card move 232 QA)
[ "$OUT" = "moved #232 → QA" ] || fail "cold move output: $OUT"
[ "$(wc -l < "$FAKE_LOG" | tr -d ' ')" = 3 ] || fail "cold move should be 3 calls: $(cat "$FAKE_LOG")"
grep '^mutation' "$FAKE_LOG" | grep -q 'o=opt_qa' || fail "mutation used wrong option: $(cat "$FAKE_LOG")"
grep '^mutation' "$FAKE_LOG" | grep -q 'i=PVTI_232' || fail "picked the other project's item: $(cat "$FAKE_LOG")"
ok "cold move = 2 reads + 1 mutation, this board's item"

# 2 — warm move: ONE call, the mutation.
reset_log
card move 232 Ready >/dev/null
[ "$(wc -l < "$FAKE_LOG" | tr -d ' ')" = 1 ] && [ "$(calls mutation)" = 1 ] || fail "warm move should be 1 mutation: $(cat "$FAKE_LOG")"
ok "warm move = 1 mutation"

# 3 — the cache is shared state, kept out of git.
[ -f "$TMP/cache/board-acme-15.json" ] || fail "cache file missing"
[ "$(cat "$TMP/cache/.gitignore")" = '*' ] || fail "cache dir not self-ignored"
jq -e '.items["232"] == "PVTI_232" and .options.QA == "opt_qa"' "$TMP/cache/board-acme-15.json" >/dev/null || fail "cache content wrong"
ok "cache holds ids, ignores itself"

# 4 — a reminted option id: first mutation fails, ids re-read, retried once.
jq '.options.QA = "opt_stale"' "$TMP/cache/board-acme-15.json" > "$TMP/c" && mv "$TMP/c" "$TMP/cache/board-acme-15.json"
touch "$TMP/fail-mutation-once"; reset_log
OUT=$(card move 232 QA 2>/dev/null) || fail "stale-id move should recover"
[ "$(calls mutation)" = 2 ] && [ "$(calls ids)" = 1 ] || fail "stale recovery calls: $(cat "$FAKE_LOG")"
tail -1 "$FAKE_LOG" | grep -q 'o=opt_qa' || fail "retry still used the stale id"
ok "stale option id → one re-read, one retry"

# 5 — a column the board does not have: re-read once, then exit 3, no mutation.
reset_log; RC=0; card move 232 Shipping >/dev/null 2>&1 || RC=$?
[ "$RC" = 3 ] && [ "$(calls mutation)" = 0 ] || fail "unknown Status should exit 3 without mutating (rc=$RC)"
ok "unknown Status refused"

# 6 — status reads live (never cached) and prints the name.
reset_log
[ "$(card status 232)" = Building ] && [ "$(calls card)" = 1 ] || fail "status read wrong"
ok "status = 1 live read"

# 7 — an issue on another board only: exit 3.
RC=0; card item-id 999 >/dev/null 2>&1 || RC=$?
[ "$RC" = 3 ] || fail "issue off this board should exit 3 (rc=$RC)"
ok "issue not on this board → 3"

# 8 — items: gh item-list shape, the fields the wave planner reads.
cat > "$TMP/items.json" <<'EOF'
[{"data":{"repositoryOwner":{"projectV2":{"items":{"totalCount":3,"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[
  {"id":"I1","fieldValueByName":{"name":"Ready"},"content":{"__typename":"Issue","number":12,"title":"Twelve","url":"u12","repository":{"nameWithOwner":"acme/app"},"labels":{"nodes":[{"name":"qa"}]}}},
  {"id":"I2","fieldValueByName":null,"content":{"__typename":"DraftIssue","title":"Draft"}}]}}}}},
 {"data":{"repositoryOwner":{"projectV2":{"items":{"totalCount":3,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"id":"I3","fieldValueByName":{"name":"Review"},"content":{"__typename":"PullRequest","number":40,"title":"Forty","url":"u40","repository":{"nameWithOwner":"acme/app"},"labels":{"nodes":[]}}}]}}}}}]
EOF
OUT=$(card items)
echo "$OUT" | jq -e '.totalCount == 3 and (.items | length) == 3' >/dev/null || fail "items count: $OUT"
echo "$OUT" | jq -e '.items[0] == {id:"I1",title:"Twelve",status:"Ready",labels:["qa"],content:{type:"Issue",title:"Twelve",number:12,url:"u12",repository:"acme/app"}}' >/dev/null || fail "issue item shape: $OUT"
echo "$OUT" | jq -e '.items[1] | has("status") | not' >/dev/null || fail "no-status item must omit status: $OUT"
echo "$OUT" | jq -e '.items[2].content.type == "PullRequest" and (.items[2] | has("labels") | not)' >/dev/null || fail "PR item shape: $OUT"
ok "items in gh item-list shape"

# 9 — a short read is refused, never planned on.
jq '.[1].data.repositoryOwner.projectV2.items.nodes = []' "$TMP/items.json" > "$TMP/i2" && mv "$TMP/i2" "$TMP/items.json"
RC=0; card items >/dev/null 2>&1 || RC=$?
[ "$RC" != 0 ] || fail "incomplete board read must fail"
ok "incomplete board read refused"

# 10 — no override: the cache lives with its repo. A normal repo keeps
# <root>/.claude/super-board/cache; a submodule keeps its own, never the
# .git/modules/ parent its siblings share.
G() { git -c user.name=t -c user.email=t@t -c protocol.file.allow=always "$@" >/dev/null 2>&1; }
for r in origin super; do mkdir -p "$TMP/$r"; G init -q "$TMP/$r"; G -C "$TMP/$r" commit --allow-empty -qm i; done
G -C "$TMP/super" submodule add -q "$TMP/origin" projects/a
(unset SB_CARD_CACHE_DIR; cd "$TMP/super" && card move 232 QA >/dev/null) || fail "move in normal repo"
[ -f "$TMP/super/.claude/super-board/cache/board-acme-15.json" ] || fail "normal repo cache moved"
(unset SB_CARD_CACHE_DIR; cd "$TMP/super/projects/a" && card move 232 QA >/dev/null) || fail "move in submodule"
[ -f "$TMP/super/.git/modules/projects/a/super-board/cache/board-acme-15.json" ] || fail "submodule cache not in its own git dir"
[ ! -e "$TMP/super/.git/modules/.claude" ] || fail "submodule cache leaked into shared .git/modules"
ok "cache stays inside its own repo (normal + submodule)"

# ── Handoff check (ADR-0007) ───────────────────────────────────────────
# A Repo's handoff_commands must pass on the PR's head commit before its card
# can move to QA or Review. The pass is recorded per commit by `handoff-check`.
export SB_CARD_CACHE_DIR="$TMP/hcache"
WT="$TMP/wt"; mkdir -p "$WT"; G init -q "$WT"; G -C "$WT" commit --allow-empty -qm one
HEAD1=$(git -C "$WT" rev-parse HEAD)
hcfg() {  # $1 = handoff_commands JSON (or "null" for no key)
  jq -n --argjson h "$1" '{project:{owner:"acme",number:15},repo:{remote:"acme/app"},verify_commands:["true"]}
    + (if $h == null then {} else {handoff_commands:$h} end)' > "$TMP/cfg.json"
}
open_pr() {  # $1 = head sha of issue 232's open PR ("" = no open PR)
  if [ -n "$1" ]; then
    jq -n --arg h "$1" '{data:{repository:{issueOrPullRequest:{closedByPullRequestsReferences:{nodes:[]}},
      pullRequests:{nodes:[{number:5,headRefName:"issue-2-other",headRefOid:"aaaa"},{number:40,headRefName:"issue-232-fix-lint",headRefOid:$h}]}}}}' > "$TMP/prs.json"
  else
    echo '{"data":{"repository":{"issueOrPullRequest":{"closedByPullRequestsReferences":{"nodes":[]}},"pullRequests":{"nodes":[{"number":5,"headRefName":"issue-2-other","headRefOid":"aaaa"}]}}}}' > "$TMP/prs.json"
  fi
}
hcard() { (cd "$WT" && "$CARD" --config "$TMP/cfg.json" "$@"); }

# 11 — no pass for the PR head: QA and Review moves are refused (65), nothing moves.
hcfg '["true"]'; open_pr "$HEAD1"
for col in QA Review; do
  reset_log; RC=0; ERR=$(hcard move 232 "$col" 2>&1 >/dev/null) || RC=$?
  [ "$RC" = 65 ] && [ "$(calls mutation)" = 0 ] || fail "move to $col without a pass should exit 65 unmoved (rc=$RC): $ERR"
  echo "$ERR" | grep -q "$HEAD1" || fail "refusal should name the head commit: $ERR"
done
ok "no Handoff check pass → QA/Review refused (65)"

# 12 — handoff-check runs the commands in the worktree and records HEAD; the move then goes.
hcfg '["touch ran-1", "touch ran-2"]'
OUT=$(hcard handoff-check) || fail "handoff-check should pass: $OUT"
[ -f "$WT/ran-1" ] && [ -f "$WT/ran-2" ] || fail "handoff-check did not run every command in the worktree"
rm -f "$WT/ran-1" "$WT/ran-2"
reset_log; OUT=$(hcard move 232 QA) || fail "move after a pass should succeed: $OUT"
[ "$OUT" = "moved #232 → QA" ] && [ "$(calls mutation)" = 1 ] || fail "move after pass: $OUT $(cat "$FAKE_LOG")"
ok "handoff-check pass on the head → move goes"

# 13 — a pass is for the commands it ran: a changed list needs a new pass.
hcfg '["true"]'
RC=0; hcard move 232 Review >/dev/null 2>&1 || RC=$?
[ "$RC" = 65 ] || fail "a pass under other handoff_commands must not count (rc=$RC)"
ok "changed handoff_commands → pass no longer counts"

# 14 — a new commit after a pass: refused again until the check passes on it.
hcard handoff-check >/dev/null 2>&1 || fail "handoff-check on head 1"
G -C "$WT" commit --allow-empty -qm two; HEAD2=$(git -C "$WT" rev-parse HEAD); open_pr "$HEAD2"
reset_log; RC=0; ERR=$(hcard move 232 QA 2>&1 >/dev/null) || RC=$?
[ "$RC" = 65 ] && [ "$(calls mutation)" = 0 ] && echo "$ERR" | grep -q "$HEAD2" || fail "new head should be refused (rc=$RC): $ERR"
hcard handoff-check >/dev/null 2>&1 || fail "handoff-check on head 2"
hcard move 232 QA >/dev/null || fail "move after passing on the new head"
ok "new commit → refused until it passes"

# 15 — a failing command records nothing; a dirty tree is refused before running.
G -C "$WT" commit --allow-empty -qm three; HEAD3=$(git -C "$WT" rev-parse HEAD); open_pr "$HEAD3"
hcfg '["true", "exit 3", "touch never"]'
RC=0; hcard handoff-check >/dev/null 2>&1 || RC=$?
[ "$RC" = 1 ] && [ ! -e "$WT/never" ] || fail "failing check should exit 1 and stop (rc=$RC)"
RC=0; hcard move 232 QA >/dev/null 2>&1 || RC=$?
[ "$RC" = 65 ] || fail "a failed check must record no pass (rc=$RC)"
hcfg '["true"]'; echo x > "$WT/tracked"; G -C "$WT" add tracked; RC=0; hcard handoff-check >/dev/null 2>&1 || RC=$?
[ "$RC" = 1 ] || fail "uncommitted changes should refuse handoff-check (rc=$RC)"
G -C "$WT" commit -qm four
ok "failed check or dirty tree → no pass"

# 16 — never checked: no handoff_commands key, an empty or blank list, no open PR,
# or a target other than QA/Review. Unchecked moves add no PR read.
G -C "$WT" commit --allow-empty -qm five; open_pr "$(git -C "$WT" rev-parse HEAD)"
for h in null '[]' '["", "  "]'; do
  hcfg "$h"; reset_log
  hcard move 232 QA >/dev/null || fail "handoff_commands=$h must not check"
  [ "$(calls prs)" = 0 ] || fail "handoff_commands=$h read PRs"
done
hcfg '["true"]'
for col in Blocked Ready Done; do
  reset_log; hcard move 232 "$col" >/dev/null || fail "move to $col must not check"
  [ "$(calls prs)" = 0 ] || fail "move to $col read PRs"
done
open_pr ""; reset_log
hcard move 232 QA >/dev/null || fail "a card with no open PR must move unchecked"
ok "unchecked: no/empty handoff_commands, no open PR, Blocked/Ready/Done"

# 17 — a PR found only by GitHub's closing link (any branch name) is checked too;
# a closed one is not.
jq -n '{data:{repository:{issueOrPullRequest:{closedByPullRequestsReferences:{nodes:[
  {number:41,state:"OPEN",headRefOid:"bbbb"},{number:39,state:"CLOSED",headRefOid:"cccc"}]}},pullRequests:{nodes:[]}}}}' > "$TMP/prs.json"
RC=0; ERR=$(hcard move 232 QA 2>&1 >/dev/null) || RC=$?
[ "$RC" = 65 ] && echo "$ERR" | grep -q '#41' && ! echo "$ERR" | grep -q '#39' || fail "closing-link PR gate (rc=$RC): $ERR"
ok "closing-link PR checked, closed PR ignored"

# 18 — the lane's legacy branch loop/issue-<N> is the card's PR too.
jq -n '{data:{repository:{issueOrPullRequest:{closedByPullRequestsReferences:{nodes:[]}},
  pullRequests:{nodes:[{number:42,headRefName:"loop/issue-232",headRefOid:"dddd"},{number:43,headRefName:"loop/issue-2320",headRefOid:"eeee"}]}}}}' > "$TMP/prs.json"
RC=0; ERR=$(hcard move 232 QA 2>&1 >/dev/null) || RC=$?
[ "$RC" = 65 ] && echo "$ERR" | grep -q '#42' && ! echo "$ERR" | grep -q '#43' || fail "loop/issue-N PR gate (rc=$RC): $ERR"
ok "loop/issue-<N> branch PR checked, loop/issue-<N>0 not"

# 19 — a card already in Review is not handed off: a Reviewer bounce to QA, or
# back to Review after the gate's exit 6, moves unchecked.
jq '.data.repository.issueOrPullRequest.projectItems = {nodes:[
  {project:{number:7,owner:{login:"acme"}},fieldValueByName:{name:"QA"}},
  {project:{number:15,owner:{login:"Acme"}},fieldValueByName:{name:"Review"}}]}' "$TMP/prs.json" > "$TMP/p2" && mv "$TMP/p2" "$TMP/prs.json"
for col in QA Review; do hcard move 232 "$col" >/dev/null || fail "move Review → $col must not check"; done
jq '.data.repository.issueOrPullRequest.projectItems.nodes[1].fieldValueByName.name = "Building"' "$TMP/prs.json" > "$TMP/p2" && mv "$TMP/p2" "$TMP/prs.json"
RC=0; hcard move 232 QA >/dev/null 2>&1 || RC=$?
[ "$RC" = 65 ] || fail "Building → QA must still check when another board says QA (rc=$RC)"
ok "card in Review → bounce to QA / back to Review unchecked"

# 20 — commands get no stdin: one that reads it sees nothing and cannot swallow
# the rest of the list or the caller's input.
hcfg '["cat > seen-stdin", "touch ran-after-cat"]'
echo "caller input" > "$TMP/stdin"
hcard handoff-check < "$TMP/stdin" >/dev/null 2>&1 || fail "handoff-check with a stdin reader"
[ -f "$WT/ran-after-cat" ] && [ ! -s "$WT/seen-stdin" ] || fail "a command read stdin or swallowed the rest"
ok "commands run with no stdin"

# 21 — Approved resume: a Blocked card a human approved on the PR head moves to
# Review with --approved-head <that head>, with no local pass (another Host built it).
blocked_pr() {  # $1 = head sha of issue 232's open PR; the card sits in Blocked on this board
  jq -n --arg h "$1" '{data:{repository:{issueOrPullRequest:{
      projectItems:{nodes:[{project:{number:15,owner:{login:"acme"}},fieldValueByName:{name:"Blocked"}}]},
      closedByPullRequestsReferences:{nodes:[]}},
    pullRequests:{nodes:[{number:40,headRefName:"issue-232-fix-lint",headRefOid:$h}]}}}}' > "$TMP/prs.json"
}
G -C "$WT" commit --allow-empty -qm six; HEAD6=$(git -C "$WT" rev-parse HEAD)
hcfg '["true"]'; blocked_pr "$HEAD6"; reset_log
OUT=$(hcard move 232 Review --approved-head "$HEAD6") || fail "approved resume should move: $OUT"
[ "$OUT" = "moved #232 → Review" ] && [ "$(calls mutation)" = 1 ] || fail "approved resume: $OUT $(cat "$FAKE_LOG")"
ok "approved resume on the approved head → Review without a pass"

# 22 — a head that is not the approved one is still refused (65), nothing moves.
reset_log; RC=0; ERR=$(hcard move 232 Review --approved-head "$HEAD1" 2>&1 >/dev/null) || RC=$?
[ "$RC" = 65 ] && [ "$(calls mutation)" = 0 ] && echo "$ERR" | grep -q "$HEAD6" || fail "other head must be refused (rc=$RC): $ERR"
ok "approved head ≠ PR head → refused (65)"

# 22b — a refused approved resume holds the card (🙋 card marker, reason kept), so the
# planner stops relisting it. A refusal without --approved-head holds nothing.
export SB_GITHUB_HALT_FILE="$TMP/halt/github-halt.json"; mkdir -p "$TMP/halt"
rm -f "$TMP/halt"/github-halt-card-*.json
reset_log; hcard move 232 Review >/dev/null 2>&1 || true
[ ! -e "$TMP/halt/github-halt-card-232.json" ] || fail "a plain refused move must not hold the card"
hcard move 232 Review --approved-head "$HEAD1" >/dev/null 2>&1 || true
jq -e '.reason | test("approved resume") and test("failed") and test("'"$HEAD1"'")' "$TMP/halt/github-halt-card-232.json" >/dev/null \
  || fail "refused approved resume should hold card 232 with a reason: $(cat "$TMP/halt/github-halt-card-232.json" 2>&1)"
rm -f "$TMP/halt"/github-halt-card-*.json
hcard move 232 Review --approved-head "$HEAD6" >/dev/null || fail "approved resume still moves"
[ ! -e "$TMP/halt/github-halt-card-232.json" ] || fail "an accepted resume must not hold the card"
ok "refused approved resume → card held with a reason; plain refusal or success holds nothing"

# 23 — --approved-head only counts for Blocked → Review. Another column, or a card
# that is not Blocked, takes the normal check.
reset_log; RC=0; hcard move 232 QA --approved-head "$HEAD6" >/dev/null 2>&1 || RC=$?
[ "$RC" = 65 ] || fail "approved head must not open a move to QA (rc=$RC)"
jq '.data.repository.issueOrPullRequest.projectItems.nodes[0].fieldValueByName.name = "Building"' "$TMP/prs.json" > "$TMP/p2" && mv "$TMP/p2" "$TMP/prs.json"
RC=0; hcard move 232 Review --approved-head "$HEAD6" >/dev/null 2>&1 || RC=$?
[ "$RC" = 65 ] || fail "approved head must not open a move from Building (rc=$RC)"
ok "approved head only counts for Blocked → Review"

# 24 — a malformed head is a usage error, not a quiet pass.
RC=0; hcard move 232 Review --approved-head "not-a-sha" >/dev/null 2>&1 || RC=$?
[ "$RC" = 64 ] || fail "bad --approved-head should be a usage error (rc=$RC)"
ok "bad --approved-head → usage error (64)"

echo "PASS: $pass card-helper checks"
