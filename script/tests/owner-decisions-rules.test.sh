#!/usr/bin/env bash
# Doc check (#1298, #3558): the PM and coordinator role files carry the owner decisions rule.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
pm=$root/templates/agent-team/.claude/agents/architect-pm.md
elon=$root/templates/agent-team/.claude/agents/elon.md
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

chk() {
  if grep -qE "$2" "$1"; then
    echo "ok   $3"
    return 0
  fi
  echo "FAIL $3"
  return 1
}

check_role_files() {
  local pm_file=$1 elon_file=$2 f=0
  chk "$pm_file" 'owner-decisions\.sh' "architect-pm runs owner-decisions.sh" || f=1
  chk "$pm_file" 'Owner decision' "architect-pm reads Owner decision comments" || f=1
  chk "$pm_file" 'exit 0:[[:space:]]*apply' "architect-pm applies recorded answer" || f=1
  chk "$elon_file" 'owner-decisions\.sh' "elon runs owner-decisions.sh before relaying" || f=1
  chk "$elon_file" 'Recheck decisions' "elon checks again before relaying" || f=1
  return "$f"
}

fail=0
check_role_files "$pm" "$elon" || fail=1

sed 's/ (exit 0: apply; exit 2: report failure)//' "$pm" >"$tmp/architect-pm-no-apply.md"
sed 's/ Before writing "needs owner".*report failure)\.//' "$pm" >"$tmp/architect-pm-no-sentence.md"
for fixture in "$tmp/architect-pm-no-apply.md" "$tmp/architect-pm-no-sentence.md"; do
  name=$(basename "$fixture")
  if cmp -s "$pm" "$fixture"; then
    echo "FAIL negative path ($name): fixture did not remove the target text"
    fail=1
    continue
  fi
  out=""
  if out=$(check_role_files "$fixture" "$elon"); then
    echo "FAIL negative path ($name): accepted architect-pm.md without apply rule"
    fail=1
  elif grep -Fq 'FAIL architect-pm applies recorded answer' <<<"$out"; then
    echo "ok   negative path ($name): rejects architect-pm.md without apply rule"
  else
    echo "FAIL negative path ($name): failed without apply check failure"
    fail=1
  fi
done

exit "$fail"
