#!/usr/bin/env bash
# super-board-env-check.sh — say which env keys exist, never what they hold.
#
# Onboarding needs to know whether SENTRY_AUTH_TOKEN, POSTHOG_PERSONAL_API_KEY
# or a migration DB URL is set. The guard-secrets hook (rightly) denies `grep`,
# `cat` or `source` on a dotenv file, so the old `grep -c '^NAME=' .env` check
# was blocked on every install that had the guard. This script reads the file
# itself and prints one word per key — present, empty or missing — so no value
# ever reaches stdout, stderr or the transcript. guard-secrets allows a plain
# call to it (see hooks/guard-secrets.py → ENV_CHECK).
#
# Usage:
#   super-board-env-check.sh [--file <dotenv>] KEY [KEY ...]
#
# Sources, first match wins, in the order an app sees them: the process
# environment (a key the shell profile exports, even empty, which immutable
# dotenv loaders never overwrite), the dotenv file, then — in a linked git
# worktree such as a board card's — the main checkout's dotenv.
# --file defaults to the first that exists of .env.local, .env (in the CWD);
# giving --file also turns off the main-checkout lookup, which needs git 2.31+
# (older git finds no main checkout, so it reads nothing extra).
# Accepts `KEY=…` and `export KEY=…`; a commented line does not count.
#
# This says whether a key is set, not whether a test can run. QA proves setup
# by running the test: a Setup block needs the test itself to skip or fail.
#
# Stdout, one line per key:   KEY present | KEY empty | KEY missing
# Exit: 0 every key present · 1 at least one empty or missing · 64 usage
set -euo pipefail

FILE=""
KEYS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --file) FILE="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 64 ;;
    *) KEYS+=("$1"); shift ;;
  esac
done
[ "${#KEYS[@]}" -gt 0 ] || { echo "usage: $0 [--file <dotenv>] KEY [KEY ...]" >&2; exit 64; }

# first_dotenv DIR — the first that exists of DIR/.env.local, DIR/.env.
first_dotenv() { for f in "$1/.env.local" "$1/.env"; do [ -f "$f" ] && { echo "$f"; return; }; done; return 0; }

# MAIN_FILE: in a linked git worktree (a board card's), the main checkout's
# dotenv. The worktree has none of its own but runs the same app. Read only
# when --file is not given.
MAIN_FILE=""
if [ -z "$FILE" ]; then
  FILE=$(first_dotenv .)
  git_dir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null || true)
  common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  if [ -n "$git_dir" ] && [ "$git_dir" != "$common_dir" ] && [ "$(basename "$common_dir")" = .git ]; then
    MAIN_FILE=$(first_dotenv "$(dirname "$common_dir")")
  fi
fi

file_state() { # $1 key, $2 file — awk prints a single word and nothing from the value.
  awk -v k="$1" '
    { sub(/^[ \t]+/, ""); sub(/^export[ \t]+/, "") }
    index($0, k "=") == 1 {
      v = substr($0, length(k) + 2); gsub(/^["'\'' \t]+|["'\'' \t\r]+$/, "", v)
      s = (v == "") ? "empty" : "present"
    }
    END { print (s == "" ? "missing" : s) }' "$2"
}

rc=0
for k in "${KEYS[@]}"; do
  case "$k" in
    *[!A-Za-z0-9_]*|"") echo "invalid key name: $k" >&2; exit 64 ;;
  esac
  state=missing
  # 1. The process environment, read with printenv (exported vars only). The
  #    value is held only long enough to test for empty and is never printed.
  if value=$(printenv "$k"); then
    if [ -n "$value" ]; then state=present; else state=empty; fi
  fi
  unset value
  # 2. The dotenv file, then 3. the main checkout's: the first that names the key.
  for dotenv in "$FILE" "$MAIN_FILE"; do
    [ "$state" = missing ] || break
    [ -n "$dotenv" ] && [ -f "$dotenv" ] || continue
    state=$(file_state "$k" "$dotenv")
  done
  echo "$k $state"
  [ "$state" = present ] || rc=1
done
exit "$rc"
