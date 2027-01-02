#!/usr/bin/env bash
# Co-located shell tests for script/elon-approve-issue.sh (#3668).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../elon-approve-issue.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

cat >"$tmp/fleet-watch-elon.json" <<'JSON'
{"runs":[{"id":"run_1","coordinator_handle":"term_coord_1"}]}
JSON
ledger="$tmp/elon-approvals.tsv"

run_approve() {
  local handle=$1 did=$2; shift 2
  set +e
  out=$(env -u ORCA_TERMINAL_HANDLE -u ORCA_DISPATCH_ID -u WORKER_ROLE \
    ${handle:+ORCA_TERMINAL_HANDLE="$handle"} \
    ${did:+ORCA_DISPATCH_ID="$did"} \
    FLEET_WATCH_STATE="$tmp/fleet-watch-elon.json" \
    ELON_APPROVALS_LEDGER="$ledger" \
    ELON_APPROVAL_DATE="2027-01-02" \
    bash "$script" "$@" 2>&1)
  ec=$?
  set -e
}

# Usage and argument validation
run_approve "term_coord_1" "" --help
[ "$ec" -eq 0 ] && [[ "$out" == *"Usage:"* ]] && ok || bad "--help exits 0 ($ec, $out)"
run_approve "term_coord_1" "" badrepo 42 "reason"
[ "$ec" -eq 2 ] && ok || bad "invalid repo exits 2 ($ec, $out)"
run_approve "term_coord_1" "" acme/dots notnum "reason"
[ "$ec" -eq 2 ] && ok || bad "invalid issue exits 2 ($ec, $out)"

# Non-coordinator terminal and dispatched worker are refused
run_approve "term_worker_9" "" acme/dots 42 "daily batch"
[ "$ec" -eq 1 ] && [ ! -f "$ledger" ] && ok || bad "non-coordinator handle refused ($ec, $out)"
run_approve "term_coord_1" "ctx_disp_1" acme/dots 42 "daily batch"
[ "$ec" -eq 1 ] && [ ! -f "$ledger" ] && ok || bad "dispatched worker refused even with coord handle ($ec, $out)"

# Verified coordinator writes append-only ledger idempotently
run_approve "term_coord_1" "" acme/dots '#42' "approved in daily batch"
[ "$ec" -eq 0 ] && grep -Fxq $'acme/dots#42\t2027-01-02\tapproved in daily batch' "$ledger" && ok || bad "coordinator records ledger ($ec, $out)"
run_approve "term_coord_1" "" acme/dots 42 "approved in daily batch"
[ "$ec" -eq 0 ] && [ "$(wc -l < "$ledger" | tr -d ' ')" = "1" ] && ok || bad "duplicate record is idempotent ($ec, $out)"

echo "elon-approve-issue: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
