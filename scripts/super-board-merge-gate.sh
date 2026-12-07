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
# commit). Waiting past --lock-timeout exits 4, like the local lock. Without
# --host: zero refs calls.
#
# Fork F18 (ai-core#71, ADR-0007): the lock is never left behind on purpose.
# - Every ref write is judged by reading the ref back, not by gh's exit code: a
#   create whose response was lost still holds the lock.
# - A Lock takeover is a compare-and-swap: a new lock commit whose parent is the
#   old lock, applied with a non-forced PATCH, which GitHub accepts only while the
#   ref still points at the old lock. A lock tagged `host=<this Host>` is taken
#   over at once (this gate holds the Local merge lock, so its holder is gone);
#   another Host's lock only after --stale-after, as before.
# - The release runs first on exit, before the scratch worktree is removed, and
#   tries 3 times (waits of 2s and 4s). If every try fails, the exit code stands
#   and stdout has one `lock-leak: super-board-lock/<base> <sha> host=<name>` line
#   for the Reviewer to report.
# - Every gate tees its stderr to inflight/gate-<PR>-<sha7>.log (with or without
#   --host), pruned after 14 days. A failed verify keeps its full output beside it
#   as gate-<PR>-<sha7>-verify.log (fork F8).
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
#      F16; only with `adversarial_reviewer.enabled`). The latest
#      `super-review/adversarial` commit status on the pinned head is missing
#      (never run, or set only on an older head), pending, or failed/error.
#      Stdout has one `adversarial-missing:` / `adversarial-pending:` /
#      `adversarial-failed:` line (the rollup has no status description; read it
#      on the commit). Nothing ran, nothing merged; the card stays in Review.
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
#   The `super-review/adversarial` status (fork F16) is never counted as CI.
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
# A custom parse with no rerun stays strict: the default line may suit only Pest.
FLAKY_RERUN=$(echo "$FLAKY_CFG" | jq -r 'if (.parse // "") != "" and (.rerun // "") == "" then "" else .rerun // "{cmd} {files}" end')
FLAKY_MAX=$(echo "$FLAKY_CFG" | jq -r '.max_files // 2')
if [ "$FLAKY_ON" = true ]; then
  [[ "$FLAKY_MAX" =~ ^[1-9][0-9]*$ ]] || { echo "merge_gate.flaky_rerun.max_files must be a positive whole number, got: $FLAKY_MAX" >&2; exit 64; }
  for re in "$FLAKY_MATCH" ${FLAKY_PARSE:+"$FLAKY_PARSE"}; do
    jq -n --arg re "$re" '"" | test($re)' >/dev/null 2>&1 || { echo "merge_gate.flaky_rerun: not a valid regex: $re" >&2; exit 64; }
  done
  case "$FLAKY_RERUN" in ""|*"{files}"*) : ;; *) echo "merge_gate.flaky_rerun.rerun must contain {files}, got: $FLAKY_RERUN" >&2; exit 64 ;; esac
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
INFLIGHT="$(dirname "$LOCK_DIR")"
mkdir -p "$INFLIGHT"
# Fork F8: prune kept gate logs (gate-<PR>-<sha7>*.log, below) older than 14 days.
find "$INFLIGHT" -maxdepth 1 -type f -name 'gate-*.log' -mmin +20160 -delete 2>/dev/null || true

say() { echo "[merge-gate #${PR}] $*" >&2; }

# ---- the gate log (fork F18) -----------------------------------------------
# keystone-api 2026-12-06: a gate merged and left its GitHub merge lock, and
# nothing recorded why. Every gate now tees its stderr to gate-<PR>-<sha7>.log,
# named from --expect-head, else provisionally until the head is read. A FIFO and
# a background tee rather than `exec 2> >(tee)`: bash 3.2 (macOS) cannot wait on a
# process substitution, so the log could be cut short when the gate returns.
GATE_LOG=""; TEE_PID=""; TEE_DIR=""
# Cleanup is trapped before these are made: never inherit a caller's value and delete it.
SCRATCH=""; META=""; DIFF=""
if [ -n "$EXPECT_HEAD" ]; then GATE_LOG="${INFLIGHT}/gate-${PR}-${EXPECT_HEAD:0:7}.log"
else GATE_LOG="${INFLIGHT}/gate-${PR}-pending-$$.log"; fi
if TEE_DIR=$(mktemp -d 2>/dev/null) && mkfifo "$TEE_DIR/stderr" 2>/dev/null; then
  exec 4>&2
  tee -a "$GATE_LOG" <"$TEE_DIR/stderr" >&4 2>/dev/null &
  TEE_PID=$!
  exec 2>"$TEE_DIR/stderr"
else
  say "WARNING: could not start the gate log; stderr is not kept"
fi
log_close() {  # last step of cleanup: hand stderr back and let tee drain (bounded)
  [ -n "$TEE_PID" ] || return 0
  exec 2>&4 4>&-
  local i=0
  # A verify command that left a daemon holding the FIFO would keep tee open; stop waiting after 2s.
  while kill -0 "$TEE_PID" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.1; i=$(( i + 1 )); done
  kill "$TEE_PID" 2>/dev/null; wait "$TEE_PID" 2>/dev/null
  rm -rf "$TEE_DIR"; TEE_PID=""
}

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
  LOCAL_HELD=1
  date +%s > "$LOCK_DIR/at"; echo "$$" > "$LOCK_DIR/pid"; echo "$PR" > "$LOCK_DIR/pr"
  return 0
}
LOCAL_HELD=0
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
gh_lock_message() {  # $1 = lock commit sha; prints its message, or nothing
  gh api "repos/${REPO}/git/commits/$1" 2>/dev/null | jq -r '.message // empty' 2>/dev/null || true
}
gh_new_lock_commit() {  # $1 = tree, $2 = parent (the lock taken over) or empty; prints the new sha
  # Stamped right before each write, so a lock's age counts from acquisition.
  jq -n --arg m "super-board merge lock host=${HOST} at=$(date -u +%Y-%m-%dT%H:%M:%SZ) epoch=$(date +%s)" \
        --arg t "$1" --arg p "$2" '{message:$m, tree:$t, parents:(if $p == "" then [] else [$p] end)}' \
    | gh api -X POST "repos/${REPO}/git/commits" --input - 2>/dev/null | jq -r '.sha // empty' 2>/dev/null || true
}
gh_holds() {  # $1 = lock commit sha; 0 = the ref points at it now
  local h
  h=$(gh_lock_holder) && [ -n "$h" ] && [ "$h" = "$1" ]
}
# Polls with one GET per turn; the holder's commit is read once per distinct sha,
# and a create is attempted only while no lock ref exists. Every write is judged
# by reading the ref back (fork F18): gh can exit non-zero after GitHub applied it.
gh_acquire() {
  local waited=0 tree commit holder seen="" epoch="" lhost="" msg why failures=0
  python3 "$GITHUB_READ" --check || return $?
  tree=$(python3 "$GITHUB_READ" --kind scalar -- api "repos/${REPO}/commits/${BASE}" --jq .commit.tree.sha) || return $?
  while :; do
    if holder=$(gh_lock_holder); then
      if [ -z "$holder" ]; then
        commit=$(gh_new_lock_commit "$tree" "")
        if [ -n "$commit" ]; then
          gh api -X POST "repos/${REPO}/git/refs" -f "ref=refs/heads/${GH_LOCK_REF}" -f "sha=${commit}" >/dev/null 2>&1 || true
          if gh_holds "$commit"; then
            GH_LOCK_SHA="$commit"
            say "GitHub merge lock ${GH_LOCK_REF} taken for host ${HOST}"
            return 0
          fi
        fi
        # No lock existed and none could be made: a lost race once, a broken token if it repeats.
        failures=$(( failures + 1 ))
      else
        failures=0
        if [ "$holder" != "$seen" ]; then
          seen="$holder"; msg=$(gh_lock_message "$holder")
          epoch=$(printf '%s\n' "$msg" | sed -nE 's/.*epoch=([0-9]+).*/\1/p')
          lhost=$(printf '%s\n' "$msg" | sed -nE 's/.*host=([^ ]+).*/\1/p')
        fi
        # Lock takeover (ADR-0007). Same Host: this gate holds the Local merge lock,
        # so no other gate here is running and the holder is gone. Another Host:
        # only once stale. Unreadable holder = not stale: never stolen without evidence.
        why=""
        if [ -n "$lhost" ] && [ "$lhost" = "$HOST" ]; then
          why="left by this Host (host=${HOST}); this gate holds the Local merge lock, so its holder is gone"
        elif [ -n "$epoch" ] && [ $(( $(date +%s) - epoch )) -gt "$STALE_AFTER" ]; then
          why="abandoned $(( $(date +%s) - epoch ))s ago (stale-after ${STALE_AFTER}s)"
        fi
        if [ -n "$why" ]; then
          say "taking over a GitHub merge lock ${why}"
          # Compare-and-swap: the new commit's parent is the lock we looked at, and a
          # non-forced update is a fast-forward GitHub accepts only while the ref is still there.
          commit=$(gh_new_lock_commit "$tree" "$holder")
          if [ -n "$commit" ]; then
            gh api -X PATCH "repos/${REPO}/git/refs/heads/${GH_LOCK_REF}" -f "sha=${commit}" -F force=false >/dev/null 2>&1 || true
            if gh_holds "$commit"; then
              GH_LOCK_SHA="$commit"
              say "GitHub merge lock ${GH_LOCK_REF} taken over for host ${HOST}"
              return 0
            fi
          fi
          say "takeover of ${GH_LOCK_REF} did not apply (the lock moved, or the write failed); waiting"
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
# Tries 3 times (waits of 2s and 4s). Released = the ref no longer points at this
# gate's commit: deleted, or taken over by another Host after presuming this one
# stale (never delete that one). Never changes the gate's exit code.
gh_release() {
  [ -n "$GH_LOCK_SHA" ] || return 0
  local holder try=1 pause=2
  while :; do
    if holder=$(gh_lock_holder); then
      if [ "$holder" = "$GH_LOCK_SHA" ]; then
        gh api -X DELETE "repos/${REPO}/git/refs/heads/${GH_LOCK_REF}" >/dev/null 2>&1 || true
        holder=$(gh_lock_holder) || holder="$GH_LOCK_SHA"
      fi
      if [ "$holder" != "$GH_LOCK_SHA" ]; then GH_LOCK_SHA=""; return 0; fi
    fi
    [ "$try" -ge 3 ] && break
    say "could not release GitHub merge lock ${GH_LOCK_REF} (try ${try} of 3); retrying in ${pause}s"
    sleep "$pause"; try=$(( try + 1 )); pause=$(( pause * 2 ))
  done
  echo "lock-leak: ${GH_LOCK_REF} ${GH_LOCK_SHA} host=${HOST}"
  say "WARNING: GitHub merge lock ${GH_LOCK_REF} is left behind; it expires after ${STALE_AFTER}s, or this Host's next gate takes it over"
  GH_LOCK_SHA=""
}
release() {
  gh_release
  if [ "$LOCAL_HELD" = 1 ]; then rm -rf "$LOCK_DIR"; LOCAL_HELD=0; fi
}
# Locks first, then the scratch worktree (fork F18): `git worktree remove --force`
# can be slow, and a gate killed during it used to strand both locks. Keeps the
# gate's exit code: a release failure never turns exit 2 into 0, or 0 into 1.
cleanup() {
  local rc=$?
  set +e
  release
  [ -z "${SCRATCH:-}" ] || git -C "$REPO_PATH" worktree remove --force "$SCRATCH" 2>/dev/null
  rm -rf "${SCRATCH:-}" "${META:-}" "${DIFF:-}"
  log_close
  exit "$rc"
}
trap cleanup EXIT

acquire || { say "could not take the merge lock within ${LOCK_TIMEOUT}s"; exit 4; }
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

# ---- the head guard --------------------------------------------------------
# Review evidence belongs to one commit. If the branch moved after the Reviewer
# passed it, the tests it reran and the diff it read describe something else.
pr_head() { python3 "$GITHUB_READ" --kind head -- pr view "$PR" ${REPO:+--repo "$REPO"} --json headRefName,headRefOid \
              -q '.headRefName + " " + .headRefOid'; }
HEAD=$(pr_head) || exit $?
read -r HEAD_REF HEAD_SHA <<<"$HEAD"
[ -n "${HEAD_SHA:-}" ] || { say "could not read the PR head from GitHub"; exit 1; }
# Without --expect-head the gate log gets its real name now. tee keeps writing
# through the rename (same directory, same file).
NAMED_LOG="${INFLIGHT}/gate-${PR}-${HEAD_SHA:0:7}.log"
if [ -n "$TEE_PID" ] && [ -z "$EXPECT_HEAD" ] && [ "$GATE_LOG" != "$NAMED_LOG" ]; then
  mv -f "$GATE_LOG" "$NAMED_LOG" 2>/dev/null && GATE_LOG="$NAMED_LOG"
fi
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
  # (fork F16) is not CI: it is dropped here, whether or not it is enabled, so it
  # never reads as a failed, pending or green check.
  CI_LATEST=$(echo "$CHECKS" | jq -c --arg adv "$ADVERSARIAL_CONTEXT" '
    .statusCheckRollup
    | map(select(.__typename != "StatusContext" or (.context // "") != $adv))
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

# ---- Adversarial review must pass on this head (fork F16, ADR-0005) --------
# Only when `adversarial_reviewer.enabled` is true; off, the status is ignored.
# The rollup lists the pinned head's statuses only, so a pass set on an older
# head is simply missing here. Latest status of the context wins: SUCCESS goes
# ahead; missing, PENDING/EXPECTED, FAILURE/ERROR → exit 23. The gate only reads
# the status; the Adversarial review runner sets it, including the Reviewer's
# "Claude dispute" (runner --dispute, ADR-0006) of every blocking finding on this head.
if [ "$ADVERSARIAL_ON" = true ]; then
  ADV=$(echo "$CHECKS" | jq -c --arg adv "$ADVERSARIAL_CONTEXT" '
    [.statusCheckRollup[] | select(.__typename == "StatusContext" and .context == $adv)]
    | max_by(.startedAt // "") // empty')
  # The rollup carries no status description; the reason is on the commit status itself.
  ADV_STATE=$(echo "${ADV:-null}" | jq -r '.state // "MISSING"')
  case "$ADV_STATE" in
    SUCCESS) say "Adversarial review passed on ${HEAD_SHA}" ;;
    MISSING) echo "adversarial-missing: no ${ADVERSARIAL_CONTEXT} status on ${HEAD_SHA}" ;;
    PENDING|EXPECTED) echo "adversarial-pending: ${ADVERSARIAL_CONTEXT} is ${ADV_STATE} on ${HEAD_SHA}" ;;
    *) echo "adversarial-failed: ${ADVERSARIAL_CONTEXT} is ${ADV_STATE} on ${HEAD_SHA}" ;;
  esac
  if [ "$ADV_STATE" != SUCCESS ]; then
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
# the output names no test file, a named file is not tracked in the tree, more than
# max_files (default 2) failed, or a failed file is in the PR's diff (no
# page-to-test mapping is attempted). A pass prints one stdout line per file,
# `flaky: <test> passed on rerun (first-run log: <path>)`, and appends one line per
# file to flaky-tests.jsonl beside the kept logs; that file is not a gate-*.log, so
# the 14-day prune never takes it. The gate itself makes no GitHub writes.
#
# Parse: unset = Pest, `FAILED  Tests\Browser\Foo\BarTest > ...` becomes
# tests/Browser/Foo/BarTest.php. Set = a regex whose first capture group is the
# test file path as the runner takes it; a runner whose output does not match
# names no file, so it stays strict. Rerun: the command line, `{cmd}` = the
# failed command, `{files}` = the failed files, space-separated. Default
# "{cmd} {files}" with the Pest parse only: a custom parse with no rerun stays
# strict, so a non-Pest runner opts in by setting both.
FLAKY_USED=0
FLAKY_LINES=(); FLAKY_RECORDS=()
flaky_files() {  # $1 = log; prints one parsed test file per line, deduped; 1 = unreadable
  local strip='gsub("\u001b\\[[0-9;]*[A-Za-z]"; "")' out
  if [ -n "$FLAKY_PARSE" ]; then
    out=$(jq -Rr --arg re "$FLAKY_PARSE" "$strip"' | (match($re).captures[0].string // empty)' "$1" 2>/dev/null) || return 1
  else
    out=$(jq -Rr "$strip"' | (match("FAILED\\s+(Tests\\\\Browser\\\\[A-Za-z0-9_\\\\]+)").captures[0].string // empty)
                     | sub("^Tests"; "tests") | gsub("\\\\"; "/") + ".php"' "$1" 2>/dev/null) || return 1
  fi
  printf '%s\n' "$out" | sort -u
}
path_in() {  # $1 = file, stdin = paths; 0 = a path equals $1 or ends in /$1
  awk -v f="$1" 'NF && ($0 == f || substr($0, length($0) - length(f)) == "/" f) {hit=1} END {exit !hit}'
}
flaky_rerun() {  # $1 = failed command; 0 = every failed file passed on its rerun
  local cmd="$1" dir f list tracked changed base n rerun first rerun_log at host
  local files=()
  [ "$FLAKY_ON" = true ] && [ "$FLAKY_USED" -eq 0 ] || return 1
  jq -en --arg c "$cmd" --arg re "$FLAKY_MATCH" '$c | test($re; "i")' >/dev/null || return 1
  FLAKY_USED=1
  [ -n "$FLAKY_RERUN" ] || { say "flaky rerun: merge_gate.flaky_rerun sets parse but no rerun; no rerun"; return 1; }
  # Every guard fails closed: this function runs with set -e off (it is called in a
  # `&&` list), so each step that can fail is checked by hand.
  list=$(flaky_files "$SCRATCH/.verify.log") || { say "flaky rerun: the output could not be read; no rerun"; return 1; }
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
  first="${dir}/gate-${PR}-${HEAD_SHA:0:7}-first.log"
  rerun_log="${dir}/gate-${PR}-${HEAD_SHA:0:7}-rerun.log"
  cp "$SCRATCH/.verify.log" "$first" || { say "flaky rerun: could not keep the first-run log; no rerun"; return 1; }
  rerun=$(jq -rn --arg t "$FLAKY_RERUN" --arg c "$cmd" --arg f "${files[*]}" '$t | gsub("\\{files\\}"; $f) | gsub("\\{cmd\\}"; $c)')
  say "flaky rerun (once): ${rerun}"
  if ! ( cd "$SCRATCH" && eval "$rerun" ) >"$rerun_log" 2>&1; then
    say "FAILED on rerun: ${rerun}"
    tail -30 "$rerun_log" >&2
    say "both verify logs kept: ${first} ${rerun_log}"
    return 1
  fi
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
    # Beside the gate log (fork F18), not in it.
    KEPT_LOG="${INFLIGHT}/gate-${PR}-${HEAD_SHA:0:7}-verify.log"
    cp "$SCRATCH/.verify.log" "$KEPT_LOG" 2>/dev/null && say "full verify log kept at ${KEPT_LOG}"
    say "the branch is stale against ${BASE} — send it back to Build for a rebase pass"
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
