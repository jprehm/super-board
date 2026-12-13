#!/usr/bin/env bash
# super-board-project-item.sh — make one issue Placed: on the board's Project, with a Status.
# Sourced by the filers (which set $GITHUB_READ first), or run as a command:
#
#   super-board-project-item.sh place --url <issue url> --owner <owner> --number <project> --column <name>
#
# A failed item-add or item-edit says nothing about the outcome ("Content already exists"
# is normal), so each is settled by reading the issue's projectItems. Placed rule: ADR-0011.
#
# Exit codes of sb_place and `place`:
#   0   Placed (or added, when no column is given)
#   1   not confirmed Placed; the caller writes a Placement halt
#   79  a read halted the run, already as a Placement halt

SB_PLACED_QUERY='query($url:URI!){resource(url:$url){... on Issue{projectItems(first:100){nodes{id project{id} fieldValueByName(name:"Status"){... on ProjectV2ItemFieldSingleSelectValue{name}}}}}}}'

# sb_placement_read <url> <project_id> → "<item id>\t<status>" when on the project, nothing when not.
sb_placement_read() {
  local url="$1" project_id="$2" out
  out=$(python3 "$GITHUB_READ" --kind object --placement "$url" --project-id "$project_id" -- \
    api graphql -f url="$url" -f "query=${SB_PLACED_QUERY}") || return $?
  printf '%s' "$out" | jq -r --arg p "$project_id" \
    '[.data.resource.projectItems.nodes[]? | select(.project.id == $p)] | first // empty
     | "\(.id)\t\(.fieldValueByName.name // "")"'
}

# Re-reads twice before calling it absent: GitHub's read can trail the auto-add.
sb_find_item() {
  local url="$1" project_id="$2" found delay="${SB_GITHUB_RETRY_DELAY:-1}" wait
  for wait in 0 2 5; do
    [ "$wait" -eq 0 ] || sleep "$(awk -v d="$delay" -v w="$wait" 'BEGIN { print d * w }')"
    python3 "$GITHUB_READ" --check || return $?
    found=$(sb_placement_read "$url" "$project_id") || return $?
    [ -z "$found" ] || { echo "$found"; return 0; }
  done
}

# sb_set_status <url> <item> <project_id> <field_id> <option_id> <option_name>
sb_set_status() {
  local url="$1" item="$2" project_id="$3" field_id="$4" option_id="$5" option_name="$6" found
  python3 "$GITHUB_READ" --check || return $?
  gh project item-edit --id "$item" --project-id "$project_id" \
    --field-id "$field_id" --single-select-option-id "$option_id" >/dev/null && return 0
  echo "note: Status write failed for ${url}; reading it back" >&2
  python3 "$GITHUB_READ" --check || return $?
  found=$(sb_placement_read "$url" "$project_id") || return $?
  [ "${found#*	}" = "$option_name" ] || return 1
  echo "note: ${url} already reads '${option_name}'; continuing" >&2
}

# sb_place <number> <owner> <project_id> <url> <field_id> <option_id> <option_name>
sb_place() {
  local number="$1" owner="$2" project_id="$3" url="$4" field_id="$5" option_id="$6" option_name="$7"
  local err item found status="" fresh=""
  python3 "$GITHUB_READ" --check || return $?
  err=$(mktemp) || return 1
  if item=$(gh project item-add "$number" --owner "$owner" --url "$url" --format json --jq '.id' 2>"$err") && [ -n "$item" ]; then
    fresh=1
  else
    echo "note: project item-add failed for ${url} ($(tr '\n' ' ' < "$err" | cut -c1-200)); checking the board" >&2
    rm -f "$err"
    found=$(sb_find_item "$url" "$project_id") || return $?
    [ -n "$found" ] || return 1
    item="${found%%	*}"; status="${found#*	}"
    echo "note: ${url} is already on the board as ${item}" >&2
  fi
  rm -f "$err"
  [ -n "$option_id" ] || return 0
  if [ -z "$fresh" ] && [ -n "$status" ]; then
    echo "note: ${url} already sits in '${status}'; left there" >&2
    return 0
  fi
  sb_set_status "$url" "$item" "$project_id" "$field_id" "$option_id" "$option_name"
}

# sb_is_placed <url> <project_id>: 0 Placed, 1 not, 79 halted.
sb_is_placed() {
  local found
  python3 "$GITHUB_READ" --check || return $?
  found=$(sb_placement_read "$1" "$2") || return $?
  [ -n "$found" ] && [ -n "${found#*	}" ]
}

# sb_placement_halt <issue n> <url> <project_id> <owner> <number> <column>
sb_placement_halt() {
  python3 "$GITHUB_READ" --placement "$2" --project-id "$3" --halt \
    "Issue #$1 is not Placed on project $4/$5. 🙋 Place it: .claude/bin/super-board-project-item.sh place --url $2 --owner $4 --number $5 --column \"$6\" — then: python3 .claude/bin/super-board-github-read.py --resume"
  return 79
}

sb_place_command() {
  local url="" owner="" number="" column="" project_id fields field_id option_id
  while [ $# -gt 0 ]; do
    case "$1" in
      --url) url="$2"; shift 2 ;;
      --owner) owner="$2"; shift 2 ;;
      --number) number="$2"; shift 2 ;;
      --column) column="$2"; shift 2 ;;
      *) echo "unknown argument: $1" >&2; return 64 ;;
    esac
  done
  [ -n "$url" ] && [ -n "$owner" ] && [ -n "$number" ] && [ -n "$column" ] \
    || { echo "usage: $0 place --url <issue url> --owner <owner> --number <project> --column <name>" >&2; return 64; }
  python3 "$GITHUB_READ" --check || return $?
  project_id=$(python3 "$GITHUB_READ" --kind scalar -- project view "$number" --owner "$owner" --format json --jq '.id') || return $?
  fields=$(python3 "$GITHUB_READ" --kind fields -- project field-list "$number" --owner "$owner" --format json) || return $?
  field_id=$(echo "$fields" | jq -r '.fields[] | select(.name=="Status") | .id')
  option_id=$(echo "$fields" | jq -r --arg c "$column" '.fields[] | select(.name=="Status") | .options[]? | select(.name==$c) | .id')
  [ -n "$option_id" ] || { echo "no '${column}' column on project ${owner}/${number}" >&2; return 64; }
  # Read first: item-add can succeed on an item already there, and a Status is never overwritten.
  local found rc=0
  found=$(sb_placement_read "$url" "$project_id") || return $?
  if [ -n "$found" ] && [ -n "${found#*	}" ]; then
    echo "Placed: ${url} already sits in '${found#*	}'"; return 0
  elif [ -n "$found" ]; then
    sb_set_status "$url" "${found%%	*}" "$project_id" "$field_id" "$option_id" "$column" || rc=$?
  else
    sb_place "$number" "$owner" "$project_id" "$url" "$field_id" "$option_id" "$column" || rc=$?
  fi
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 79 ] || echo "not Placed: ${url} (exit ${rc})" >&2; return "$rc"; }
  echo "Placed: ${url}"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  GITHUB_READ="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/super-board-github-read.py"
  case "${1:-}" in
    place) shift; sb_place_command "$@"; exit $? ;;
    *) echo "usage: $0 place --url <issue url> --owner <owner> --number <project> --column <name>" >&2; exit 64 ;;
  esac
fi
