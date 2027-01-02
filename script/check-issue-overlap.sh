#!/usr/bin/env bash
# Refuse work whose "Allowed files" overlap another issue in progress or an open PR (#1678, #3340).
# Usage: check-issue-overlap.sh [--repo owner/name] [--spec <brief file>] [--live-issues N,N] <issue>
# Reads the Allowed files of <issue> (or of --spec, a brief), then those of the other open issues labeled
# status:進行中 and the file lists of open PRs (a PR that closes or refs <issue> is its own work, skipped).
# Prints each overlap and exits 1 on any. Exit 0: none. Exit 2: usage.
# --live-issues N,N (#2453): the issues with a live worker in the active run (worker-startup.sh passes it only when it could
# read the run). Then a tracking epic is skipped, and so is an in-progress issue not in the list (a stale label); both are printed,
# not counted as an overlap. An empty list means no live worker. Without the flag every in-progress issue counts. Open PRs always count.
# Also warns (stderr, exit unchanged) when the Allowed files mix owner-reviewed files with code (#1748): file two issues.
# Path extraction, glob/brace/folder matching, and shared append-only exemptions live in script/lib/overlap_paths.py.
set -euo pipefail
usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

repo="" spec="" issue="" live="" live_known=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage ;;
    --repo) [ $# -ge 2 ] || usage; repo=$2; shift 2 ;;
    --spec) [ $# -ge 2 ] || usage; spec=$2; shift 2 ;;
    --live-issues) [ $# -ge 2 ] || usage; live=$2; live_known=1; shift 2 ;;
    *) [ -z "$issue" ] || usage; issue=${1#\#}; shift ;;
  esac
done
case "$issue" in ''|*[!0-9]*) usage ;; esac
r=(); [ -z "$repo" ] || r=(-R "$repo")

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3_bin=${PYTHON:-python3}
overlap_py="$here/lib/overlap_paths.py"
cfg=${FLEET_WATCH_CONFIG:-$HOME/.config/fleet-watch/config.json}
if [ ! -f "$overlap_py" ]; then
  echo "check-issue-overlap: check could not run: missing $overlap_py" >&2
  exit 2
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
issue_body_file="$tmp_dir/issue-body.txt"
mine_file="$tmp_dir/mine.txt"
inflight_file="$tmp_dir/inflight.json"
prs_file="$tmp_dir/prs.json"

# The brief may omit the issue's Allowed files, so use both.
gh issue view "$issue" ${r[@]+"${r[@]}"} --json body -q .body >"$issue_body_file" 2>/dev/null || : >"$issue_body_file"
if ! "$python3_bin" "$overlap_py" extract --file "$issue_body_file" >"$mine_file"; then
  echo "check-issue-overlap: check could not run: failed to extract issue Allowed files" >&2
  exit 2
fi
if [ -n "$spec" ]; then
  [ -f "$spec" ] || usage
  if ! "$python3_bin" "$overlap_py" extract --file "$spec" >>"$mine_file"; then
    echo "check-issue-overlap: check could not run: failed to extract spec Allowed files" >&2
    exit 2
  fi
fi
awk 'NF && !seen[$0]++' "$mine_file" >"$mine_file.dedup" && mv "$mine_file.dedup" "$mine_file"
[ -s "$mine_file" ] || exit 0

# Owner-reviewed paths come from the ship.sh path rules, so the two cannot drift.
# shellcheck source=lib/protected-paths.sh
. "$here/lib/protected-paths.sh"
owner_path() { # <path>: hooks, settings, rules, protected-paths.sh and docs/intent/ (owner decision 2026-11-28, #2061)
  owner_only_path "$1" || protected_path "$1"
}
owner_files="" code_files=""
while IFS= read -r a; do
  [ -n "$a" ] || continue
  if owner_path "$a"; then owner_files+="$a "
  else case "$a" in */|*.md|changelog.d/*) ;; *) code_files+="$a " ;; esac; fi
done <"$mine_file"
if [ -n "$owner_files" ] && [ -n "$code_files" ]; then
  echo "warning: Allowed files mix owner-reviewed files (${owner_files% }) with code (${code_files% })." >&2
  echo "warning: File two issues: the code one first, the owner-reviewed one blocked by it (team.md, Issue budget)." >&2
fi

gh issue list ${r[@]+"${r[@]}"} --state open --label 'status:進行中' --limit 100 --json number,body,labels >"$inflight_file" 2>/dev/null || printf '[]\n' >"$inflight_file"
gh pr list ${r[@]+"${r[@]}"} --state open --limit 100 --json number,body,files >"$prs_file" 2>/dev/null || printf '[]\n' >"$prs_file"

rc=0
"$python3_bin" - "$overlap_py" "$issue" "$live_known" "$live" "$cfg" "$mine_file" "$inflight_file" "$prs_file" <<'PY' || rc=$?
import importlib.util
import json
import re
import sys

overlap_py, issue_s, live_known_s, live_csv, cfg_path, mine_path, inflight_path, prs_path = sys.argv[1:9]
spec = importlib.util.spec_from_file_location('_overlap_paths', overlap_py)
op = importlib.util.module_from_spec(spec)
spec.loader.exec_module(op)

issue = int(issue_s)
live_known = live_known_s == '1'
live_set = {tok.strip() for tok in live_csv.split(',') if tok.strip()}
with open(mine_path, encoding='utf-8') as fh:
    mine = [line for line in fh.read().splitlines() if line.strip()]
globs = op.load_shared_paths(config_path=cfg_path or None)

try:
    with open(inflight_path, encoding='utf-8') as fh:
        inflight = json.loads(fh.read() or '[]')
except (OSError, ValueError):
    inflight = []
try:
    with open(prs_path, encoding='utf-8') as fh:
        prs = json.loads(fh.read() or '[]')
except (OSError, ValueError):
    prs = []

ignored_seen = set()
found = False


def note_ignored(path, what):
    if path not in ignored_seen:
        ignored_seen.add(path)
        print(f'ignored shared path: {path} (shared append-only, {what})')


for row in inflight if isinstance(inflight, list) else []:
    if not isinstance(row, dict):
        continue
    num = row.get('number')
    if num is None or int(num) == issue:
        continue
    num = int(num)
    if live_known:
        labels = {
            lbl.get('name') for lbl in (row.get('labels') or [])
            if isinstance(lbl, dict) and lbl.get('name')
        }
        if 'tracking' in labels:
            print(f'skipped tracking epic: #{num} (an epic holds no files itself)')
            continue
        if str(num) not in live_set:
            print(f'skipped stale in-progress: #{num} has no live worker in the active run')
            continue
    theirs = op.extract_allowed_paths(row.get('body') or '')
    overlaps, shared_ignored = op.find_overlaps(mine, theirs, shared_globs=globs)
    for path in shared_ignored:
        note_ignored(path, f'in-progress issue #{num}')
    for a, _b in overlaps:
        print(f'overlap: {a} is also in the Allowed files of in-progress issue #{num}', file=sys.stderr)
        found = True

own_pat = re.compile(rf'#{issue}(?![0-9])')
for pr in prs if isinstance(prs, list) else []:
    if not isinstance(pr, dict):
        continue
    num = pr.get('number')
    if num is None:
        continue
    num = int(num)
    if own_pat.search(str(pr.get('body') or '')):
        continue
    files = [f.get('path') for f in (pr.get('files') or []) if isinstance(f, dict) and f.get('path')]
    overlaps, shared_ignored = op.find_overlaps(mine, files, shared_globs=globs)
    for path in shared_ignored:
        note_ignored(path, f'open PR #{num}')
    for a, b in overlaps:
        print(f'overlap: {b} is also in open PR #{num} (it touches {b}; allowed here: {a})', file=sys.stderr)
        found = True

if found:
    print(
        'check-issue-overlap: overlap found. Bundle the overlapping work into one issue, or wait for the other to merge.',
        file=sys.stderr,
    )
    sys.exit(3)
PY
# Uncaught Python errors exit 1, so only exit 3 means a real overlap.
if [ "$rc" -eq 3 ]; then
  exit 1
elif [ "$rc" -ne 0 ]; then
  echo "check-issue-overlap: check could not run (exit $rc)" >&2
  exit 2
fi
