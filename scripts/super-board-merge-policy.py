#!/usr/bin/env python3
"""super-board-merge-policy.py — decide who merges a PR and which migrations run.

Called by super-board-merge-gate.sh inside the merge lock. Pure function of the
config, the PR metadata and the diff; no network, no side effects.

    super-board-merge-policy.py --config <cfg.json> --meta <pr.json> --diff <file>
    super-board-merge-policy.py --config <cfg.json> --local [--base <ref>]

`--local` (read-only, run in the card's worktree) prints the gate's own size
count for <base>...HEAD (default base origin/<base_branch>; fetch first):
    { "size": 312, "cap": 400, "migration_lines": 0, "over": false,
      "target": 320, "over_target": false, "report": "size: 312 / 400" }
`target` is the first-build Headroom target, 80% of the cap rounded down;
`over_target` means slice. Cap 0: target null, over_target and over false.

`--meta` is `gh pr view --json labels,files,additions,deletions,body`.
`--diff` is `gh pr diff` (only ADDED lines are searched for keywords; lines
split on \n only, and files under paths.runs_dir are evidence, never scanned).

Stdout, one JSON object:
    { "human":      [ {"category": "money", "why": "path src/billing/charge.ts"} ],
      "migrations": [ "supabase/migrations/2026_add_col.sql" ],
      "run":        [ {"env": "staging", "cmd": "npm run db:migrate:staging"} ],
      "needs_you":  [ "npm run db:migrate:live   # live: not in allowed_envs" ],
      "done":       false }

`human` non-empty → the gate exits 7 (a human merges). `needs_you` non-empty →
exit 8 unless the gate verifies a head-bound approval. `done` stays false for
compatibility: labels never supply authority. Exit 2 on
unreadable metadata, so the gate fails safe to "human".

Rules, from references/config-schema.json → merge_policy / migrations:
- merge_policy.default "human" → everything waits for a human.
- config `host` other than "claude" (codex, opencode) with merge_policy.default
  unset → everything waits for a human; an explicit "auto" merges as usual.
  Read from config only (no host detection). No `host` key → the Claude
  default ("auto"), so configs written before the key existed do not change.
- merge_policy.auto_max_lines (default 400; 0 = no cap): changed lines
  (additions + deletions) above it → human ("big PR — please review"). Files
  matching merge_policy.size_exclude (default: lockfiles, generated output,
  snapshots) and migration files (migrations.globs) do not count; migration
  lines are reported separately. Per-file counts come from `files[].additions/
  deletions`; without them the PR totals are used.
- merge_policy.always_human.<category>: any label, path glob or added-line
  keyword match → human. Categories ship as money, auth, schema; setting
  always_human replaces them all (`{}` turns category gating off).
- migrations: a changed path matching migrations.globs makes this a migration
  PR. Every env in allowed_envs with a command runs (a command of "-" means the
  deploy pipeline applies it: nothing to run). target_env not in allowed_envs, or
  allowed with no command → needs you. migrations.human_steps (any migration PR)
  and `needs-you: <command>` lines in the PR body, bare or inside the status alert (any PR) → needs you.
Globs: `**/` any directories (incl. none), `**` anything, `*` within one path
segment, `?` one character.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys

DEFAULT_ALWAYS_HUMAN = {
    "money": {
        "labels": ["money", "payments", "billing", "pricing"],
        "paths": ["**/billing/**", "**/payments/**", "**/stripe/**", "**/checkout/**"],
        "keywords": ["stripe.", "payment_intent", "price_id", "invoice.create"],
    },
    "auth": {
        "labels": ["auth", "security"],
        "paths": ["**/auth/**", "**/authz/**", "**/permissions/**"],
        "keywords": ["jwt.sign", "bcrypt", "password_hash", "service_role"],
    },
    "schema": {
        "labels": ["schema", "destructive"],
        "paths": [],
        "keywords": ["drop table", "drop column", "truncate table", "rename column", "drop schema"],
    },
}
DEFAULT_MIGRATION_GLOBS = [
    "supabase/migrations/**", "prisma/migrations/**", "drizzle/**",
    "**/migrations/*.sql", "db/migrate/**", "alembic/versions/**",
]
DEFAULT_ALLOWED_ENVS = ["test", "staging"]
DEFAULT_AUTO_MAX_LINES = 400
DEFAULT_SIZE_EXCLUDE = [
    # lockfiles
    "**/package-lock.json", "**/yarn.lock", "**/pnpm-lock.yaml", "**/bun.lockb", "**/bun.lock",
    "**/npm-shrinkwrap.json", "**/Cargo.lock", "**/poetry.lock", "**/uv.lock", "**/Pipfile.lock",
    "**/Gemfile.lock", "**/composer.lock", "**/go.sum", "**/Podfile.lock", "**/pubspec.lock",
    # generated output
    "**/generated/**", "**/__generated__/**", "**/*.generated.*", "**/*.gen.*",
    "**/*.min.js", "**/*.min.css", "**/*.map", "**/*.pb.go", "**/*_pb2.py",
    # snapshots
    "**/__snapshots__/**", "**/*.snap",
]


def glob_re(pattern: str) -> re.Pattern:
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out += "(?:.*/)?"; i += 3
        elif pattern.startswith("**", i):
            out += ".*"; i += 2
        elif pattern[i] == "*":
            out += "[^/]*"; i += 1
        elif pattern[i] == "?":
            out += "[^/]"; i += 1
        else:
            out += re.escape(pattern[i]); i += 1
    return re.compile("^" + out + "$")


def matches(path: str, globs) -> str | None:
    for g in globs or []:
        if glob_re(g).match(path):
            return g
    return None


def added_lines(diff: str, runs_dir: str) -> str:
    """Added lines of a unified diff, split on \\n only, skipping evidence under runs_dir (fork F3)."""
    out, keep = [], True
    prefix = runs_dir.rstrip("/") + "/" if runs_dir else None
    for line in diff.split("\n"):
        if line.startswith("diff --git "):
            m = re.match(r"diff --git a/.* b/(.*)$", line)
            keep = not (prefix and m and m.group(1).startswith(prefix))
        elif keep and line.startswith("+") and not line.startswith("+++"):
            out.append(line[1:])
    return "\n".join(out).lower()


def size_count(cfg: dict, meta: dict) -> tuple[int, int, int]:
    """(size, migration lines, cap) for PR metadata — the one count the gate and --local share."""
    policy = cfg.get("merge_policy") or {}
    globs = (cfg.get("migrations") or {}).get("globs") or DEFAULT_MIGRATION_GLOBS
    cap = policy.get("auto_max_lines")
    cap = DEFAULT_AUTO_MAX_LINES if cap is None else int(cap)
    excl = policy.get("size_exclude")
    excl = DEFAULT_SIZE_EXCLUDE if excl is None else excl
    files = meta.get("files") or []
    if not (files and all("additions" in f for f in files)):
        return int(meta.get("additions") or 0) + int(meta.get("deletions") or 0), 0, cap
    size = mig_lines = 0
    for f in files:
        n = int(f.get("additions") or 0) + int(f.get("deletions") or 0)
        p = f.get("path") or ""
        if matches(p, globs):
            mig_lines += n
        elif not matches(p, excl):
            size += n
    return size, mig_lines, cap


def local_files(base: str) -> list[dict]:
    """`files[]` in GitHub's shape for <base>...HEAD: destination path on renames, binary = 0."""
    out = subprocess.run(["git", "diff", "--numstat", "-z", "-M", f"{base}...HEAD"],
                         check=True, capture_output=True).stdout.decode("utf-8", "replace")
    parts, files, i = out.split("\0"), [], 0
    while i < len(parts):
        if not parts[i]:
            i += 1
            continue
        add, dele, path = parts[i].split("\t", 2)
        if not path:  # rename: old and new path follow as their own fields
            path, i = parts[i + 2], i + 3
        else:
            i += 1
        files.append({"path": path, "additions": 0 if add == "-" else int(add),
                      "deletions": 0 if dele == "-" else int(dele)})
    return files


def local_main(cfg: dict, base: str | None) -> int:
    base = base or "origin/" + (cfg.get("base_branch") or "main")
    size, mig_lines, cap = size_count(cfg, {"files": local_files(base)})
    target = cap * 8 // 10 if cap > 0 else None  # first-build Headroom target: 80% of the cap
    print(json.dumps({"size": size, "cap": cap, "migration_lines": mig_lines,
                      "over": cap > 0 and size > cap, "target": target,
                      "over_target": target is not None and size > target,
                      "report": f"size: {size} / {cap}"}))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", required=True)
    ap.add_argument("--meta")
    ap.add_argument("--diff")
    ap.add_argument("--local", action="store_true")
    ap.add_argument("--base")
    a = ap.parse_args()

    cfg = json.load(open(a.config))
    if a.local:
        return local_main(cfg, a.base)
    if not (a.meta and a.diff):
        ap.error("--meta and --diff are required without --local")
    try:
        meta = json.load(open(a.meta))
    except ValueError:
        return 2
    if not isinstance(meta, dict) or "files" not in meta:
        return 2
    diff = open(a.diff, errors="replace", newline="").read()

    labels = {(l.get("name") or "").lower() for l in meta.get("labels") or []}
    paths = [f.get("path") or "" for f in meta.get("files") or []]
    # Evidence (screenshots, logs) is committed for proof, never keyword-scanned.
    added = added_lines(diff, (cfg.get("paths") or {}).get("runs_dir") or "docs/super-board/runs")
    body = meta.get("body") or ""

    policy = cfg.get("merge_policy") or {}
    human = []
    host = cfg.get("host")
    if (policy.get("default") or "auto") == "human":
        human.append({"category": "default", "why": "merge_policy.default is \"human\""})
    elif not policy.get("default") and host not in (None, "claude"):
        human.append({"category": "default", "why": f"host {host}: auto-merge not turned on "
                      "(set merge_policy.default to \"auto\")"})
    mig = cfg.get("migrations") or {}
    globs = mig.get("globs") or DEFAULT_MIGRATION_GLOBS
    mig_files = [p for p in paths if matches(p, globs)]

    size, mig_lines, cap = size_count(cfg, meta)
    if cap > 0 and size > cap:
        extra = f" (+{mig_lines} migration lines counted separately)" if mig_lines else ""
        human.append({"category": "size",
                      "why": f"big PR — please review: {size} changed lines > auto_max_lines {cap}{extra}"})
    always = policy["always_human"] if isinstance(policy.get("always_human"), dict) else DEFAULT_ALWAYS_HUMAN
    for cat, rule in always.items():
        rule = rule or {}
        hit = next((f"label {l}" for l in rule.get("labels") or [] if l.lower() in labels), None)
        if not hit:
            hit = next((f"path {p} (matches {g})" for p in paths
                        for g in [matches(p, rule.get("paths"))] if g), None)
        if not hit:
            hit = next((f"keyword \"{k}\" in an added line" for k in rule.get("keywords") or []
                        if k.lower() in added), None)
        if hit:
            human.append({"category": cat, "why": hit})

    run, needs = [], []
    if mig_files:
        allowed = mig.get("allowed_envs")
        allowed = DEFAULT_ALLOWED_ENVS if allowed is None else allowed
        base = cfg.get("base_branch") or "main"
        target = mig.get("target_env") or ("live" if base in ("main", "master") else "staging")
        cmds = mig.get("commands") or {}
        for env in allowed:
            cmd = (cmds.get(env) or "").strip()
            if cmd and cmd != "-":
                run.append({"env": env, "cmd": cmd})
            elif env == target and not cmd:
                needs.append(f"<your {env} migrate command>   # {env}: allowed, but migrations.commands.{env} is not set")
        if target not in allowed:
            cmd = (cmds.get(target) or "").strip()
            if cmd != "-":
                needs.append(f"{cmd or '<your ' + target + ' migrate command>'}   # {target}: the base deploys here and it is not in allowed_envs")
        needs += [str(s) for s in mig.get("human_steps") or []]
    for line in body.splitlines():
        m = re.match(r"^\s*(?:>\s*)?(?:[-*]\s*)?needs-you:\s*(.+?)\s*$", line, re.I)
        if m and m.group(1).lower() != "done":
            needs.append(m.group(1).strip("`"))

    print(json.dumps({"human": human, "migrations": mig_files, "run": run,
                      "needs_you": needs, "done": False}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
