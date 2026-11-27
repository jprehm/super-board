#!/usr/bin/env bash
# Fork F4: pre-flight inputs (ported from keystone 2f55fed0d, 3272f5d7a).
# - Long PR lists reach jq through files: 100 PR bodies passed as --argjson broke
#   the kernel's per-argument limit (jq: Argument list too long, rc 126).
# - --config reads the repo from config.repo.remote; a --repo that is not
#   owner/name exits 64 before any GitHub read (an agent once passed config.repo,
#   an object, and three failed reads halted the run).
set -euo pipefail
cd "$(dirname "$0")"
PRE="$(pwd)/../scripts/super-board-preflight.sh"

fail() { echo "FAIL: $1" >&2; exit 1; }

TMP=$(mktemp -d); export SB_GITHUB_RETRY_DELAY=0 SB_GITHUB_HALT_FILE="$TMP/halt.json"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/fx"; export GH_LOG="$TMP/gh.log" FX="$TMP/fx"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  "api rate_limit"*)          echo '{"resources":{"graphql":{"remaining":5000,"reset":0},"core":{"remaining":5000,"reset":0}}}' ;;
  "issue view "*)             cat "$FX/issue.json" ;;
  "pr list"*"--state merged"*) cat "$FX/merged.json" ;;
  "pr list"*"--state open"*)   cat "$FX/open.json" ;;
  "issue list"*"--state closed"*) echo '[]' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

printf '%s' '{"number":20,"title":"Export invoices as CSV","body":"## Acceptance Criteria\n- [ ] it works"}' > "$FX/issue.json"
# 100 merged and 100 open PRs with 3 KB bodies: about 300 KB per list, over the
# 128 KB a single argv string may hold.
python3 - "$FX" <<'PY'
import json, sys
body = 'x' * 3000
json.dump([{'number': i, 'title': f'Unrelated change {i}', 'body': body, 'url': f'u{i}'} for i in range(1, 101)],
          open(f'{sys.argv[1]}/merged.json', 'w'))
json.dump([{'number': 200 + i, 'title': f'Other work {i}', 'body': body, 'url': f'u{i}', 'headRefName': f'b{i}',
            'files': [{'path': f'src/f{i}.ts'}]} for i in range(1, 101)], open(f'{sys.argv[1]}/open.json', 'w'))
PY

# 1 — long lists go through files and the verdict still comes out.
RC=0; OUT=$("$PRE" --repo acme/app --issues 20 2>"$TMP/err") || RC=$?
[ "$RC" -eq 0 ] || fail "long PR lists must not break jq, rc $RC: $(tail -3 "$TMP/err")"
[ "$(echo "$OUT" | jq -r '."20".verdict')" = proceed ] || fail "expected proceed, got: $OUT"

# 2 — --config reads config.repo.remote, URL normalised.
printf '{"repo":{"path":".","remote":"https://github.com/acme/app.git"}}' > "$TMP/c.json"
: > "$GH_LOG"
"$PRE" --config "$TMP/c.json" --issues 20 >/dev/null 2>&1 || fail "--config must work"
grep -q -- '--repo acme/app ' "$GH_LOG" || fail "--config must read owner/name from repo.remote: $(head -2 "$GH_LOG")"

# 3 — a --repo that is not owner/name exits 64 before any GitHub read.
for bad in '{"path":".","remote":"x"}' 'acme' 'acme/app/extra' ''; do
  : > "$GH_LOG"
  RC=0; "$PRE" --repo "$bad" --issues 20 >/dev/null 2>&1 || RC=$?
  [ "$RC" -eq 64 ] || fail "bad --repo '$bad' must exit 64, got $RC"
  ! grep -q '^pr \|^issue ' "$GH_LOG" || fail "bad --repo '$bad' must not read GitHub"
done
[ ! -f "$TMP/halt.json" ] || fail "a bad --repo must not halt the run"

# 4 — a github.com URL is accepted as --repo (same normalisation as wave-plan's slug_of).
for url in https://github.com/acme/app github.com/acme/app https://github.com/acme/app.git/ acme/app/; do
  : > "$GH_LOG"
  "$PRE" --repo "$url" --issues 20 >/dev/null 2>&1 || fail "'$url' must be accepted"
  grep -q -- '--repo acme/app ' "$GH_LOG" || fail "'$url' must normalise to acme/app"
done

# 5 — a missing --config file is a usage error.
RC=0; "$PRE" --config "$TMP/nope.json" --issues 20 >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 64 ] || fail "a missing --config must exit 64, got $RC"

echo "PASS: test-preflight-inputs.sh (5 scenarios)"
