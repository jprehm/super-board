#!/usr/bin/env bash
# Fork F9: `--host <name>` limits a run to its Host's cards (labels `host:<name>`),
# so two Board runs can drain one board from two Hosts. `--takeover` is the
# single-Host run with labels: it also works unlabelled cards and takes over Ready
# cards labelled for other Hosts, but never touches their in-flight cards.
# No --host = the planner's output is unchanged. Offline: --items/--deps only.
set -euo pipefail
cd "$(dirname "$0")"
PLAN="../scripts/super-board-wave-plan.sh"
CFG=$(jq 'del(.max_workers)' fixtures/wave-config.json)
fail() { echo "FAIL: $1" >&2; exit 1; }

# A board split between Hosts a and b, plus unlabelled cards. Live board reads
# carry no assignees, so claims are not visible to the planner; #31 carries one
# anyway to prove the host filters do not depend on it.
ITEMS=$(jq -n '{items: [
  {status:"Ready",    labels:["host:a"],         content:{type:"Issue", number:1,  title:"a ready", assignees:[]}},
  {status:"Ready",    labels:["Host:B", "bug"],  content:{type:"Issue", number:2,  title:"b ready", assignees:[]}},
  {status:"Ready",                               content:{type:"Issue", number:3,  title:"bare ready", assignees:[]}},
  {status:"Review",   labels:["host:a"],         content:{type:"Issue", number:4,  title:"a review", assignees:[]}},
  {status:"Review",   labels:["host:b"],         content:{type:"Issue", number:5,  title:"b review", assignees:[]}},
  {status:"Review",                              content:{type:"Issue", number:6,  title:"bare review", assignees:[]}},
  {status:"Blocked",  labels:["host:a"],         content:{type:"Issue", number:7,  title:"a blocked", assignees:[]}},
  {status:"Blocked",  labels:["host:b"],         content:{type:"Issue", number:8,  title:"b blocked", assignees:[]}},
  {status:"Building", labels:["host:a"],         content:{type:"Issue", number:9,  title:"a stranded", assignees:[]}},
  {status:"Building", labels:["host:b"],         content:{type:"Issue", number:10, title:"b building", assignees:[]}},
  {status:"Done",     labels:["host:a", "qa"],   content:{type:"Issue", number:11, title:"a done", assignees:[]}},
  {status:"Done",     labels:["HOST:b"],         content:{type:"Issue", number:12, title:"b done", assignees:["bot"]}},
  {status:"Done",                                content:{type:"Issue", number:13, title:"bare done", assignees:[]}},
  {status:"Ready",    labels:["host:a", "host:b"], content:{type:"Issue", number:14, title:"two hosts", assignees:[]}},
  {status:"QA",       labels:["host:b"],         content:{type:"Issue", number:31, title:"b qa claimed", assignees:["bot"]}}]}')
# Every Ready and Blocked card is free (blockers closed).
DEPS=$(jq -n '[1,2,3,7,8,14] | map({(tostring): {runnable:true, parseable:true, blockers:[3]}}) | add')
plan() { "$PLAN" --config <(echo "$CFG") --items <(echo "$ITEMS") --deps <(echo "$DEPS") "$@"; }
nums() { echo "$1" | jq -c "[$2] | sort"; }

# 1 — multi-Host: only host:a cards are planned, swept, stranded and released.
A=$(plan --host a)
[ "$(nums "$A" '.cards[].number')" = '[1,4]' ]       || fail "--host a must pick only host:a cards: $A"
echo "$A" | jq -e '[.flag[] | select(.number == 14) | .why | test("more than one Host")] == [true]' >/dev/null \
  || fail "a card labelled for two Hosts is flagged, not planned by both: $(echo "$A" | jq -c .flag)"
[ "$(nums "$A" '.sweep[].number')" = '[7]' ]         || fail "--host a sweeps only host:a Blocked cards: $A"
[ "$(nums "$A" '.stranded[].number')" = '[9]' ]      || fail "--host a strands only host:a Building cards: $A"
[ "$(nums "$A" '.releaseClaims[].number')" = '[1,4,9,14]' ] \
  || fail "--host a releases only host:a claims (Ready/Building/QA/Review): $A"
echo "$A" | jq -e '.otherHost == [] and .relabel == []' >/dev/null \
  || fail "multi-Host mode ignores other Hosts' cards, it does not report or take them: $A"

# 2 — the other Host sees the mirror image; label case does not matter.
B=$(plan --host B)
[ "$(nums "$B" '.cards[].number')" = '[2,5]' ] || fail "--host B must pick unclaimed host:b cards in any case: $B"
[ "$(nums "$B" '.releaseClaims[].number')" = '[2,5,10,14,31]' ] || fail "--host B claim release: $B"

# 3 — takeover: unlabelled + own cards as before, plus other Hosts' Ready cards
#     relabelled; other Hosts' in-flight cards reported as other-host, never picked.
T=$(plan --host a --takeover)
[ "$(nums "$T" '.cards[].number')" = '[1,2,3,4,6,14]' ] || fail "takeover picks bare, own and other-Ready cards: $T"
echo "$T" | jq -e '.relabel == [{number:2, title:"b ready", from:["Host:B"], to:"host:a"},
                                {number:14, title:"two hosts", from:["host:b"], to:"host:a"}]' >/dev/null \
  || fail "takeover must relabel other Hosts' Ready cards (and strip a stray label), raw label names: $(echo "$T" | jq -c .relabel)"
[ "$(nums "$T" '.otherHost[].number')" = '[5,10,31]' ] || fail "in-flight host:b cards (claimed too) are other-host: $T"
echo "$T" | jq -e '.otherHost | all(.reason == "other-host")' >/dev/null || fail "otherHost reason: $T"
echo "$T" | jq -e '.otherHost[] | select(.number == 31) | .status == "QA" and .labels == ["host:b"]' >/dev/null \
  || fail "otherHost entries carry status and raw host labels: $T"
[ "$(nums "$T" '.sweep[].number')" = '[7]' ]      || fail "takeover never sweeps another Host's Blocked card: $T"
[ "$(nums "$T" '.stranded[].number')" = '[9]' ]   || fail "takeover never strands another Host's Building card: $T"
[ "$(nums "$T" '.releaseClaims[].number')" = '[1,3,4,6,9,14]' ] \
  || fail "takeover releases only unlabelled + own claims: $T"

# 4 — relabel follows the final pick: a throttled wave relabels only what it took.
T1=$("$PLAN" --config <(echo "$CFG" | jq '.max_workers = 3') --items <(echo "$ITEMS") --deps <(echo "$DEPS") --host a --takeover)
echo "$T1" | jq -e '.relabel == []' >/dev/null || fail "a card cut by max_workers is not relabelled: $T1"

# 5 — Done cleanup: in any --host mode every Done card wearing host:* is listed
#     for unlabelling, claimed or not, whatever Host it names.
for out in "$A" "$T"; do
  echo "$out" | jq -e '.doneHostLabels == [{number:11, title:"a done", labels:["host:a"]},
                                           {number:12, title:"b done", labels:["HOST:b"]}]' >/dev/null \
    || fail "Done cards lose their host:* labels: $(echo "$out" | jq -c .doneHostLabels)"
done

# 6 — no --host: today's keys only, and host labels are just labels.
N=$(plan)
echo "$N" | jq -e 'keys == (["cards","sweep","resume","refreshApproval","flag","stranded","openPrs","capped","prQueue","humanMerged","staleNeedsYou"] | sort)' >/dev/null \
  || fail "without --host the output keys must not change: $(echo "$N" | jq -c keys)"
[ "$(nums "$N" '.cards[].number')" = '[1,2,3,4,5,6,14]' ] || fail "without --host every unclaimed card is planned: $N"

# 7 — bad input is refused.
RC=0; plan --takeover >/dev/null 2>&1 || RC=$?; [ "$RC" -eq 64 ] || fail "--takeover without --host must exit 64, got $RC"
RC=0; plan --host 'a b;rm' >/dev/null 2>&1 || RC=$?; [ "$RC" -eq 64 ] || fail "a bad Host name must exit 64, got $RC"
RC=0; plan --host >/dev/null 2>&1 || RC=$?; [ "$RC" -eq 64 ] || fail "--host with no name must exit 64, got $RC"

# 8 — the flag: value joins unreadable cards and two-Host cards with `+`. Older jq
#     (Mac mini) refused a bare `+` inside the output object and exited 3, so the
#     plan must exit 0 and carry both kinds of flagged entry.
DEPS_BAD=$(echo "$DEPS" | jq '."1" = {runnable:false, parseable:false, why:"bad blocked-by line", blockers:[]}')
RC=0
F=$("$PLAN" --config <(echo "$CFG") --items <(echo "$ITEMS") --deps <(echo "$DEPS_BAD") --host a) || RC=$?
[ "$RC" -eq 0 ] || fail "a plan whose flag: list has both kinds of entry must exit 0, got $RC"
echo "$F" | jq -e '.flag == [{number:1, title:"a ready", why:"bad blocked-by line"},
                             {number:14, title:"two hosts", why:"labelled for more than one Host: host:a, host:b"}]' >/dev/null \
  || fail "flag: must list the unreadable card then the two-Host card: $(echo "$F" | jq -c .flag)"

echo "PASS: test-wave-plan-host.sh (8 scenarios)"
