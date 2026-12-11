#!/usr/bin/env bash
# super-board-card.sh — read and move project cards for a few GraphQL points.
#
# Why this exists: on 2026-10-04 a 3-card wave spent ~2,850 of the 5,000/hr
# GraphQL points (~950 a card) and the board stalled an hour after every wave.
# Almost all of it was board lookups, not work. Measured with
# `rateLimit(dryRun:true){cost}` against gh 2.101:
#   gh project item-list          101 points per 100-item page (fieldValues(100)
#                                 x labels/users/reviewers/pullRequests(10) each),
#                                 so a 131-card board costs ~203 per call
#   gh project field-list         101 — the same query with items(first:100),
#                                 fetched only to be thrown away
#   gh project view               2   (owner lookup + project)
#   gh issue/pr view, pr list     1 each
# Lanes moved a card as item-list + field-list + item-edit: ~305 points a move.
# This script moves one for 1 point (cached ids) or 2 (first sight of an issue),
# +1 for a move to QA or Review when handoff_commands is set,
# and lists the whole board for ~1 point per 100 cards.
#
# Usage:
#   super-board-card.sh [--config <cfg.json>] [--owner O --number N] [--repo owner/name] <verb>
#     move <issue> <Status> [--approved-head <sha>]
#                             set the card's Status column (Ready, QA, Review, Blocked, Done, …).
#                             With config handoff_commands set, a move to QA or Review first
#                             reads the card's open PRs (1 point) and exits 65 unless every
#                             PR head commit has a Handoff check pass (ADR-0007). No open PR,
#                             a card already in Review, or any other column: unchecked.
#                             --approved-head <sha> marks an Approved resume (ADR-0007): a Blocked
#                             card moving to Review whose every open PR head is <sha>, the head a
#                             human approved, skips the pass check. Any other move ignores it. A
#                             refused move with it holds the card (github-read --hold-card) so the
#                             planner stops relisting it; --resume --card <N> clears the hold.
#     handoff-check           run config handoff_commands from this worktree's root on a clean
#                             HEAD and record a pass for that commit. Exit 1 on a failed
#                             command, uncommitted changes, or a command that changed files;
#                             64 outside a git worktree.
#     status <issue>          print the card's current Status name (1 point, never cached)
#     item-id <issue>         print the card's project item id (cached)
#     ids                     print {projectId, fieldId, options:{name:id}} (cached)
#     items                   the whole board in `gh project item-list --format json` shape
#                             ({items:[{id,status,labels,title,content:{type,number,title,url,repository}}],totalCount})
#     slice <card> <title> <body-file>
#                             file one Slice of an oversized card (F11): a new issue whose body
#                             opens with `Split from #<card>`, made a sub-issue of the card's
#                             parent when its title has `[epic]` (else of the card), put on
#                             this board in Backlog — never further; a person promotes it.
#                             Prints `sliced #<new> from #<card> under #<parent> → Backlog`.
#                             Runs the `--check --card <card>` halt gate before its writes.
#                             Writes are tried once: a failure after the create exits 69
#                             naming the filed issue, so it is finished by hand, not re-filed.
#
# Owner/number/repo come from --config (project.owner, project.number,
# repo.remote), else $BUILD_LOOP_OWNER / $BUILD_LOOP_PROJECT and the origin remote.
#
# Handoff check passes: <cache dir>/handoff/<commit sha>, holding the commands run.
#
# Cache: <main checkout>/.claude/super-board/cache/board-<owner>-<number>.json
# (a submodule: <its git dir>/super-board/cache/), shared by every worktree. Option ids are reminted whenever someone edits the
# column list, so a failed move drops the cache, re-reads it once, and retries
# once — a stale id costs one extra point, never a wrong move.
#
# Exit: 0 ok · 64 usage · 66 config · 69 GitHub read/mutation failed ·
#       79 reads halted (super-board-github-read.py) · 77 slice: this card's reads halted ·
#       3 issue not on this board / Status option missing ·
#       65 move: a PR head has no Handoff check pass (fix, commit, push, handoff-check, move again).
#       64 also: --approved-head is not a full 40-hex sha. 77/79 pass through from the halt check;
#       a refused move with --approved-head (any code but 77/79) also holds the card.
set -euo pipefail
# Fixed read commands: a malformed payload is GitHub's, so it halts (#32).
export SB_GITHUB_READ_STRICT=1

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONFIG="${SB_CONFIG:-}"; OWNER="${BUILD_LOOP_OWNER:-}"; NUMBER="${BUILD_LOOP_PROJECT:-}"; REPO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2 ;;
    --owner)  OWNER="$2"; shift 2 ;;
    --number) NUMBER="$2"; shift 2 ;;
    --repo)   REPO="$2"; shift 2 ;;
    -h|--help) sed -n '2,59p' "$0"; exit 0 ;;
    --) shift; break ;;
    -*) echo "unknown flag: $1" >&2; exit 64 ;;
    *) break ;;
  esac
done
VERB="${1:-}"; [ -n "$VERB" ] || { echo "usage: super-board-card.sh <move|status|item-id|ids|items|slice|handoff-check> …" >&2; exit 64; }
shift

if [ -n "$CONFIG" ]; then
  [ -r "$CONFIG" ] || { echo "config not found: $CONFIG" >&2; exit 66; }
  CJ=$(cat "$CONFIG")
  [ -n "$OWNER" ]  || OWNER=$(echo "$CJ" | jq -r '.project.owner // ""')
  [ -n "$NUMBER" ] || NUMBER=$(echo "$CJ" | jq -r '.project.number // ""')
  [ -n "$REPO" ]   || REPO=$(echo "$CJ" | jq -r '.repo.remote // ""')
  HANDOFF_JSON=$(echo "$CJ" | jq -c '[.handoff_commands // [] | .[] | strings | select(test("\\S"))]')
fi
HANDOFF_JSON="${HANDOFF_JSON:-[]}"
[ -n "$REPO" ] || REPO=$(git remote get-url origin 2>/dev/null || true)
REPO=$(echo "$REPO" | sed -E 's#^(https?://github\.com/|git@github\.com:)##; s#\.git$##')
[ -n "$OWNER" ] && [ -n "$NUMBER" ] || { echo "project owner/number unknown: pass --config or --owner/--number" >&2; exit 66; }

# Reads go through the kit's bounded retry helper when it is installed, so a
# board read shares the run's halt file; plain gh otherwise.
gh_read() {
  if [ -f "$HERE/super-board-github-read.py" ]; then
    python3 "$HERE/super-board-github-read.py" --kind json -- "$@"
  else
    gh "$@"
  fi
}
# The worker rule before any GitHub write: a halted run (79) or halted card (77) writes nothing.
halt_check() {  # $1 = card
  [ -f "$HERE/super-board-github-read.py" ] || return 0
  python3 "$HERE/super-board-github-read.py" --card "$1" --check
}
no_errors() { jq -e 'if type == "array" then all(.[]; (.errors // null) == null) else (.errors // null) == null end' >/dev/null; }

# ── cache ───────────────────────────────────────────────────────────────
cache_dir() {
  if [ -n "${SB_CARD_CACHE_DIR:-}" ]; then echo "$SB_CARD_CACHE_DIR"; return; fi
  local common
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  # Same rule as halt_path() in super-board-github-read.py: a submodule's common
  # dir is .git/modules/<path>, shared-parent territory, so its state stays inside.
  if [ -z "$common" ]; then echo "$PWD/.claude/super-board/cache"
  elif [ "$(basename "$common")" = .git ]; then echo "$(dirname "$common")/.claude/super-board/cache"
  else echo "$common/super-board/cache"; fi
}
CACHE_DIR=$(cache_dir)
CACHE="$CACHE_DIR/board-${OWNER}-${NUMBER}.json"
cache_get() { [ -s "$CACHE" ] && jq -r "($1) // empty" "$CACHE" 2>/dev/null || true; }
cache_put() {  # $1 = jq filter applied to the current cache, with --arg/--argjson in "$@"
  local filter="$1"; shift
  mkdir -p "$CACHE_DIR"
  [ -f "$CACHE_DIR/.gitignore" ] || echo '*' > "$CACHE_DIR/.gitignore"
  local cur tmp
  cur=$(cat "$CACHE" 2>/dev/null || echo '{}'); echo "$cur" | jq -e . >/dev/null 2>&1 || cur='{}'
  tmp=$(mktemp "$CACHE_DIR/.board.XXXXXX")
  echo "$cur" | jq "$@" "$filter" > "$tmp" && mv "$tmp" "$CACHE" || rm -f "$tmp"
}
cache_drop() { rm -f "$CACHE"; }

# ── reads ───────────────────────────────────────────────────────────────
load_ids() {  # fills PROJECT_ID FIELD_ID OPTIONS_JSON — 0 points when cached, else 1
  PROJECT_ID=$(cache_get .projectId); FIELD_ID=$(cache_get .fieldId)
  OPTIONS_JSON=$(cache_get '.options // empty | tojson')
  [ -n "$PROJECT_ID" ] && [ -n "$FIELD_ID" ] && [ -n "$OPTIONS_JSON" ] && return 0
  local out
  out=$(gh_read api graphql -f query='query($owner:String!,$number:Int!){
      repositoryOwner(login:$owner){ ... on ProjectV2Owner { projectV2(number:$number){ id
        field(name:"Status"){ ... on ProjectV2SingleSelectField { id options { id name } } } } } } }' \
      -F owner="$OWNER" -F number="$NUMBER") || return $?
  echo "$out" | no_errors || { echo "Status field read returned errors" >&2; return 69; }
  PROJECT_ID=$(echo "$out" | jq -r '.data.repositoryOwner.projectV2.id // empty')
  FIELD_ID=$(echo "$out" | jq -r '.data.repositoryOwner.projectV2.field.id // empty')
  OPTIONS_JSON=$(echo "$out" | jq -c '[.data.repositoryOwner.projectV2.field.options[]? | {(.name): .id}] | add // {}')
  [ -n "$PROJECT_ID" ] && [ -n "$FIELD_ID" ] || { echo "project $OWNER/$NUMBER or its Status field not found" >&2; return 69; }
  cache_put '.projectId = $p | .fieldId = $f | .options = $o' --arg p "$PROJECT_ID" --arg f "$FIELD_ID" --argjson o "$OPTIONS_JSON"
}

# One targeted query (1 point): this issue's item on this board, and its Status.
read_card() {  # $1 = issue; sets ITEM_ID STATUS_NAME
  [ -n "$REPO" ] || { echo "repo unknown: pass --repo or a config with repo.remote" >&2; return 66; }
  local out
  out=$(gh_read api graphql -f query='query($owner:String!,$name:String!,$issue:Int!){
      repository(owner:$owner,name:$name){ issueOrPullRequest(number:$issue){
        ... on Issue { projectItems(first:20){ nodes{ id project{ number owner{ ... on User{login} ... on Organization{login} } }
          fieldValueByName(name:"Status"){ ... on ProjectV2ItemFieldSingleSelectValue{ name } } } } }
        ... on PullRequest { projectItems(first:20){ nodes{ id project{ number owner{ ... on User{login} ... on Organization{login} } }
          fieldValueByName(name:"Status"){ ... on ProjectV2ItemFieldSingleSelectValue{ name } } } } } } } }' \
      -F owner="${REPO%%/*}" -F name="${REPO##*/}" -F issue="$1") || return $?
  echo "$out" | no_errors || { echo "card read for #$1 returned errors" >&2; return 69; }
  local node
  node=$(echo "$out" | jq -c --argjson n "$NUMBER" --arg o "$OWNER" '
    [.data.repository.issueOrPullRequest.projectItems.nodes[]?
     | select(.project.number == $n and ((.project.owner.login // "") | ascii_downcase) == ($o | ascii_downcase))][0] // empty')
  [ -n "$node" ] || { echo "#$1 is not on project $OWNER/$NUMBER" >&2; return 3; }
  ITEM_ID=$(echo "$node" | jq -r .id)
  STATUS_NAME=$(echo "$node" | jq -r '.fieldValueByName.name // ""')
  cache_put '.items[$k] = $v' --arg k "$1" --arg v "$ITEM_ID"
}

item_id() {  # $1 = issue
  ITEM_ID=$(cache_get ".items[\"$1\"]")
  [ -n "$ITEM_ID" ] || read_card "$1"
}

mutate() {  # plain gh, one try per call; callers own any retry (slice never retries: it would file a second Slice)
  local out
  out=$(gh api graphql "$@" 2>&1) || { echo "$out" >&2; return 69; }
  echo "$out" | no_errors || { echo "$out" >&2; return 69; }
  echo "$out"
}

set_status() {  # $1 = item id, $2 = option id — one mutation
  mutate -f query='mutation($p:ID!,$i:ID!,$f:ID!,$o:String!){
      updateProjectV2ItemFieldValue(input:{projectId:$p,itemId:$i,fieldId:$f,value:{singleSelectOptionId:$o}}){ projectV2Item{ id } } }' \
      -f p="$PROJECT_ID" -f i="$1" -f f="$FIELD_ID" -f o="$2" >/dev/null
}

# ── Handoff check (ADR-0007) ───────────────────────────────────────────
# A pass is a file named for the commit it passed on, holding the commands it
# ran: a changed handoff_commands list needs a fresh pass.
handoff_pass() { echo "$CACHE_DIR/handoff/$1"; }
tree_dirty() { [ -n "$(git -C "$1" status --porcelain --untracked-files=no)" ]; }

# One read (1 point): the card's Status on this board and its open PRs, found by
# GitHub's closing links and by the lane branch names issue-<N>-<slug> and
# loop/issue-<N> among the 100 most recently updated open PRs.
# Prints {status, prs:[{number, headRefOid}]}.
handoff_read() {  # $1 = issue
  [ -n "$REPO" ] || { echo "repo unknown: pass --repo or a config with repo.remote" >&2; return 66; }
  local out
  out=$(gh_read api graphql -f query='query($owner:String!,$name:String!,$issue:Int!){
      repository(owner:$owner,name:$name){
        issueOrPullRequest(number:$issue){ ... on Issue {
          projectItems(first:20){ nodes{ project{ number owner{ ... on User{login} ... on Organization{login} } }
            fieldValueByName(name:"Status"){ ... on ProjectV2ItemFieldSingleSelectValue{ name } } } }
          closedByPullRequestsReferences(first:10, includeClosedPrs:false){ nodes{ number state headRefOid } } } }
        pullRequests(states:OPEN, first:100, orderBy:{field:UPDATED_AT, direction:DESC}){
          nodes{ number headRefName headRefOid } } } }' \
      -F owner="${REPO%%/*}" -F name="${REPO##*/}" -F issue="$1") || return $?
  echo "$out" | no_errors || { echo "open PR read for #$1 returned errors" >&2; return 69; }
  echo "$out" | jq -c --arg pre "issue-$1-" --arg loop "loop/issue-$1" --argjson n "$NUMBER" --arg o "$OWNER" '
    .data.repository as $r
    | { status: ([ ($r.issueOrPullRequest.projectItems.nodes // [])[]
                   | select(.project.number == $n and ((.project.owner.login // "") | ascii_downcase) == ($o | ascii_downcase))
                   | .fieldValueByName.name // "" ][0] // ""),
        prs: ([ ($r.issueOrPullRequest.closedByPullRequestsReferences.nodes // [])[] | select(.state == "OPEN") ]
              + [ ($r.pullRequests.nodes // [])[] | select((.headRefName | startswith($pre)) or .headRefName == $loop) ]
              | unique_by(.number) | map({number, headRefOid})) }'
}

# 0 = may move, 65 = an open PR head has no pass. A card already in Review is
# not handed off: a Reviewer bounce to QA, or the gate's exit 6 back to Review.
handoff_gate() {  # $1 = issue, $2 = target Status, $3 = approved head ("" = none)
  local read pr sha missing=0
  read=$(handoff_read "$1") || return $?
  [ "$(echo "$read" | jq -r .status)" != Review ] || return 0
  # Approved resume: the pass is a local file, so a card built on another Host has none here.
  if [ -n "${3:-}" ] && [ "$2" = Review ] && [ "$(echo "$read" | jq -r .status)" = Blocked ] \
     && echo "$read" | jq -e --arg h "$3" '.prs | all(.headRefOid == $h)' >/dev/null; then
    return 0
  fi
  while read -r pr sha; do
    [ -n "$pr" ] || continue
    if [ "$(cat "$(handoff_pass "$sha")" 2>/dev/null)" != "$HANDOFF_JSON" ]; then
      echo "handoff check: PR #$pr head $sha has no pass. Run super-board-card.sh --config <cfg> handoff-check in the card's worktree on that commit, then move again." >&2
      missing=1
    fi
  done < <(echo "$read" | jq -r '.prs[] | "\(.number) \(.headRefOid)"')
  [ "$missing" = 0 ] || return 65
}

# Runs handoff_commands from the worktree root on a clean HEAD and records a pass
# for that commit. Exit 1 when a command fails, the tree is dirty, or a command
# changed tracked files (an autofix: commit it, then run again); 64 outside git.
handoff_check() {
  [ "$HANDOFF_JSON" != "[]" ] || { echo "no handoff_commands in the config; nothing to check"; return 0; }
  local root sha cmd tmp i=0
  root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "handoff-check: run it inside the card's worktree" >&2; return 64; }
  tree_dirty "$root" && { echo "handoff-check: uncommitted changes; commit them first so the pass names a commit" >&2; return 1; }
  sha=$(git -C "$root" rev-parse HEAD)
  while IFS= read -r cmd <&3; do
    i=$((i + 1)); echo "handoff-check [$i]: $cmd" >&2
    (cd "$root" && bash -c "$cmd" </dev/null) || { echo "handoff-check: failed on $sha: $cmd" >&2; return 1; }
  done 3< <(echo "$HANDOFF_JSON" | jq -r '.[]')
  if [ "$(git -C "$root" rev-parse HEAD)" != "$sha" ] || tree_dirty "$root"; then
    echo "handoff-check: the commands changed the worktree; commit the changes and run again" >&2; return 1
  fi
  mkdir -p "$CACHE_DIR/handoff"
  [ -f "$CACHE_DIR/.gitignore" ] || echo '*' > "$CACHE_DIR/.gitignore"
  tmp=$(mktemp "$CACHE_DIR/handoff/.pass.XXXXXX")
  printf '%s' "$HANDOFF_JSON" > "$tmp" && mv "$tmp" "$(handoff_pass "$sha")"
  echo "handoff check passed on $sha"
}

move() {  # $1 = issue, $2 = Status name, $3 = approved head (optional)
  local issue="$1" name="$2" approved="${3:-}" opt attempt
  case "$name" in
    QA|Review) [ "$HANDOFF_JSON" = "[]" ] || handoff_gate "$issue" "$name" "$approved" || return $? ;;
  esac
  for attempt in 1 2; do
    load_ids || return $?
    opt=$(echo "$OPTIONS_JSON" | jq -r --arg n "$name" '.[$n] // empty')
    if [ -z "$opt" ]; then
      [ "$attempt" = 1 ] && { cache_drop; continue; }
      echo "Status option '$name' is not on project $OWNER/$NUMBER" >&2; return 3
    fi
    item_id "$issue" || return $?
    if set_status "$ITEM_ID" "$opt"; then echo "moved #$issue → $name"; return 0; fi
    [ "$attempt" = 1 ] && { echo "move failed; re-reading board ids once" >&2; cache_drop; }
  done
  return 69
}

items() {  # whole board, gh item-list shape, ~1 point per 100 cards
  local pages
  pages=$(gh_read api graphql --paginate --slurp -f query='query($owner:String!,$number:Int!,$endCursor:String){
      repositoryOwner(login:$owner){ ... on ProjectV2Owner { projectV2(number:$number){
        items(first:100, after:$endCursor){ totalCount pageInfo{ hasNextPage endCursor }
          nodes{ id fieldValueByName(name:"Status"){ ... on ProjectV2ItemFieldSingleSelectValue{ name } }
            content{ __typename
              ... on Issue { number title url repository{ nameWithOwner } labels(first:30){ nodes{ name } } }
              ... on PullRequest { number title url repository{ nameWithOwner } labels(first:30){ nodes{ name } } }
              ... on DraftIssue { title } } } } } } } }' \
      -F owner="$OWNER" -F number="$NUMBER") || return $?
  echo "$pages" | no_errors || { echo "board read returned errors" >&2; return 69; }
  echo "$pages" | jq -e '
    [ .[].data.repositoryOwner.projectV2.items ] as $p
    | ($p[0].totalCount) as $total
    | [ $p[].nodes[] | select(.content != null)
        | { id,
            title: .content.title,
            content: ({ type: .content.__typename, title: .content.title }
                      + (if .content.__typename == "DraftIssue" then {} else
                          { number: .content.number, url: .content.url,
                            repository: .content.repository.nameWithOwner } end)) }
          + (if .fieldValueByName.name then { status: .fieldValueByName.name } else {} end)
          + (if ((.content.labels.nodes // []) | length) > 0
             then { labels: [ .content.labels.nodes[].name ] } else {} end) ] as $items
    | if ($items | length) == ([ $p[].nodes[] ] | length) and ([ $p[].nodes[] ] | length) == $total
      then { items: $items, totalCount: $total }
      else error("board read incomplete: \([ $p[].nodes[] ] | length) of \($total) items") end' \
    || { echo "board read incomplete" >&2; return 69; }
}

slice() {  # $1 = card, $2 = title, $3 = body file
  local card="$1" title="$2" body="$3" out card_id repo_id parent_id parent_n new new_id new_n item opt
  [ -n "$REPO" ] || { echo "repo unknown: pass --repo or a config with repo.remote" >&2; return 66; }
  out=$(gh_read api graphql -f query='query($owner:String!,$name:String!,$issue:Int!){
      repository(owner:$owner,name:$name){ id issue(number:$issue){ id number parent{ id number title } } } }' \
      -F owner="${REPO%%/*}" -F name="${REPO##*/}" -F issue="$card") || return $?
  echo "$out" | no_errors || { echo "card read for #$card returned errors" >&2; return 69; }
  card_id=$(echo "$out" | jq -r '.data.repository.issue.id // empty')
  [ -n "$card_id" ] || { echo "#$card is not an issue in $REPO" >&2; return 3; }
  repo_id=$(echo "$out" | jq -r '.data.repository.id')
  if echo "$out" | jq -e '(.data.repository.issue.parent.title // "") | contains("[epic]")' >/dev/null; then
    parent_id=$(echo "$out" | jq -r '.data.repository.issue.parent.id')
    parent_n=$(echo "$out" | jq -r '.data.repository.issue.parent.number')
  else parent_id="$card_id"; parent_n="$card"; fi
  load_ids || return $?
  opt=$(echo "$OPTIONS_JSON" | jq -r '.Backlog // empty')
  [ -n "$opt" ] || { echo "Status option 'Backlog' is not on project $OWNER/$NUMBER" >&2; return 3; }
  halt_check "$card" || return $?

  new=$(mutate -f query='mutation($repositoryId:ID!,$title:String!,$body:String!){
      createIssue(input:{repositoryId:$repositoryId,title:$title,body:$body}){ issue{ id number url } } }' \
      -f repositoryId="$repo_id" -f title="$title" -f body="$(printf 'Split from #%s.\n\n' "$card"; cat "$body")") || return 69
  new_id=$(echo "$new" | jq -r '.data.createIssue.issue.id'); new_n=$(echo "$new" | jq -r '.data.createIssue.issue.number')
  echo "filed #$new_n" >&2
  local left="slice #$new_n is filed; finish it by hand (sub-issue of #$parent_n, Backlog), never re-file it"
  mutate -f query='mutation($issueId:ID!,$subIssueId:ID!){ addSubIssue(input:{issueId:$issueId,subIssueId:$subIssueId}){ subIssue{ number } } }' \
      -f issueId="$parent_id" -f subIssueId="$new_id" >/dev/null || { echo "$left" >&2; return 69; }
  item=$(mutate -f query='mutation($projectId:ID!,$contentId:ID!){ addProjectV2ItemById(input:{projectId:$projectId,contentId:$contentId}){ item{ id } } }' \
      -f projectId="$PROJECT_ID" -f contentId="$new_id") || { echo "$left" >&2; return 69; }
  item=$(echo "$item" | jq -r '.data.addProjectV2ItemById.item.id')
  set_status "$item" "$opt" || { echo "$left" >&2; return 69; }
  echo "sliced #$new_n from #$card under #$parent_n → Backlog"
}

case "$VERB" in
  slice)   [ $# -eq 3 ] || { echo "usage: slice <card> <title> <body-file> (always Backlog)" >&2; exit 64; }
           [ -r "$3" ] || { echo "body file not found: $3" >&2; exit 64; }
           slice "$1" "$2" "$3" ;;
  move)    approved=""
           if [ $# -eq 4 ] && [ "$3" = --approved-head ]; then
             approved="$4"
             printf '%s' "$approved" | grep -Eq '^[0-9a-f]{40}$' || { echo "--approved-head needs a full 40-hex commit sha" >&2; exit 64; }
             set -- "$1" "$2"
           fi
           [ $# -eq 2 ] || { echo "usage: move <issue> <Status> [--approved-head <sha>]" >&2; exit 64; }
           rc=0; move "$1" "$2" "$approved" || rc=$?
           # A refused approved resume holds the card (a 🙋 card marker) so the planner stops
           # relisting it under `resume` every wave; `super-board-github-read.py --resume --card <N>` clears it.
           # Exit 77/79 already carry their own halt.
           if [ "$rc" != 0 ] && [ -n "$approved" ] && [ "$rc" != 77 ] && [ "$rc" != 79 ] && [ -f "$HERE/super-board-github-read.py" ]; then
             python3 "$HERE/super-board-github-read.py" --hold-card "$1" \
               --reason "approved resume of #$1 to $2 failed (exit $rc) on approved head $approved; fix the cause, then move it by hand" || true
           fi
           exit "$rc" ;;
  status)  [ $# -eq 1 ] || { echo "usage: status <issue>" >&2; exit 64; }; read_card "$1"; echo "$STATUS_NAME" ;;
  item-id) [ $# -eq 1 ] || { echo "usage: item-id <issue>" >&2; exit 64; }; item_id "$1"; echo "$ITEM_ID" ;;
  ids)     load_ids; jq -n --arg p "$PROJECT_ID" --arg f "$FIELD_ID" --argjson o "$OPTIONS_JSON" '{projectId:$p, fieldId:$f, options:$o}' ;;
  items)   items ;;
  handoff-check) [ $# -eq 0 ] || { echo "usage: handoff-check (run in the card's worktree)" >&2; exit 64; }; handoff_check ;;
  *) echo "unknown verb: $VERB" >&2; exit 64 ;;
esac
