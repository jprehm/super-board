#!/usr/bin/env bash
# super-board-project-item.sh — put an issue on a Project and print its item id.
# Sourced by the filers, which set $GITHUB_READ first.
#
# `gh project item-add` can exit non-zero while the item IS on the board: GitHub
# answers "Content already exists in this project" after project auto-add or a slow
# first call. Halting on that exit stopped a keystone-api run twice (2026-12-12/13).
# So a failed add is settled by reading the issue's projectItems, never by the
# message: only an issue that is not on this project is an unknown outcome.
#
# sb_project_item_add <number> <owner> <project_id> <issue_url>
#   0   the item id on stdout
#   1   the add failed and the issue is not on this project, or the lookup failed
#   79  the lookup read halted the run (github-read wrote the halt)

SB_PROJECT_ITEMS_QUERY='query($url:URI!){resource(url:$url){... on Issue{projectItems(first:100){nodes{id project{id}}}}}}'

sb_project_item_add() {
  local number="$1" owner="$2" project_id="$3" url="$4" err id items rc
  python3 "$GITHUB_READ" --check || return $?
  err=$(mktemp) || return 1
  if id=$(gh project item-add "$number" --owner "$owner" --url "$url" --format json --jq '.id' 2>"$err") && [ -n "$id" ]; then
    rm -f "$err"; echo "$id"; return 0
  fi
  echo "note: project item-add failed for ${url} ($(tr '\n' ' ' < "$err" | cut -c1-200)); checking the board" >&2
  rm -f "$err"
  python3 "$GITHUB_READ" --check || return $?
  items=$(python3 "$GITHUB_READ" --kind object -- api graphql -f url="$url" -f "query=${SB_PROJECT_ITEMS_QUERY}") || {
    rc=$?
    echo "warn: board lookup for ${url} failed; it may be on the board with no Status" >&2
    [ "$rc" -eq 79 ] && return 79
    return 1
  }
  id=$(printf '%s' "$items" | jq -r --arg p "$project_id" \
    '.data.resource.projectItems.nodes[]? | select(.project.id == $p) | .id' | head -1)
  [ -n "$id" ] && [ "$id" != "null" ] || return 1
  echo "note: ${url} is already on the board as ${id}; continuing" >&2
  echo "$id"
}
