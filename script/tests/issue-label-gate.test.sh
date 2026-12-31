#!/usr/bin/env bash
# Tests for issue-label-gate.sh: routes state changes through issue_state.py and never adds retired board labels (#3334).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../issue-label-gate.sh"
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "issue-label-gate.test.sh: skip, jq not on PATH" >&2; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
[ "${GH_FAIL:-}" != 1 ] || exit 1
case "$1 $2" in
  "issue list") cat "$GH_ISSUES" ;;
  "issue view")
    [ "${GH_VIEW_FAIL:-0}" != 1 ] || exit 1
    cat "$GH_ISSUE_VIEW" ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export GH_LOG="$tmp/gh.log" GH_ISSUES="$tmp/issues.json" GH_ISSUE_VIEW="$tmp/issue-view.json"
run() { # [args...] ; sets out and ec
  : >"$GH_LOG"
  set +e
  out=$(PATH="$tmp/bin:$PATH" bash "$script" --repo acme/dots "$@" 2>"$tmp/err")
  ec=$?
  set -e
}
set -e
label_json() { # number label... -> one issue object
  local n=$1 l; shift
  l=$(printf '{"name":"%s"},' "$@"); l=${l%,}
  printf '{"number":%s,"labels":[%s]}' "$n" "$l"
}

# No labels at all: needs-triage and P2 via issue_state.py.
printf '[%s]\n' "$(label_json 1)" >"$GH_ISSUES"
run
[ "$ec" = 0 ] && ok || bad "dry run exits 0 ($ec)"
grep -Fxq '#1 +needs-triage +P2' <<<"$out" && ok || bad "unlabeled issue needs needs-triage and P2 ($out)"
grep -q 'issue edit' "$GH_LOG" && bad "dry run must not edit" || ok
run --apply
grep -Fxq 'issue edit 1 --repo acme/dots --add-label needs-triage,P2' "$GH_LOG" && ok || bad "apply should add both labels ($(cat "$GH_LOG"))"

# Ready issue without P gets P2 and drops retired status:接下來; P1 without state gets needs-triage only.
printf '[%s,%s]\n' "$(label_json 2 ready-for-agent status:接下來)" "$(label_json 3 P1)" >"$GH_ISSUES"
run
grep -Fxq '#2 +P2 -status:接下來' <<<"$out" && ok || bad "ready issue without P gets P2 and drops status:接下來 ($out)"
grep -Fxq '#3 +needs-triage' <<<"$out" && ok || bad "P1 issue without state gets needs-triage ($out)"

# All six states (and old holds) already have a state; clean repo reports ok without adding retired board labels.
printf '[%s,%s,%s,%s,%s,%s,%s]\n' \
  "$(label_json 4 blocked P2)" \
  "$(label_json 5 tracking P2)" \
  "$(label_json 6 deferred P3)" \
  "$(label_json 7 status:進行中 P2)" \
  "$(label_json 8 owner P2)" \
  "$(label_json 11 ready-for-agent P2)" \
  "$(label_json 12 needs-triage P2)" >"$GH_ISSUES"
run
grep -q 'needs-triage' <<<"$out" && bad "a hold or in flight label is a state ($out)" || ok
grep -q 'status:接下來\|status:等你決定' <<<"$out" && bad "gate must never add status:接下來 or status:等你決定 ($out)" || ok
grep -q 'issue-label-gate: .* ok' <<<"$out" && ok || bad "a fully labeled repo reports ok ($out)"

# Duplicate states heal according to precedence (status:進行中 > owner > tracking > blocked > needs-triage > ready-for-agent).
printf '[%s,%s,%s]\n' \
  "$(label_json 9 needs-triage status:進行中 P2)" \
  "$(label_json 10 ready-for-agent status:接下來 status:進行中 P2)" \
  "$(label_json 15 ready-for-agent blocked P2)" >"$GH_ISSUES"
run
grep -Fxq '#9 -needs-triage' <<<"$out" && ok || bad "needs-triage comes off an in flight issue ($out)"
grep -Fxq '#10 -ready-for-agent -status:接下來' <<<"$out" && ok || bad "ready-for-agent and next come off an in flight issue ($out)"
grep -Fxq '#15 -ready-for-agent' <<<"$out" && ok || bad "blocked beats ready-for-agent ($out)"

# Retired board labels are removed even when the state itself is already clean.
printf '[%s,%s,%s]\n' \
  "$(label_json 13 needs-triage status:接下來 P2)" \
  "$(label_json 14 blocked status:等你決定 P2)" \
  "$(label_json 16 owner status:等你決定 P2)" >"$GH_ISSUES"
run
grep -Fxq '#13 -status:接下來' <<<"$out" && ok || bad "status:接下來 is removed from needs-triage ($out)"
grep -Fxq '#14 -status:等你決定' <<<"$out" && ok || bad "status:等你決定 is removed from blocked ($out)"
grep -Fxq '#16 -status:等你決定' <<<"$out" && ok || bad "status:等你決定 is removed from owner ($out)"

# --issue mode: moving ready-for-agent -> blocked removes ready-for-agent (and retired board labels) in one edit.
printf '%s\n' "$(label_json 42 ready-for-agent status:接下來 P2)" >"$GH_ISSUE_VIEW"
run --issue 42 --add-label blocked
[ "$ec" = 0 ] && ok || bad "dry run ready->blocked exits 0 ($ec) $(cat "$tmp/err")"
grep -Fxq '#42 +blocked -ready-for-agent -status:接下來' <<<"$out" && ok || bad "ready->blocked removes ready-for-agent ($out)"
grep -q 'issue edit' "$GH_LOG" && bad "dry run --issue must not edit" || ok
run --apply --issue 42 --add-label blocked
[ "$ec" = 0 ] && ok || bad "apply ready->blocked exits 0 ($ec) $(cat "$tmp/err")"
grep -Fxq 'issue edit 42 --repo acme/dots --add-label blocked --remove-label ready-for-agent,status:接下來' "$GH_LOG" \
  && ok || bad "apply ready->blocked sends one atomic gh issue edit ($(cat "$GH_LOG"))"

# --issue mode: refuses retired board labels and refuses multiple state labels.
run --apply --issue 42 --add-label status:接下來
[ "$ec" = 1 ] && ok || bad "adding retired status:接下來 exits 1 ($ec)"
grep -q 'issue edit' "$GH_LOG" && bad "refused retired label must not edit" || ok
run --apply --issue 42 --add-label ready-for-agent,blocked
[ "$ec" = 1 ] && ok || bad "adding two state labels exits 1 ($ec)"
grep -q 'issue edit' "$GH_LOG" && bad "refused dual state must not edit" || ok

# --issue mode: refuses disallowed transition (cron cannot move needs-triage -> blocked) and unreadable issue.
printf '%s\n' "$(label_json 43 needs-triage P2)" >"$GH_ISSUE_VIEW"
run --apply --issue 43 --add-label blocked --actor cron
[ "$ec" = 1 ] && ok || bad "cron cannot move needs-triage -> blocked ($ec)"
grep -q 'issue edit' "$GH_LOG" && bad "refused transition must not edit" || ok
GH_VIEW_FAIL=1 run --apply --issue 43 --add-label blocked
[ "$ec" = 1 ] && ok || bad "unreadable issue exits 1 ($ec)"
grep -q 'issue edit' "$GH_LOG" && bad "unreadable issue must not edit" || ok

# --issue mode: ready-for-agent overlap check uses shared overlap_paths.py (glob, brace, folder parity, #3340).
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
[ "${GH_FAIL:-}" != 1 ] || exit 1
case "$1 $2" in
  "issue list")
    if [[ " $* " == *" ready-for-agent "* ]] && [ -f "$GH_READY_ISSUES" ]; then
      cat "$GH_READY_ISSUES"
    elif [[ " $* " == *" status:進行中 "* ]]; then
      echo '[]'
    else
      cat "$GH_ISSUES"
    fi ;;
  "issue view")
    [ "${GH_VIEW_FAIL:-0}" != 1 ] || exit 1
    if [[ " $* " == *" -q .body "* ]]; then jq -r '.body // ""' "$GH_ISSUE_VIEW"; else cat "$GH_ISSUE_VIEW"; fi ;;
  "pr list") echo '[]' ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export GH_READY_ISSUES="$tmp/ready-issues.json"
printf '%s\n' '{"number":50,"body":"Task.\n\n## Acceptance\n- [ ] ok\n\n## Out of scope\n- none\n\n## Verify\n- echo ok\n\n## Allowed files\n- web/src/app/i18n/locales/{en,jp}/customer.json\n","labels":[{"name":"needs-triage"},{"name":"P2"}]}' >"$GH_ISSUE_VIEW"
printf '%s\n' '[{"number":51,"body":"## Allowed files\n- web/src/app/i18n/locales/jp/customer.json\n","labels":[{"name":"ready-for-agent"}]}]' >"$GH_READY_ISSUES"
run --issue 50 --add-label ready-for-agent
[ "$ec" = 1 ] && grep -q 'overlaps #51' "$tmp/err" && ok || bad "brace overlap with ready-for-agent #51 must refuse ($ec) $(cat "$tmp/err")"

printf '%s\n' '[{"number":52,"body":"## Allowed files\n- web/src/app/i18n/locales/*/mobile.json\n","labels":[{"name":"ready-for-agent"}]}]' >"$GH_READY_ISSUES"
run --issue 50 --add-label ready-for-agent
! grep -q 'overlaps #52' "$tmp/err" && ok || bad "disjoint locale glob #52 must not overlap ($(cat "$tmp/err"))"
rm -f "$GH_READY_ISSUES"

# A failed gh call in repo sweep mode never blocks work.
GH_FAIL=1 run --apply
[ "$ec" = 0 ] && ok || bad "a failed gh call exits 0 ($ec)"
grep -q 'could not list' "$tmp/err" && ok || bad "a failed list says so ($(cat "$tmp/err"))"
set +e
bash "$script" --bogus >/dev/null 2>&1
[ "$?" = 2 ] && ok || bad "an unknown flag exits 2"
set -e
echo "issue-label-gate: $pass passed, $fail failed"
[ "$fail" = 0 ]
