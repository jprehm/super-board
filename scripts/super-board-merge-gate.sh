#!/usr/bin/env bash
# super-board-merge-gate.sh — take the merge mutex, prove the branch still works
# against the base as it is RIGHT NOW, then merge. Release either way.
#
# WHY THIS EXISTS, MEASURED
#
# GitHub's `mergeable: MERGEABLE` / `mergeStateStatus: CLEAN` answers one
# question: does the text conflict? It says nothing about whether the branch
# still compiles against the base it is about to land on. On 2026-08-20 that gap
# was hit twice in one session on the same repo:
#
#   PR #89 read MERGEABLE/CLEAN and failed `tsc` against current `staging`,
#   because a PR that merged after #89 was tested had added a member to a shared
#   interface. Eleven test files that git merged without a single conflict marker
#   no longer typechecked. Merging on GitHub's word would have turned the base
#   branch red.
#
# Nothing textual conflicted. Nothing was wrong with either branch. The two facts
# were simply established at different times, and only one of them was rechecked.
#
# WHY THE CHECK IS INSIDE THE LOCK, NOT BEFORE IT
#
# A check that runs before the mutex proves the branch was good against a base
# that another lane may replace while this one waits its turn — which is exactly
# the stale-approval shape above, reintroduced one level down. Inside the lock,
# nothing can move the base between the proof and the merge.
#
# The cost is one verification run serialised per merge. The alternative, paid
# once, is a red base branch and every lane after it bouncing on someone else's
# failure.
#
# WHY A DIRECTORY LOCK RATHER THAN THE ORCHESTRATOR'S PROMISE CHAIN
#
# The previous mutex lived in the wave workflow as a JS promise chain, which
# serialised the WHOLE Review lane — reading the diff, rerunning the suite and
# the truth-check all queued behind one card, not just the merge. It also could
# not be seen by the `claude-p` backend or by a second orchestrator on another
# machine. `mkdir` is atomic on every POSIX filesystem, so the lock is visible to
# anything that can see the repo.
#
# CONFIG
#
#   verify_commands: ["cd server && npm run typecheck", "cd server && npm test"]
#
# Missing, empty, or whitespace-only commands halt with exit 9 before locking or
# reading GitHub. Configure the owning project's checks; this gate invents none.
#
# Usage:
#   super-board-merge-gate.sh --config <config.json> --pr <number>
#                             [--expect-head <sha>] [--subject <title>] [--body-file <md>]
#                             [--lock-timeout 3600] [--stale-after 10800] [--dry-run]
#                             [--host <name>]
#
# `--expect-head` is the PR head commit the Reviewer actually reviewed and
# tested (its `headRefOid` when review passed). The gate pins everything to one
# commit: it verifies that commit, and merges with `--match-head-commit`, so a
# push that lands after review — or during verification — cannot ride in on
# evidence gathered for a different commit. Without the flag the gate pins the
# head it reads on entry and warns.
#
# `--subject` / `--body-file` set the squash commit message (writing-standard.md
# § 1): subject = the PR title (`🐛 [fix] receipts: …`), body = the commit bullets
# plus `Closes #N`. Without them GitHub writes its own message.
#
# `--lock-timeout` is how long THIS caller waits for its turn. `--stale-after` is
# how old a lock must be before it is presumed abandoned. They are deliberately
# two numbers: collapsing them means a caller that waits 20 minutes will reap a
# lock legitimately held for 20 minutes by a slow verification run — which is
# exactly the merge it was waiting politely for.
#
# The wait defaults to 3600s (fork F15). Set `merge_gate.lock_timeout_s` in the
# config to change it for every gate on the board; `--lock-timeout` overrides
# both. The wait must cover at least one whole gate run of the holder: the holder
# runs every verify_commands entry inside the lock. A Browser suite takes 30
# minutes or more, and on keystone-api on 2026-11-30 a 1800s wait timed out on
# every queued gate (exit 4) in waves 1, 2 and 3. Stale-after stays 3x the wait.
#
# `merge_gate.flaky_rerun` (fork F17) is on by default: a failed Browser verify
# command reruns only its failed test files, once, before exit 2. `false` turns it
# off; an object sets `match`, `parse`, `rerun` and `max_files` ("flaky Browser
# rerun" below, and config-schema.json).
#
# `--host <name>` (fork F10) is passed only in a multi-Host Board run (ADR-0004).
# The local directory lock cannot be seen from another Host, so with it the
# gate also holds a GitHub lock: the ref refs/heads/super-board-lock/<base>,
# created through the refs API (creation fails with 422 while it exists). It
# points at a parentless commit on the base's tree whose message records the
# holder: `super-board merge lock host=<name> at=<ISO8601> epoch=<secs>`. The
# ref is taken after the local lock and held through verify, migrations and the
# merge; it is deleted on every exit (only while it still points at this gate's
# commit). A ref older than --stale-after is deleted and re-created. Waiting past
# --lock-timeout exits 4, like the local lock. Without --host: zero refs calls.
#
# Exit codes, all meaningful to the caller:
#   0  merged
#   2  verification failed — branch needs a rebase pass, NOT a Blocked card.
#      A failed Browser command first reruns its failed test files once (fork
#      F17, below); exit 0 after a passing rerun prints `flaky: <test> passed on
#      rerun (first-run log: <path>)` lines on stdout for the Reviewer to carry
#      into the PR.
#   3  PR is closed without a merge; no merge attempted
#   4  could not take the lock within the timeout
#   5  the base could not be merged in (real conflict) — needs a rebase pass
#   6  the PR head is not the commit that was reviewed — review evidence is void,
#      the card goes back to Review (not Blocked, not a rebase pass)
#   7  merge policy says a human merges this one (money / auth / destructive
#      schema, a diff over auto_max_lines — default 400, "big PR — please
#      review" — or merge_policy.default "human"). Stdout lists each
#      `human-gate: <category> — <evidence>`. Nothing ran, nothing merged; the
#      card → Blocked with the 🙋 template: the human reviews and merges it, or
#      comments "done" after its pinned request to approve — the next wave re-runs
#      the gate, which then skips the policy check and merges.
#   9  verification-readiness: repair config.verify_commands and restart; preserve
#      card/worktree/approval state. Never bounce to Build or retry a rebase.
#   20 CI failed on the pinned head (fork F1; only with `ci_required_checks`) —
#      at least one check failed. Nothing ran, nothing merged. Stdout lists
#      `ci-failed: <check>` lines. Card → Ready with `loop:ci-fix-N` (a Build
#      pass, not Blocked) until `ci_fix_cap`.
#   21 CI pending, including a required check that has not reported: a check
#      is still running, none has reported yet, or a required check is missing
#      or SKIPPED (a draft's checks are all SKIPPED). Stdout lists
#      `ci-pending: <check>` lines. Leave the card in Review; the next wave
#      re-asks the gate alone. After `ci_pending_timeout_min` → Blocked 🙋.
#   22 CI cannot start (a check hit STARTUP_FAILURE — e.g. exhausted Actions
#      budget). Stdout lists `ci-cannot-start: <check>`. Card → Blocked 🙋.
#   23 no passing Adversarial review on this head: run the Adversarial step (fork
#      F16; only with `adversarial_reviewer.enabled`). Each Adversarial reviewer
#      has its own commit status (ADR-0008): `super-review/adversarial-gemini`,
#      and `super-review/adversarial-codex` when `adversarial_reviewer.codex.enabled`
#      is also set. The latest status of a reviewer on the pinned head is missing
#      (never run, or set only on an older head), pending, or failed/error. The
#      legacy `super-review/adversarial` stands in for Gemini's only while
#      `-gemini` is missing on that head. Stdout has one `adversarial-missing:` /
#      `adversarial-pending:` / `adversarial-failed:` line per reviewer that has
#      not passed (the rollup has no status description; read it on the commit). Nothing ran, nothing merged; the card stays in Review.
#      Checked after the CI gate, so CI exits 20–22 win. Under --dry-run it only
#      logs "a real run would exit 23", like the CI gate.
#   79 required GitHub evidence unavailable: local run halt; preserve card and
#      approval state, stop dispatch, and explicitly restart after diagnosis.
#   77 a lane read halted this card alone (fork F12): nothing merged; leave the
#      card where it is, the planner flags it until `--resume --card <N>`.
#   8  🙋 needs you — the PR has migrations for a database the robot may not
#      touch (merge_policy → migrations.allowed_envs), an allowed migrate command
#      failed, or a human-only step is declared (`needs-you:` line in the PR body,
#      or migrations.human_steps). Stdout lists the exact commands as
#      `needs-you: <command>` lines. Card → Blocked with the 🙋 template; once the
#      current request has verified trusted-human approval, the gate re-runs and
#      merges.
#
# CI MUST BE GREEN (fork F1; on only when the config has `ci_required_checks`)
#
#   Every check on the pinned head must be SUCCESS, SKIPPED or NEUTRAL (GitHub's
#   own "passing" set), and CI must actually have run. CI may skip a draft PR:
#   its jobs report SKIPPED, which GitHub calls passing. So:
#
#     ci_required_checks: ["checks", "browser"]
#
#   names → each named check must be on the head, and a SKIPPED latest attempt is
#   pending, not green. `[]` → a head whose checks are ALL SKIPPED is pending.
#   Zero checks is pending too, except when every changed file is under
#   `paths.runs_dir` (a workflow that ignores those paths never reports).
#   Local verify_commands never replace the remote checks.
#   No `super-review/adversarial*` status (fork F16, ADR-0008) is ever counted as CI.
#
# MERGE POLICY AND MIGRATIONS (config, all optional — defaults shown in
# references/config-schema.json)
#
#   merge_policy: { default: "auto"|"human", auto_max_lines: 400, size_exclude,
#                   always_human: { <category>: {labels, paths, keywords} } }
#   migrations:   { globs, allowed_envs, target_env, commands: {<env>: cmd},
#                   human_steps }
#
# Detection reads the PR's labels, changed paths and the diff's ADDED lines
# (keywords, case-insensitive). The policy is checked before verification — a
# card a human will merge does not need the gate's build proof spent on it —
# and migrations run after verification, inside the lock, right before the
# merge. `--dry-run` reports both and runs neither.
set -euo pipefail
# Fixed read commands: a malformed payload is GitHub's, so it halts (#32).
export SB_GITHUB_READ_STRICT=1
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GITHUB_READ="$HERE/super-board-github-read.py"

CONFIG=""; PR=""; LOCK_TIMEOUT=""; STALE_AFTER=""; DRY=0; EXPECT_HEAD=""; SUBJECT=""; MSG_FILE=""; HOST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config)        CONFIG="$2"; shift 2 ;;
    --pr)            PR="$2"; shift 2 ;;
    --expect-head)   EXPECT_HEAD="$2"; shift 2 ;;
    --subject)       SUBJECT="$2"; shift 2 ;;
    --body-file)     MSG_FILE="$2"; shift 2 ;;
    --lock-timeout)  LOCK_TIMEOUT="$2"; shift 2 ;;
    --stale-after)   STALE_AFTER="$2"; shift 2 ;;
    --dry-run)       DRY=1; shift ;;
    --host)          HOST="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$CONFIG" ] && [ -e "$CONFIG" ] || { echo "config not found: ${CONFIG:-<unset>}" >&2; exit 66; }
[ -n "$PR" ] || { echo "--pr <number> is required" >&2; exit 64; }
[ -z "$MSG_FILE" ] || [ -r "$MSG_FILE" ] || { echo "--body-file not readable: $MSG_FILE" >&2; exit 66; }
CONFIG_JSON=$(cat "$CONFIG")
# The wait: --lock-timeout, else merge_gate.lock_timeout_s, else 3600s (fork F15).
if [ -z "$LOCK_TIMEOUT" ]; then
  LOCK_TIMEOUT=$(echo "$CONFIG_JSON" | jq -r '.merge_gate.lock_timeout_s // 3600')
fi
[[ "$LOCK_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "lock timeout must be a positive whole number of seconds, got: $LOCK_TIMEOUT" >&2; exit 64; }
# A lock is presumed abandoned only well past the point a caller stops waiting,
# so a slow-but-alive merge is never stolen from. The floor matters as much as
# the multiple: an impatient caller (say --lock-timeout 6 in a test) would
# otherwise outlive 3x its own wait and reap a lock that was never abandoned.
# A gate with a Browser suite in verify_commands legitimately holds the lock for
# 30 minutes or more, so nothing is presumed dead before an hour.
STALE_FLOOR=3600
if [ -z "$STALE_AFTER" ]; then
  STALE_AFTER=$(( LOCK_TIMEOUT * 3 ))
  [ "$STALE_AFTER" -lt "$STALE_FLOOR" ] && STALE_AFTER="$STALE_FLOOR"
fi
printf '%s\n' "$CONFIG_JSON" | python3 "$HERE/super-board-verification-ready.py" --config -
# Flaky Browser rerun (fork F17): on unless merge_gate.flaky_rerun is false. An
# object overrides match / parse / rerun / max_files. `objects` keeps a boolean
# or null from being indexed (jq would exit 5, which reads as a conflict).
FLAKY_ON=$(echo "$CONFIG_JSON" | jq -r '[.merge_gate | objects | .flaky_rerun][0] != false')
FLAKY_CFG=$(echo "$CONFIG_JSON" | jq -c '[.merge_gate | objects | .flaky_rerun | objects][0] // {}')
FLAKY_MATCH=$(echo "$FLAKY_CFG" | jq -r '.match // "browser"')
FLAKY_PARSE=$(echo "$FLAKY_CFG" | jq -r '.parse // ""')
FLAKY_PARSE_COUNT=$(echo "$FLAKY_CFG" | jq -r '.parse_count // ""')
# A custom parse with no rerun stays strict: the default line may suit only Pest.
FLAKY_RERUN=$(echo "$FLAKY_CFG" | jq -r 'if (.parse // "") != "" and (.rerun // "") == "" then "" else .rerun // "{cmd} {file}" end')
FLAKY_MAX=$(echo "$FLAKY_CFG" | jq -r '.max_files // 2')
if [ "$FLAKY_ON" = true ]; then
  [[ "$FLAKY_MAX" =~ ^[1-9][0-9]*$ ]] || { echo "merge_gate.flaky_rerun.max_files must be a positive whole number, got: $FLAKY_MAX" >&2; exit 64; }
  for re in "$FLAKY_MATCH" ${FLAKY_PARSE:+"$FLAKY_PARSE"} ${FLAKY_PARSE_COUNT:+"$FLAKY_PARSE_COUNT"}; do
    jq -n --arg re "$re" '"" | test($re)' >/dev/null 2>&1 || { echo "merge_gate.flaky_rerun: not a valid regex: $re" >&2; exit 64; }
  done
  case "$FLAKY_RERUN" in ""|*"{files}"*|*"{file}"*) : ;; *) echo "merge_gate.flaky_rerun.rerun must contain {file} or {files}, got: $FLAKY_RERUN" >&2; exit 64 ;; esac
fi
BASE=$(echo "$CONFIG_JSON" | jq -r '.base_branch // "main"')
REPO=$(echo "$CONFIG_JSON" | jq -r '.repo.remote // ""' | sed -E 's#^https?://github\.com/##; s#\.git$##')
REPO_PATH=$(echo "$CONFIG_JSON" | jq -r '.repo.path // "."')
if [ -n "$HOST" ] && [ -z "$REPO" ]; then
  echo "--host needs repo.remote in the config: the GitHub merge lock lives on that repo" >&2; exit 64
fi
export SB_REPO_PATH="$REPO_PATH"
# Read with a while-loop rather than `mapfile`: macOS ships bash 3.2 and every
# other script in this repo runs there, so this one does too.
VERIFY=()
while IFS= read -r line; do
  if [[ "$line" =~ [^[:space:]] ]]; then VERIFY+=("$line"); fi
done < <(echo "$CONFIG_JSON" | jq -r '.verify_commands[] | select(test("\\S"))')

# Defend the shell boundary too: extraction must leave a command to execute.
if [ "${#VERIFY[@]}" -eq 0 ]; then
  echo "verification-readiness: verify_commands yielded no usable shell commands; repair the project config and restart the board." >&2
  exit 9
fi
python3 "$GITHUB_READ" --check

LOCK_DIR="${REPO_PATH}/.claude/super-board/inflight/merge.lock"
mkdir -p "$(dirname "$LOCK_DIR")"
# Fork F8: prune kept verify logs (gate-<PR>-<sha>.log, below) older than 14 days.
find "$(dirname "$LOCK_DIR")" -maxdepth 1 -type f -name 'gate-*.log' -mmin +20160 -delete 2>/dev/null || true

say() { echo "[merge-gate #${PR}] $*" >&2; }

# ---- the mutex -------------------------------------------------------------
# mkdir is atomic: it succeeds for exactly one caller and fails for the rest.
# The pid/date inside is for a human reading a stuck lock, never for logic.
acquire() {
  local waited=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    # A lock older than the timeout belongs to a process that died holding it.
    # Reaping it is safe because the only thing it guards is a merge, and a dead
    # merge has already either landed or not.
    if [ -f "$LOCK_DIR/at" ]; then
      local age=$(( $(date +%s) - $(cat "$LOCK_DIR/at" 2>/dev/null || echo 0) ))
      if [ "$age" -gt "$STALE_AFTER" ]; then
        say "reaping a lock abandoned ${age}s ago (stale-after ${STALE_AFTER}s) by pid $(cat "$LOCK_DIR/pid" 2>/dev/null || echo '?')"
        rm -rf "$LOCK_DIR"; continue
      fi
    fi
    [ "$waited" -ge "$LOCK_TIMEOUT" ] && return 1
    sleep 5; waited=$(( waited + 5 ))
  done
  date +%s > "$LOCK_DIR/at"; echo "$$" > "$LOCK_DIR/pid"; echo "$PR" > "$LOCK_DIR/pr"
  return 0
}
# ---- the GitHub lock (fork F10, only with --host) -------------------------
# Same shape as the directory lock, one level up: a ref creation succeeds for
# exactly one caller. GH_LOCK_SHA is set only while this gate holds the ref.
GH_LOCK_REF="super-board-lock/${BASE}"
GH_LOCK_SHA=""
gh_lock_holder() {  # prints the lock ref's commit sha; empty = no lock (404); exit 1 = unreadable
  local out err
  err=$(mktemp)
  if out=$(gh api "repos/${REPO}/git/ref/heads/${GH_LOCK_REF}" 2>"$err"); then
    rm -f "$err"; printf '%s' "$out" | jq -r '.object.sha // empty' 2>/dev/null; return 0
  fi
  if grep -q 'HTTP 404' "$err"; then rm -f "$err"; return 0; fi
  rm -f "$err"; return 1
}
gh_lock_epoch() {  # $1 = lock commit sha; prints the epoch it was taken at, or nothing
  gh api "repos/${REPO}/git/commits/$1" 2>/dev/null | jq -r '.message // empty' 2>/dev/null \
    | sed -nE 's/.*epoch=([0-9]+).*/\1/p' || true
}
# Polls with one GET per turn; the holder's commit is read once per distinct sha,
# and a create is attempted only while no lock ref exists. The lock commit is
# stamped right before each create, so its age counts from acquisition, not from
# when this caller started waiting.
gh_acquire() {
  local waited=0 tree commit holder seen="" epoch="" failures=0
  python3 "$GITHUB_READ" --check || return $?
  tree=$(python3 "$GITHUB_READ" --kind scalar -- api "repos/${REPO}/commits/${BASE}" --jq .commit.tree.sha) || return $?
  while :; do
    if holder=$(gh_lock_holder); then
      if [ -z "$holder" ]; then
        commit=$(jq -n --arg m "super-board merge lock host=${HOST} at=$(date -u +%Y-%m-%dT%H:%M:%SZ) epoch=$(date +%s)" \
                   --arg t "$tree" '{message:$m, tree:$t, parents:[]}' \
                 | gh api -X POST "repos/${REPO}/git/commits" --input - 2>/dev/null | jq -r '.sha // empty' 2>/dev/null) || commit=""
        if [ -n "$commit" ] && gh api -X POST "repos/${REPO}/git/refs" -f "ref=refs/heads/${GH_LOCK_REF}" -f "sha=${commit}" >/dev/null 2>&1; then
          GH_LOCK_SHA="$commit"
          say "GitHub merge lock ${GH_LOCK_REF} taken for host ${HOST}"
          return 0
        fi
        # No lock existed and none could be made: a lost race once, a broken token if it repeats.
        failures=$(( failures + 1 ))
      else
        failures=0
        if [ "$holder" != "$seen" ]; then seen="$holder"; epoch=$(gh_lock_epoch "$holder"); fi
        # Unreadable age = not stale: a lock is only ever stolen on evidence.
        if [ -n "$epoch" ] && [ $(( $(date +%s) - epoch )) -gt "$STALE_AFTER" ]; then
          say "taking over a GitHub merge lock abandoned $(( $(date +%s) - epoch ))s ago (stale-after ${STALE_AFTER}s)"
          gh api -X DELETE "repos/${REPO}/git/refs/heads/${GH_LOCK_REF}" >/dev/null 2>&1 || true
          continue
        fi
      fi
    else
      failures=$(( failures + 1 ))
    fi
    if [ "$failures" -ge 3 ]; then
      python3 "$GITHUB_READ" --halt "GitHub merge lock ${GH_LOCK_REF} could not be read or created 3 times; check the token can write refs on ${REPO}, then restart. Nothing was merged." || return $?
    fi
    [ "$waited" -ge "$LOCK_TIMEOUT" ] && return 1
    sleep 5; waited=$(( waited + 5 ))
  done
}
gh_release() {
  [ -n "$GH_LOCK_SHA" ] || return 0
  local holder
  # Never delete a lock that another Host took over after presuming this one stale.
  if ! holder=$(gh_lock_holder); then
    say "WARNING: could not read GitHub merge lock ${GH_LOCK_REF} to release it; it expires after ${STALE_AFTER}s"
  elif [ "$holder" = "$GH_LOCK_SHA" ]; then
    gh api -X DELETE "repos/${REPO}/git/refs/heads/${GH_LOCK_REF}" >/dev/null 2>&1 \
      || say "WARNING: could not delete GitHub merge lock ${GH_LOCK_REF}; it expires after ${STALE_AFTER}s"
  fi
  GH_LOCK_SHA=""
}
release() { gh_release; rm -rf "$LOCK_DIR"; }

acquire || { say "could not take the merge lock within ${LOCK_TIMEOUT}s"; exit 4; }
trap release EXIT
if [ -n "$HOST" ]; then
  GH_RC=0; gh_acquire || GH_RC=$?
  case "$GH_RC" in
    0) : ;;
    1) say "could not take the GitHub merge lock within ${LOCK_TIMEOUT}s"; exit 4 ;;
    *) exit "$GH_RC" ;;
  esac
fi

say "lock taken; verifying against ${BASE} as it is now"

# ---- the freshness check ---------------------------------------------------
# Done in a throwaway worktree so the branch under test is never mutated: the
# gate proves a merge, it does not perform one locally and it never pushes.
SCRATCH=$(mktemp -d)
cleanup() { git -C "$REPO_PATH" worktree remove --force "$SCRATCH" 2>/dev/null || true; rm -rf "$SCRATCH" "${META:-}" "${DIFF:-}"; release; }
trap cleanup EXIT

# ---- the head guard --------------------------------------------------------
# Review evidence belongs to one commit. If the branch moved after the Reviewer
# passed it, the tests it reran and the diff it read describe something else.
pr_head() { python3 "$GITHUB_READ" --kind head -- pr view "$PR" ${REPO:+--repo "$REPO"} --json headRefName,headRefOid \
              -q '.headRefName + " " + .headRefOid'; }
HEAD=$(pr_head) || exit $?
read -r HEAD_REF HEAD_SHA <<<"$HEAD"
[ -n "${HEAD_SHA:-}" ] || { say "could not read the PR head from GitHub"; exit 1; }
# Fork F12 (keystone #808): a lane read that halted this card alone (exit 77) means its
# evidence is incomplete. The gate's own reads are STRICT and never write one.
CARD=$(sed -nE 's/^issue-([1-9][0-9]*)-.*/\1/p' <<<"$HEAD_REF")
[ -z "$CARD" ] || python3 "$GITHUB_READ" --check --card "$CARD" || exit $?
pr_state() { python3 "$GITHUB_READ" --kind merge-state -- pr view "$PR" ${REPO:+--repo "$REPO"} --json state,mergeCommit,headRefOid; }
STATE=$(pr_state) || exit $?
if [ "$(echo "$STATE" | jq -r .state)" = MERGED ]; then
  say "already merged; no verification, migration, or merge is repeated"
  exit 0
fi
[ "$(echo "$STATE" | jq -r .state)" = OPEN ] || { say "PR is closed; refusing merge"; exit 3; }
if [ -n "$EXPECT_HEAD" ]; then
  case "$HEAD_SHA" in
    "$EXPECT_HEAD"*) : ;;
    *) say "head moved: reviewed ${EXPECT_HEAD}, PR head is now ${HEAD_SHA}"
       say "the review evidence is void — send the card back to Review"
       exit 6 ;;
  esac
else
  say "WARNING: no --expect-head; pinning the head read now (${HEAD_SHA}), not the reviewed one"
fi

# ---- merge policy + migration plan ----------------------------------------
# One read of the PR's labels, paths, size and body plus its diff, classified by
# super-board-merge-policy.py (beside this script). Unreadable → human: a policy
# the gate cannot evaluate must not default to "merge".
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Outside $SCRATCH: `git worktree add` below needs that directory empty.
META=$(mktemp); DIFF=$(mktemp)
python3 "$GITHUB_READ" --kind metadata -- pr view "$PR" ${REPO:+--repo "$REPO"} --json labels,files,additions,deletions,changedFiles,body > "$META"
python3 "$GITHUB_READ" --kind diff --meta "$META" -- pr diff "$PR" ${REPO:+--repo "$REPO"} > "$DIFF"
PLAN=$(python3 "$HERE/super-board-merge-policy.py" --config "$CONFIG" --meta "$META" --diff "$DIFF") || {
  echo "human-gate: policy — could not classify the PR (unreadable metadata)"
  say "merge policy could not be evaluated — a human merges this one"; exit 7; }

# The label is display-only. A request posted before `done` pins the exact head
# and policy/commands. Re-read trusted approval evidence; never mint it here.
APPROVED=false
approval_check() {
  APPROVAL=$(python3 "$HERE/super-board-approval.py" --repo "$REPO" --pr "$PR" \
    --head "$HEAD_SHA" --plan "$PLAN") || APPROVAL='{"approved":false}'
  python3 "$GITHUB_READ" --check || exit $?
  APPROVED=$(echo "$APPROVAL" | jq -r '.approved // false')
}
approval_request() {
  python3 "$HERE/super-board-approval.py" --request --repo "$REPO" --pr "$PR" \
    --head "$HEAD_SHA" --plan "$PLAN"
}
HUMAN=$(echo "$PLAN" | jq -r '.human[] | "human-gate: \(.category) — \(.why)"')
if [ -n "$HUMAN" ] || [ "$(echo "$PLAN" | jq '.needs_you | length')" -gt 0 ]; then
  approval_check
fi
if [ -n "$HUMAN" ] && [ "$APPROVED" != true ]; then
  echo "$HUMAN"
  echo "$PLAN" | jq -r '.needs_you[] | "needs-you: " + .'
  approval_request
  say "merge policy: waiting for a trusted human to approve this exact head"; exit 7
fi

# ---- CI must be green (fork F1) ------------------------------------------
# Only when the config has `ci_required_checks`. Checked before the build proof
# and the migrations so a red PR spends neither. Precedence: red > cannot-start >
# runs_dir-only (zero checks, every file under paths.runs_dir: green) > pending >
# green. Pending covers a running check, an empty rollup ("no evidence" must not
# read as "all passed"), a required check that is missing or SKIPPED, and, with
# an empty list, a head whose every check is SKIPPED.
# One rollup read serves both the CI check and the Adversarial review (fork F16).
ADVERSARIAL_CONTEXT=super-review/adversarial
ADVERSARIAL_ON=$(echo "$CONFIG_JSON" | jq -r '(.adversarial_reviewer | objects | .enabled) == true')
# ADR-0008: Codex is a second Adversarial reviewer, only under the master switch above.
CODEX_ON=$(echo "$CONFIG_JSON" | jq -r --arg on "$ADVERSARIAL_ON" '$on == "true" and ((.adversarial_reviewer.codex | objects | .enabled) == true)')
CI_ON=$(echo "$CONFIG_JSON" | jq -r 'has("ci_required_checks")')
if [ "$CI_ON" = true ] || [ "$ADVERSARIAL_ON" = true ]; then
  CHECKS=$(python3 "$GITHUB_READ" --kind checks -- pr view "$PR" ${REPO:+--repo "$REPO"} --json headRefOid,statusCheckRollup) || exit $?
  CI_HEAD=$(echo "$CHECKS" | jq -r .headRefOid)
  if [ "$CI_HEAD" != "$HEAD_SHA" ]; then
    say "head moved while reading CI: pinned ${HEAD_SHA}, PR head is now ${CI_HEAD}"
    say "the review evidence is void — send the card back to Review"
    exit 6
  fi
fi
if [ "$CI_ON" = true ]; then
  # A re-run keeps its earlier attempts in the rollup under the same name, so keep
  # only the latest attempt of each check: a still-running attempt first, then the
  # latest completedAt, then the highest job id. The Adversarial review status
  # (fork F16) is not CI: every super-review/adversarial* context (legacy, -gemini,
  # -codex) is dropped here, whether or not it is enabled, so it never reads as a
  # failed, pending or green check.
  CI_LATEST=$(echo "$CHECKS" | jq -c --arg adv "$ADVERSARIAL_CONTEXT" '
    .statusCheckRollup
    | map(select(.__typename != "StatusContext" or ((.context // "") | (. != $adv and (startswith($adv + "-") | not)))))
    | group_by([.workflowName // "", .name // .context // "unnamed"])
    | map(max_by([
        (if (.__typename != "StatusContext" and .status != "COMPLETED") then 1 else 0 end),
        (.completedAt // .createdAt // ""),
        ((.detailsUrl // .targetUrl // "") | (capture("/job/(?<id>[0-9]+)").id // "0") | tonumber)
      ]))')
  CI_CLASSIFIED=$(echo "$CI_LATEST" | jq -r '
    .[] |
    (.name // .context // "unnamed") as $n |
    if .__typename == "StatusContext" then
      (if .state == "SUCCESS" then empty
       elif (.state == "PENDING" or .state == "EXPECTED") then "pending\t\($n)"
       else "failed\t\($n)" end)
    else
      (if .status != "COMPLETED" then "pending\t\($n)"
       elif (.conclusion == "SUCCESS" or .conclusion == "SKIPPED" or .conclusion == "NEUTRAL") then empty
       elif .conclusion == "STARTUP_FAILURE" then "cannot-start\t\($n)"
       else "failed\t\($n) (\(.conclusion // "unknown"))" end)
    end')
  CI_TOTAL=$(echo "$CI_LATEST" | jq 'length')
  # One line per required name missing from the rollup or whose latest attempt
  # was SKIPPED. Matched on the check name alone, in any workflow.
  CI_REQUIRED=$(echo "$CONFIG_JSON" | jq -c '.ci_required_checks // [] | map(select(type == "string"))')
  CI_REQUIRED_GAPS=$(echo "$CI_LATEST" | jq -r --argjson req "$CI_REQUIRED" '
    . as $latest | $req[] | . as $want |
    ([$latest[] | select((.name // .context) == $want)] | first) as $c |
    if $c == null then "\($want) (required, missing)"
    elif ($c.__typename != "StatusContext" and $c.status == "COMPLETED" and $c.conclusion == "SKIPPED")
      then "\($want) (required, skipped)"
    else empty end')
  CI_ALL_SKIPPED=$(echo "$CI_LATEST" | jq -r 'length > 0 and all(.[];
    .__typename != "StatusContext" and .status == "COMPLETED" and .conclusion == "SKIPPED")')
  # Same default as merge-policy (an empty value falls back too).
  RUNS_DIR=$(echo "$CONFIG_JSON" | jq -r '(.paths.runs_dir // "" | if . == "" then "docs/super-board/runs" else . end) | sub("/+$"; "")')
  CI_RUNS_ONLY=false
  if [ -n "$RUNS_DIR" ]; then
    CI_RUNS_ONLY=$(jq -r --arg dir "$RUNS_DIR/" '(.files | length) > 0 and all(.files[]; .path | startswith($dir))' "$META")
  fi
  ci_emit() { echo "$CI_CLASSIFIED" | awk -F'\t' -v k="$1" -v p="$2" '$1==k {print p ": " $2}'; }
  ci_gaps() { echo "$CI_REQUIRED_GAPS" | awk 'NF {print "ci-pending: " $0}'; }
  CI_CODE=0
  if echo "$CI_CLASSIFIED" | grep -q '^failed'; then
    ci_emit failed ci-failed; say "CI failed on ${HEAD_SHA} — a Build pass must fix it"; CI_CODE=20
  elif echo "$CI_CLASSIFIED" | grep -q '^cannot-start'; then
    ci_emit cannot-start ci-cannot-start; say "CI cannot start on ${HEAD_SHA} — a human must fix the runner or budget"; CI_CODE=22
  elif [ "$CI_TOTAL" -eq 0 ] && [ "$CI_RUNS_ONLY" = true ]; then
    say "CI green on ${HEAD_SHA}: no checks, and every changed file is under ${RUNS_DIR}/"
  elif [ "$CI_TOTAL" -eq 0 ]; then
    echo "ci-pending: no checks reported yet"; say "no CI check reported on ${HEAD_SHA} yet"; CI_CODE=21
  elif echo "$CI_CLASSIFIED" | grep -q '^pending'; then
    ci_emit pending ci-pending; ci_gaps
    say "CI is still running on ${HEAD_SHA}"; CI_CODE=21
  elif [ -n "$CI_REQUIRED_GAPS" ]; then
    ci_gaps
    say "a required check has not run on ${HEAD_SHA} (a draft may skip every job; mark it ready for review)"; CI_CODE=21
  elif [ "$CI_REQUIRED" = '[]' ] && [ "$CI_ALL_SKIPPED" = true ]; then
    echo "ci-pending: every check SKIPPED (ci_required_checks is empty)"
    say "every check on ${HEAD_SHA} was SKIPPED: CI has not run (a draft?), which is not green"; CI_CODE=21
  else
    say "CI green on ${HEAD_SHA} (${CI_TOTAL} check(s))"
  fi
  if [ "$CI_CODE" -ne 0 ]; then
    if [ "$DRY" -eq 1 ]; then say "dry run: a real run would exit ${CI_CODE} here"; else exit "$CI_CODE"; fi
  fi
fi

# ---- Adversarial review must pass on this head (fork F16, ADR-0005, ADR-0008) --
# Only when `adversarial_reviewer.enabled` is true; off, every status is ignored.
# One status per Adversarial reviewer: Gemini always, Codex with codex.enabled.
# The rollup lists the pinned head's statuses only, so a pass set on an older
# head is simply missing here. Latest status of a context wins: SUCCESS goes
# ahead; missing, PENDING/EXPECTED, FAILURE/ERROR → exit 23. The legacy
# super-review/adversarial counts for Gemini only while -gemini is missing, so an
# old pass never masks a newer -gemini failure. The gate only reads the statuses;
# the Adversarial review runner sets them, including the Reviewer's "Claude
# dispute" (runner --dispute, ADR-0006) of every blocking finding of one reviewer.
adversarial_latest() {
  echo "$CHECKS" | jq -c --arg ctx "$1" '
    [.statusCheckRollup[] | select(.__typename == "StatusContext" and .context == $ctx)]
    | max_by(.startedAt // "") // empty'
}
if [ "$ADVERSARIAL_ON" = true ]; then
  ADV_FAILED=0
  ADV_REVIEWERS=gemini
  [ "$CODEX_ON" = true ] && ADV_REVIEWERS="gemini codex"
  for reviewer in $ADV_REVIEWERS; do
    ctx="${ADVERSARIAL_CONTEXT}-${reviewer}"
    ADV=$(adversarial_latest "$ctx")
    if [ -z "$ADV" ] && [ "$reviewer" = gemini ]; then
      LEGACY=$(adversarial_latest "$ADVERSARIAL_CONTEXT")
      [ -n "$LEGACY" ] && { ADV=$LEGACY; ctx=$ADVERSARIAL_CONTEXT; }
    fi
    # The rollup carries no status description; the reason is on the commit status itself.
    ADV_STATE=$(echo "${ADV:-null}" | jq -r '.state // "MISSING"')
    case "$ADV_STATE" in
      SUCCESS) say "Adversarial review passed on ${HEAD_SHA} (${ctx})" ;;
      MISSING) echo "adversarial-missing: no ${ctx} status on ${HEAD_SHA}" ;;
      PENDING|EXPECTED) echo "adversarial-pending: ${ctx} is ${ADV_STATE} on ${HEAD_SHA}" ;;
      *) echo "adversarial-failed: ${ctx} is ${ADV_STATE} on ${HEAD_SHA}" ;;
    esac
    if [ "$ADV_STATE" != SUCCESS ]; then ADV_FAILED=1; fi
  done
  if [ "$ADV_FAILED" -eq 1 ]; then
    say "no passing Adversarial review on ${HEAD_SHA}: run the Adversarial step"
    if [ "$DRY" -eq 1 ]; then say "dry run: a real run would exit 23 here"; else exit 23; fi
  fi
fi

git -C "$REPO_PATH" fetch origin "$HEAD_REF" "$BASE" --quiet

git -C "$REPO_PATH" worktree add --detach "$SCRATCH" "$HEAD_SHA" --quiet 2>/dev/null || {
  say "could not create a scratch worktree for ${HEAD_REF}@${HEAD_SHA}"; exit 5; }

if ! git -C "$SCRATCH" merge "origin/${BASE}" --no-edit --quiet 2>/dev/null; then
  CONFLICTS=$(git -C "$SCRATCH" diff --name-only --diff-filter=U | tr '\n' ' ')
  say "the base does not merge in cleanly — conflicts: ${CONFLICTS}"
  say "this is a rebase pass for the Builder lane, not a Blocked card"
  exit 5
fi

# ---- flaky Browser rerun (fork F17) ---------------------------------------
# keystone-api 2026-12-06: 4 of 9 gate failures were Browser tests outside the
# diff that passed on the next gate unchanged, and each bounce cost a whole Build,
# QA and Review round. So a failed Browser command (its text matches
# merge_gate.flaky_rerun.match, default "browser", case-insensitive) reruns only
# its failed test files, once per gate run, here inside the lock and the scratch
# worktree. Every other command stays strict. No rerun, and exit 2 as before, when
# the output gives no failure count, any failure maps to no Browser test file (the
# mapped count must equal the runner's own count; see flaky_scan), the output
# names no test file, a named file is not tracked in the tree, more than
# max_files (default 2) failed, or a failed file is in the PR's diff (no
# page-to-test mapping is attempted). A pass prints one stdout line per file,
# `flaky: <test> passed on rerun (first-run log: <path>)`, and appends one line per
# file to flaky-tests.jsonl beside the kept logs; that file is not a gate-*.log, so
# the 14-day prune never takes it. The gate itself makes no GitHub writes.
#
# Parse: unset = Pest, `FAILED  Tests\Browser\Foo\BarTest > ...` becomes
# tests/Browser/Foo/BarTest.php; laravel/pao's JSON line (an agent run prints it
# instead of the FAILED lines) is read too, by `.test` class, `.trace`, then `.file`.
# Set = a regex whose first capture group is the test file path as the runner
# takes it, and parse_count = a regex whose first capture group is the runner's
# failure count; with no parse_count there is no count, so it stays strict. Rerun: the command line, `{cmd}` = the
# failed command. `{file}` = one failed file: the line runs once per file, and
# every run must pass. `{files}` = all the failed files, space-separated, in one
# run. Default "{cmd} {file}" with the Pest parse only: a custom parse with no
# rerun stays strict, so a non-Pest runner opts in by setting both. One file per
# run because Pest's --parallel runner (paratest) takes a single path: keystone-api
# 2026-12-07, "{cmd} {files}" with two failed files died "Too many arguments"
# before any test ran, and the Flaky pass never came.
FLAKY_USED=0 FLAKY_FOR=
FLAKY_LINES=(); FLAKY_RECORDS=()
# flaky_scan accounts for every failure, not just the ones whose file is easy to
# read (wusm-elentra-1x-api PR #1599, 2026-12-10: pao's `.file` for a Pest Browser
# assertion is the vendor exception class, so 4 of 5 failures were dropped, the
# one file left was rerun, passed, and the PR merged with 4 files never rerun).
# It prints {count, files, unmapped}: count = the runner's own failure count (null
# when the output gives none), files = one test file per mapped failure (not
# deduped), unmapped = names of failures that map to no Browser test file.
#   Pest text: count = the sum of `N failed` on `Tests:` summary lines; each
#     line that starts with `FAILED  <class> > ...` maps by its class (a FAILED
#     string inside a message is not a failure).
#   pao JSON: count = .failed + .errors; each failures[] / error_details[] entry
#     maps by its `.test` class (`P\Tests\Browser\Foo\BarTest::it ...`), then the
#     first `.trace` frame that is a *Test.php under tests/Browser/, then
#     `.file` the same way. Any unmapped failure stops the rerun, even when the
#     counts match.
#   Custom parse: files = the parse capture per matching line; count = the sum of
#     the parse_count capture, null without parse_count (so no rerun).
flaky_scan() {  # $1 = log; prints the JSON object; 1 = unreadable
  local lines='[inputs | gsub("\u001b\\[[0-9;]*[A-Za-z]"; "")] as $l'
  if [ -n "$FLAKY_PARSE" ]; then
    jq -Rn --arg re "$FLAKY_PARSE" --arg cre "$FLAKY_PARSE_COUNT" '
      '"$lines"'
      | {files: [$l[] | (match($re).captures[0].string // empty)],
         count: (if $cre == "" then null
                 else [$l[] | (match($cre).captures[0].string // empty) | tonumber] | if length == 0 then null else add end end),
         unmapped: []}' "$1" 2>/dev/null
    return
  fi
  jq -Rn '
    def cls: (capture("(?:^|\\\\)Tests\\\\Browser\\\\(?<c>[A-Za-z0-9_\\\\]+)").c | "tests/Browser/" + gsub("\\\\"; "/") + ".php") // empty;
    def path: (capture("(?:^|/)tests/Browser/(?<p>[A-Za-z0-9_./-]+?Test\\.php)").p | "tests/Browser/" + .) // empty;
    def detail: [(.test | strings | cls), (.trace[]? | strings | path), (.file | strings | path)][0];
    '"$lines"'
    | [$l[] | capture("^\\s*FAILED\\s+(?<t>\\S+)").t | {name: ., file: ([cls][0])}] as $text
    | [$l[] | capture("Tests:.*?\\b(?<n>[0-9]+) failed").n | tonumber] as $sums
    | [$l[] | (fromjson? // empty) | objects | select(has("failures") or has("error_details") or has("failed") or has("errors"))] as $pao
    | [$pao[] | (.failures // [])[], (.error_details // [])[] | {name: (.test // .file // "?"), file: detail}] as $det
    | ($text + $det) as $all
    | {count: (if ($sums | length) + ($pao | length) == 0 then null
               else ($sums | add // 0) + ([$pao[] | (.failed // 0) + (.errors // 0)] | add // 0) end),
       files: [$all[] | .file | strings],
       unmapped: [$all[] | select(.file == null) | .name]}' "$1" 2>/dev/null
}
path_in() {  # $1 = file, stdin = paths; 0 = a path equals $1 or ends in /$1
  awk -v f="$1" 'NF && ($0 == f || substr($0, length($0) - length(f)) == "/" f) {hit=1} END {exit !hit}'
}
flaky_rerun() {  # $1 = failed command; 0 = every failed file passed on its rerun
  local cmd="$1" dir f list tracked changed base n first rerun_log at host
  local files=()
  [ "$FLAKY_ON" = true ] && [ "$FLAKY_USED" -eq 0 ] || return 1
  jq -en --arg c "$cmd" --arg re "$FLAKY_MATCH" '$c | test($re; "i")' >/dev/null || return 1
  FLAKY_USED=1 FLAKY_FOR="$cmd"
  [ -n "$FLAKY_RERUN" ] || { say "flaky rerun: merge_gate.flaky_rerun sets parse but no rerun; no rerun"; return 1; }
  # Every guard fails closed: this function runs with set -e off (it is called in a
  # `&&` list), so each step that can fail is checked by hand.
  local scan count mapped
  scan=$(flaky_scan "$SCRATCH/.verify.log") && [ -n "$scan" ] \
    && count=$(echo "$scan" | jq -r '.count // "none"') && mapped=$(echo "$scan" | jq -r '.files | length') \
    || { say "flaky rerun: the output could not be read; no rerun"; return 1; }
  if ! [[ "$count" =~ ^[1-9][0-9]*$ ]]; then
    say "flaky rerun: the output gives no failure count; no rerun"; return 1
  fi
  if [ "$mapped" -ne "$count" ] || [ "$(echo "$scan" | jq '.unmapped | length')" -gt 0 ]; then
    if [ "$mapped" -lt "$count" ]; then
      say "flaky rerun: $(( count - mapped )) of ${count} failures name no test file; no rerun"
    elif [ "$mapped" -eq "$count" ]; then
      say "flaky rerun: $(echo "$scan" | jq '.unmapped | length') failures name no test file; no rerun"
    else
      say "flaky rerun: ${mapped} failures read but the runner reports ${count}; no rerun"
    fi
    list=$(echo "$scan" | jq -r '.unmapped | join(", ")')
    [ -z "$list" ] || say "flaky rerun: no test file for: ${list}"
    return 1
  fi
  list=$(echo "$scan" | jq -r '.files[]' | sort -u)
  while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done <<<"$list"
  n=${#files[@]}
  if [ "$n" -eq 0 ]; then say "flaky rerun: no failed test file could be read from the output; no rerun"; return 1; fi
  if [ "$n" -gt "$FLAKY_MAX" ]; then say "flaky rerun: ${n} test files failed (max_files ${FLAKY_MAX}); no rerun"; return 1; fi
  # Files go through eval below: only plain relative paths that the tree tracks.
  # The command may cd first, so a file matches a tracked path it equals or ends.
  tracked=$(git -C "$SCRATCH" ls-files) \
    && base=$(git -C "$SCRATCH" merge-base "origin/${BASE}" "$HEAD_SHA") \
    && changed=$(git -C "$SCRATCH" diff --name-only "$base" "$HEAD_SHA") \
    || { say "flaky rerun: could not list the tree or the PR's diff; no rerun"; return 1; }
  for f in "${files[@]}"; do
    if ! [[ "$f" =~ ^[A-Za-z0-9_./-]+$ ]] || [[ "$f" == /* || "$f" == *..* ]] \
       || ! printf '%s\n' "$tracked" | path_in "$f"; then
      say "flaky rerun: ${f} is not a test file in the tree; no rerun"; return 1
    fi
    if printf '%s\n' "$changed" | path_in "$f"; then
      say "flaky rerun: ${f} is in the PR's diff; no rerun"; return 1
    fi
  done
  dir="$(dirname "$LOCK_DIR")"
  # One UTC stamp per gate run names the pair, so a re-ask on the same head keeps
  # the earlier run's logs (PR #1599 had two flaky: lines naming one path). Two
  # runs in one second get a -2, -3 suffix. No %N: BSD date has none.
  local stem k=1
  stem="${dir}/gate-${PR}-${HEAD_SHA:0:7}-$(date -u +%Y%m%dT%H%M%SZ)"
  first="${stem}-first.log"
  while [ -e "$first" ]; do k=$((k + 1)); first="${stem}-${k}-first.log"; done
  rerun_log="${first%-first.log}-rerun.log"
  cp "$SCRATCH/.verify.log" "$first" || { say "flaky rerun: could not keep the first-run log; no rerun"; return 1; }
  # {files}: one run with every file. Else {file}: one run per file. A "{file}"
  # gsub never touches "{files}", so the order only matters for templates with both.
  local runs=() line
  case "$FLAKY_RERUN" in
    *"{files}"*) runs=("$(jq -rn --arg t "$FLAKY_RERUN" --arg c "$cmd" --arg f "${files[*]}" '$t | gsub("\\{files\\}"; $f) | gsub("\\{cmd\\}"; $c)')") ;;
    *) for f in "${files[@]}"; do
         runs+=("$(jq -rn --arg t "$FLAKY_RERUN" --arg c "$cmd" --arg f "$f" '$t | gsub("\\{file\\}"; $f) | gsub("\\{cmd\\}"; $c)')")
       done ;;
  esac
  : > "$rerun_log"
  for line in "${runs[@]}"; do
    say "flaky rerun (once): ${line}"
    if ! ( cd "$SCRATCH" && eval "$line" ) >>"$rerun_log" 2>&1; then
      say "FAILED on rerun: ${line}"
      tail -30 "$rerun_log" >&2
      say "both verify logs kept: ${first} ${rerun_log}"
      return 1
    fi
  done
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ); host="${HOST:-$(hostname -s 2>/dev/null || hostname)}"
  for f in "${files[@]}"; do
    FLAKY_LINES+=("flaky: ${f} passed on rerun (first-run log: ${first})")
    FLAKY_RECORDS+=("$(jq -nc --arg at "$at" --arg pr "$PR" --arg head "$HEAD_SHA" --arg test "$f" --arg host "$host" \
      --arg first "$first" --arg rerun "$rerun_log" \
      '{at:$at, pr:($pr | tonumber? // $pr), head:$head, test:$test, host:$host, logs:[$first, $rerun]}')")
  done
  say "flaky rerun passed: ${files[*]}"
  return 0
}

for cmd in "${VERIFY[@]}"; do
  say "verify: ${cmd}"
  if ! ( cd "$SCRATCH" && eval "$cmd" ) >"$SCRATCH/.verify.log" 2>&1; then
    say "FAILED: ${cmd}"
    tail -30 "$SCRATCH/.verify.log" >&2
    flaky_rerun "$cmd" && continue
    # Keep the whole log (fork F8): cleanup deletes $SCRATCH, and the next pass
    # needs it to tell a real failure from a load timeout. Pruned after 14 days.
    KEPT_LOG="$(dirname "$LOCK_DIR")/gate-${PR}-${HEAD_SHA:0:7}.log"
    cp "$SCRATCH/.verify.log" "$KEPT_LOG" 2>/dev/null && say "full verify log kept at ${KEPT_LOG}"
    if [ "$FLAKY_FOR" = "$cmd" ]; then
      # A failed Browser run that no Flaky rerun cleared: a rebase fixes nothing.
      say "${cmd} failed against ${BASE} and no Flaky rerun cleared it — send it back to Build"
    else
      say "the branch is stale against ${BASE} — send it back to Build for a rebase pass"
    fi
    exit 2
  fi
done
# After the loop, so a gate that bounces on a later strict command records no
# Flaky pass. A dry run prints the lines but records nothing.
for l in ${FLAKY_LINES[@]+"${FLAKY_LINES[@]}"}; do echo "$l"; done
if [ "$DRY" -eq 0 ]; then
  for r in ${FLAKY_RECORDS[@]+"${FLAKY_RECORDS[@]}"}; do echo "$r" >> "$(dirname "$LOCK_DIR")/flaky-tests.jsonl"; done
fi
say "verified green against ${BASE} (${#VERIFY[@]} command(s))"

python3 "$GITHUB_READ" --check ${CARD:+--card "$CARD"}

# ---- migrations (inside the lock, after the build proof) -------------------
# Run the configured migrate command for every allowed env, from the verified
# scratch tree. Collect, never stop early, so a human gets every command at once.
NEEDS=()
while IFS= read -r line; do [ -n "$line" ] && NEEDS+=("$line"); done \
  < <(echo "$PLAN" | jq -r '.needs_you[]')
if [ "$(echo "$PLAN" | jq '.migrations | length')" -gt 0 ]; then
  say "migrations in this PR: $(echo "$PLAN" | jq -r '.migrations | join(" ")')"
  while IFS=$'\t' read -r env cmd; do
    [ -n "$env" ] || continue
    if [ "$DRY" -eq 1 ]; then say "dry run: would migrate ${env}: ${cmd}"; continue; fi
    say "migrate ${env}: ${cmd}"
    python3 "$GITHUB_READ" --check ${CARD:+--card "$CARD"}
    if ! ( cd "$SCRATCH" && eval "$cmd" ) >"$SCRATCH/.migrate.log" 2>&1; then
      say "FAILED: migrate ${env}"; tail -20 "$SCRATCH/.migrate.log" >&2
      NEEDS+=("${cmd}   # ${env}: failed in the merge gate — fix, run it, then mark done")
    fi
  done < <(echo "$PLAN" | jq -r '.run[] | [.env, .cmd] | @tsv')
fi
if [ "${#NEEDS[@]}" -gt 0 ]; then
  if [ "$APPROVED" = true ] && [ "$(echo "$PLAN" | jq '.needs_you | length')" -eq "${#NEEDS[@]}" ]; then
    say "a trusted human confirmed the current head and human steps"
  else
    for n in "${NEEDS[@]}"; do echo "needs-you: $n"; done
    approval_request
    say "🙋 needs you before this merges — card → Blocked with the commands above"
    exit 8
  fi
fi

# An approval can be superseded while verification/migrations run. Re-read just
# before merging; GitHub independently pins the code with --match-head-commit.
if [ "$APPROVED" = true ]; then
  # Code remains pinned; body-declared human steps and config can change without
  # a commit. Reclassify them too instead of reusing the old approval scope.
  python3 "$GITHUB_READ" --kind metadata -- pr view "$PR" ${REPO:+--repo "$REPO"} --json labels,files,additions,deletions,changedFiles,body > "$META"
  PLAN=$(python3 "$HERE/super-board-merge-policy.py" --config "$CONFIG" --meta "$META" --diff "$DIFF") || {
    say "human approval scope could not be refreshed"; exit 7; }
  approval_check
  if [ "$APPROVED" != true ]; then
    approval_request
    say "human approval changed during verification; keep the card Blocked"
    if [ -n "$HUMAN" ]; then exit 7; else exit 8; fi
  fi
fi

# ---- the merge -------------------------------------------------------------
if [ "$DRY" -eq 1 ]; then
  say "dry run: would squash-merge PR #${PR}"
  exit 0
fi

# --match-head-commit makes GitHub refuse if anything was pushed after HEAD_SHA,
# including during the verification run above.
python3 "$GITHUB_READ" --check ${CARD:+--card "$CARD"}
if gh pr merge "$PR" ${REPO:+--repo "$REPO"} --squash --delete-branch \
     ${SUBJECT:+--subject "$SUBJECT"} ${MSG_FILE:+--body-file "$MSG_FILE"} \
     --match-head-commit "$HEAD_SHA" 2>&1 | tail -3 >&2; then
  say "merged ${HEAD_SHA}"
  # Post-merge tidy-up: drop worktrees and local branches the merge just made
  # redundant. Optional (only when the cleanup-wt hook is installed), local-only, and it
  # can never fail the merge that already happened.
  if [ -f "$REPO_PATH/.claude/hooks/cleanup-wt.py" ]; then
    ( cd "$REPO_PATH" && python3 .claude/hooks/cleanup-wt.py --post-merge --base "$BASE" </dev/null ) >&2 || true
  fi
  exit 0
fi
STATE=$(pr_state) || exit $?
if [ "$(echo "$STATE" | jq -r .state)" = MERGED ]; then
  say "merge response was lost; GitHub confirms the merge commit"
  exit 0
fi
NOW_SHA=$(echo "$STATE" | jq -r .headRefOid)
if [ "$NOW_SHA" != "$HEAD_SHA" ]; then
  say "head moved during the gate: verified ${HEAD_SHA}, PR head is now ${NOW_SHA}"
  say "the review evidence is void — send the card back to Review"
  exit 6
fi
python3 "$GITHUB_READ" --halt "Merge response failed and GitHub has not confirmed a merge; reconcile PR #${PR} before restarting. No merge was retried."
