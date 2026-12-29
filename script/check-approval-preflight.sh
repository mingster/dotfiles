#!/usr/bin/env bash
# R24: Verify approval.json exists, is valid, matches requested scope/target/component,
# and has enough remaining TTL before running production ssh execution.
# Usage: check-approval-preflight.sh (--file <path> | --namespace <ns>)
#        [--min-ttl <seconds>] [--scope <scope>] [--target <target>] [--component <component>] [--now <epoch>]
#   -h, --help  print this Usage block
set -euo pipefail

print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
die() { echo "check-approval-preflight: $*" >&2; exit "${2:-1}"; }

file="${GUARD_APPROVAL_FILE:-}" namespace="" min_ttl=300 scope="" target="" component="" now_epoch=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    --file) [ $# -ge 2 ] || die "--file needs a value" 2; file=$2; shift 2 ;;
    --namespace) [ $# -ge 2 ] || die "--namespace needs a value" 2; namespace=$2; shift 2 ;;
    --min-ttl) [ $# -ge 2 ] || die "--min-ttl needs a value" 2; min_ttl=$2; shift 2 ;;
    --scope) [ $# -ge 2 ] || die "--scope needs a value" 2; scope=$2; shift 2 ;;
    --target) [ $# -ge 2 ] || die "--target needs a value" 2; target=$2; shift 2 ;;
    --component) [ $# -ge 2 ] || die "--component needs a value" 2; component=$2; shift 2 ;;
    --now) [ $# -ge 2 ] || die "--now needs a value" 2; now_epoch=$2; shift 2 ;;
    *) die "unknown argument: $1" 2 ;;
  esac
done

[[ "$min_ttl" =~ ^[1-9][0-9]*$ ]] || die "--min-ttl must be a positive integer number of seconds" 2
[ -z "$now_epoch" ] || [[ "$now_epoch" =~ ^[0-9]+$ ]] || die "--now must be an integer Unix epoch" 2

if [ -n "$namespace" ]; then
  [[ "$namespace" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid --namespace: $namespace" 2
  root=${GUARD_APPROVAL_ROOT:-/usr/local/etc/agent-team}
  if [ -d "$root" ]; then
    file="$root/$namespace/approval.json"
  else
    file="$HOME/.config/$namespace/approval.json"
  fi
fi

[ -n "$file" ] || die "provide --file <path> or --namespace <ns>" 2
[ -f "$file" ] || die "approval file not found: $file" 1
[ -r "$file" ] || die "approval file is not readable: $file" 1

python3 - "$file" "$min_ttl" "$scope" "$target" "$component" "$now_epoch" <<'PY'
import json
import math
import sys
import time

path, min_ttl_s, want_scope, want_target, want_component, now_s = sys.argv[1:7]
min_ttl = int(min_ttl_s)
now = float(now_s) if now_s else time.time()

try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    print(f"check-approval-preflight: FAIL: invalid approval JSON in {path}: {exc}", file=sys.stderr)
    sys.exit(1)

if isinstance(data, dict) and "approvals" in data:
    entries = data["approvals"]
    if not isinstance(entries, list):
        print(f"check-approval-preflight: FAIL: invalid approvals list in {path}", file=sys.stderr)
        sys.exit(1)
elif isinstance(data, dict):
    entries = [data]
else:
    print(f"check-approval-preflight: FAIL: invalid approval JSON object in {path}", file=sys.stderr)
    sys.exit(1)

if not entries:
    print(f"check-approval-preflight: FAIL: no approval entries in {path}", file=sys.stderr)
    sys.exit(1)

best_reason = None
best_rank = -1

for entry in entries:
    if not isinstance(entry, dict):
        if best_rank < 0:
            best_rank, best_reason = 0, f"invalid entry in {path}"
        continue
    exp = entry.get("expires_at")
    if isinstance(exp, bool) or not isinstance(exp, (int, float)) or not math.isfinite(exp):
        if best_rank < 1:
            best_rank, best_reason = 1, f"missing or invalid expires_at in {path}"
        continue
    e_scope = entry.get("scope")
    if not isinstance(e_scope, str) or not e_scope:
        if best_rank < 1:
            best_rank, best_reason = 1, f"missing or invalid scope in {path}"
        continue
    e_target = entry.get("target")
    if e_target is not None and not isinstance(e_target, str):
        if best_rank < 1:
            best_rank, best_reason = 1, f"invalid target in {path}"
        continue
    e_comp = entry.get("component")
    if want_scope and e_scope != want_scope:
        if best_rank < 2:
            best_rank, best_reason = 2, f"scope mismatch: need '{want_scope}', found '{e_scope}'"
        continue
    if want_target and (e_target or "") != want_target:
        if best_rank < 3:
            best_rank, best_reason = 3, f"target mismatch: need '{want_target}', found '{e_target or ''}'"
        continue
    if want_component and e_comp not in (None, "", want_component):
        if best_rank < 4:
            best_rank, best_reason = 4, f"component mismatch: need '{want_component}', found '{e_comp}'"
        continue
    remaining = int(exp - now)
    if remaining <= 0:
        if best_rank < 5:
            best_rank, best_reason = 5, f"approval for scope '{e_scope}' expired {-remaining}s ago"
        continue
    if remaining < min_ttl:
        if best_rank < 6:
            best_rank, best_reason = 6, (
                f"insufficient remaining TTL for scope '{e_scope}': {remaining}s left, need at least {min_ttl}s"
            )
        continue
    print(f"check-approval-preflight: ok (scope={e_scope}, remaining={remaining}s >= {min_ttl}s)")
    sys.exit(0)

print(f"check-approval-preflight: FAIL: {best_reason or 'no valid approval found'}", file=sys.stderr)
sys.exit(1)
PY
