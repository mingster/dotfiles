#!/usr/bin/env bash
# Weekly dependency check: bun outdated and bun audit --json per project, one summary line each.
# Read only: it never installs, updates, writes into a project or calls gh.
#
# Usage: check-deps-weekly.sh [-h|--help] [--dry-run] [<project dir>...]
# With no directory it checks the repos Orca has registered (orca repo list).
# A project is checked at its root and in web/, wherever package.json and a bun lockfile sit together.
# Exit 0 when the round ran, findings and failed checks included (read the lines). Exit 2 on bad usage.
set -euo pipefail

# Packages whose new releases usually carry security fixes. Matched by exact name.
PINS='better-auth next prisma'

dry=0
dirs=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    --dry-run) dry=1; shift ;;
    -*) echo "check-deps-weekly: unknown flag $1" >&2; exit 2 ;;
    *) dirs+=("$1"); shift ;;
  esac
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ ${#dirs[@]} -eq 0 ]; then
  if ! orca repo list --json >"$tmp/repos.json" 2>/dev/null \
    || ! python3 -c 'import json, sys
for repo in json.load(sys.stdin)["result"]["repos"]: print(repo["path"])' <"$tmp/repos.json" >"$tmp/repos" 2>/dev/null; then
    echo "deps: CHECK FAILED (no project given and orca repo list failed)"
    exit 0
  fi
  while IFS= read -r dir; do dirs+=("$dir"); done <"$tmp/repos"
  [ ${#dirs[@]} -gt 0 ] || { echo "deps: skipped (no projects)"; exit 0; }
fi

# summarize <label> <outdated rc> <audit rc>: reads the captured output in $tmp, prints one line.
# Exit codes alone do not tell findings from errors: bun audit exits 1 for both.
summarize() {
  python3 - "$tmp" "$PINS" "$@" <<'PY'
import json
import sys
from collections import Counter
from pathlib import Path

tmp, pins, label, outdated_rc, audit_rc = sys.argv[1:]
action, failed, info = [], [], []


def read(name):
    return (Path(tmp) / name).read_text(encoding="utf-8", errors="replace")


def reason(name):
    lines = [line.strip() for line in read(name).splitlines() if line.strip()]
    errors = [line for line in lines if line.startswith("error:")]
    return (errors or ["unreadable output"])[0]


try:
    audit = json.loads(read("audit.out"))
    found = [(name, a["severity"]) for name, rows in audit.items() for a in rows]
    if audit_rc != "0" and not found:
        raise ValueError
except (ValueError, AttributeError, KeyError, TypeError):
    failed.append(f"bun audit: {reason('audit.err')}")
else:
    count = Counter(severity for _, severity in found)
    severe = sorted({name for name, severity in found if severity in ("critical", "high")})
    totals = f"{count['critical']} critical, {count['high']} high advisories"
    if severe:
        action.append(f"{totals} ({', '.join(severe)})")
    else:
        info.append(totals)
    lower = len(found) - count["critical"] - count["high"]
    if lower:
        info.append(f"{lower} lower severity advisories")

text = [line for line in read("outdated.out").splitlines() if line.strip()]
rows = [[cell.strip() for cell in line.strip().strip("|").split("|")] for line in text if line.startswith("|")]
rows = [row for row in rows if len(row) == 4 and row[0] != "Package" and row[0].strip("-")]
# Anything besides the version banner with no table row means bun changed its output.
unread = not rows and any(not line.startswith("bun outdated ") for line in text)
if outdated_rc != "0" or unread:
    failed.append(f"bun outdated: {reason('outdated.err')}")
else:
    stale = []
    for package, current, update, latest in rows:
        name = package.split(" ")[0]
        # prisma tags release candidates as latest; a prerelease is not an update to ask for.
        target = update if "-" in latest else latest
        if name in pins.split() and current != target:
            stale.append(f"{name} {current} -> {target}")
    if stale:
        action.append(f"outdated pins: {', '.join(stale)}")
    else:
        info.append("pins up to date")
    info.append(f"{len(rows)} outdated packages")

status = "ACTION REQUIRED" if action else "CHECK FAILED" if failed else "clean"
print(f"deps {label}: {status}: {'; '.join(action + failed + info)}")
PY
}

check_root() {
  local label="$1" root="$2" outdated_rc=0 audit_rc=0
  if [ "$dry" -eq 1 ]; then
    echo "PLANNED deps check $label: bun outdated, bun audit --json"
    return 0
  fi
  (cd "$root" && bun outdated --no-env-file) >"$tmp/outdated.out" 2>"$tmp/outdated.err" </dev/null || outdated_rc=$?
  (cd "$root" && bun audit --json --no-env-file) >"$tmp/audit.out" 2>"$tmp/audit.err" </dev/null || audit_rc=$?
  summarize "$label" "$outdated_rc" "$audit_rc" || echo "deps $label: CHECK FAILED: could not read bun output"
}

if [ "$dry" -eq 0 ] && ! command -v bun >/dev/null 2>&1; then
  echo "deps: CHECK FAILED (bun not found)"
  exit 0
fi

for dir in "${dirs[@]}"; do
  name=$(basename "$dir")
  if [ ! -d "$dir" ]; then
    echo "deps $name: skipped (no such directory)"
    continue
  fi
  checked=0
  for sub in '' /web; do
    root="$dir$sub"
    [ -f "$root/package.json" ] || continue
    [ -f "$root/bun.lock" ] || [ -f "$root/bun.lockb" ] || continue
    check_root "$name$sub" "$root"
    checked=1
  done
  [ "$checked" -eq 1 ] || echo "deps $name: skipped (no package.json with a bun lockfile)"
done
