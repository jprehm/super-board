#!/usr/bin/env bash
# Fork F3: the legacy dispatcher's own fixed reads halt on a 404 or unknown field
# (SB_GITHUB_READ_STRICT), but the `claude -p` workers it spawns must not inherit
# that: an agent's malformed read fails one call, never the whole run.
set -euo pipefail
cd "$(dirname "$0")"
unset SB_GITHUB_READ_STRICT
export SB_LIB_ONLY=1
# shellcheck disable=SC1091
. ../scripts/super-board-run.sh
set +e
if [ -n "$(printenv SB_GITHUB_READ_STRICT)" ]; then
  echo "FAIL: super-board-run.sh exports SB_GITHUB_READ_STRICT to the workers it spawns" >&2; exit 1
fi
echo "PASS: test-run-worker-env.sh (workers inherit lenient reads)"
