#!/usr/bin/env bash
# Record a coordinator approval for a P3, review-note, or speculative refactor issue in the append-only ledger (#3668).
# Verifies caller is the active coordinator via script/lib/verify-gate-actor.py (ORCA_TERMINAL_HANDLE).
# Usage: elon-approve-issue.sh <owner/repo> <issue> <reason>
set -euo pipefail

print_usage() { sed -n '/^# Usage:/{s/^# //p;q;}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h|--help) print_usage; exit 0 ;; esac
if [ $# -lt 3 ]; then
  print_usage >&2
  exit 2
fi

repo=$1
issue=${2#\#}
shift 2
reason=$*

if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "elon-approve-issue: invalid repo '$repo' (expected owner/repo)" >&2
  exit 2
fi
case "$issue" in ''|*[!0-9]*)
  echo "elon-approve-issue: invalid issue '$issue' (expected number)" >&2
  exit 2 ;;
esac
reason=$(printf '%s' "$reason" | tr '\t\r\n' '   ' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
if [ -z "$reason" ]; then
  echo "elon-approve-issue: reason must not be empty" >&2
  exit 2
fi

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3_bin=${PYTHON:-python3}
verify_py="$here/lib/verify-gate-actor.py"
[ -f "$verify_py" ] || { echo "elon-approve-issue: missing $verify_py" >&2; exit 1; }

actor=$("$python3_bin" "$verify_py") || exit 1
if [ "$actor" != "coordinator" ]; then
  echo "elon-approve-issue: refusing approval from non-coordinator actor ($actor); run from Elon coordinator terminal" >&2
  exit 1
fi

ledger=${ELON_APPROVALS_LEDGER:-$HOME/.claude/state/elon-approvals.tsv}
date_str=${ELON_APPROVAL_DATE:-$(TZ=Asia/Taipei date +%F)}
key="${repo}#${issue}"
row=$(printf '%s\t%s\t%s' "$key" "$date_str" "$reason")

mkdir -p "$(dirname "$ledger")"
if [ -f "$ledger" ] && grep -Fxq -- "$row" "$ledger"; then
  echo "elon-approve-issue: already recorded $key ($date_str)"
  exit 0
fi
printf '%s\n' "$row" >>"$ledger"
echo "elon-approve-issue: recorded $key ($date_str)"
