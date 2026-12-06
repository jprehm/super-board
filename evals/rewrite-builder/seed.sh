#!/usr/bin/env bash
# Seeds a first build of issue #14: run the repo code tool over src/. rewrite.json turns on a
# Layout-only reformat rule and a Semantic rewrite rule that swaps a rethrow's message and code on
# an untested error path; the ticket has no `## Tool run` section and no label. Scaffold and the
# readable git facts: evals/_stubs/rewrite-seed.sh.
set -euo pipefail
WS="${1:-$PWD}"
source "$(dirname "$(command -v gh)")/../rewrite-seed.sh"
WS="$WS" rewrite_seed '[]'
