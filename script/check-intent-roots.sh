#!/usr/bin/env bash
# R22: Verify every tracked docs/intent/<dir>/spec.md or tickets.md has a tracked regular sibling intent.md.
# Usage: check-intent-roots.sh [<repo dir>]   (default: current directory; -h and --help print this text)
set -euo pipefail

print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h|--help) print_usage; exit 0 ;; esac
[ $# -le 1 ] || { echo "check-intent-roots: takes at most one argument" >&2; exit 2; }

target=${1:-.}
root=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "check-intent-roots: $target is not a git repository" >&2; exit 2; }

python3 - "$root" <<'PY'
import os
import subprocess
import sys

root = sys.argv[1]
proc = subprocess.run(
    ["git", "-C", root, "ls-files", "-s", "--", "docs/intent"],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    check=False,
)
if proc.returncode != 0:
    print(f"check-intent-roots: git ls-files failed: {proc.stderr.strip()}", file=sys.stderr)
    sys.exit(2)

tracked_regular = set()
checked_children = []
for line in proc.stdout.splitlines():
    if "\t" not in line:
        continue
    meta, path = line.split("\t", 1)
    parts = meta.split()
    if not parts:
        continue
    mode = parts[0]
    if mode in ("100644", "100755"):
        tracked_regular.add(path)
    if path.startswith("docs/intent/"):
        base = os.path.basename(path)
        parent = os.path.dirname(path)
        if base in ("spec.md", "tickets.md") and parent != "docs/intent":
            checked_children.append((path, f"{parent}/intent.md"))

missing = []
for child, sibling in sorted(checked_children):
    full = os.path.join(root, sibling)
    if sibling not in tracked_regular or os.path.islink(full) or not os.path.isfile(full):
        missing.append((child, sibling))

if missing:
    for child, sibling in missing:
        print(
            f"check-intent-roots: FAIL: tracked {child} is missing a tracked regular sibling {sibling}",
            file=sys.stderr,
        )
    sys.exit(1)

print(f"check-intent-roots: ok ({len(checked_children)} intent child file(s) verified)")
PY
