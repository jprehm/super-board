#!/usr/bin/env bash
# Tests `super-board-card.sh slice` against a fake gh. No network.
#
# Ticket #63 (F11): a first build that crosses 80% of the Size cap keeps its
# Slice and files the moved criteria as Backlog sub-issues itself — under the
# card's parent `[epic]`, else under the card — each saying `Split from #<card>`.
# Nothing it files may land past Backlog: a person promotes it to Ready.
set -euo pipefail
cd "$(dirname "$0")"
CARD="$PWD/../scripts/super-board-card.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }
pass=0; ok() { pass=$((pass + 1)); echo "  ✅ $1"; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Fake gh: one log line per call, kind told apart by query shape.
q=""; for a in "$@"; do case "$a" in query=*) q="${a#query=}" ;; esac; done
kind=other
case "$q" in
  *createIssue*) kind=create ;;
  *addSubIssue*) kind=subissue ;;
  *addProjectV2ItemById*) kind=additem ;;
  *updateProjectV2ItemFieldValue*) kind=status ;;
  *'field(name:"Status")'*) kind=ids ;;
  *parent*) kind=parent ;;
esac
{ printf '%s ' "$kind" "$@" | tr '\n' ' '; echo; } >> "$FAKE_LOG"
[ -f "$FAKE_DIR/fail-$kind" ] && { echo "GraphQL: boom ($kind)" >&2; exit 1; }
case "$kind" in
  parent)
    case "$*" in
      *issue=70*) echo '{"data":{"repository":{"id":"R_1","issue":{"id":"I_70","number":70,"parent":{"id":"I_50","number":50,"title":"[epic] Card sizing"}}}}}' ;;
      *issue=71*) echo '{"data":{"repository":{"id":"R_1","issue":{"id":"I_71","number":71,"parent":{"id":"I_40","number":40,"title":"Plain parent"}}}}}' ;;
      *issue=72*) echo '{"data":{"repository":{"id":"R_1","issue":{"id":"I_72","number":72,"parent":null}}}}' ;;
      *) echo '{"data":{"repository":{"id":"R_1","issue":null}}}' ;;
    esac ;;
  create) echo '{"data":{"createIssue":{"issue":{"id":"I_90","number":90,"url":"https://github.com/acme/app/issues/90"}}}}' ;;
  subissue) echo '{"data":{"addSubIssue":{"subIssue":{"number":90}}}}' ;;
  additem) echo '{"data":{"addProjectV2ItemById":{"item":{"id":"PVTI_90"}}}}' ;;
  status) echo '{"data":{"updateProjectV2ItemFieldValue":{"projectV2Item":{"id":"PVTI_90"}}}}' ;;
  ids) echo '{"data":{"repositoryOwner":{"projectV2":{"id":"PVT_1","field":{"id":"PVTSSF_1","options":[{"id":"opt_backlog","name":"Backlog"},{"id":"opt_ready","name":"Ready"},{"id":"opt_qa","name":"QA"}]}}}}}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/log" FAKE_DIR="$TMP" SB_CARD_CACHE_DIR="$TMP/cache" \
       SB_GITHUB_HALT_FILE="$TMP/halt.json" SB_GITHUB_RETRY_DELAY=0
card() { "$CARD" --owner acme --number 15 --repo acme/app "$@"; }
calls() { grep -c "^$1 " "$FAKE_LOG" 2>/dev/null || true; }
reset() { : > "$FAKE_LOG"; rm -f "$TMP"/fail-*; }
printf '## Problem\nThe rest of the card.\n\n## Acceptance Criteria\n- [ ] moved criterion\n' > "$TMP/body.md"

# 1 — card under an [epic]: the slice is a sub-issue of the epic, in Backlog.
reset
OUT=$(card slice 70 "✨ [feat] app: second slice" "$TMP/body.md") || fail "slice under epic failed: $OUT"
echo "$OUT" | grep -q '#90' || fail "output must name the new issue: $OUT"
echo "$OUT" | grep -q 'under #50' || fail "output must name the epic: $OUT"
grep '^create' "$FAKE_LOG" | grep -q 'repositoryId=R_1' || fail "issue not created in the card's repo: $(cat "$FAKE_LOG")"
grep '^create' "$FAKE_LOG" | grep -q 'title=✨ \[feat\] app: second slice' || fail "title not passed: $(cat "$FAKE_LOG")"
grep '^subissue' "$FAKE_LOG" | grep -q 'issueId=I_50' || fail "not a sub-issue of the epic: $(cat "$FAKE_LOG")"
grep '^subissue' "$FAKE_LOG" | grep -q 'subIssueId=I_90' || fail "sub-issue is not the new issue: $(cat "$FAKE_LOG")"
grep '^additem' "$FAKE_LOG" | grep -q 'contentId=I_90' || fail "new issue not added to the board: $(cat "$FAKE_LOG")"
grep '^status' "$FAKE_LOG" | grep -q 'o=opt_backlog' || fail "slice not put in Backlog: $(cat "$FAKE_LOG")"
grep '^status' "$FAKE_LOG" | grep -q 'i=PVTI_90' || fail "Status set on the wrong item: $(cat "$FAKE_LOG")"
ok "card with an [epic] parent → sub-issue of the epic, in Backlog"

# 2 — the body says where it came from, and keeps the caller's text.
grep '^create' "$FAKE_LOG" | grep -q 'body=Split from #70' || fail "body must open with Split from #70: $(cat "$FAKE_LOG")"
grep '^create' "$FAKE_LOG" | grep -q 'moved criterion' || fail "caller's body lost: $(cat "$FAKE_LOG")"
ok "body opens with Split from #<card>"

# 3 — a parent that is not an [epic], or no parent: the slice goes under the card.
for n in 71 72; do
  reset
  OUT=$(card slice "$n" "slice" "$TMP/body.md") || fail "slice of #$n failed: $OUT"
  grep '^subissue' "$FAKE_LOG" | grep -q "issueId=I_$n" || fail "#$n: not a sub-issue of the card: $(cat "$FAKE_LOG")"
  echo "$OUT" | grep -q "under #$n" || fail "#$n: output must name the card: $OUT"
done
ok "no [epic] parent → sub-issue of the card"

# 4 — Backlog is fixed: no Status argument is accepted.
reset; RC=0; card slice 70 "slice" "$TMP/body.md" Ready >/dev/null 2>&1 || RC=$?
[ "$RC" = 64 ] && [ "$(calls create)" = 0 ] || fail "a Status argument must be refused before any write (rc=$RC)"
ok "slice refuses a Status argument (always Backlog)"

# 5 — usage errors write nothing.
reset; RC=0; card slice 70 "slice" "$TMP/missing.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 64 ] && [ ! -s "$FAKE_LOG" ] || fail "missing body file must exit 64 with no gh call (rc=$RC)"
ok "missing body file → 64, nothing filed"

# 6 — an unknown card writes nothing.
reset; RC=0; card slice 999 "slice" "$TMP/body.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 3 ] && [ "$(calls create)" = 0 ] || fail "unknown card must exit 3 before any write (rc=$RC)"
ok "unknown card → 3, nothing filed"

# 7 — a step after the create fails: exit non-zero, name the filed issue, never re-create.
for step in subissue additem status; do
  reset; touch "$TMP/fail-$step"; rm -rf "$TMP/cache"
  RC=0; ERR=$(card slice 70 "slice" "$TMP/body.md" 2>&1 >/dev/null) || RC=$?
  [ "$RC" = 69 ] || fail "$step failure should exit 69 (rc=$RC)"
  [ "$(calls create)" = 1 ] || fail "$step failure must not re-create: $(cat "$FAKE_LOG")"
  echo "$ERR" | grep -q '#90' || fail "$step failure must name the filed issue: $ERR"
done
ok "a failed link or board step names the filed issue, never re-files"

# 8 — the create itself is never retried.
reset; touch "$TMP/fail-create"
RC=0; card slice 70 "slice" "$TMP/body.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 69 ] && [ "$(calls create)" = 1 ] || fail "failed create must exit 69 after one try (rc=$RC, $(calls create) creates)"
ok "a failed create is tried once"

# 9 — a halted run files nothing: the card read stops at the halt (exit 79).
reset; echo '{"reason":"earlier outage"}' > "$TMP/halt.json"
RC=0; card slice 70 "slice" "$TMP/body.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 79 ] && [ "$(calls create)" = 0 ] || fail "halted run must exit 79 before any write (rc=$RC, $(calls create) creates)"
rm -f "$TMP/halt.json"
ok "a halted run files nothing (79)"

# 10 — the card itself is halted (a lane read for it failed): its reads still answer, but
# slice runs the `--check --card <card>` gate before its first write, so nothing is filed.
reset; echo '{"reason":"lane read failed"}' > "$TMP/github-halt-card-72.json"
RC=0; card slice 72 "slice" "$TMP/body.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 77 ] && [ "$(calls create)" = 0 ] || fail "halted card must stop before any write (rc=$RC, $(calls create) creates)"
rm -f "$TMP/github-halt-card-72.json"
ok "a halted card files nothing (--check before writes)"

echo "PASS: $pass card slice checks"
