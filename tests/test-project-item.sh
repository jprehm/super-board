#!/usr/bin/env bash
# Tests the `place` command of scripts/super-board-project-item.sh: the Operator's
# step after a Placement halt. Deterministic, no network: `gh` is a stub on PATH.
#
#   bash tests/test-project-item.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/super-board-project-item.sh"
WORK="$(mktemp -d)"
export SB_GITHUB_RETRY_DELAY=0 SB_GITHUB_HALT_FILE="$WORK/halt.json"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "contains: $3" "$2" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1" "no: $3" "found it" ;; *) ok "$1" ;; esac; }

# ── gh stub
#   ON_BOARD   — the issue is on project PVT_stub
#   STATUS_NOW — its Status ("" = none)
#   FAIL_ADD   — item-add fails with "already exists"
cat > "$WORK/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 ${2:-}" in
  "api graphql")
    status=null; [ -z "${STATUS_NOW:-}" ] || status="{\"name\":\"${STATUS_NOW}\"}"
    nodes=''; [ -z "${ON_BOARD:-}" ] || nodes="{\"id\":\"PVTI_found\",\"project\":{\"id\":\"PVT_stub\"},\"fieldValueByName\":${status}}"
    echo "{\"data\":{\"resource\":{\"projectItems\":{\"nodes\":[${nodes}]}}}}" ;;
  "project view") echo "PVT_stub" ;;
  "project field-list")
    echo '{"fields":[{"id":"FLD_status","name":"Status","options":[{"id":"opt_Backlog","name":"Backlog"},{"id":"opt_Ready","name":"Ready"}]}]}' ;;
  "project item-add")
    [ -z "${FAIL_ADD:-}" ] || { echo "GraphQL: Content already exists in this project" >&2; exit 1; }
    echo "PVTI_new" ;;
  "project item-edit") exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$WORK/gh"
export PATH="$WORK:$PATH" GH_LOG="$WORK/gh.log"

URL=https://github.com/acme/app/issues/412
place() { : > "$GH_LOG"; rm -f "$SB_GITHUB_HALT_FILE"; "$SCRIPT" place --url "$URL" --owner acme --number 7 "$@" 2>"$WORK/err"; }

echo "── place"
OUT=$(place --column Backlog); RC=$?
is  "an issue not on the board is Placed" 0 "$RC"
has "it is added" "$(cat "$GH_LOG")" "project item-add 7 --owner acme --url $URL"
has "and given the column" "$(cat "$GH_LOG")" "project item-edit --id PVTI_new --project-id PVT_stub --field-id FLD_status --single-select-option-id opt_Backlog"
has "and says so" "$OUT" "Placed: $URL"

OUT=$(ON_BOARD=1 place --column Backlog); RC=$?
is  "an issue on the board with no Status is Placed" 0 "$RC"
has "Status is set on its item" "$(cat "$GH_LOG")" "project item-edit --id PVTI_found"

OUT=$(ON_BOARD=1 STATUS_NOW=Ready place --column Backlog); RC=$?
is    "an issue that is already Placed is left alone" 0 "$RC"
lacks "no add"  "$(cat "$GH_LOG")" "item-add"
lacks "no move" "$(cat "$GH_LOG")" "item-edit"

OUT=$(FAIL_ADD=1 place --column Backlog); RC=$?
is "an issue it cannot confirm Placed fails" 1 "$RC"
is "and writes no halt: the Operator is already on it" "no" "$([ -e "$SB_GITHUB_HALT_FILE" ] && echo yes || echo no)"

is "an unknown column is refused" 64 "$(place --column Nope >/dev/null 2>&1; echo $?)"
is "a missing argument is refused" 64 "$("$SCRIPT" place --url "$URL" >/dev/null 2>&1; echo $?)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
