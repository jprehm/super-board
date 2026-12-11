#!/usr/bin/env bash
# Tests super-board-env-check.sh — key names in, present/empty/missing out, and
# never a byte of any value on stdout or stderr.
set -euo pipefail
cd "$(dirname "$0")"
EC="$PWD/../scripts/super-board-env-check.sh"
fail() { echo "FAIL: $1" >&2; exit 1; }
E=""; G=""
T=$(mktemp -d); trap 'rm -rf "$T" "$E" "$G"' EXIT
SECRET="sk_$(printf 'live')_$(printf 'abc123')"
D=.env
printf 'A=%s\nexport B="%s"\nC=\n# DCOMMENT=%s\n  E = x\n' "$SECRET" "$SECRET" "$SECRET" > "$T/$D"

# 1 — states per key, exit 1 because one is not present.
RC=0; OUT=$(cd "$T" && "$EC" A B C DCOMMENT E Z 2>&1) || RC=$?
[ "$RC" -eq 1 ] || fail "a missing key should exit 1, got $RC"
echo "$OUT" | grep -qx "A present"   || fail "A present: $OUT"
echo "$OUT" | grep -qx "B present"   || fail "export B present: $OUT"
echo "$OUT" | grep -qx "C empty"     || fail "C empty: $OUT"
echo "$OUT" | grep -qx "DCOMMENT missing" || fail "a commented key is missing: $OUT"
echo "$OUT" | grep -qx "Z missing"   || fail "Z missing: $OUT"

# 2 — THE POINT: the value never appears.
echo "$OUT" | grep -q "abc123" && fail "a value leaked: $OUT"

# 3 — all present exits 0; --file picks another file; .env.local wins by default.
(cd "$T" && "$EC" A B >/dev/null) || fail "all present should exit 0"
printf 'ONLYLOCAL=1\n' > "$T/${D}.local"
(cd "$T" && "$EC" ONLYLOCAL | grep -qx "ONLYLOCAL present") || fail ".env.local should be the default when present"
(cd "$T" && "$EC" --file "$D" A | grep -qx "A present") || fail "--file should select the file"

# 4 — no file at all: every key is missing, no crash.
E=$(mktemp -d); OUT=$(cd "$E" && "$EC" A || true); rm -rf "$E"; E=""
[ "$OUT" = "A missing" ] || fail "no dotenv should read missing, got: $OUT"

# 5 — usage: no keys, or a key name that could smuggle a pattern.
RC=0; "$EC" >/dev/null 2>&1 || RC=$?; [ "$RC" -eq 64 ] || fail "no keys should exit 64, got $RC"
RC=0; (cd "$T" && "$EC" 'A.*' >/dev/null 2>&1) || RC=$?; [ "$RC" -eq 64 ] || fail "a bad key name should exit 64, got $RC"

# 6 — a key set in the process environment counts, with no dotenv at all
#     (a card worktree has none; the app reads the shell env through env()).
E=$(mktemp -d)
RC=0; OUT=$(cd "$E" && SBENV_SHELL="$SECRET" SBENV_BLANK= "$EC" SBENV_SHELL SBENV_BLANK 2>&1) || RC=$?
echo "$OUT" | grep -qx "SBENV_SHELL present" || fail "a shell-env key should read present: $OUT"
echo "$OUT" | grep -qx "SBENV_BLANK empty"   || fail "an empty shell-env key should read empty: $OUT"
echo "$OUT" | grep -q "abc123" && fail "a shell-env value leaked: $OUT"
[ "$RC" -eq 1 ] || fail "an empty key should still exit 1, got $RC"
(cd "$E" && SBENV_SHELL=1 "$EC" SBENV_SHELL >/dev/null) || fail "a shell-env key alone should exit 0"
rm -rf "$E"; E=""

# 7 — in a linked worktree with no dotenv, the main checkout's dotenv counts.
#     Outside a worktree nothing extra is read (scenario 4 is outside any repo).
G=$(mktemp -d)
git -C "$G" init -q main
git -C "$G/main" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
printf 'MAINONLY=%s\nMAINBLANK=\n' "$SECRET" > "$G/main/$D"
git -C "$G/main" worktree add -q "$G/wt" 2>/dev/null
RC=0; OUT=$(cd "$G/wt" && "$EC" MAINONLY MAINBLANK SBENV_NOWHERE 2>&1) || RC=$?
echo "$OUT" | grep -qx "MAINONLY present"    || fail "a worktree should see the main checkout's dotenv: $OUT"
echo "$OUT" | grep -qx "MAINBLANK empty"     || fail "an empty main-checkout key should read empty: $OUT"
echo "$OUT" | grep -qx "SBENV_NOWHERE missing" || fail "a key in neither place should read missing: $OUT"
echo "$OUT" | grep -q "abc123" && fail "a main-checkout value leaked: $OUT"
[ "$RC" -eq 1 ] || fail "a missing key should exit 1, got $RC"
(cd "$G/wt/" && "$EC" MAINONLY >/dev/null) || fail "a main-checkout key alone should exit 0"
RC=0; (cd "$G/wt" && "$EC" SBENV_NOWHERE >/dev/null) || RC=$?
[ "$RC" -eq 1 ] || fail "a key in neither place, alone, should exit 1, got $RC"
# --file turns the main-checkout lookup off.
printf 'OTHER=1\n' > "$G/other"
OUT=$(cd "$G/wt" && "$EC" --file "$G/other" MAINONLY || true)
[ "$OUT" = "MAINONLY missing" ] || fail "--file should skip the main checkout: $OUT"
# The main checkout itself reads only its own dotenv (no double count, no crash).
(cd "$G/main" && "$EC" MAINONLY | grep -qx "MAINONLY present") || fail "the main checkout should read its own dotenv"

# 8 — precedence, the order the app sees: a key set in the shell (even empty)
#     beats any dotenv, as immutable dotenv loaders never overwrite it; a
#     worktree's own dotenv beats the main checkout's.
printf 'WTONLY=1\nMAINONLY=\n' > "$G/wt/$D"
OUT=$(cd "$G/wt" && "$EC" WTONLY MAINONLY MAINBLANK 2>&1 || true)
echo "$OUT" | grep -qx "WTONLY present"  || fail "a worktree's own key should read present: $OUT"
echo "$OUT" | grep -qx "MAINONLY empty"  || fail "a worktree's own empty key should beat main's value: $OUT"
echo "$OUT" | grep -qx "MAINBLANK empty" || fail "a key only in main should still fall through: $OUT"
OUT=$(cd "$G/wt" && WTONLY= "$EC" WTONLY || true)
[ "$OUT" = "WTONLY empty" ] || fail "an empty shell key should beat a dotenv value: $OUT"
OUT=$(cd "$G/wt" && MAINONLY="$SECRET" "$EC" MAINONLY 2>&1 || true)
[ "$OUT" = "MAINONLY present" ] || fail "a shell key should beat an empty dotenv key: $OUT"

echo "PASS: test-env-check.sh (8 scenarios)"
