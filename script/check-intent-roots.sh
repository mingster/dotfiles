#!/usr/bin/env bash
# R22: Verify every tracked docs/intent/<dir>/spec.md or tickets.md has a tracked regular sibling intent.md.
# Also verify spec status parity for folders dated 2026-12-31 or later: when intent.md is Accepted,
# spec.md must carry Status: ... Accepted ... or Status: Proposed <date> (open: <question>).
# Usage: check-intent-roots.sh [<repo dir>]   (default: current directory; -h and --help print this text)
set -euo pipefail

print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h|--help) print_usage; exit 0 ;; esac
[ $# -le 1 ] || { echo "check-intent-roots: takes at most one argument" >&2; exit 2; }

target=${1:-.}
root=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "check-intent-roots: $target is not a git repository" >&2; exit 2; }

python3 - "$root" <<'PY'
import datetime
import os
import re
import subprocess
import sys

PARITY_CUTOFF = datetime.date(2026, 12, 31)
FOLDER_DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})(?:-|$)")
STATUS_LINE_RE = re.compile(r"^(?:\*\*Status\*\*:|\*\*Status:\*\*|Status:)\s*(.*)$")
ACCEPTED_RE = re.compile(r"\bAccepted\b")
NOT_ACCEPTED_RE = re.compile(r"\bnot\s+accepted\b", re.I)
PROPOSED_OPEN_RE = re.compile(
    r"^Proposed(?:\s+\d{4}-\d{2}-\d{2})?\s+\(open:\s*[^\s)].*\)\s*$"
)
FENCE_RE = re.compile(r"^\s*(?:```|~~~)")


def first_status_value(path: str) -> str | None:
    in_fence = False
    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = raw.rstrip("\r\n")
            if FENCE_RE.match(line):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            m = STATUS_LINE_RE.match(line)
            if m:
                return m.group(1).strip()
    return None


def is_accepted(status: str | None) -> bool:
    return bool(status and ACCEPTED_RE.search(status) and not NOT_ACCEPTED_RE.search(status))


def folder_date_checked(parent: str) -> datetime.date | None:
    folder = os.path.basename(parent)
    m = FOLDER_DATE_RE.match(folder)
    if not m:
        return None
    try:
        parsed = datetime.date.fromisoformat(m.group(1))
    except ValueError:
        return None
    return parsed if parsed >= PARITY_CUTOFF else None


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
parity_errors = []
for child, sibling in sorted(checked_children):
    full = os.path.join(root, sibling)
    if sibling not in tracked_regular or os.path.islink(full) or not os.path.isfile(full):
        missing.append((child, sibling))
        continue
    if os.path.basename(child) != "spec.md":
        continue
    parent = os.path.dirname(child)
    folder_date = folder_date_checked(parent)
    if folder_date is None:
        continue
    intent_status = first_status_value(full)
    if not is_accepted(intent_status):
        continue
    spec_full = os.path.join(root, child)
    if child not in tracked_regular or os.path.islink(spec_full) or not os.path.isfile(spec_full):
        parity_errors.append(
            f"{child} is not a tracked regular file (sibling {sibling} is Accepted)"
        )
        continue
    spec_status = first_status_value(spec_full)
    if is_accepted(spec_status) or (spec_status and PROPOSED_OPEN_RE.match(spec_status)):
        continue
    parity_errors.append(
        f"{child} must have Status: ... Accepted ... or Status: Proposed <date> (open: <question>) "
        f"because sibling {sibling} is Accepted (folder dated {folder_date.isoformat()} >= 2026-12-31)"
    )

if missing or parity_errors:
    for child, sibling in missing:
        print(
            f"check-intent-roots: FAIL: tracked {child} is missing a tracked regular sibling {sibling}",
            file=sys.stderr,
        )
    for err in parity_errors:
        print(f"check-intent-roots: FAIL: {err}", file=sys.stderr)
    sys.exit(1)

print(f"check-intent-roots: ok ({len(checked_children)} intent child file(s) verified)")
PY
