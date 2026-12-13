#!/usr/bin/env bash
# Tests scripts/super-review-file-refactor.sh. Deterministic, no network: `gh`
# is a stub on PATH. Covers arg validation, fingerprint dedupe, Backlog
# placement, and the guarantee that board failures never fail the script —
# a mergeable PR must not be stranded because a card would not place.
#
#   bash tests/test-file-refactor.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/super-review-file-refactor.sh"
WORK="$(mktemp -d)"
export SB_GITHUB_RETRY_DELAY=0 SB_GITHUB_HALT_FILE="$WORK/halt.json"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
lacks() { case "$2" in *"$3"*) bad "$1" "no: $3" "found it" ;; *) ok "$1" ;; esac; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "contains: $3" "$2" ;; esac; }

cat > "$WORK/config.json" <<'JSON'
{"version":1,"project":{"owner":"acme","title":"Board","number":7},
 "variant":"full","repo":{"path":".","remote":"https://github.com/acme/app.git"}}
JSON

# The Reviewer's part of the ticket format (writing-standard.md § 3).
printf '## Problem\nShallow module: interface nearly as complex as implementation.\n\n## Context\n- **Where:** `src/order-intake.ts`\n\n## Fix\nDeepen OrderIntake behind one entry point.\n' > "$WORK/body.md"

# ── gh stub. Behaviour switches on env so each case stays declarative.
#   DEDUPE_HIT   — issue number the fingerprint search should return ("" = none)
#   STATUS_OPTS  — Status option names the board exposes
#   FAIL_ITEMADD — non-empty makes `project item-add` fail
#   ITEMADD_EXISTS — item-add answers "Content already exists" and exits 1
#   ON_BOARD      — the issue's projectItems lookup finds it on this project
#   FAIL_LOOKUP   — the projectItems lookup fails
#   ON_BOARD_FROM — the lookup finds it only from this read on (GitHub lagging)
#   STATUS_NOW    — the found item's Status ("" = none)
#   FAIL_EDIT     — `project item-edit` fails
cat > "$WORK/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 ${2:-}" in
  "repo view") echo "acme/app" ;;
  "api graphql") case "$*" in *projectItems*)
      [ -z "${FAIL_LOOKUP:-}" ] || { echo "HTTP 502" >&2; exit 1; }
      n=$(( $(cat "$GH_LOG.lookups" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$GH_LOG.lookups"
      status=null; [ -z "${STATUS_NOW:-}" ] || status="{\"name\":\"${STATUS_NOW}\"}"
      nodes='{"id":"PVTI_other","project":{"id":"PVT_other"},"fieldValueByName":{"name":"Done"}}'
      if [ -n "${ON_BOARD:-}" ] && [ "$n" -ge "${ON_BOARD_FROM:-1}" ]; then
        nodes="${nodes},{\"id\":\"PVTI_found\",\"project\":{\"id\":\"PVT_stub\"},\"fieldValueByName\":${status}}"
      fi
      echo "{\"data\":{\"resource\":{\"projectItems\":{\"nodes\":[${nodes}]}}}}"; exit 0 ;; esac
    [ -z "${FAIL_DEDUPE:-}" ] || exit 1;
    if [ -n "${DEDUPE_HIT:-}" ]; then
      hits=$(jq -n --argjson n "$DEDUPE_HIT" '[{number:$n,state:"OPEN",body:"imports|tc-1|silent-drop OrderIntake|shallow outage|test"}]')
    else hits='[]'; fi
    echo "$hits" | jq '[{data:{repository:{issues:{totalCount:length,pageInfo:{hasNextPage:false,endCursor:null},nodes:.}}}}]' ;;
  "issue comment") [ -z "${FAIL_COMMENT:-}" ] || exit 1; exit 0 ;;
  "issue create")
    # Keep the rendered body. The command log holds a temp path, not its
    # contents, so without this a test cannot see what was actually filed.
    prev=""
    for a in "$@"; do
      [ "$prev" = "--body-file" ] && [ -r "$a" ] && cat "$a" > "$BODY_LOG"
      prev="$a"
    done
    echo "https://github.com/acme/app/issues/412" ;;
  "label create")  exit 0 ;;
  "project item-add")
    [ -n "${FAIL_ITEMADD:-}" ] && exit 1
    [ -n "${ITEMADD_EXISTS:-}" ] && { echo "GraphQL: Content already exists in this project (addProjectV2ItemById)" >&2; exit 1; }
    echo "PVTI_stub" ;;
  "project view")  [ -z "${FAIL_VIEW:-}" ] || { echo "HTTP 502" >&2; exit 1; }; echo "PVT_stub" ;;
  "project field-list")
    OPTS=""
    for encoded in ${STATUS_OPTS:-Backlog Ready Done}; do
      name=$(echo "$encoded" | tr '_' ' ')
      OPTS="${OPTS}{\"id\":\"opt_${encoded}\",\"name\":\"${name}\"},"
    done
    echo "{\"fields\":[{\"id\":\"FLD_status\",\"name\":\"Status\",\"options\":[${OPTS%,}]}]}" ;;
  "project item-edit") [ -z "${FAIL_EDIT:-}" ] || exit 1; exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$WORK/gh"
export PATH="$WORK:$PATH"
export GH_LOG="$WORK/gh.log"
BODY_LOG="$WORK/body.filed"
export BODY_LOG

run() { : > "$GH_LOG"; rm -f "$GH_LOG.lookups"; "$SCRIPT" "$@" 2>"$WORK/err"; }

echo "── arg validation"
DEDUPE_HIT="" run --config "$WORK/config.json" --title T --body-file "$WORK/body.md" >/dev/null
is "fingerprint required" 64 "$( DEDUPE_HIT="" "$SCRIPT" --config "$WORK/config.json" --title T --body-file "$WORK/body.md" >/dev/null 2>&1; echo $? )"
is "title required"       64 "$( DEDUPE_HIT="" "$SCRIPT" --config "$WORK/config.json" --fingerprint f --body-file "$WORK/body.md" >/dev/null 2>&1; echo $? )"
is "config must exist"    66 "$( DEDUPE_HIT="" "$SCRIPT" --config /nope.json --title T --fingerprint f --body-file "$WORK/body.md" >/dev/null 2>&1; echo $? )"
is "body-file must exist" 66 "$( DEDUPE_HIT="" "$SCRIPT" --config "$WORK/config.json" --title T --fingerprint f --body-file /nope.md >/dev/null 2>&1; echo $? )"
is "strength is an enum"  64 "$( DEDUPE_HIT="" "$SCRIPT" --config "$WORK/config.json" --title T --fingerprint f --body-file "$WORK/body.md" --strength huge >/dev/null 2>&1; echo $? )"

echo "── happy path"
OUT=$(DEDUPE_HIT="" run --config "$WORK/config.json" --title "OrderIntake is shallow" \
  --body-file "$WORK/body.md" --fingerprint "OrderIntake|shallow" --files "src/a.ts,src/b.ts" \
  --strength strong --pr 99)
is  "returns the new issue number" "412" "$OUT"
has "files render as a list"       "$(cat "$GH_LOG")" "issue create"
has "lands in Backlog, not Ready"  "$(cat "$GH_LOG")" "opt_Backlog"
has "labels the source"            "$(cat "$GH_LOG")" "source:review"
has "labels the strength"          "$(cat "$GH_LOG")" "strength:strong"
has "title in ticket format"       "$(cat "$GH_LOG")" "♻️ [refactor] orderintake: OrderIntake is shallow"

echo "── a pre-formatted title is not prefixed twice (#65)"
title_of() { grep '^issue create' "$GH_LOG" | sed -E 's/.*--title (.*) --body-file.*/\1/'; }
for case in "♻️ [refactor] images: one image-with-fallback component|♻️ [refactor] orderintake: one image-with-fallback component" \
            "🐛 [bug] people: buttons squeeze names|♻️ [refactor] orderintake: buttons squeeze names" \
            "Map [x] fields: keep order|♻️ [refactor] orderintake: Map [x] fields: keep order" \
            "drop the web root-path fallbacks: after the move|♻️ [refactor] orderintake: drop the web root-path fallbacks: after the move"; do
  DEDUPE_HIT="" run --config "$WORK/config.json" --title "${case%%|*}" \
    --body-file "$WORK/body.md" --fingerprint "OrderIntake|title-${#case}" >/dev/null
  is "title: ${case%%|*}" "${case#*|}" "$(title_of)"
done
printf 'just a note\n' > "$WORK/nosections.md"
is "refuses a body without Problem/Context/Fix" 66 "$( DEDUPE_HIT="" "$SCRIPT" --config "$WORK/config.json" --title T --fingerprint f --body-file "$WORK/nosections.md" >/dev/null 2>&1; echo $? )"

echo "── dedupe"
OUT=$(ON_BOARD=1 STATUS_NOW=Backlog DEDUPE_HIT="301" run --config "$WORK/config.json" --title "Seen before" \
  --body-file "$WORK/body.md" --fingerprint "OrderIntake|shallow" --pr 99)
is  "returns the existing issue" "301" "$OUT"
has "comments instead of creating" "$(cat "$GH_LOG")" "issue comment 301"
case "$(cat "$GH_LOG")" in
  *"issue create"*) bad "no duplicate card created" "no 'issue create'" "found one" ;;
  *) ok "no duplicate card created" ;;
esac

echo "── the two machine-read sections, and where the card lands"

# A card filed mid-wave by an agent is the one most likely to arrive without a
# `## Blocked by` section or acceptance criteria. Six did on 2026-08-21 and every
# one had to be completed by hand before the loop could pick it up.

# 1 — a bare note gains BOTH sections, and lands in the holding column. `Ready`
#     feeds the Builder lane, and a card nobody wrote criteria for is not
#     buildable no matter how good the prose is.
printf '## Problem\nThe Window rule is written twice.\n\n## Context\n- **Where:** `src/window.ts`\n\n## Fix\nOne rule.\n' > "$WORK/bare.md"
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Backlog Ready Done" run --config "$WORK/config.json" \
  --title "Bare note" --body-file "$WORK/bare.md" --fingerprint "bare|note")
has "appends Blocked by when absent"      "$(cat "$BODY_LOG")" "## Blocked by"
has "states None explicitly"              "$(cat "$BODY_LOG")" "- None."
has "appends a criteria placeholder"      "$(cat "$BODY_LOG")" "## Acceptance Criteria"
has "appends a Risk line"                 "$(cat "$BODY_LOG")" "## Risk"
has "sends a bare note to the holding column" "$(cat "$GH_LOG")" "opt_Backlog"

# 2 — a card that already carries criteria is buildable, so it goes straight to
#     Ready and the next wave takes it.
printf '## Problem\nBody.\n\n## Context\n- **Where:** `src/x.ts`\n\n## Fix\nOne.\n\n## Acceptance Criteria\n\n- [ ] one real thing\n\n## Risk\n🟢 **Low** · one file.\n\n## Blocked by\n\n- None.\n' > "$WORK/full.md"
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Backlog Ready Done" run --config "$WORK/config.json" \
  --title "Complete card" --body-file "$WORK/full.md" --fingerprint "full|card")
has "a card with criteria lands in Ready" "$(cat "$GH_LOG")" "opt_Ready"
case "$(grep -c '## Blocked by' "$BODY_LOG")" in
  1) ok "does not duplicate a section the caller wrote" ;;
  *) bad "does not duplicate a section the caller wrote" "1" "$(grep -c '## Blocked by' "$BODY_LOG")" ;;
esac

# 3 — THE ONE THAT MATTERS. The fallback chain degrades DOWNWARD in commitment.
#     A holding-column request on a board with no holding column must never land
#     in Ready: that would build a note nobody graded. Briefly it did.
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Ready Done" run --config "$WORK/config.json" \
  --title "No holding column" --body-file "$WORK/bare.md" --fingerprint "no|holding")
case "$(cat "$GH_LOG")" in
  *opt_Ready*) bad "a bare note must never fall back into Ready" "no opt_Ready" "found it" ;;
  *) ok "a bare note never falls back into Ready" ;;
esac

echo "── --kind review-finding: a Pre-existing finding (ADR-0009)"
is "kind is an enum" 64 "$( DEDUPE_HIT="" "$SCRIPT" --config "$WORK/config.json" --title T --fingerprint f --body-file "$WORK/body.md" --kind chore >/dev/null 2>&1; echo $? )"
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Backlog Ready Done" run --config "$WORK/config.json" --kind review-finding \
  --title "old helper divides by zero" --body-file "$WORK/full.md" --fingerprint "src/util.py|Bug|divides-by-zero" --pr 99)
is  "returns the new issue number"              "412" "$OUT"
has "lands in Backlog even with criteria"       "$(cat "$GH_LOG")" "opt_Backlog"
case "$(cat "$GH_LOG")" in
  *opt_Ready*) bad "a review finding never lands in Ready" "no opt_Ready" "found it" ;;
  *) ok "a review finding never lands in Ready" ;;
esac
has "labels only bug:review-finding"            "$(grep '^issue create' "$GH_LOG")" "--label bug:review-finding"
case "$(grep '^issue create' "$GH_LOG")" in
  *refactor*|*source:review*|*strength:*) bad "carries no refactor labels" "only bug:review-finding" "$(grep '^issue create' "$GH_LOG")" ;;
  *) ok "carries no refactor labels" ;;
esac
has "bug title"                                 "$(grep '^issue create' "$GH_LOG")" "🐛 [bug] src/util.py: old helper divides by zero"
has "cites the PR"                              "$(cat "$BODY_LOG")" "**Spotted reviewing:** #99"
has "says it was there before the PR"           "$(cat "$BODY_LOG")" "Pre-existing finding"
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Backlog Ready Done" run --config "$WORK/config.json" --kind review-finding \
  --column Ready --title "forced" --body-file "$WORK/full.md" --fingerprint "f|forced")
is "--column cannot send a review finding to Ready" 64 "$?"
DEDUPE_HIT="" run --config "$WORK/config.json" --kind review-finding --title "spaced" \
  --body-file "$WORK/full.md" --fingerprint "src/a.py|Verification miss|x" >/dev/null
is "a review-finding fingerprint with a space is refused" 64 "$?"
case "$(cat "$GH_LOG")" in *"issue create"*) bad "a refused fingerprint files nothing" "no create" "created" ;; *) ok "a refused fingerprint files nothing" ;; esac

echo "── degradation (must never fail the review)"
# A board with NO holding column at all: warn loudly, because a status-less card
# sits in a No Status group nobody opens. Observed for real on 2026-08-20, where
# every reviewer-filed card vanished this way.
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Ready Done" run --config "$WORK/config.json" --title "No backlog column" \
  --body-file "$WORK/body.md" --fingerprint "X|y")
is  "still returns the issue number" "412" "$OUT"
has "warns about the missing column" "$(cat "$WORK/err")" "none of the usual aliases"
has "says what the consequence is"   "$(cat "$WORK/err")" "will not appear in any column"

# A board that calls its holding column `Todo` rather than `Backlog` must still
# receive the card. This is the finfluencer board's exact shape.
OUT=$(DEDUPE_HIT="" STATUS_OPTS="Todo Ready Done" run --config "$WORK/config.json" --title "Todo board" \
  --body-file "$WORK/body.md" --fingerprint "X|z")
is  "files onto a Todo-column board" "412" "$OUT"
has "reports the alias it used"      "$(cat "$WORK/err")" "filed #412 into 'Todo'"
case "$(cat "$WORK/err")" in
  *"NO status"*) bad "alias board must not warn about no status" "no warning" "warned" ;;
  *) ok "alias board places the card properly" ;;
esac

# Multi-word option names must stay intact while walking the fallback list.
OUT=$(DEDUPE_HIT="" STATUS_OPTS="To_do Ready Done" run --config "$WORK/config.json" --title "To do board" \
  --body-file "$WORK/body.md" --fingerprint "X|to-do")
has "files onto a To do-column board" "$(cat "$GH_LOG")" "opt_To_do"
has "reports the multi-word alias intact" "$(cat "$WORK/err")" "filed #412 into 'To do'"

OUT=$(DEDUPE_HIT="" FAIL_ITEMADD=1 run --config "$WORK/config.json" --title "Board down" \
  --body-file "$WORK/body.md" --fingerprint "X|z")
is  "survives a board failure" "412" "$OUT"
has "warns about placement"    "$(cat "$SB_GITHUB_HALT_FILE")" "is not Placed"

echo "── required-read and uncertain-write failure"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(FAIL_DEDUPE=1 run --config "$WORK/config.json" --title "Read outage" --body-file "$WORK/body.md" --fingerprint "outage|test"); RC=$?
is "three failed dedupe reads halt" 79 "$RC"
case "$(cat "$GH_LOG")" in *"issue create"*|*"issue comment"*) bad "unreadable dedupe never writes" "no writes" "write attempted" ;; *) ok "unreadable dedupe never writes" ;; esac
is "three dedupe attempts" 3 "$(grep -c '^api graphql' "$GH_LOG")"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(ON_BOARD=1 STATUS_NOW=Backlog FAIL_COMMENT=1 DEDUPE_HIT=301 run --config "$WORK/config.json" --title "Write outage" --body-file "$WORK/body.md" --fingerprint "outage|test"); RC=$?
is "uncertain comment outcome halts" 79 "$RC"
is "comment is attempted once" 1 "$(grep -c '^issue comment' "$GH_LOG")"
is "failed comment does not report success ID" "" "$OUT"

echo "── item-add says already exists: the board lookup decides (keystone-api #1901, #1937)"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(DEDUPE_HIT="" ITEMADD_EXISTS=1 ON_BOARD=1 run --config "$WORK/config.json" --title "Raced auto-add" \
  --body-file "$WORK/body.md" --fingerprint "race|found"); RC=$?
is  "already on the board continues" 0 "$RC"
is  "returns the issue" "412" "$OUT"
has "sets Status on this project's item" "$(cat "$GH_LOG")" "project item-edit --id PVTI_found"
is  "no halt written" "no" "$([ -e "$SB_GITHUB_HALT_FILE" ] && echo yes || echo no)"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(DEDUPE_HIT="" ITEMADD_EXISTS=1 run --config "$WORK/config.json" --title "Not there" \
  --body-file "$WORK/body.md" --fingerprint "race|missing"); RC=$?
is  "not on this project still halts" 79 "$RC"
has "halt keeps the reconcile reason" "$(cat "$SB_GITHUB_HALT_FILE" 2>/dev/null)" "is not Placed"
case "$(cat "$GH_LOG")" in *"item-edit"*) bad "never sets Status on another project's item" "no item-edit" "item-edit" ;; *) ok "never sets Status on another project's item" ;; esac
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(DEDUPE_HIT="" ITEMADD_EXISTS=1 FAIL_LOOKUP=1 run --config "$WORK/config.json" --title "Lookup down" \
  --body-file "$WORK/body.md" --fingerprint "race|lookup"); RC=$?
is  "failed lookup halts" 79 "$RC"
is  "halt file written" "yes" "$([ -e "$SB_GITHUB_HALT_FILE" ] && echo yes || echo no)"
rm -f "$SB_GITHUB_HALT_FILE"

echo "── Placed: lag, Status read-back, an existing Status, the halt, and an unfinished filing"
halt_kind() { jq -r '.operation.kind // "null"' "$SB_GITHUB_HALT_FILE" 2>/dev/null || echo none; }
file() { DEDUPE_HIT="${DEDUPE_HIT:-}" run --config "$WORK/config.json" --title "$1" --body-file "$WORK/body.md" --fingerprint "placed|$1"; }
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(ITEMADD_EXISTS=1 ON_BOARD=1 ON_BOARD_FROM=3 file lag); RC=$?
is  "a lookup that trails the auto-add is read again" 0 "$RC"
is  "three reads, the last one hits" 3 "$(cat "$GH_LOG.lookups")"
has "then Status is set on the found item" "$(cat "$GH_LOG")" "project item-edit --id PVTI_found"
OUT=$(ITEMADD_EXISTS=1 ON_BOARD=1 STATUS_NOW=Building file has-status); RC=$?
is    "an item that already has a Status is Placed" 0 "$RC"
lacks "it is never moved"           "$(cat "$GH_LOG")" "item-edit"
OUT=$(FAIL_EDIT=1 ON_BOARD=1 STATUS_NOW=Backlog file edit-landed); RC=$?
is  "a failed Status write that landed carries on" 0 "$RC"
is  "no halt when the read-back matches" "none" "$(halt_kind)"
is  "the Status write is not repeated" 1 "$(grep -c '^project item-edit' "$GH_LOG")"
OUT=$(FAIL_EDIT=1 ON_BOARD=1 file edit-lost); RC=$?
is  "a failed Status write that did not land halts" 79 "$RC"
is  "as a Placement halt" "placed" "$(halt_kind)"
has "the halt names the place command" "$(jq -r .reason "$SB_GITHUB_HALT_FILE")" "super-board-project-item.sh place --url https://github.com/acme/app/issues/412 --owner acme --number 7 --column \"Backlog\""
has "and the resume line" "$(cat "$SB_GITHUB_HALT_FILE")" "super-board-github-read.py --resume"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(ITEMADD_EXISTS=1 file absent); RC=$?
is  "not on the project halts as a Placement halt" "placed" "$(halt_kind)"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(ITEMADD_EXISTS=1 FAIL_LOOKUP=1 file lookup-down); RC=$?
is  "a failed lookup halts as a Placement halt" "placed" "$(halt_kind)"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(FAIL_VIEW=1 file board-down); RC=$?
is    "an unreadable board halts" 79 "$RC"
lacks "before anything is filed" "$(cat "$GH_LOG")" "issue create"
rm -f "$SB_GITHUB_HALT_FILE"
OUT=$(DEDUPE_HIT=301 run --config "$WORK/config.json" --title "Unfinished" --body-file "$WORK/body.md" --fingerprint "OrderIntake|shallow"); RC=$?
is    "a re-run finishes an unfinished filing" 0 "$RC"
is    "and returns the existing issue" "301" "$OUT"
has   "it adds the existing issue to the board" "$(cat "$GH_LOG")" "--url https://github.com/acme/app/issues/301"
lacks "with no sighting comment" "$(cat "$GH_LOG")" "issue comment"
lacks "and no new issue" "$(cat "$GH_LOG")" "issue create"
rm -f "$SB_GITHUB_HALT_FILE"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
