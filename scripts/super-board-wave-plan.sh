#!/usr/bin/env bash
# super-board-wave-plan.sh — compute the next workflow-backend wave from board state.
# Read-only: no gh writes, no locks. The orchestrator owns every mutation; this
# script only says what the next wave should contain and what should be swept.
#
# WAVE SHAPE (changed 2026-08-20 — see "why" below)
#
# A wave is no longer a fixed number of slots. It is:
#
#   every Ready card whose `## Blocked by` list is fully closed,
#   plus every card already in flight in QA or Review,
#   minus anything already claimed by an assignee.
#
# Width therefore follows the dependency graph rather than a tuning knob. On a
# board with 19 free cards the wave is 19; on a board with 2 it is 2. The
# workflow runtime caps *concurrent* agents (min(16, cpus-2)) and queues the
# rest, so dispatching wide costs nothing and finishes sooner.
#
# WHY THE OLD FIXED CAP WAS WRONG, MEASURED. On a real board on 2026-08-20,
# `max_workers` was 7 and 23 of 32 Ready cards were waiting on an open blocker.
# A cap that does not look at dependencies spends its slots on cards that will
# hit their own preflight and park — so it throttled the free cards while doing
# nothing about the blocked ones. Filtering first and then not capping is
# strictly better: fewer wasted dispatches AND more real work per wave.
#
# `max_workers` is kept as a safety valve. Absent or 0 means unlimited, which is
# the default. Set it only to deliberately throttle a machine.
#
# THE BLOCKED SWEEP. `Blocked` used to be terminal: a card parked naming the
# issue it waited on, that issue later closed, and nothing ever read the note
# back. Cards sat until a human noticed — five of them did, on the board above.
# This script now reports, in `sweep`, every Blocked card whose blockers have all
# closed. The orchestrator moves them to Ready before launching, so they join the
# very next wave.
#
# FAIL SAFE ON AN UNREADABLE DEPENDENCY LINE. A card whose `## Blocked by`
# section cannot be parsed confidently is never treated as free. It is reported
# in `flag` so the orchestrator can comment on it, and it is left where it is.
# Guessing "runnable" is how a card gets built against a base branch that does
# not have what it needs. See super-board-deps.sh for what "unreadable" means and
# the three shapes that produce it.
#
# STRANDED BUILDING CARDS. No lane selects from Building: a Builder moves its card
# Ready → Building and on to QA in one lifecycle. A wave stopped (or crashed) in
# between leaves the card in Building, and nothing ever picks it up again. The
# planner runs only between waves, after the crash-recovery sweep has stripped
# leaked claims, so a Building card with no assignee has no live worker. It is
# reported in `stranded`; the orchestrator checks its branch and worktree and
# moves it back to Ready, keeping the branch.
#
# LABEL ROUTING (v3.0.0). One board shape for every project; a card's label picks
# its lane. Three labels: `qa`, `bug`, `feature`. A Ready card labelled `qa` skips
# the Builder and goes straight to the Tester (lane "qa"); every other Ready card,
# labelled or not, is built first (lane "build"). Each picked card carries `lane`
# and its `labels`. The old per-board `variant` is gone: a config still saying
# "qa-only" is refused (exit 65) until `super-board onboard` upgrades it, because
# reading it as "full" would start building on a board meant only for testing.
#
# OPEN-PR CAP AND HUMAN MERGES (fork F6; on only when the config has
# `max_open_prs`, 0 = no cap). The planner reads open PRs in the main and
# companion repos and the 100 newest PRs merged into `base_branch`, then:
# - counts board cards (not PRs) with an open PR in any column but Done, Blocked
#   and human-gated included, and admits fresh Ready cards (no PR yet) only while
#   that count is under the cap. Cards that already have a PR always run, first.
#   A PR belongs to card N when its head branch starts `issue-<N>-` (any repo) or,
#   in the main repo, its body closes #N. `openPrs` is {cap,count,room}; `capped`
#   the fresh Ready cards held back; `prQueue` the Blocked cards with an open PR.
# - `humanMerged`: Blocked, Review or QA cards with a merged main-repo PR on
#   `issue-<N>-` whose body closes #N, and no open PR left. `Closes #N` does
#   nothing for a PR into a non-default branch, so a hand-merged card stayed
#   Blocked with its issue open. `Refs #N` never counts.
# - `staleNeedsYou`: Done cards still labelled `needs-you`, with the PRs to unlabel.
# This script writes nothing; the orchestrator acts on the lists.
#
# HOSTS (fork F9; on only with --host). A Host is a machine running Board runs
# (ADR-0004). Cards are split between Hosts by the label `host:<name>`, any case.
# - `--host <name>` = multi-Host mode: plan, resume, refresh, strand and sweep only
#   cards labelled `host:<name>`; unlabelled and other Hosts' cards are ignored.
# - `--host <name> --takeover` = single-Host mode with labels: unlabelled and own
#   cards as without --host, plus Ready cards labelled for another Host. Each of those
#   that makes the final `cards` is listed in `relabel` (remove `from`, add `to`).
#   Other Hosts' Building/QA/Review cards go to `otherHost` (reason `other-host`),
#   never into `cards`; their Blocked cards are left alone.
# - `releaseClaims`: the Ready/Building/QA/Review cards whose bot_identity claim this
#   run's crash sweep may strip: own-labelled, plus unlabelled under --takeover. Every
#   Host shares one bot_identity, so the label is the only thing telling claims apart.
# - `doneHostLabels`: Done cards still wearing a `host:*` label, with the raw names
#   to remove. The open-PR cap, `prQueue` and `staleNeedsYou` stay board-wide.
# Without --host none of these keys appear and the output is unchanged.
#
# CARD HALTS (fork F12, keystone #808). A lane read that failed for that card only leaves
# `github-halt-card-<N>.json` (super-board-github-read.py --card-halts lists them).
# Such a card, in any column and claimed or not, is left out of `cards`, `sweep`,
# `stranded` and the rest, and listed in `flag` with `cardHalt: true` and the saved
# reason: a 🙋 for that card while the board runs on. `--resume --card <N>` clears it.
#
# Usage:
#   super-board-wave-plan.sh --config <config.json> [--items <project-items.json>]
#                            [--deps <deps.json>] [--prs <open-prs.json>]
#                            [--merged <merged-prs.json>]
#                            [--host <name> [--takeover]]
# Without --items, fetches live board state via super-board-card.sh items — the
# item-list shape for ~1 GraphQL point per 100 cards, where `gh project item-list`
# spends 101 per 100 (fieldValues x four nested connections).
# Without --deps, derives the graph via super-board-deps.sh. Pass --deps in tests
# to keep the script offline. --prs is an array of {repo, number, url,
# headRefName, body} (`repo` is "main" for the main repo); --merged an array of
# {number, url, headRefName, body, mergedAt, mergeCommit:{oid}}.
#
# Stdout:
#   { "cards": [ {"number":10,"status":"Review","title":"…","lane":"review","labels":[]} ],
#     "sweep": [ {"number":37,"title":"…","clearedBy":[32]} ],
#     "resume": [ {"number":51,"title":"…","approvedHead":"<40-hex sha>"} ],
#     "refreshApproval": [ {"number":52,"title":"…","why":"PR head changed after review"} ],
#     "flag":  [ {"number":82,"title":"…","why":"…"} ],
#     "stranded": [ {"number":44,"title":"…"} ],
#     "openPrs": {"cap":8,"count":9,"room":0}, "capped": 12,       (fork F6; null/0/[] when off)
#     "prQueue": [ {"number":303,"title":"…","prs":["https://…/pull/798"]} ],
#     "humanMerged": [ {"number":303,"title":"…","status":"Blocked","pr":"…","mergeCommit":"…","mergedAt":"…"} ],
#     "staleNeedsYou": [ {"number":561,"title":"…","prs":["…"]} ],
#     -- only with --host (fork F9):
#     "releaseClaims": [ {"number":4,"title":"…","status":"Review"} ],
#     "relabel": [ {"number":2,"title":"…","from":["host:b"],"to":"host:a"} ],     (takeover only)
#     "otherHost": [ {"number":5,"title":"…","status":"Review","labels":["host:b"],"reason":"other-host"} ],
#     "doneHostLabels": [ {"number":11,"title":"…","labels":["host:a"]} ] }
set -euo pipefail
# Fixed read commands (fork F3): a 404 or unknown field is a bug here, so it halts.
export SB_GITHUB_READ_STRICT=1

CONFIG=""; ITEMS_FILE=""; DEPS_FILE=""; PRS_FILE=""; MERGED_FILE=""; HOST=""; TAKEOVER=false
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2 ;;
    --items)  ITEMS_FILE="$2"; shift 2 ;;
    --deps)   DEPS_FILE="$2"; shift 2 ;;
    --prs)    PRS_FILE="$2"; shift 2 ;;
    --merged) MERGED_FILE="$2"; shift 2 ;;
    --host)   [ $# -ge 2 ] || { echo "--host needs a Host name" >&2; exit 64; }
              HOST="$2"; shift 2 ;;
    --takeover) TAKEOVER=true; shift ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done
# Fork F9. A Host name becomes a label (`host:<name>`), so keep it label-safe.
if [ -n "$HOST" ] && ! printf '%s' "$HOST" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$'; then
  echo "invalid Host name: ${HOST} (letters, digits, . _ -)" >&2; exit 64
fi
[ "$TAKEOVER" = false ] || [ -n "$HOST" ] || { echo "--takeover needs --host <name>" >&2; exit 64; }
HOST_MODE=""; [ -z "$HOST" ] || { [ "$TAKEOVER" = true ] && HOST_MODE=takeover || HOST_MODE=multi; }
HOST=$(printf '%s' "$HOST" | tr '[:upper:]' '[:lower:]')

[ -n "$CONFIG" ] && [ -e "$CONFIG" ] || { echo "config not found: ${CONFIG:-<unset>}" >&2; exit 66; }

# Read the config ONCE — $CONFIG may be a process substitution (test mode),
# which is a FIFO and cannot be read twice.
CONFIG_JSON=$(cat "$CONFIG")
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
printf '%s\n' "$CONFIG_JSON" | python3 "$HERE/super-board-verification-ready.py" --config -
export SB_REPO_PATH=$(echo "$CONFIG_JSON" | jq -r '.repo.path // "."')
python3 "$HERE/super-board-github-read.py" --check
CARD_HALTS=$(python3 "$HERE/super-board-github-read.py" --card-halts)
VARIANT=$(echo "$CONFIG_JSON" | jq -r '.variant // ""')
# 0 or absent = unlimited. A wave is sized by the dependency graph, not a knob.
MAX_WORKERS=$(echo "$CONFIG_JSON" | jq -r '.max_workers // 0')
OWNER=$(echo "$CONFIG_JSON" | jq -r '.project.owner')
NUMBER=$(echo "$CONFIG_JSON" | jq -r '.project.number')

if [ -n "$ITEMS_FILE" ]; then
  ITEMS=$(cat "$ITEMS_FILE")
else
  ITEMS=$("$HERE/super-board-card.sh" --owner "$OWNER" --number "$NUMBER" items)
fi

# `variant` was removed in v3.0.0 (labels route cards now). Absent or "full" is
# fine. Anything else — "qa-only", or a typo — is refused loudly rather than
# guessed: a guess either builds on a test-only board or strands the QA column.
case "$VARIANT" in
  ""|full) COLUMNS='["Review","QA","Ready"]' ;;
  qa-only) echo "config still says variant \"qa-only\" — removed in v3.0.0. Run /super-board onboard: it upgrades the config and labels those cards qa." >&2; exit 65 ;;
  *) echo "invalid variant in config: ${VARIANT} (variant was removed in v3.0.0 — delete the key)" >&2; exit 65 ;;
esac

# The dependency graph. Only Ready and Blocked cards are gated by it — a card in
# QA or Review already passed its own preflight and is mid-flight.
if [ -n "$DEPS_FILE" ]; then
  DEPS=$(cat "$DEPS_FILE")
else
  REPO=$(echo "$CONFIG_JSON" | jq -r '.repo.remote // ""' \
           | sed -E 's#^https?://github\.com/##; s#\.git$##')
  [ -n "$REPO" ] || { echo "config.repo.remote is required to derive dependencies" >&2; exit 66; }
  HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  # A graph we cannot fetch is not a graph of zero blockers. Fail rather than
  # plan a wave that treats every card as free.
  DEPS=$("$HERE/super-board-deps.sh" --repo "$REPO" --limit 300) || {
    rc=$?; echo "could not derive the dependency graph for ${REPO}" >&2; exit "$rc"; }
fi

# Fork F6: open and merged PRs, read only when the config has max_open_prs.
# A PR list we cannot read is not an empty one: fail rather than plan a wave that
# thinks nothing is open or merged.
PR_SWEEP=$(echo "$CONFIG_JSON" | jq -r 'has("max_open_prs")')
MAX_OPEN_PRS=$(echo "$CONFIG_JSON" | jq -r '.max_open_prs // 0')
PRS='[]'; MERGED='[]'
# Twin of the --repo normalisation in super-board-preflight.sh: keep the two sed scripts identical.
slug_of() { sed -E 's#^(https?://)?github\.com/##; s#/+$##; s#\.git$##'; }
if [ "$PR_SWEEP" = true ]; then
  if [ -n "$PRS_FILE" ]; then
    PRS=$(cat "$PRS_FILE")
  else
    # Built first, not read from a process substitution: a failure in there would
    # not stop the script, and an unread repo would plan as zero open PRs.
    REMOTES=$(echo "$CONFIG_JSON" | jq -r '
      ( ["main", (.repo.remote // "")] ),
      ( (.companion_repos // [])[] | [(.name // "companion"), (.remote // "")] )
      | @tsv')
    while IFS=$'\t' read -r label remote; do
      [ -n "$remote" ] || continue
      slug=$(printf '%s' "$remote" | slug_of)
      page=$(python3 "$HERE/super-board-github-read.py" --kind json -- \
               pr list -R "$slug" --state open --limit 300 --json number,url,headRefName,body) || {
        rc=$?; echo "could not read open PRs for ${slug}" >&2; exit "$rc"; }
      PRS=$(printf '%s\n%s\n' "$PRS" "$page" | jq -c -s --arg repo "$label" '.[0] + [ .[1][] | . + {repo: $repo} ]')
    done <<< "$REMOTES"
  fi
  if [ -n "$MERGED_FILE" ]; then
    MERGED=$(cat "$MERGED_FILE")
  else
    main_slug=$(echo "$CONFIG_JSON" | jq -r '.repo.remote // ""' | slug_of)
    base=$(echo "$CONFIG_JSON" | jq -r '.base_branch // "main"')
    if [ -n "$main_slug" ]; then
      MERGED=$(python3 "$HERE/super-board-github-read.py" --kind json -- \
                 pr list -R "$main_slug" --state merged --base "$base" --limit 100 \
                 --json number,url,headRefName,body,mergedAt,mergeCommit) || {
        rc=$?; echo "could not read merged PRs for ${main_slug}" >&2; exit "$rc"; }
    fi
  fi
fi
# PR bodies can outgrow the argument list, so the lists reach jq as files.
PR_DIR=$(mktemp -d)
trap 'rm -rf "$PR_DIR"' EXIT
printf '%s' "$PRS" > "$PR_DIR/prs.json"
printf '%s' "$MERGED" > "$PR_DIR/merged.json"

# Review extras used to be gated behind human_approves_merge, because concurrent
# auto-merges into one base branch race. That guard now lives where the race
# actually is — the merge step takes a lock inside the wave workflow and the
# freshness gate re-verifies under it — so reviews may run in parallel here.
echo "$ITEMS" | jq --argjson cols "$COLUMNS" --argjson cap "$MAX_WORKERS" --argjson deps "$DEPS" \
                  --argjson prcap "$MAX_OPEN_PRS" --argjson prsweep "$PR_SWEEP" \
                  --arg host "$HOST" --arg hostmode "$HOST_MODE" --argjson halts "$CARD_HALTS" \
                  --slurpfile prsf "$PR_DIR/prs.json" --slurpfile mergedf "$PR_DIR/merged.json" '
  $prsf[0] as $prs | $mergedf[0] as $merged | .items as $items0
  # Fork F12: a card-halted card stays where it is; only `flag` names it.
  | def halted_card: $halts[((.content.number // 0) | tostring)] != null;
  .items |= map(select(halted_card | not))
  |
  def dep($n): $deps[($n | tostring)];
  # gh project item-list puts label names on the item (`labels`); some shapes put
  # them on the content, as strings or {name}. Lower-cased, names only.
  def labels_of: [ ((.labels // []) + (.content.labels // []))[]
                   | (if type == "object" then .name else . end) | ascii_downcase ] | unique;
  def lane_of($status; $labels):
    if $status == "Review" then "review"
    elif $status == "QA" then "qa"
    elif ($labels | index("qa")) then "qa"
    else "build" end;
  # Unknown to the graph (closed, or beyond the fetch limit) is not "free".
  def free($n): (dep($n) | if . == null then false else .runnable end);

  # Fork F9. Raw `host:*` label names (kept for removal), matched in any case.
  def host_labels: [ ((.labels // []) + (.content.labels // []))[]
                     | (if type == "object" then .name else . end)
                     | select(ascii_downcase | startswith("host:")) ] | unique;
  def owned: host_labels | any(ascii_downcase == ("host:" + $host));
  def foreign: [ host_labels[] | select(ascii_downcase != ("host:" + $host)) ];
  # Cards this run plans: all (no --host), own (multi), or unlabelled + own +
  # Ready cards of other Hosts (takeover).
  def in_scope:
    if $hostmode == "" then true
    elif $hostmode == "multi" then owned and (foreign | length == 0)
    else owned or (host_labels | length == 0) or (.status == "Ready") end;
  # Claims this run may release: never those of another Host.
  def release_scope:
    owned or ($hostmode == "takeover" and (host_labels | length == 0));

  # Fork F5: a `blocked-by: -` Block comment gates a card only while it sits in
  # Blocked. Nothing rewrites the old comment once a person drags the card back to
  # Ready, so there the issue body governs again (`body` in the graph). A 🙋 card
  # stays gated until the gate is answered (`needsYouCleared`); clearing frees the
  # build only, the merge gate still needs its own pinned approval.
  def stale_gate($s; $n):
    $s == "Ready" and (dep($n) | . != null and (.humanGated // false)
                                 and (((.needsYou // false) and ((.needsYouCleared // false) | not)) | not)
                                 and .body != null);
  # A stale-gated card is human-gated, so free($n) never admits it: this adds only those.
  def stale_free($n):
    stale_gate("Ready"; $n) and (dep($n) | .body.parseable and ((.body.openBlockers | length) == 0));
  def unreadable($s; $n):
    dep($n) | if . == null then null
              elif stale_gate($s; $n) then (if .body.parseable then null else .body.why end)
              elif .parseable then null else .why end;

  # Fork F6. Card number -> its open PR urls: branch `issue-<N>-…` in any repo; a
  # closing keyword `#N` only in the main repo, where #N means this board'"'"'s issue.
  def pr_cards:
    [ (.headRefName // "") | capture("^issue-(?<n>[0-9]+)-").n ]
    + (if (.repo // "main") == "main"
       then [ (.body // "") | scan("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\\s+#([0-9]+)\\b") | .[0] ]
       else [] end)
    | unique;
  ( reduce ($prs[] | . as $pr | pr_cards[] | {n: ., url: $pr.url}) as $x
      ({}; .[$x.n] += [$x.url]) ) as $prmap
  # Card number -> merged main-repo PRs that finish it (branch AND closing keyword), newest first.
  | ( reduce ($merged | sort_by(.mergedAt // "") | reverse | .[]
              | . as $pr
              | ((.headRefName // "") | capture("^issue-(?<n>[0-9]+)-").n) as $n
              | select((.body // "") | test("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\\s+#" + $n + "\\b"))
              | {n: $n, pr: $pr}) as $x
      ({}; .[$x.n] += [$x.pr]) ) as $mergedmap
  # Any merged main-repo PR on the card'"'"'s branch: the PRs to unlabel once it is Done.
  | ( reduce ($merged[] | . as $pr
              | ((.headRefName // "") | capture("^issue-(?<n>[0-9]+)-").n) as $n
              | {n: $n, url: $pr.url}) as $x
      ({}; .[$x.n] += [$x.url]) ) as $branchmap
  # Every board card with an open PR counts toward the cap, claimed or card-halted or not. Done never does.
  | [ $items0[]
      | select(.content.type == "Issue" and .status != "Done")
      | select($prmap[(.content.number | tostring)] != null) ] as $prItems
  | ($prItems | length) as $prcount
  | (if $prcap > 0 then ([$prcap - $prcount, 0] | max) else null end) as $room

  | [ .items[]
    | select(.content.type == "Issue")
    | select((.content.assignees // []) | length == 0)
    | select(in_scope)
    | labels_of as $l
    | { number: .content.number, status: .status, title: .content.title,
        lane: lane_of(.status; $l), labels: $l,
        hasPr: ($prmap[(.content.number | tostring)] != null) }
      + (if $hostmode == "takeover" and (foreign | length > 0)
         then { takeFrom: foreign } else {} end) ] as $all

  # In flight: already past preflight, so the graph does not gate them. Iterated
  # in $cols order (Review, then QA) rather than board order, so a throttled wave
  # spends its slots on the work closest to Done.
  | [ $cols[] as $c | $all[] | select(.status == $c and $c != "Ready") ] as $flight

  # Ready: only the ones the graph says are actually free.
  | [ $all[] | select(.status == "Ready") | select(free(.number)) ] as $ready
  # Fork F5: plus Ready cards whose stale `blocked-by: -` defers to a free body.
  | [ $all[] | select(.status == "Ready") | select(free(.number) or stale_free(.number)) ] as $ready

  # Fork F6: Ready cards that already have a PR finish first and never need room;
  # fresh Ready cards take only the room left under max_open_prs.
  | [ $ready[] | select(.hasPr) ] as $readyPr
  | [ $ready[] | select(.hasPr | not) ] as $fresh
  | (if $room == null then $fresh else $fresh[:$room] end) as $admitted

  # Downstream-first, so work already begun finishes before new work starts.
  | ([ ($flight + $readyPr + $admitted)[] | del(.hasPr) ]) as $picked0
  | (if $cap > 0 then ($picked0 | .[:$cap]) else $picked0 end) as $taken
  | [ $taken[] | del(.takeFrom) ] as $picked
  | [ $all[] | del(.takeFrom) ] as $all
  | { cards: $picked,
      openPrs: { cap: $prcap, count: $prcount, room: $room },
      capped: (($fresh | length) - ($admitted | length)),

      # Blocked cards holding an open PR: the human'"'"'s queue that frees the cap.
      prQueue: [ $prItems[]
                 | select(.status == "Blocked")
                 | { number: .content.number, title: .content.title,
                     prs: $prmap[(.content.number | tostring)] } ],

      # Blocked cards whose blockers have all closed. The orchestrator moves
      # these to Ready before launching, so they join this very wave.
      sweep: [ $all[]
               | select(.status == "Blocked")
               | select(free(.number))
               | { number, title,
                   clearedBy: (dep(.number) | .blockers) } ],

      # Verified current-head human approval from the dependency helper. The
      # Reviewer independently rechecks it; labels are only UI state.
      resume: [ $all[]
                | select(.status == "Blocked")
                | select(dep(.number) != null and (dep(.number).needsYouDone // false))
                | { number, title, approvedHead: dep(.number).approvedHead } ],

      # Changed code while Blocked needs a new review/request, never approval.
      refreshApproval: [ $all[]
                         | select(.status == "Blocked")
                         | select(dep(.number).approvalRefresh // false)
                         | { number, title, why: dep(.number).approvalWhy } ],

      # Cards the graph could not read. Left where they are, reported so the
      # orchestrator can ask for the line to be fixed.
      flag:  ([ $all[]
               | select(.status as $s | ["Ready","Blocked"] | index($s))
               | unreadable(.status; .number) as $why
               | select($why != null)
               | { number, title, why: $why } ]
             # Fork F9: two Host labels in multi-Host mode would be planned by both
             # Hosts under one bot_identity. Neither plans it; ask for one label.
             + (if $hostmode == "multi" then
                 [ $items0[]
                   | select(.content.type == "Issue" and .status != "Done")
                   | select(owned and (foreign | length > 0))
                   | { number: .content.number, title: .content.title,
                       why: ("labelled for more than one Host: " + (host_labels | join(", "))) } ]
               else [] end)
             # Fork F12: a lane read halted this card alone.
             + [ $items0[]
                 | select(.content.type == "Issue" and .status != "Done")
                 | select(in_scope and halted_card)
                 | { number: .content.number, title: .content.title, cardHalt: true,
                     why: ("GitHub read halted this card: " + ($halts[(.content.number | tostring)].reason // "no saved reason")
                           + " — fix it, then super-board-github-read.py --resume --card " + (.content.number | tostring)) } ]),

      # Building with no claim between waves = no live worker. Back to Ready.
      stranded: [ $all[] | select(.status == "Building") | { number, title } ],

      # Fork F6: a human merged the PR that closes the card, and no PR is still
      # open on it. The orchestrator finishes what the merge gate does after a merge.
      humanMerged: [ $all[]
                     | select(.status as $s | ["Blocked","Review","QA"] | index($s))
                     | select(.hasPr | not)
                     | ($mergedmap[(.number | tostring)] // []) as $m
                     | select($m | length > 0)
                     | { number, title, status, pr: $m[0].url,
                         mergeCommit: ($m[0].mergeCommit.oid // null),
                         mergedAt: ($m[0].mergedAt // null) } ],

      # Done cards still wearing `needs-you`. Claimed or not: a label is not work.
      staleNeedsYou: [ .items[]
                       | select($prsweep)
                       | select(.content.type == "Issue" and .status == "Done")
                       | select(labels_of | index("needs-you"))
                       | { number: .content.number, title: .content.title,
                           prs: ((($branchmap[(.content.number | tostring)] // [])
                                  + ($prmap[(.content.number | tostring)] // [])) | unique) } ] }
  # Fork F9: Host lists, only with --host so the plan without it is unchanged.
  + (if $hostmode == "" then {} else {
      releaseClaims: [ .items[]
                       | select(.content.type == "Issue")
                       | select(.status as $s | ["Ready","Building","QA","Review"] | index($s))
                       | select(release_scope)
                       | { number: .content.number, title: .content.title, status } ],
      relabel: [ $taken[] | select(.takeFrom != null)
                 | { number, title, from: .takeFrom, to: ("host:" + $host) } ],
      otherHost: (if $hostmode == "takeover" then
                   [ .items[]
                     | select(.content.type == "Issue")
                     | select(.status as $s | ["Building","QA","Review"] | index($s))
                     | select((owned | not) and (foreign | length > 0))
                     | { number: .content.number, title: .content.title, status,
                         labels: host_labels, reason: "other-host" } ]
                 else [] end),
      doneHostLabels: [ .items[]
                        | select(.content.type == "Issue" and .status == "Done")
                        | select(host_labels | length > 0)
                        | { number: .content.number, title: .content.title, labels: host_labels } ]
    } end)'
