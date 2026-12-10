#!/usr/bin/env bash
# Tests super-board-merge-gate.sh — the merge mutex and the freshness gate.
# Scenarios 1-7 stop at or before the first `gh pr view`. Scenarios 8-13 run past
# it against a local bare `origin` and a `gh` stub on PATH, to pin the head guard.
#
# The gate exists because `mergeable: CLEAN` was trusted twice on 2026-08-20 and
# was wrong both times: the text did not conflict, but a shared interface had
# grown on the base since the branch was tested, so the merge would have turned
# the base branch red. These tests pin the two properties that prevent it — one
# merge at a time, and the proof happens under the lock.
set -euo pipefail
cd "$(dirname "$0")"
GATE="../scripts/super-board-merge-gate.sh"

fail() { echo "FAIL: $1" >&2; exit 1; }

setup() {  # $1 = verify_commands JSON array
  TMP=$(mktemp -d)
  export SB_GITHUB_HALT_FILE="$TMP/halt.json" SB_GITHUB_RETRY_DELAY=0
  mkdir -p "$TMP/bin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/gh"
  chmod +x "$TMP/bin/gh"
  export PATH="$TMP/bin:$PATH"
  mkdir -p "$TMP/.claude/super-board/inflight"
  printf '{"base_branch":"staging","repo":{"path":"%s","remote":"https://github.com/x/y.git"},"verify_commands":%s}' \
    "$TMP" "${1:-[\"git diff --check\"]}" > "$TMP/c.json"
  LOCK="$TMP/.claude/super-board/inflight/merge.lock"
}
teardown() { rm -rf "$TMP"; }

# 1 — a held, fresh lock makes a second caller wait and then give up with 4.
#     Exit 4 is distinct on purpose: "someone else is merging" is not the same
#     answer as "this branch is broken", and the caller routes them differently.
setup
mkdir -p "$LOCK"; date +%s > "$LOCK/at"
RC=0; "$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 --stale-after 9999 >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 4 ] || fail "a contended fresh lock should exit 4, got $RC"
[ -d "$LOCK" ] || fail "the loser must not delete the winner's lock"
teardown

# 2 — a lock older than --stale-after is reaped. A process that died holding it
#     would otherwise wedge every future merge on the board.
setup
mkdir -p "$LOCK"; echo $(( $(date +%s) - 99999 )) > "$LOCK/at"
OUT=$("$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 --stale-after 60 2>&1 || true)
echo "$OUT" | grep -q "reaping a lock abandoned" || fail "an abandoned lock should be reaped, got: $OUT"
teardown

# 3 — THE REGRESSION THIS FILE EXISTS FOR. --lock-timeout and --stale-after must
#     be independent. A caller willing to wait 20 minutes must NOT thereby decide
#     that a 20-minute-old lock is dead: that reaps the very merge it is queued
#     behind. With them collapsed into one number (the first implementation), a
#     lock aged just past the wait window was stolen.
setup
mkdir -p "$LOCK"; echo $(( $(date +%s) - 30 )) > "$LOCK/at"
OUT=$("$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 --stale-after 9999 2>&1 || true)
echo "$OUT" | grep -q "reaping" && fail "a 30s-old lock must survive a 6s waiter with stale-after 9999"
echo "$OUT" | grep -q "could not take the merge lock" || fail "the waiter should time out politely, got: $OUT"
teardown

# 4 — the default stale-after has an absolute floor, not just a multiple of the
#     wait. An impatient caller must not be able to reap by being impatient: with
#     only a 3x multiple, `--lock-timeout 6` outlived its own 18s threshold inside
#     the polling loop and stole a live lock.
setup
mkdir -p "$LOCK"; echo $(( $(date +%s) - 60 )) > "$LOCK/at"
OUT=$("$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 2>&1 || true)
echo "$OUT" | grep -q "reaping" && fail "a 60s-old lock must survive an impatient waiter (floor is 3600s)"
echo "$OUT" | grep -q "could not take the merge lock" || fail "the impatient waiter should time out, got: $OUT"
teardown

# 5 — missing verification is a setup halt, not permission to merge.
for commands in '[]' '["", " ", "\t\n"]' '["\u0000"]' '["git\u0000 diff --check"]'; do
  setup "$commands"
  RC=0; OUT=$("$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 2>&1) || RC=$?
  [ "$RC" -eq 9 ] || fail "unusable verification must exit 9, got $RC: $OUT"
  echo "$OUT" | grep -q 'verification-readiness' || fail "must name the setup problem"
  echo "$OUT" | grep -q 'verify_commands' || fail "must name the setting to repair"
  [ ! -d "$LOCK" ] || fail "readiness failure must not acquire the merge lock"
  [ ! -f "$TMP/halt.json" ] || fail "readiness failure must not attempt GitHub reads"
  teardown
done
setup
jq 'del(.verify_commands)' "$TMP/c.json" > "$TMP/missing.json"
RC=0; "$GATE" --config "$TMP/missing.json" --pr 1 >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 9 ] || fail "missing verification must exit 9, got $RC"
teardown

# 6 — the lock is released on every exit path, including the failures above.
#     A gate that strands its own lock wedges the board it was written to protect.
setup
OUT=$("$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 2>&1 || true)
[ ! -d "$LOCK" ] || fail "the lock must be released on exit, even when the run fails"
teardown

# 7 — usage errors are distinct from operational ones, so a caller never reads a
#     typo as "the branch is broken".
setup
RC=0; "$GATE" --config "$TMP/c.json" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 64 ] || fail "a missing --pr should exit 64, got $RC"
RC=0; "$GATE" --config /nope/nope.json --pr 1 >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 66 ] || fail "a missing config should exit 66, got $RC"
teardown

# ── Head guard (8-11). A real git origin with a `staging` base and a `feat`
#    branch; `gh` is a stub that reports feat's head and logs every call.
#    STUB_OID       — headRefOid `gh pr view` reports
#    STUB_OID_AFTER — headRefOid reported once a merge has been attempted
#    STUB_MERGE_RC  — exit code of `gh pr merge`
head_setup() {
  setup '["git diff --check"]'
  ORIGIN="$TMP/origin.git"; git init -q --bare "$ORIGIN"
  git -C "$TMP" init -q -b staging 2>/dev/null || { git -C "$TMP" init -q; git -C "$TMP" checkout -q -b staging; }
  git -C "$TMP" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$TMP" remote add origin "$ORIGIN"; git -C "$TMP" push -q origin staging
  git -C "$TMP" checkout -q -b feat
  git -C "$TMP" -c user.email=t@t -c user.name=t commit -q --allow-empty -m feat
  git -C "$TMP" push -q origin feat; git -C "$TMP" checkout -q staging
  SHA=$(git -C "$TMP" rev-parse feat)
  mkdir -p "$TMP/bin"; export GH_LOG="$TMP/gh.log"; : > "$GH_LOG"
  export LOCK_STATE="$TMP/ghlock"; mkdir -p "$LOCK_STATE"
  cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
# Fork F10: a GitHub refs API stub. $LOCK_STATE/ref holds the lock ref's commit
# sha; $LOCK_STATE/commit-<sha> holds that commit's JSON.
REF_PATH="repos/x/y/git/ref/heads/super-board-lock/staging"
case "$*" in
  "api repos/x/y/commits/staging --jq .commit.tree.sha")
    echo treesha; exit 0 ;;
  "api -X POST repos/x/y/git/commits --input -")
    [ "${STUB_REFS_FAIL:-0}" = 0 ] || { echo 'gh: Resource not accessible (HTTP 403)' >&2; exit 1; }
    n=$(ls "$LOCK_STATE" | grep -c '^commit-' || true); sha="lock$((n + 1))"
    jq -c --arg sha "$sha" '{sha:$sha, message:.message}' > "$LOCK_STATE/commit-$sha"
    cat "$LOCK_STATE/commit-$sha"; exit 0 ;;
  "api -X POST repos/x/y/git/refs"*)
    if [ -f "$LOCK_STATE/ref" ]; then echo 'gh: Reference already exists (HTTP 422)' >&2; exit 1; fi
    sha=$(printf '%s\n' "$*" | sed -E 's/.*sha=([^ ]+).*/\1/'); echo "$sha" > "$LOCK_STATE/ref"
    jq -n --arg sha "$sha" '{object:{sha:$sha}}'; exit 0 ;;
  "api $REF_PATH")
    [ -f "$LOCK_STATE/ref" ] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
    jq -n --arg sha "$(cat "$LOCK_STATE/ref")" '{object:{sha:$sha}}'; exit 0 ;;
  "api repos/x/y/git/commits/"*)
    f="$LOCK_STATE/commit-${2##*/}"; [ -f "$f" ] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
    cat "$f"; exit 0 ;;
  "api -X DELETE repos/x/y/git/refs/heads/super-board-lock/staging")
    [ -f "$LOCK_STATE/ref" ] || { echo 'gh: Reference does not exist (HTTP 422)' >&2; exit 1; }
    rm -f "$LOCK_STATE/ref"; exit 0 ;;
esac
case "$1 $2" in
  "pr view")
    case "$*" in *state,mergeCommit*)
      [ "${STUB_STATE_FAIL:-0}" = 0 ] || { grep -q '^pr merge' "$GH_LOG" && exit 1; }
      state="${STUB_STATE:-OPEN}"; oid="$STUB_OID"
      if grep -q '^pr merge' "$GH_LOG"; then state="${STUB_STATE_AFTER:-OPEN}"; oid="${STUB_OID_AFTER:-$STUB_OID}"; fi
      jq -n --arg state "$state" --arg head "$oid" '{state:$state,headRefOid:$head,mergeCommit:(if $state=="MERGED" then {oid:$head} else null end)}'; exit 0 ;;
    esac
    case "$*" in *labels*)
      if [ -n "${STUB_META_AFTER:-}" ] && [ -f "$STUB_VERIFIED" ]; then printf '%s\n' "$STUB_META_AFTER"; exit 0; fi
      if [ -n "${STUB_META:-}" ]; then printf '%s\n' "$STUB_META"; else echo '{"files":[],"labels":[],"body":"","additions":0,"deletions":0,"changedFiles":0}'; fi
      exit 0 ;; esac
    oid="$STUB_OID"; grep -q '^pr merge' "$GH_LOG" && oid="${STUB_OID_AFTER:-$STUB_OID}"
    echo "feat $oid" ;;
  "pr merge") exit "${STUB_MERGE_RC:-0}" ;;
  "pr diff")
    [ "${STUB_DIFF_FAIL:-0}" = 0 ] || exit 1
    if [ -n "${STUB_DIFF:-}" ]; then printf '%b' "$STUB_DIFF"; exit 0; fi
    python3 - <<'DIFF'
import json, os
m = json.loads(os.environ.get('STUB_META') or '{"files":[],"additions":0,"deletions":0}')
for i, f in enumerate(m.get('files', [])):
    p = f['path']; print(f'diff --git a/{p} b/{p}\n--- a/{p}\n+++ b/{p}')
    added = m.get('additions', 0) if i == 0 else 0
    removed = m.get('deletions', 0) if i == 0 else 0
    if added or removed:
        print(f'@@ -1,{removed} +1,{added} @@')
        print(''.join('-old\n' for _ in range(removed)) + ''.join('+new\n' for _ in range(added)), end='')
DIFF
    ;;
  "api graphql")
    jq -n --arg head "$STUB_OID" '[{data:{repository:{defaultBranchRef:{name:"main"},pullRequest:{headRefOid:$head,state:"OPEN",baseRefName:"main",body:"",closingIssuesReferences:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[{number:42,repository:{nameWithOwner:"x/y"}}]}}}}}]' ;;
  "api --paginate")
    [ "${STUB_APPROVAL:-0}" = 1 ] || { echo '[[]]'; exit 0; }
    case "$*" in
      */issues/42/comments*) cat "$STUB_COMMENTS" ;;
      */issues/1/comments*) echo '[[]]' ;;
      *) exit 1 ;;
    esac ;;
  "api repos/x/y/collaborators/owner/permission")
    [ "${STUB_PERMISSION_FAIL:-0}" = 0 ] || exit 1
    echo '{"permission":"admin"}' ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$TMP/bin/gh"
}
gate() { SB_GITHUB_RETRY_DELAY=0 SB_GITHUB_HALT_FILE="$TMP/halt.json" PATH="$TMP/bin:$PATH" "$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout 6 "$@"; }

# 8 — head moved after review: the reviewed sha no longer matches the PR head.
#     Exit 6, and no merge is attempted on evidence gathered for another commit.
head_setup
RC=0; STUB_OID="$SHA" gate --expect-head deadbeef >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 6 ] || fail "a moved head should exit 6, got $RC"
grep -q '^pr merge' "$GH_LOG" && fail "no merge may be attempted when the head moved"
teardown

# 9 — head unchanged: merge pins the reviewed commit with --match-head-commit.
head_setup
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "a matching head should merge (exit 0), got $RC"
grep -q -- "--match-head-commit $SHA" "$GH_LOG" || fail "merge must pass --match-head-commit $SHA, got: $(cat "$GH_LOG")"
# Fork F10: without --host the gate never touches the refs API.
grep -q 'git/ref\|git/commits\|commits/staging' "$GH_LOG" && fail "no --host must make no refs API calls, got: $(cat "$GH_LOG")"
teardown

# ── GitHub merge lock (fork F10, 9c-9g). With --host the gate also holds
#    refs/heads/super-board-lock/<base>, created through the refs API.
lock_msg() {  # $1 = age in seconds
  local e=$(( $(date +%s) - $1 ))
  printf 'super-board merge lock host=other at=2026-01-01T00:00:00Z epoch=%s' "$e"
}
hold_lock() {  # $1 = age in seconds
  jq -n --arg m "$(lock_msg "$1")" '{sha:"held1", message:$m}' > "$LOCK_STATE/commit-held1"
  echo held1 > "$LOCK_STATE/ref"
}
line_of() { grep -n -- "$1" "$GH_LOG" | head -1 | cut -d: -f1; }
last_line_of() { grep -n -- "$1" "$GH_LOG" | tail -1 | cut -d: -f1; }

# 9c — a free lock: created before verify, held through the merge, deleted after.
head_setup
RC=0; OUT=$(STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman 2>&1) || RC=$?
[ "$RC" -eq 0 ] || fail "--host with a free lock should merge, got $RC: $OUT"
[ ! -f "$LOCK_STATE/ref" ] || fail "the lock ref must be deleted after a merge"
C=$(line_of 'POST repos/x/y/git/refs'); M=$(line_of '^pr merge'); D=$(last_line_of 'DELETE repos/x/y/git/refs')
[ -n "$C" ] && [ -n "$M" ] && [ -n "$D" ] && [ "$C" -lt "$M" ] && [ "$M" -lt "$D" ] \
  || fail "lock must be created before the merge and deleted after it, got: $(cat "$GH_LOG")"
grep -q 'host=ironman' "$LOCK_STATE"/commit-lock1 || fail "the lock commit must name the holding Host"
teardown

# 9d — a held, fresh lock: wait, then the existing lock-timeout exit 4; no merge.
head_setup; hold_lock 30
RC=0; OUT=$(STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman --stale-after 9999 2>&1) || RC=$?
[ "$RC" -eq 4 ] || fail "a held GitHub lock should exit 4, got $RC: $OUT"
grep -q '^pr merge' "$GH_LOG" && fail "no merge may happen while another Host holds the lock"
[ "$(cat "$LOCK_STATE/ref" 2>/dev/null)" = held1 ] || fail "the loser must not delete the other Host's lock ref"
grep -q 'POST repos/x/y/git/refs' "$GH_LOG" && fail "a held lock is polled with GETs, never a rejected create"
[ "$(grep -c 'git/commits/held1' "$GH_LOG")" -eq 1 ] || fail "the holder's commit is read once per distinct sha"
[ ! -d "$LOCK" ] || fail "the local lock must be released after a GitHub lock timeout"
teardown

# 9e — a lock older than the stale limit is taken over and the merge proceeds.
head_setup; hold_lock 99999
RC=0; OUT=$(STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman --stale-after 60 2>&1) || RC=$?
[ "$RC" -eq 0 ] || fail "a stale GitHub lock should be taken over and merged, got $RC: $OUT"
echo "$OUT" | grep -q 'taking over' || fail "a takeover should be reported, got: $OUT"
grep -q '^pr merge' "$GH_LOG" || fail "the merge must proceed after a takeover"
[ ! -f "$LOCK_STATE/ref" ] || fail "the taken-over lock ref must be deleted after the merge"
teardown

# 9f — verify fails: exit 2, and the lock ref is deleted.
head_setup
jq '.verify_commands = ["git rev-parse --verify nonexistent-ref"]' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 2 ] || fail "a verify failure under --host should exit 2, got $RC"
grep -q 'POST repos/x/y/git/refs' "$GH_LOG" || fail "the lock ref must have been taken"
[ ! -f "$LOCK_STATE/ref" ] || fail "the lock ref must be deleted after a verify failure"
teardown

# 9g — release never deletes a lock ref that now points at another holder's commit.
head_setup
cat > "$TMP/bin/takeover-verify" <<'SH'
#!/usr/bin/env bash
jq -n '{sha:"other9", message:"super-board merge lock host=other at=x epoch=1"}' > "$LOCK_STATE/commit-other9"
echo other9 > "$LOCK_STATE/ref"
SH
chmod +x "$TMP/bin/takeover-verify"
jq --arg c "$TMP/bin/takeover-verify" '.verify_commands = [$c]' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman >/dev/null 2>&1 || RC=$?
[ "$(cat "$LOCK_STATE/ref" 2>/dev/null)" = other9 ] || fail "release must leave another holder's lock ref alone"
teardown

# 9h — the lock commit is stamped when the lock is taken, not when waiting began.
head_setup; hold_lock 30
START=$(date +%s)
( sleep 4; rm -f "$LOCK_STATE/ref" ) &
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman --stale-after 9999 --lock-timeout 30 >/dev/null 2>&1 || RC=$?
wait
[ "$RC" -eq 0 ] || fail "a lock released while waiting should be taken and merged, got $RC"
E=$(jq -r .message "$LOCK_STATE"/commit-lock* | sed -nE 's/.*epoch=([0-9]+).*/\1/p' | tail -1)
[ -n "$E" ] && [ "$E" -ge $(( START + 4 )) ] || fail "lock epoch $E must be at acquisition (>= $(( START + 4 )))"
teardown

# 9j — two gates started together on one host both merge when the holder's
#      verify run is shorter than the wait (fork F15, keystone-api 2026-11-30:
#      a 30-minute Browser suite outlasted the old 1800s wait, so every queued
#      gate exited 4). The wait comes from merge_gate.lock_timeout_s; no flag.
head_setup
jq '.verify_commands = ["sleep 8"] | .merge_gate = {lock_timeout_s: 30}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
both() {
  RC1=0; RC2=0
  STUB_OID="$SHA" SB_GITHUB_RETRY_DELAY=0 "$GATE" --config "$TMP/c.json" --pr 1 --expect-head "$SHA" >"$TMP/g1.out" 2>&1 & P1=$!
  STUB_OID="$SHA" SB_GITHUB_RETRY_DELAY=0 "$GATE" --config "$TMP/c.json" --pr 1 --expect-head "$SHA" >"$TMP/g2.out" 2>&1 & P2=$!
  wait "$P1" || RC1=$?; wait "$P2" || RC2=$?
}
both
[ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ] || fail "both gates should merge within merge_gate.lock_timeout_s, got $RC1 and $RC2: $(cat "$TMP/g1.out" "$TMP/g2.out")"
[ "$(grep -c '^pr merge' "$GH_LOG")" -eq 2 ] || fail "each gate must merge once, got: $(cat "$GH_LOG")"
# The same pair with a wait shorter than the holder's verify run: one gives up with 4.
jq '.merge_gate.lock_timeout_s = 3' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
both
[ $(( RC1 + RC2 )) -eq 4 ] || fail "with a 3s wait one gate should exit 4 and one merge, got $RC1 and $RC2"
teardown

# 9k — a lock timeout that is not a positive whole number is a usage error (64).
setup
for bad in '0' '"soon"' '-5'; do
  jq --argjson v "$bad" '.merge_gate = {lock_timeout_s: $v}' "$TMP/c.json" > "$TMP/b.json"
  RC=0; "$GATE" --config "$TMP/b.json" --pr 1 >/dev/null 2>&1 || RC=$?
  [ "$RC" -eq 64 ] || fail "merge_gate.lock_timeout_s=$bad should exit 64, got $RC"
done
RC=0; "$GATE" --config "$TMP/c.json" --pr 1 --lock-timeout abc >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 64 ] || fail "--lock-timeout abc should exit 64, got $RC"
teardown

# 9i — a token that cannot write refs halts the run (79, halt recorded); no merge.
head_setup
RC=0; STUB_REFS_FAIL=1 STUB_OID="$SHA" gate --expect-head "$SHA" --host ironman --lock-timeout 30 >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "repeated lock write failures should halt with 79, got $RC"
[ -f "$TMP/halt.json" ] || fail "the halt must be recorded"
grep -q '^pr merge' "$GH_LOG" && fail "no merge after a lock halt"
teardown

# --host needs a GitHub repo to lock on.
setup
jq '.repo.remote = ""' "$TMP/c.json" > "$TMP/n.json"
RC=0; "$GATE" --config "$TMP/n.json" --pr 1 --host ironman >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 64 ] || fail "--host without repo.remote should exit 64, got $RC"
teardown

# 9b — the squash message: --subject and --body-file reach `gh pr merge` (writing standard).
head_setup
printf -- '- 413 shows the size message\nCloses #1\n' > "$TMP/msg.md"
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" --subject "🐛 [fix] receipts: show a size error" --body-file "$TMP/msg.md" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "a merge with a subject should exit 0, got $RC"
grep -q -- "--subject 🐛 \[fix\] receipts: show a size error" "$GH_LOG" || fail "merge must pass --subject, got: $(cat "$GH_LOG")"
grep -q -- "--body-file $TMP/msg.md" "$GH_LOG" || fail "merge must pass --body-file, got: $(cat "$GH_LOG")"
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" --body-file /nope.md >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 66 ] || fail "an unreadable --body-file should exit 66, got $RC"
teardown

# 10 — a push lands during verification: GitHub refuses the pinned merge and the
#      head has moved, so this is void evidence (6), not branch protection (3).
head_setup
RC=0; STUB_OID="$SHA" STUB_OID_AFTER=cafef00dcafef00dcafef00dcafef00dcafef00d STUB_MERGE_RC=1 gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 6 ] || fail "a head that moved mid-gate should exit 6, got $RC"
teardown

# 11 — same refusal with the head unchanged is still GitHub saying no (3).
head_setup
RC=0; STUB_OID="$SHA" STUB_MERGE_RC=1 gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "unconfirmed merge must pause for reconciliation, got $RC"
teardown

# A lost merge response is reconciled, never blindly repeated.
head_setup
RC=0; STUB_OID="$SHA" STUB_STATE_AFTER=MERGED STUB_MERGE_RC=1 gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "GitHub-confirmed lost merge response must report merged"
[ "$(grep -c '^pr merge' "$GH_LOG")" -eq 1 ] || fail "merge mutation must only run once"
teardown
head_setup
RC=0; STUB_OID="$SHA" STUB_STATE_FAIL=1 STUB_MERGE_RC=1 gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "unreadable merge outcome must halt"
[ "$(grep -c '^pr merge' "$GH_LOG")" -eq 1 ] || fail "unknown merge outcome must not replay mutation"
teardown

# 12 — post-merge cleanup: when the cleanup-wt hook is installed the gate runs it with
#      --post-merge --base <base> after a merge, and its failure never fails the
#      merge that already happened.
head_setup
mkdir -p "$TMP/.claude/hooks"
printf 'import sys\nopen("%s/cleanup.args","w").write(" ".join(sys.argv[1:]))\nsys.exit(1)\n' "$TMP" \
  > "$TMP/.claude/hooks/cleanup-wt.py"
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "a failing cleanup must not fail the merge, got $RC"
grep -q -- "--post-merge --base staging" "$TMP/cleanup.args" 2>/dev/null \
  || fail "cleanup-wt should run with --post-merge --base staging, got: $(cat "$TMP/cleanup.args" 2>/dev/null)"
teardown

# 13 — a refused merge never cleans up. (Scenario 9 is the no-cleanup-wt path.)
head_setup
mkdir -p "$TMP/.claude/hooks"
printf 'open("%s/cleanup.ran","w")\n' "$TMP" > "$TMP/.claude/hooks/cleanup-wt.py"
RC=0; STUB_OID="$SHA" STUB_MERGE_RC=1 gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "an unconfirmed merge should halt, got $RC"
[ ! -f "$TMP/cleanup.ran" ] || fail "cleanup must not run when the merge was refused"
teardown

# ── Merge policy and migrations (14-25). Same origin and stub; STUB_META is the
#    `gh pr view --json labels,files,…` answer, STUB_DIFF the `gh pr diff` text.
cfgset() { jq "$1" "$TMP/c.json" > "$TMP/c2.json" && mv "$TMP/c2.json" "$TMP/c.json"; }
meta() {  # $1 labels csv, $2 files csv, $3 body, $4 size
  jq -cn --arg l "$1" --arg f "$2" --arg b "${3:-}" --argjson n "${4:-1}" \
    '{labels: ($l | split(",") | map(select(. != "") | {name: .})),
      files:  ($f | split(",") | map(select(. != "") | {path: .})),
      additions: $n, deletions: 0, body: $b} | .changedFiles = (.files | length)'
}

# Required policy evidence: an unavailable diff must halt before migrations or merge.
head_setup
cfgset ".migrations = {allowed_envs: [\"staging\"], target_env: \"staging\", commands: {staging: \"touch $TMP/ran\"}}"
RC=0; SB_GITHUB_RETRY_DELAY=0 STUB_DIFF_FAIL=1 STUB_OID="$SHA" STUB_META="$(meta "" supabase/migrations/1.sql)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "failed required diff must halt run (79), got $RC"
[ ! -f "$TMP/ran" ] || fail "no migration may run without policy evidence"
grep -q '^pr merge' "$GH_LOG" && fail "no merge may run without policy evidence"
[ "$(grep -c '^pr diff' "$GH_LOG")" -eq 3 ] || fail "exactly three failed read attempts"
teardown

# 14 — a money label: a human merges. Exit 7, the category is named, no merge.
head_setup
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta money src/x.ts)" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 7 ] || fail "a money label should exit 7, got $RC"
echo "$OUT" | grep -q "^human-gate: money — label money" || fail "exit 7 must name the category, got: $OUT"
grep -q '^pr merge' "$GH_LOG" && fail "no merge may be attempted on a human-gated PR"
teardown

# 15 — an auth path, by glob; merge_policy.default human; a diff over auto_max_lines.
head_setup
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" src/auth/session.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "a path under **/auth/** should exit 7, got $RC"
cfgset '.merge_policy = {default: "human"}'
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "merge_policy.default human should exit 7, got $RC"
cfgset '.merge_policy = {default: "auto", auto_max_lines: 100}'
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts "" 400)" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 7 ] || fail "400 lines over auto_max_lines 100 should exit 7, got $RC"
echo "$OUT" | grep -q "human-gate: size" || fail "the size gate must say so, got: $OUT"
teardown

# 15b — the size cap defaults to 400 changed lines: 401 gates ("big PR"), 400
#       merges, and auto_max_lines 0 turns the cap off.
head_setup
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts "" 401)" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 7 ] || fail "401 lines over the default cap 400 should exit 7, got $RC"
echo "$OUT" | grep -q "human-gate: size — big PR — please review" || fail "the size gate must say big PR, got: $OUT"
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts "" 400)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "400 lines is at the default cap and should merge, got $RC"
cfgset '.merge_policy = {auto_max_lines: 0}'
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts "" 5000)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "auto_max_lines 0 should turn the size cap off, got $RC"
teardown

# 15d — a non-Claude host (config `host` only) merges by hand unless
#       merge_policy.default is "auto"; claude, no host and an explicit auto merge.
head_setup
for h in codex opencode; do
  cfgset ".host = \"$h\" | del(.merge_policy)"
  RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts)" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
  [ "$RC" -eq 7 ] || fail "host $h with no merge_policy.default should exit 7, got $RC"
  echo "$OUT" | grep -q "^human-gate: default — host $h: auto-merge not turned on" || fail "host $h gate must say why, got: $OUT"
done
grep -q '^pr merge' "$GH_LOG" && fail "no merge may run on a non-Claude host without auto"
cfgset '.host = "codex" | .merge_policy = {default: "auto"}'
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "host codex with merge_policy.default auto should merge, got $RC"
teardown
T15=$(mktemp -d); printf '%s' "$(meta "" src/x.ts)" > "$T15/m.json"
for c in '{"host":"claude"}' '{}' '{"host":"claude","merge_policy":{}}' '{"host":"opencode","merge_policy":{"default":"auto"}}'; do
  echo "$c" > "$T15/c.json"
  python3 ../scripts/super-board-merge-policy.py --config "$T15/c.json" --meta "$T15/m.json" --diff /dev/null \
    | jq -e '.human == []' >/dev/null || fail "config $c should leave a small clean PR ungated"
done
for c in '{"host":"codex"}' '{"host":"opencode","merge_policy":{"auto_max_lines":0}}'; do
  echo "$c" > "$T15/c.json"
  python3 ../scripts/super-board-merge-policy.py --config "$T15/c.json" --meta "$T15/m.json" --diff /dev/null \
    | jq -e '.human | length == 1 and .[0].category == "default"' >/dev/null \
    || fail "config $c should add one default human entry"
done
rm -rf "$T15"

# 15c — lockfiles, snapshots and generated files do not count toward the cap;
#       migration SQL is left out and reported separately; size_exclude is
#       configurable ([] counts everything).
head_setup
BIG=$(jq -cn '{labels: [], body: "", additions: 2300, deletions: 0, files: [
  {path: "src/x.ts", additions: 300, deletions: 0},
  {path: "package-lock.json", additions: 900, deletions: 0},
  {path: "src/__snapshots__/x.test.ts.snap", additions: 500, deletions: 0},
  {path: "src/api/__generated__/types.ts", additions: 400, deletions: 0},
  {path: "db/migrations/001_add.sql", additions: 200, deletions: 0}], changedFiles: 5}')
cfgset '.migrations = {allowed_envs: ["test"], target_env: "test", commands: {test: "true"}}'
RC=0; STUB_OID="$SHA" STUB_META="$BIG" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "300 counted lines (rest excluded) should merge, got $RC"
cfgset '.merge_policy = {auto_max_lines: 250}'
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$BIG" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 7 ] || fail "300 counted lines over cap 250 should exit 7, got $RC"
echo "$OUT" | grep -q "300 changed lines > auto_max_lines 250 (+200 migration lines counted separately)" \
  || fail "size gate should count 300 and report migration lines separately, got: $OUT"
cfgset '.merge_policy = {size_exclude: []}'
RC=0; STUB_OID="$SHA" STUB_META="$BIG" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "size_exclude [] should count the lockfile and exit 7, got $RC"
teardown

# 16 — a destructive keyword counts in an ADDED line only. Deleting a DROP TABLE
#      is not adding one.
head_setup
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" db/x.sql)" STUB_DIFF='diff --git a/src/x.ts b/src/x.ts\n--- a/src/x.ts\n+++ b/src/x.ts\n@@ -0,0 +1 @@\n+DROP TABLE users;\n' gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "an added DROP TABLE should exit 7 (schema), got $RC"
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" db/x.sql | jq ' .additions=0 | .deletions=1')" STUB_DIFF='diff --git a/db/x.sql b/db/x.sql\n--- a/db/x.sql\n+++ b/db/x.sql\n@@ -1 +0,0 @@\n-DROP TABLE users;\n' gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "a removed DROP TABLE must not gate, got $RC"
teardown

# 16b — a stale UI label cannot approve a policy gate.
head_setup
RC=0; STUB_OID="$SHA" STUB_META="$(meta money,needs-you:done src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "a needs-you:done label alone must not authorize a policy bypass, got $RC"
teardown

# 16c — a trusted done confirms the request emitted for the exact current head.
# The request exists before the human comment; processing never binds old done
# to whatever head happens to exist now.
head_setup
export STUB_APPROVAL=1 STUB_COMMENTS="$TMP/comments.json"
echo '[[]]' > "$STUB_COMMENTS"
OUT=$(STUB_OID="$SHA" STUB_META="$(meta money src/x.ts)" gate --expect-head "$SHA" 2>/dev/null || true)
REQUEST=$(echo "$OUT" | sed -n 's/^approval-request: //p')
[ -n "$REQUEST" ] || fail "a hold must emit a pinned request"
make_approval() {
  jq -n --argjson request "$REQUEST" '[[
    {id:1,body:("Reason tag: 🙋 needs you\napproval-request: " + ($request|tojson)),created_at:"2026-10-03T00:00:01Z",updated_at:"2026-10-03T00:00:01Z",user:{login:"owner",type:"User"}},
    {id:2,body:"done",created_at:"2026-10-03T00:00:02Z",updated_at:"2026-10-03T00:00:02Z",user:{login:"owner",type:"User"}}
  ]]' > "$STUB_COMMENTS"
}
make_approval
RC=0; STUB_OID="$SHA" STUB_META="$(meta money src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "current trusted approval must merge, got $RC"
: > "$GH_LOG"
# A later code version cannot reuse the same human's done.
REQUEST=$(echo "$REQUEST" | jq '.head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"')
make_approval
RC=0; STUB_OID="$SHA" STUB_META="$(meta money,needs-you:done src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "old-head approval must hold, got $RC"
grep -q '^pr merge' "$GH_LOG" && fail "old approval must never reach merge"
# Neither unreadable authority nor a newer human block can authorize.
REQUEST=$(echo "$REQUEST" | jq --arg head "$SHA" '.head=$head')
make_approval
RC=0; STUB_PERMISSION_FAIL=1 STUB_OID="$SHA" STUB_META="$(meta money src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "unreadable authority must halt, got $RC"
rm -f "$SB_GITHUB_HALT_FILE"  # next test starts a separate recovered run
jq '.[0] += [{id:3,body:"Reason tag: 🙋 new decision",created_at:"2026-10-03T00:00:03Z",updated_at:"2026-10-03T00:00:03Z",user:{login:"owner",type:"User"}}]' "$STUB_COMMENTS" > "$TMP/new.json"
mv "$TMP/new.json" "$STUB_COMMENTS"
RC=0; STUB_OID="$SHA" STUB_META="$(meta money,needs-you:done src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "new human block must revoke prior approval, got $RC"
# Verify takes time: a same-head body edit adds a new human step during it.
make_approval
export STUB_VERIFIED="$TMP/verified"
jq --arg cmd "touch $STUB_VERIFIED" '.verify_commands=[$cmd]' "$TMP/c.json" > "$TMP/new.json"
mv "$TMP/new.json" "$TMP/c.json"
RC=0; STUB_META_AFTER="$(meta money src/x.ts 'needs-you: run a new command')" STUB_OID="$SHA" STUB_META="$(meta money src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 7 ] || fail "changed human steps during verify must revoke approval, got $RC"
grep -q '^pr merge' "$GH_LOG" && fail "stale approval after verification must not merge"
unset STUB_APPROVAL STUB_COMMENTS STUB_VERIFIED
teardown

# 16d — head-bound approval also covers a declared human-only command; label
# changes cannot grant it, and a later human request during verification revokes it.
head_setup
export STUB_APPROVAL=1 STUB_COMMENTS="$TMP/comments.json"
echo '[[]]' > "$STUB_COMMENTS"
OUT=$(STUB_OID="$SHA" STUB_META="$(meta '' src/x.ts 'needs-you: confirm live setting')" gate --expect-head "$SHA" 2>/dev/null || true)
REQUEST=$(echo "$OUT" | sed -n 's/^approval-request: //p')
make_approval
RC=0; STUB_OID="$SHA" STUB_META="$(meta '' src/x.ts 'needs-you: confirm live setting')" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "trusted confirmation of current human step must merge, got $RC"
: > "$GH_LOG"
cat > "$TMP/new-block.py" <<'NEWBLOCK'
import json, os
p=os.environ["STUB_COMMENTS"]
x=json.load(open(p))
x[0].append({"id":3,"body":"Reason tag: 🙋 a new human decision","created_at":"2026-10-03T00:00:03Z","updated_at":"2026-10-03T00:00:03Z","user":{"login":"owner","type":"User"}})
with open(p,"w") as f: json.dump(x,f)
NEWBLOCK
jq --arg cmd "python3 $TMP/new-block.py" '.verify_commands=[$cmd]' "$TMP/c.json" > "$TMP/new.json"
mv "$TMP/new.json" "$TMP/c.json"
RC=0; STUB_OID="$SHA" STUB_META="$(meta '' src/x.ts 'needs-you: confirm live setting')" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 8 ] || fail "a newer human request during verification must hold, got $RC"
grep -q '^pr merge' "$GH_LOG" && fail "revoked human approval must not reach merge"
unset STUB_APPROVAL STUB_COMMENTS
teardown

# 17 — custom categories replace the defaults: with always_human = {} a money
#      label merges.
head_setup
cfgset '.merge_policy = {always_human: {}}'
RC=0; STUB_OID="$SHA" STUB_META="$(meta money src/x.ts)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "always_human {} should let a money label merge, got $RC"
teardown

# 18 — a migration whose target env is allowed: the gate runs the configured
#      command for each allowed env, then merges.
head_setup
cfgset ".migrations = {allowed_envs: [\"test\",\"staging\"], target_env: \"staging\",
        commands: {test: \"touch $TMP/ran-test\", staging: \"touch $TMP/ran-staging\"}}"
RC=0; STUB_OID="$SHA" STUB_META="$(meta "" supabase/migrations/001_add.sql)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 0 ] || fail "an allowed migration should merge, got $RC"
[ -f "$TMP/ran-test" ] && [ -f "$TMP/ran-staging" ] || fail "both allowed migrate commands should have run"
teardown

# 19 — the target env is NOT allowed (live): 🙋 exit 8 with the exact command,
#      no merge. The allowed env still ran, so the human has one step left.
head_setup
cfgset ".migrations = {allowed_envs: [\"staging\"], target_env: \"live\",
        commands: {staging: \"touch $TMP/ran-staging\", live: \"npm run db:migrate:live\"}}"
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" prisma/migrations/2026/migration.sql)" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 8 ] || fail "a migration for a disallowed env should exit 8, got $RC"
echo "$OUT" | grep -q "^needs-you: npm run db:migrate:live" || fail "exit 8 must print the exact command, got: $OUT"
[ -f "$TMP/ran-staging" ] || fail "the allowed env should still migrate"
grep -q '^pr merge' "$GH_LOG" && fail "no merge while a human step is open"
teardown

# 20 — a UI label cannot confirm that human-only steps ran.
head_setup
cfgset ".migrations = {allowed_envs: [\"staging\"], target_env: \"live\",
        commands: {staging: \"true\", live: \"npm run db:migrate:live\"}}"
RC=0; STUB_OID="$SHA" STUB_META="$(meta needs-you:done prisma/migrations/2026/migration.sql)" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 8 ] || fail "a needs-you:done label alone must not confirm human steps, got $RC"
teardown

# 21 — an allowed migrate command that FAILS is a needs-you, and needs-you:done
#      does not excuse a command that is failing right now.
head_setup
cfgset '.migrations = {allowed_envs: ["staging"], target_env: "staging", commands: {staging: "exit 3"}}'
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta needs-you:done drizzle/0001.sql)" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 8 ] || fail "a failing migrate command should exit 8, got $RC"
echo "$OUT" | grep -q "staging: failed in the merge gate" || fail "the failure must be named, got: $OUT"
teardown

# 22 — a human-only step declared in the PR body, on a PR with no migrations.
head_setup
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts 'Notes
needs-you: `npm run backfill -- --env live`')" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 8 ] || fail "a needs-you: line in the body should exit 8, got $RC"
echo "$OUT" | grep -q "^needs-you: npm run backfill -- --env live" || fail "the declared step must be printed, got: $OUT"
teardown

# 22b — the status block carries needs-you inside its alert (writing-standard.md § 2).
head_setup
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" src/x.ts '<!-- sb:status -->
> [!WARNING]
> 🛑 Blocked · needs you · Closes #7 · head `3f9c2a1`
> needs-you: `npm run backfill -- --env live`
<!-- /sb:status -->

<!-- sb:problem -->
## Problem
<!-- /sb:problem -->')" gate --expect-head "$SHA" 2>/dev/null) || RC=$?
[ "$RC" -eq 8 ] || fail "a needs-you line in the status alert should exit 8, got $RC"
echo "$OUT" | grep -q "^needs-you: npm run backfill -- --env live" || fail "the status-block step must be printed, got: $OUT"
teardown

# 23 — metadata the gate cannot read fails safe to a human (7), never to merge.
head_setup
RC=0; STUB_OID="$SHA" STUB_META='not json' gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 79 ] || fail "unreadable PR metadata should halt (79), got $RC"
teardown

# 24 — dry run: migrations are reported, never executed.
head_setup
cfgset ".migrations = {allowed_envs: [\"staging\"], target_env: \"staging\", commands: {staging: \"touch $TMP/ran\"}}"
RC=0; OUT=$(STUB_OID="$SHA" STUB_META="$(meta "" supabase/migrations/1.sql)" gate --expect-head "$SHA" --dry-run 2>&1) || RC=$?
[ "$RC" -eq 0 ] || fail "a dry run should exit 0, got $RC"
[ ! -f "$TMP/ran" ] || fail "a dry run must not run a migrate command"
echo "$OUT" | grep -q "would migrate staging" || fail "a dry run should say what it would migrate, got: $OUT"
teardown

# 25 — the glob dialect: **/ spans zero or more directories; * stays in one segment.
P="../scripts/super-board-merge-policy.py"
pol() { printf '%s' "$1" > "$T25/m.json"; python3 "$P" --config "$T25/c.json" --meta "$T25/m.json" --diff /dev/null; }
T25=$(mktemp -d); echo '{"base_branch":"staging","migrations":{"globs":["**/migrations/*.sql"]}}' > "$T25/c.json"
pol "$(meta "" migrations/1.sql)"          | jq -e '.migrations == ["migrations/1.sql"]' >/dev/null || fail "**/ should match zero directories"
pol "$(meta "" a/b/migrations/1.sql)"      | jq -e '.migrations | length == 1' >/dev/null || fail "**/ should match nested directories"
pol "$(meta "" migrations/old/1.sql)"      | jq -e '.migrations | length == 0' >/dev/null || fail "* must not cross a /"
rm -rf "$T25"

# Dry-run also reports missing verification before querying or merging a PR.
head_setup
jq '.verify_commands = ["", " "]' "$TMP/c.json" > "$TMP/invalid.json"
RC=0; STUB_OID="$SHA" "$GATE" --config "$TMP/invalid.json" --pr 1 --dry-run >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 9 ] || fail "dry-run must expose missing verification as setup, got $RC"
[ ! -s "$GH_LOG" ] || fail "unready setup must not call GitHub"
teardown

# A real configured command still runs; a failed project check blocks the merge.
head_setup
jq '.verify_commands = ["", " ", "git rev-parse --verify nonexistent-ref"]' "$TMP/c.json" > "$TMP/failing.json"
RC=0; STUB_OID="$SHA" "$GATE" --config "$TMP/failing.json" --pr 1 --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 2 ] || fail "failed configured project check must exit 2, got $RC"
grep -q '^pr merge' "$GH_LOG" && fail "failed check must not merge"
teardown

# ── Flaky Browser rerun (26-36, fork F17). keystone-api 2026-12-06: 4 of 9 gate
#    failures were Browser tests outside the diff that passed on the next gate
#    unchanged, each costing a whole Build, QA and Review round. A failed Browser
#    command reruns only its failed test files once; everything else stays strict.
#    The base carries three Browser test files; feat changes app.txt (and, with
#    $1 = in-diff, AlphaTest.php too). browser.sh is a fake Pest runner:
#    FAIL_TESTS  — classes the first (no-argument) run reports FAILED
#    FAIL_TEXT   — printed instead of Pest output when set (an unparseable failure)
#    RERUN_RC    — exit code of a run that is given test files
#    MAX_PATHS   — when set, more test paths than this exit 1 "Too many
#                  arguments" before running, as paratest (`--parallel`) does
flaky_setup() {
  head_setup
  git -C "$TMP" checkout -q staging
  mkdir -p "$TMP/tests/Browser"
  for t in AlphaTest BetaTest GammaTest; do echo "<?php // $t" > "$TMP/tests/Browser/$t.php"; done
  git -C "$TMP" add tests; git -C "$TMP" -c user.email=t@t -c user.name=t commit -q -m tests
  git -C "$TMP" push -q origin staging
  git -C "$TMP" checkout -q feat
  git -C "$TMP" -c user.email=t@t -c user.name=t merge -q --no-edit staging
  echo change > "$TMP/app.txt"
  [ "${1:-}" != in-diff ] || echo "<?php // changed" > "$TMP/tests/Browser/AlphaTest.php"
  git -C "$TMP" add -A app.txt tests; git -C "$TMP" -c user.email=t@t -c user.name=t commit -q -m change
  git -C "$TMP" push -q origin feat; git -C "$TMP" checkout -q staging
  SHA=$(git -C "$TMP" rev-parse feat)
  export BROWSER_LOG="$TMP/browser.log"; : > "$BROWSER_LOG"
  cat > "$TMP/bin/browser.sh" <<'SH'
#!/usr/bin/env bash
echo "${*:-<all>}" >> "$BROWSER_LOG"
if [ -n "${MAX_PATHS:-}" ] && [ $# -gt "$MAX_PATHS" ]; then echo "Too many arguments, expected arguments \"command\" \"path\"."; exit 1; fi
if [ $# -gt 0 ]; then
  [ "${RERUN_RC:-0}" -eq 0 ] && { echo "  Tests:    $# passed"; exit 0; }
  for f in "$@"; do c=$(basename "$f" .php); printf '  \033[41;1m FAILED \033[0m Tests\\Browser\\%s > it still fails\n' "$c"; done
  exit "$RERUN_RC"
fi
if [ -n "${FAIL_TEXT:-}" ]; then echo "$FAIL_TEXT"; exit 1; fi
for c in $FAIL_TESTS; do
  printf '  \033[31m⨯\033[0m it opens the menu\n'
  printf '  \033[41;1m FAILED \033[0m Tests\\Browser\\%s > it opens the menu   TimeoutException\n' "$c"
  printf '  at tests/Browser/%s.php:233\n' "$c"
done
set -- $FAIL_TESTS; echo "  Tests:    $# failed, 20 passed"
exit 1
SH
  chmod +x "$TMP/bin/browser.sh"
  cp "$TMP/bin/browser.sh" "$TMP/bin/unit.sh"
  jq '.verify_commands = ["browser.sh"]' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
}
INFLIGHT_REL=".claude/super-board/inflight"

# 26 — the only Browser failure passes on rerun: merge, a `flaky:` line on stdout,
#      one line in flaky-tests.jsonl. Only the failed file is rerun.
flaky_setup
RC=0; OUT=$(FAIL_TESTS=AlphaTest RERUN_RC=0 STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "a Browser failure that passes on rerun should merge, got $RC: $(cat "$TMP/err")"
grep -q '^pr merge' "$GH_LOG" || fail "a flaky pass must merge"
echo "$OUT" | grep -q "^flaky: tests/Browser/AlphaTest.php passed on rerun (first-run log: .*gate-1-.*\.log)$" \
  || fail "stdout must carry the flaky: line, got: $OUT"
[ "$(sed -n 2p "$BROWSER_LOG")" = "tests/Browser/AlphaTest.php" ] || fail "only the failed file is rerun, got: $(cat "$BROWSER_LOG")"
[ "$(wc -l < "$BROWSER_LOG" | tr -d ' ')" -eq 2 ] || fail "one first run and one rerun, got: $(cat "$BROWSER_LOG")"
REC="$TMP/$INFLIGHT_REL/flaky-tests.jsonl"
[ "$(wc -l < "$REC" | tr -d ' ')" -eq 1 ] || fail "one flaky-tests.jsonl line per Flaky pass"
jq -e --arg sha "$SHA" '.pr == 1 and .head == $sha and .test == "tests/Browser/AlphaTest.php"
  and (.host | length > 0) and (.at | test("^[0-9]{4}-")) and (.logs | length == 2)
  and all(.logs[]; test("gate-1-.*\\.log$"))' "$REC" >/dev/null || fail "bad flaky record: $(cat "$REC")"
for l in $(jq -r '.logs[]' "$REC"); do [ -f "$l" ] || fail "kept log missing: $l"; done
teardown

# The gate's run count: how many times browser.sh (or unit.sh) was invoked.
runs() { wc -l < "$BROWSER_LOG" | tr -d ' '; }
no_merge_exit2() {  # $1 = rc, $2 = what
  [ "$1" -eq 2 ] || fail "$2 should exit 2, got $1: $(cat "$TMP/err")"
  grep -q '^pr merge' "$GH_LOG" && fail "$2 must not merge"
  [ ! -f "$TMP/$INFLIGHT_REL/flaky-tests.jsonl" ] || fail "$2 must record no Flaky pass"
}

# 26a — two gate runs on the same PR head (a re-ask after a human gate) keep two
#       first-run logs, and each flaky-tests.jsonl record points at its own.
#       wusm-elentra-1x-api PR #1599 had two flaky: lines naming one log path.
flaky_setup
for t in AlphaTest BetaTest; do
  RC=0; FAIL_TESTS=$t STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
  [ "$RC" -eq 0 ] || fail "26a run $t should pass, got $RC: $(cat "$TMP/err")"
done
[ "$(ls "$TMP/$INFLIGHT_REL" | grep -c -- '-first\.log$')" -eq 2 ] || fail "two gate runs need two first-run logs, got: $(ls "$TMP/$INFLIGHT_REL")"
[ "$(grep -l 'Tests.Browser.AlphaTest' "$TMP/$INFLIGHT_REL"/*-first.log | wc -l | tr -d ' ')" -eq 1 ] \
  && [ "$(grep -l 'Tests.Browser.BetaTest' "$TMP/$INFLIGHT_REL"/*-first.log | wc -l | tr -d ' ')" -eq 1 ] \
  || fail "each run keeps its own first-run log, got: $(head -3 "$TMP/$INFLIGHT_REL"/*-first.log)"
REC="$TMP/$INFLIGHT_REL/flaky-tests.jsonl"
for t in AlphaTest BetaTest; do
  L=$(jq -r --arg t "tests/Browser/$t.php" 'select(.test == $t) | .logs[0]' "$REC")
  grep -q "Tests.Browser.$t" "$L" || fail "the $t record must point at its own first-run log, got: $L"
done
teardown

# 26b — a dry run reruns and prints the flaky: line, but records nothing.
flaky_setup
RC=0; OUT=$(FAIL_TESTS=AlphaTest STUB_OID="$SHA" gate --expect-head "$SHA" --dry-run 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "a dry-run flaky pass should exit 0, got $RC: $(cat "$TMP/err")"
echo "$OUT" | grep -q '^flaky: tests/Browser/AlphaTest.php' || fail "a dry run still prints the flaky: line"
[ ! -f "$TMP/$INFLIGHT_REL/flaky-tests.jsonl" ] || fail "a dry run must not record a Flaky pass"
teardown

# 27 — the failed test fails again on rerun: exit 2, both logs kept.
flaky_setup
RC=0; OUT=$(FAIL_TESTS=AlphaTest RERUN_RC=1 STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
no_merge_exit2 "$RC" "a test that fails again on rerun"
[ "$(runs)" -eq 2 ] || fail "exactly one rerun, got: $(cat "$BROWSER_LOG")"
ls "$TMP/$INFLIGHT_REL"/gate-1-*-first.log >/dev/null 2>&1 || fail "the first-run log must be kept"
ls "$TMP/$INFLIGHT_REL"/gate-1-*-rerun.log >/dev/null 2>&1 || fail "the rerun log must be kept"
echo "$OUT" | grep -q '^flaky:' && fail "no flaky: line when the rerun fails"
teardown

# 28 — more than max_files (default 2) failed files: exit 2, no rerun. A Repo
#      may raise the cap with merge_gate.flaky_rerun.max_files.
flaky_setup
RC=0; FAIL_TESTS="AlphaTest BetaTest GammaTest" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "three failed files"
[ "$(runs)" -eq 1 ] || fail "three failed files must not rerun, got: $(cat "$BROWSER_LOG")"
teardown
flaky_setup
jq '.merge_gate = {flaky_rerun: {max_files: 3}}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; FAIL_TESTS="AlphaTest BetaTest GammaTest" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
[ "$RC" -eq 0 ] || fail "max_files 3 should rerun three files, got $RC: $(cat "$TMP/err")"
[ "$(sed -n '2,$p' "$BROWSER_LOG" | tr '\n' ' ')" = "tests/Browser/AlphaTest.php tests/Browser/BetaTest.php tests/Browser/GammaTest.php " ] \
  || fail "each of the three files reruns in its own call, got: $(cat "$BROWSER_LOG")"
[ "$(runs)" -eq 4 ] || fail "one first run and three single-file reruns, got: $(cat "$BROWSER_LOG")"
[ "$(wc -l < "$TMP/$INFLIGHT_REL/flaky-tests.jsonl" | tr -d ' ')" -eq 3 ] || fail "one record per Flaky pass"
teardown

# 28b — two failed files under a runner that takes one path (paratest behind
#       `--parallel`, keystone-api 2026-12-07: "Too many arguments" before any
#       test ran): the default reruns each file in its own call, and merges.
flaky_setup
RC=0; OUT=$(MAX_PATHS=1 FAIL_TESTS="AlphaTest BetaTest" STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "two flaky files under a one-path runner should merge, got $RC: $(cat "$TMP/err")"
[ "$(runs)" -eq 3 ] || fail "one first run and one rerun per file, got: $(cat "$BROWSER_LOG")"
[ "$(echo "$OUT" | grep -c '^flaky: ')" -eq 2 ] || fail "one flaky: line per file, got: $OUT"
teardown

# 28c — per-file reruns: one file that fails again fails the gate.
flaky_setup
cat > "$TMP/bin/browser.sh.wrap" <<'SH'
#!/usr/bin/env bash
case "$*" in *BetaTest*) export RERUN_RC=1 ;; esac
exec "$(dirname "$0")/browser.sh.real" "$@"
SH
mv "$TMP/bin/browser.sh" "$TMP/bin/browser.sh.real"; mv "$TMP/bin/browser.sh.wrap" "$TMP/bin/browser.sh"; chmod +x "$TMP/bin/browser.sh"
RC=0; OUT=$(FAIL_TESTS="AlphaTest BetaTest" STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
no_merge_exit2 "$RC" "one of two files failing again"
echo "$OUT" | grep -q '^flaky:' && fail "no flaky: line when any rerun fails"
teardown

# 29 — output that names no test file (or a file the tree does not track): exit 2, no rerun.
for text in "PHP Fatal error: out of memory" ' FAILED  Tests\Browser\NoSuchTest > it is gone'; do
  flaky_setup
  RC=0; FAIL_TEXT="$text" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
  no_merge_exit2 "$RC" "unparseable output ($text)"
  [ "$(runs)" -eq 1 ] || fail "unparseable output must not rerun ($text)"
  teardown
done

# 30 — a failed test file that is in the PR's diff: exit 2, no rerun.
flaky_setup in-diff
RC=0; FAIL_TESTS=AlphaTest STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a failed test in the diff"
[ "$(runs)" -eq 1 ] || fail "a test in the diff must not rerun"
grep -q "in the PR's diff" "$TMP/err" || fail "the reason must be logged"
teardown

# 31 — a non-Browser command is never rerun, even with Pest-shaped output.
flaky_setup
jq '.verify_commands = ["unit.sh"]' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; FAIL_TESTS=AlphaTest STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a non-Browser failure"
[ "$(runs)" -eq 1 ] || fail "a non-Browser command must run once"
teardown

# 32 — merge_gate.flaky_rerun: false restores the strict gate.
flaky_setup
jq '.merge_gate = {flaky_rerun: false}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; FAIL_TESTS=AlphaTest STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "flaky_rerun false"
[ "$(runs)" -eq 1 ] || fail "flaky_rerun false must not rerun"
teardown

# 33 — once per gate run: a second failing Browser command gets no rerun.
flaky_setup
jq '.verify_commands = ["browser.sh", "FAIL_TESTS=BetaTest browser.sh"]' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; FAIL_TESTS=AlphaTest STUB_OID="$SHA" gate --expect-head "$SHA" >"$TMP/out" 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a second Browser failure"
[ "$(runs)" -eq 3 ] || fail "first run, its rerun, then the second command once, got: $(cat "$BROWSER_LOG")"
grep -q '^flaky:' "$TMP/out" && fail "a gate that bounced prints no flaky: line"
teardown

# 34 — a non-Pest runner opts in with its own parse, parse_count and rerun.
flaky_setup
jq '.merge_gate = {flaky_rerun: {parse: "^NOTOK (\\S+)$", parse_count: "^# failed (\\d+)$", rerun: "{cmd} --only {files}"}}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; OUT=$(FAIL_TEXT=$'NOTOK tests/Browser/BetaTest.php\n# failed 1' STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "a custom parse/rerun should rerun and merge, got $RC: $(cat "$TMP/err")"
[ "$(sed -n 2p "$BROWSER_LOG")" = "--only tests/Browser/BetaTest.php" ] || fail "custom rerun line, got: $(cat "$BROWSER_LOG")"
echo "$OUT" | grep -q '^flaky: tests/Browser/BetaTest.php passed on rerun' || fail "custom flaky line, got: $OUT"
teardown

# 34a — a custom parse with no parse_count has no failure count: no rerun.
flaky_setup
jq '.merge_gate = {flaky_rerun: {parse: "^NOTOK (\\S+)$", rerun: "{cmd} --only {files}"}}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; FAIL_TEXT="NOTOK tests/Browser/BetaTest.php" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a custom parse without parse_count"
[ "$(runs)" -eq 1 ] || fail "a custom parse without parse_count must not rerun"
grep -q 'flaky rerun: the output gives no failure count; no rerun' "$TMP/err" || fail "34a reason, got: $(cat "$TMP/err")"
teardown

# 34b — a custom parse with no rerun stays strict (the default line suits Pest only).
flaky_setup
jq '.merge_gate = {flaky_rerun: {parse: "^NOTOK (\\S+)$"}}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; FAIL_TEXT="NOTOK tests/Browser/BetaTest.php" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a custom parse without rerun"
[ "$(runs)" -eq 1 ] || fail "a custom parse without rerun must not rerun"
teardown

# 34c — laravel/pao (F20): an agent-run Pest prints one JSON line instead of the
#       FAILED lines. Browser files in failures[] and error_details[] are rerun,
#       and a file named twice is rerun once. Its count is .failed + .errors.
flaky_setup
PAO='{"tool":"pest","result":"failed","failed":1,"errors":2,"failures":[{"test":"P\\Tests\\Browser\\AlphaTest","file":"/scratch/wt/tests/Browser/AlphaTest.php","line":3}],"error_details":[{"test":"P\\Tests\\Browser\\BetaTest","file":"/scratch/wt/tests/Browser/BetaTest.php","line":9},{"test":"P\\Tests\\Browser\\AlphaTest","file":"/scratch/wt/tests/Browser/AlphaTest.php","line":5}]}'
RC=0; OUT=$(FAIL_TEXT="$PAO" STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "a pao failure line should rerun and merge, got $RC: $(cat "$TMP/err")"
[ "$(sed -n '2,$p' "$BROWSER_LOG" | sort | tr '\n' ' ')" = "tests/Browser/AlphaTest.php tests/Browser/BetaTest.php " ] \
  || fail "pao rerun must cover each Browser file once, got: $(cat "$BROWSER_LOG")"
[ "$(echo "$OUT" | grep -c '^flaky: ')" -eq 2 ] || fail "one flaky: line per pao file, got: $OUT"
teardown

# 34c2 — a failure that maps to no Browser test file (here a Unit test in the
#        Browser command's output) is never rerun, so nothing is: exit 2, the
#        failure is named, and no "rebase pass" line, since a rebase fixes nothing.
flaky_setup
PAO='{"tool":"pest","result":"failed","failed":2,"failures":[{"test":"P\\Tests\\Browser\\AlphaTest::it works","file":"/scratch/wt/tests/Browser/AlphaTest.php","line":3},{"test":"P\\Tests\\Unit\\UnitTest::it adds","file":"/scratch/wt/tests/Unit/UnitTest.php","line":3}]}'
RC=0; FAIL_TEXT="$PAO" STUB_OID="$SHA" gate --expect-head "$SHA" >"$TMP/out" 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a pao failure that maps to no Browser file"
[ "$(runs)" -eq 1 ] || fail "an unmapped failure must stop the rerun, got: $(cat "$BROWSER_LOG")"
grep -q 'flaky rerun: 1 of 2 failures name no test file; no rerun' "$TMP/err" || fail "34c2 count line, got: $(cat "$TMP/err")"
grep -qF 'flaky rerun: no test file for: P\Tests\Unit\UnitTest::it adds' "$TMP/err" || fail "34c2 must name the failure, got: $(cat "$TMP/err")"
grep -q 'rebase pass' "$TMP/err" && fail "a failed Browser run is not a rebase pass, got: $(cat "$TMP/err")"
grep -q 'send it back to Build' "$TMP/err" || fail "34c2 still bounces to Build, got: $(cat "$TMP/err")"
teardown

# 34c2b — Pest text: an unmapped FAILED line is named, and a FAILED string
#         that is not at a line start (an assertion message, a page dump) can
#         not stand in for it, even when the counts would then match.
flaky_setup
RC=0; FAIL_TEXT=$'  FAILED  Tests\\Browser\\AlphaTest > it opens\n  FAILED  Tests\\Unit\\UnitTest > it adds\n  Expected "FAILED  Tests\\Browser\\BetaTest" in the page\n  Tests:    2 failed, 20 passed' \
  STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "Pest text with an unmapped failure"
[ "$(runs)" -eq 1 ] || fail "34c2b must not rerun, got: $(cat "$BROWSER_LOG")"
grep -qF 'flaky rerun: no test file for: Tests\Unit\UnitTest' "$TMP/err" || fail "34c2b must name the Pest failure, got: $(cat "$TMP/err")"
teardown

# 34c2c — a trace frame under tests/Browser/ that is not a test file (a page
#         helper) maps nothing: a rerun of it would run no test.
flaky_setup
mkdir -p "$TMP/tests/Browser/Support"; echo '<?php // helper' > "$TMP/tests/Browser/Support/Page.php"
git -C "$TMP" add tests; git -C "$TMP" -c user.email=t@t -c user.name=t commit -q -m helper
git -C "$TMP" push -q origin staging; git -C "$TMP" checkout -q feat
git -C "$TMP" -c user.email=t@t -c user.name=t merge -q --no-edit staging; git -C "$TMP" push -q origin feat
git -C "$TMP" checkout -q staging; SHA=$(git -C "$TMP" rev-parse feat)
PAO='{"result":"failed","failed":1,"failures":[{"test":"P\\Tests\\Unit\\HelperTest::it","file":"/w/vendor/x/E.php","line":4,"trace":["/w/vendor/x/E.php:4","/w/tests/Browser/Support/Page.php:9"]}]}'
RC=0; FAIL_TEXT="$PAO" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a trace that hits a Browser helper"
[ "$(runs)" -eq 1 ] || fail "34c2c must not rerun, got: $(cat "$BROWSER_LOG")"
teardown

# 34c3 — a failure whose .test names no Browser class still maps through its
#        first .trace frame under tests/Browser/, then through .file.
flaky_setup
PAO='{"result":"failed","failed":2,"failures":[{"test":"closure","file":"/w/vendor/x/Exception.php","line":4,"trace":["/w/vendor/x/Exception.php:4","/w/tests/Browser/AlphaTest.php:12"]},{"test":"closure","file":"/w/tests/Browser/BetaTest.php","line":7}]}'
RC=0; OUT=$(FAIL_TEXT="$PAO" STUB_OID="$SHA" gate --expect-head "$SHA" 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "trace and file mapping should rerun and merge, got $RC: $(cat "$TMP/err")"
[ "$(sed -n '2,$p' "$BROWSER_LOG" | sort | tr '\n' ' ')" = "tests/Browser/AlphaTest.php tests/Browser/BetaTest.php " ] \
  || fail "34c3 reruns the trace and .file tests, got: $(cat "$BROWSER_LOG")"
teardown

# 34c4 — pao reports more failures than it lists: the missing ones were never
#        read, so no rerun.
flaky_setup
PAO='{"result":"failed","failed":3,"failures":[{"test":"P\\Tests\\Browser\\AlphaTest::it works","file":"/w/tests/Browser/AlphaTest.php","line":3}]}'
RC=0; FAIL_TEXT="$PAO" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a pao count above its list"
[ "$(runs)" -eq 1 ] || fail "34c4 must not rerun, got: $(cat "$BROWSER_LOG")"
grep -q 'flaky rerun: 2 of 3 failures name no test file; no rerun' "$TMP/err" || fail "34c4 reason, got: $(cat "$TMP/err")"
teardown

# 34c5 — Pest text with FAILED lines but no `Tests:` summary has no failure
#        count: no rerun.
flaky_setup
RC=0; FAIL_TEXT=$'  FAILED  Tests\\Browser\\AlphaTest > it opens the menu' STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "Pest text without a summary"
[ "$(runs)" -eq 1 ] || fail "34c5 must not rerun, got: $(cat "$BROWSER_LOG")"
grep -q 'flaky rerun: the output gives no failure count; no rerun' "$TMP/err" || fail "34c5 reason, got: $(cat "$TMP/err")"
teardown

# 34c6 — a failed command the Flaky rerun does not match keeps the rebase-pass line.
flaky_setup
jq '.verify_commands = ["FAIL_TESTS=AlphaTest unit.sh"]' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "a failed non-Browser command"
grep -q 'the branch is stale against staging — send it back to Build for a rebase pass' "$TMP/err" \
  || fail "34c6 keeps the rebase-pass line, got: $(cat "$TMP/err")"
teardown

# 34d — wusm-elentra-1x-api PR #1599, 2026-12-10: pao reported 5 failures in 4
#       files, but a Pest Browser assertion's `.file` is the vendor exception
#       class. Only 1 file was read, rerun and passed; 4 failed files were never
#       rerun and the PR merged. Each failure now maps through its `.test` class,
#       so 4 files are over max_files 2: exit 2, no rerun.
flaky_setup
for t in SideNavBookmarksTest Me/Exams/ExamExamsTest Smoke/AllSectionsSmokeTest Smoke/SpaSmokeTest; do
  mkdir -p "$TMP/tests/Browser/$(dirname "$t")"; echo "<?php // $t" > "$TMP/tests/Browser/$t.php"
done
git -C "$TMP" add tests; git -C "$TMP" -c user.email=t@t -c user.name=t commit -q -m more-tests
git -C "$TMP" push -q origin staging; git -C "$TMP" checkout -q feat
git -C "$TMP" -c user.email=t@t -c user.name=t merge -q --no-edit staging; git -C "$TMP" push -q origin feat
git -C "$TMP" checkout -q staging; SHA=$(git -C "$TMP" rev-parse feat)
V='/w/vendor/pestphp/pest-plugin-browser/src/Exceptions/ExpectationFailedException.php'
vf() {  # $1 = test class under Tests\Browser (backslashes), $2 = its path under tests/Browser
  printf '{"test":"P\\\\Tests\\\\Browser\\\\%s::it works","file":"%s","line":40,"message":"x","trace":["%s:40","/w/tests/Browser/%s.php:12"]}' "$1" "$V" "$V" "$2"
}
PAO="{\"result\":\"failed\",\"tests\":292,\"passed\":285,\"failed\":5,\"failures\":[$(vf SideNavBookmarksTest SideNavBookmarksTest),$(vf SideNavBookmarksTest SideNavBookmarksTest),$(vf 'Me\\\\Exams\\\\ExamExamsTest' Me/Exams/ExamExamsTest),$(vf 'Smoke\\\\AllSectionsSmokeTest' Smoke/AllSectionsSmokeTest),{\"test\":\"P\\\\Tests\\\\Browser\\\\Smoke\\\\SpaSmokeTest::it loads\",\"file\":\"/w/tests/Browser/Smoke/SpaSmokeTest.php\",\"line\":9,\"message\":\"x\"}]}"
echo "$PAO" | jq -e '.failures | length == 5' >/dev/null || fail "34d fixture is not valid pao JSON"
RC=0; FAIL_TEXT="$PAO" STUB_OID="$SHA" gate --expect-head "$SHA" >"$TMP/out" 2>"$TMP/err" || RC=$?
no_merge_exit2 "$RC" "pao failures in 4 files"
[ "$(runs)" -eq 1 ] || fail "4 failed files are over max_files: no rerun, got: $(cat "$BROWSER_LOG")"
grep -q 'flaky rerun: 4 test files failed (max_files 2); no rerun' "$TMP/err" || fail "34d must name 4 files, got: $(cat "$TMP/err")"
teardown

# 35 — flaky-tests.jsonl survives the 14-day prune of gate-*.log.
flaky_setup
touch -t 202001010000 "$TMP/$INFLIGHT_REL/flaky-tests.jsonl" "$TMP/$INFLIGHT_REL/gate-9-abcdef0.log"
FAIL_TESTS="" STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>&1 || true
[ -f "$TMP/$INFLIGHT_REL/flaky-tests.jsonl" ] || fail "flaky-tests.jsonl must survive the prune"
[ ! -f "$TMP/$INFLIGHT_REL/gate-9-abcdef0.log" ] || fail "an old gate log is still pruned"
teardown

# 36 — a bad flaky_rerun config is a usage error (64), before the lock.
for bad in '{"max_files": 0}' '{"max_files": "two"}' '{"match": "("}' '{"rerun": "{cmd}"}'; do
  flaky_setup
  jq --argjson v "$bad" '.merge_gate = {flaky_rerun: $v}' "$TMP/c.json" > "$TMP/f.json" && mv "$TMP/f.json" "$TMP/c.json"
  RC=0; STUB_OID="$SHA" gate --expect-head "$SHA" >/dev/null 2>&1 || RC=$?
  [ "$RC" -eq 64 ] || fail "flaky_rerun=$bad should exit 64, got $RC"
  teardown
done

echo "PASS: test-merge-gate.sh (merge, policy and approval scenarios)"
