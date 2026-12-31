#!/usr/bin/env bash
# Tests for worker-startup.sh: duplicate workers and the max_workers ceiling.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
setup_hand_start_fixtures
set -e
run_path="$ghbin:$run_path_saved"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"

# 1839: one live worker per (repo, issue, role class). A bundle covers every #N on its Issues: and Refs: lines.
dup_gh="$tmp/dup-gh"
mkdir -p "$dup_gh"
cat >"$dup_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "api "*) printf '%s\n' "${DUP_EVENTS:-[]}" | jq -r "${@: -1}" ;;
esac
exit 0
EOS
chmod +x "$dup_gh/gh"
cat >"$dup_gh/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1" in
  search-issues)
    case "$*" in
      *"is:closed"*) printf '%s\n' "${DUP_CLOSED:-[]}" ;;
      *) printf '[]\n' ;;
    esac ;;
  list-comments) printf '%s\n' "${DUP_COMMENTS:-[]}" ;;
  get-issue) printf '{"labels":[],"title":""}\n' ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$dup_gh/gh-rest"
cat >"$tmp/orca-dup" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" orchestration task-list "*)
    [ -z "\${DUP_LIST_FAIL:-}" ] || { echo '{"ok":false,"error":{"message":"runtime unavailable"}}'; exit 1; }
    [ -z "\${DUP_LIST_GARBAGE:-}" ] || { echo 'warning: slow runtime'; echo '{"ok":true}'; exit 0; }
    [ -z "\${DUP_LIST_NOTOK:-}" ] || { echo '{"ok":false,"error":{"message":"no such run"}}'; exit 0; }
    if [ -n "\${DUP_HAND:-}" ]; then
      printf '%s\n' '{"ok":true,"result":{"tasks":[{"id":"task_h1","status":"dispatched","title":"hand start","spec":"Refs acme/app#1810\n"},{"id":"task_h2","status":"dispatched","title":""}]}}'
      exit 0
    fi
    if [ -n "\${DUP_PM:-}" ]; then
      printf '%s\n' '{"ok":true,"result":{"tasks":[{"id":"task_pm","status":"dispatched","task_title":"#1900|architect-pm","spec":"Refs acme/app#1900\nPR #1905\n"},{"id":"task_sweep","status":"dispatched","task_title":"#0|architect-pm","spec":"## Issues\n- #1910\n"}]}}'
      exit 0
    fi
    if [ -n "\${DUP_SIB:-}" ]; then
      printf '%s\n' '{"ok":true,"result":{"tasks":[{"id":"task_s","status":"dispatched","task_title":"#1749|fullstack-dev","spec":"Refs acme/app#1745\n"},{"id":"task_sec","status":"dispatched","task_title":"#1850|fullstack-dev|bundle","spec":"Refs acme/app#1850\n## Issues\n- #1851\n## Notes\n#1852 is only mentioned here\n## Issues: #1860\n"}]}}'
      exit 0
    fi
    printf '%s\n' '{"ok":true,"result":{"tasks":[{"id":"task_a","status":"dispatched","task_title":"#1745|fullstack-dev|bundle","spec":"Refs acme/app#1745\nIssues: #1745 #1746\n"},{"id":"task_old","status":"ready","task_title":"#1800|fullstack-dev"}]}}'
    exit 0 ;;
  *" orchestration worker-list "*)
    if [ -n "\${DUP_LIVE_N:-}" ]; then
      jq -cn --argjson n "\$DUP_LIVE_N" '{ok:true,result:{workers:[range(\$n)|{dispatchId:"ctx_n\(.)",state:"ready",liveness:"live",terminalState:"active"}]}}'
      exit 0
    fi
    if [ -n "\${DUP_HAND:-}" ]; then
      printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_hand1","taskId":"task_h1","state":"ready","liveness":"live","terminalState":"active","workspace":"ws_1::/workspaces/app/hand"},{"dispatchId":"ctx_hand2","taskId":"task_h2","state":"ready","liveness":"live","terminalState":"active","workspace":"ws_2::/workspaces/app/b1820"}]}}'
      exit 0
    fi
    if [ "\${DUP_PM:-}" = done ]; then
      printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_pm1","taskId":"task_pm","dispatchStatus":"completed","liveness":"live","terminalState":"active"}]}}'
      exit 0
    fi
    if [ -n "\${DUP_PM:-}" ]; then
      printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_pm1","taskId":"task_pm","state":"running","liveness":"live","terminalState":"active"},{"dispatchId":"ctx_sweep","taskId":"task_sweep","state":"running","liveness":"live","terminalState":"active"}]}}'
      exit 0
    fi
    if [ -n "\${DUP_SIB:-}" ]; then
      printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_s1","taskId":"task_s","state":"ready","liveness":"live","terminalState":"active"},{"dispatchId":"ctx_sec1","taskId":"task_sec","state":"ready","liveness":"live","terminalState":"active"}]}}'
      exit 0
    fi
    printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_dup1","taskId":"task_a","state":"ready","liveness":"live","terminalState":"active"},{"dispatchId":"ctx_gone","taskId":"task_old","state":"failed","liveness":"exited","terminalState":"released"}]}}'
    exit 0 ;;
esac
exec "$tmp/orca" "\$@"
EOS
chmod +x "$tmp/orca-dup"
dup_spec_saved=$(cat "$spec_file")
run_path_dup_saved=$run_path
run_path="$dup_gh:$run_path_dup_saved"
export GH_REST_CLI="$dup_gh/gh-rest"
export GH_STUB_LOG="$tmp/dup-gh.log"
dup_run() { # <title> [extra args...]
  printf 'Refs acme/app#%s\n\n# %s\n\n%s\n' "$(printf '%s' "$1" | sed -E 's/^#([0-9]+).*/\1/')" "$1" "$dup_spec_saved" >"$spec_file"
  : >"$GH_STUB_LOG"
  orca_stub="$tmp/orca-dup" PICK_STUB_MODE=sonnet route_run "$1" claude claude-sonnet-5-5-medium "${@:2}"
}
# (a) a live #1745 bundle that also covers #1746 refuses a second fullstack-dev on #1746.
dup_run "#1746|fullstack-dev"
[ "$route_ec" = 2 ] && ok || bad "1839a: a second live builder on a bundled issue exits 2 (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'refused: acme/app#1746 already has live fullstack-dev worker ctx_dup1' "$tmp/route.err" && ok || bad "1839a: refusal names the live worker ($(cat "$tmp/route.err"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "1839a: a refused start must not reach worker-start" || ok
grep -q '^issue edit' "$GH_STUB_LOG" && bad "1839a: a refused start must not claim the issue" || ok
dup_run "#1745|fullstack-dev-strong" --route-override "test"
[ "$route_ec" = 2 ] && ok || bad "1839a: every builder role is one class (ec=$route_ec) $(cat "$tmp/route.err")"
# A live task whose title issue is in the new start's Issues: line is a duplicate too.
printf 'Refs acme/app#1747\nIssues: #1747 #1745\n\n# bundle\n\n%s\n' "$dup_spec_saved" >"$spec_file"
orca_stub="$tmp/orca-dup" PICK_STUB_MODE=sonnet route_run "#1747|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 2 ] && ok || bad "1839a: a new bundle that covers a live issue exits 2 (ec=$route_ec) $(cat "$tmp/route.err")"
# (b) the same issue with role qa-sdet is another role class and starts.
dup_run "#1746|qa-sdet"
[ "$route_ec" = 0 ] && ok || bad "1839b: qa-sdet on a live builder's issue starts (ec=$route_ec) $(cat "$tmp/route.err")"
# A sibling with no overlap starts; a released worker does not count; another repo with the same number starts.
dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839: an unrelated issue starts (ec=$route_ec) $(cat "$tmp/route.err")"
dup_run "#1800|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839: a released worker is not live (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs other/repo#1746\n\n# other\n\n%s\n' "$dup_spec_saved" >"$spec_file"
orca_stub="$tmp/orca-dup" PICK_STUB_MODE=sonnet route_run "#1746|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "1839: the same number in another repo starts (ec=$route_ec) $(cat "$tmp/route.err")"
# --allow-overlap REASON starts a duplicate on a hand start.
dup_run "#1746|fullstack-dev" --allow-overlap "owner asked"
[ "$route_ec" = 0 ] && grep -Fq 'allow-overlap: acme/app#1746 already has live fullstack-dev worker ctx_dup1' "$tmp/route.err" \
  && ok || bad "1839: --allow-overlap starts a duplicate and says so (ec=$route_ec) $(cat "$tmp/route.err")"
# 1960: a live worker with no "#N|role" title still holds issue N by its task spec Refs or its branch (worktree b<N>/w<N>).
DUP_HAND=1 dup_run "#1810|fullstack-dev"
[ "$route_ec" = 2 ] && grep -Fq 'refused: acme/app#1810 already has live builder worker ctx_hand1' "$tmp/route.err" && ok || bad "1960: an untitled worker whose spec refs the issue blocks a builder (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_HAND=1 dup_run "#1820|fullstack-dev"
[ "$route_ec" = 2 ] && grep -Fq 'refused: acme/app#1820 already has live builder worker ctx_hand2' "$tmp/route.err" && ok || bad "1960: an untitled worker on branch b1820 blocks a builder (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_HAND=1 dup_run "#1821|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1960: an unrelated issue still starts beside untitled workers (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_HAND=1 dup_run "#1820|qa-sdet"
[ "$route_ec" = 0 ] && ok || bad "1960: an untitled worker counts as a builder, so qa-sdet starts (ec=$route_ec) $(cat "$tmp/route.err")"
# #2104: a titled worker covers its title issue and its bundle (Issues: line or ## Issues section), never a Refs-only number.
spec_refs_only() { printf 'Refs acme/app#%s\n\n# %s\n\n%s\n' "$1" "$2" "$dup_spec_saved" >"$spec_file"; }
sib_run() { # <title> [extra args...] (the brief is already in $spec_file)
  : >"$GH_STUB_LOG"
  orca_stub="$tmp/orca-dup" PICK_STUB_MODE=sonnet route_run "$@"
}
# A child #1749 whose brief refs its parent #1745 starts beside the live #1745 bundle, which does not bundle #1749.
spec_refs_only 1745 "child 1749"
sib_run "#1749|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "2104: a child whose brief refs its parent starts (ec=$route_ec) $(cat "$tmp/route.err")"
# A parent #1745 starts beside a live #1749 whose brief refs #1745: a Refs line does not hold the parent.
DUP_SIB=1 spec_refs_only 1745 "parent 1745"
DUP_SIB=1 sib_run "#1745|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "2104: a parent whose child refs it starts (ec=$route_ec) $(cat "$tmp/route.err")"
# A live bundle's ## Issues section and its Issues: heading line hold their numbers; a number under a later heading does not.
DUP_SIB=1 spec_refs_only 1852 "notes 1852"
DUP_SIB=1 sib_run "#1852|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "2104: a number under a later heading starts (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_SIB=1 spec_refs_only 1851 "section 1851"
DUP_SIB=1 sib_run "#1851|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 2 ] && grep -Fq 'refused: acme/app#1851 already has live fullstack-dev worker ctx_sec1' "$tmp/route.err" && ok || bad "2104: a ## Issues section number is refused (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_SIB=1 spec_refs_only 1860 "issues line 1860"
DUP_SIB=1 sib_run "#1860|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 2 ] && grep -Fq 'refused: acme/app#1860 already has live fullstack-dev worker ctx_sec1' "$tmp/route.err" && ok || bad "2104: a ## Issues: line number is refused (ec=$route_ec) $(cat "$tmp/route.err")"
# #3417: a builder or rework start waits while architect-pm is still live for the same issue or a bundled one.
DUP_PM=1 dup_run "#1900|fullstack-dev"
[ "$route_ec" = 2 ] && grep -Fq 'refused: architect-pm is still live for #1900; wait for its Fix round before starting rework' "$tmp/route.err" \
  && ok || bad "3417: a builder is refused while architect-pm is live on its issue (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'ctx_pm1' "$tmp/route.err" && ok || bad "3417: the refusal names the live architect-pm dispatch ($(cat "$tmp/route.err"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "3417: a refused start must not reach worker-start" || ok
DUP_PM=1 dup_run "#1900|fullstack-dev-strong" --route-override "test"
[ "$route_ec" = 2 ] && ok || bad "3417: every builder role waits for architect-pm (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs acme/app#1901\nIssues: #1901 #1900\n\n# bundle\n\n%s\n' "$dup_spec_saved" >"$spec_file"
DUP_PM=1 sib_run "#1901|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 2 ] && grep -Fq 'architect-pm is still live for #1900' "$tmp/route.err" && ok || bad "3417: a bundle that covers the planned issue is refused (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_PM=done dup_run "#1900|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "3417: a finished architect-pm lets the builder start (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_PM=1 dup_run "#1902|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "3417: architect-pm on another issue does not block (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_PM=1 dup_run "#1910|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "3417: a #0 backlog sweep that lists the issue does not block (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_PM=1 dup_run "#1900|qa-sdet"
[ "$route_ec" = 0 ] && ok || bad "3417: a verifier is not held by architect-pm (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs other/repo#1900\n\n# other\n\n%s\n' "$dup_spec_saved" >"$spec_file"
DUP_PM=1 sib_run "#1900|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "3417: the same number in another repo starts (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_PM=1 dup_run "#1900|fullstack-dev" --allow-overlap "owner asked"
[ "$route_ec" = 0 ] && grep -Fq 'allow-overlap: architect-pm is still live for #1900' "$tmp/route.err" \
  && ok || bad "3417: --allow-overlap starts beside a live architect-pm and says so (ec=$route_ec) $(cat "$tmp/route.err")"
# (d) an unreadable task list fails closed: FLEET_WATCH=1 exits 2 even with --allow-overlap; a hand start needs --allow-overlap.
DUP_LIST_FAIL=1 FLEET_WATCH=1 dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && grep -q 'refused: cannot read the live task list' "$tmp/route.err" && ok || bad "1839d: fleet-watch start exits 2 on an unreadable list (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIST_FAIL=1 FLEET_WATCH=1 dup_run "#1748|fullstack-dev" --allow-overlap x
[ "$route_ec" = 2 ] && ok || bad "1839d: fleet-watch cannot override an unreadable list (ec=$route_ec)"
DUP_LIST_FAIL=1 dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && grep -q 'runtime unavailable' "$tmp/route.err" && ok || bad "1839d: a hand start prints the error and exits 2 (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIST_GARBAGE=1 dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && grep -q 'refused: cannot read the live task list' "$tmp/route.err" && ok || bad "1839d: a list that is not JSON fails closed (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIST_NOTOK=1 dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && ok || bad "1839d: an ok:false reply with exit 0 fails closed (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIST_FAIL=1 dup_run "#1748|fullstack-dev" --allow-overlap x
[ "$route_ec" = 0 ] && grep -q 'worker-start' "$tmp/orca-route.log" && ok || bad "1839d: a hand start with --allow-overlap starts (ec=$route_ec) $(cat "$tmp/route.err")"
# (c) a builder start whose last closed PR has two Review FAILs and no newer ready-for-agent label exits 2.
two_fails='[{"body":"Review: FAIL head=a model=x\nbad"},{"body":"Verdict: FAIL head=b\nworse"},{"body":"Review: PASS"}]'
closed_prs='[{"number":1760,"closed_at":"2026-11-25T03:00:00Z","pull_request":{"merged_at":null},"body":"Closes acme/app#1748"},{"number":1700,"closed_at":"2026-11-20T03:00:00Z","pull_request":{"merged_at":null},"body":"Closes #1748"},{"number":1761,"closed_at":"2026-11-25T04:00:00Z","pull_request":{"merged_at":"2026-11-25T04:00:00Z"},"body":"Closes #1748"}]'
DUP_CLOSED=$closed_prs DUP_COMMENTS=$two_fails DUP_EVENTS='[{"event":"labeled","label":{"name":"needs-triage"},"created_at":"2026-11-25T03:00:05Z"}]' dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && ok || bad "1839c: two FAILs then a close refuses a builder (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'refused: last PR #1760 closed after two FAILs; relabel needs-triage' "$tmp/route.err" && ok || bad "1839c: refusal names the PR and needs-triage ($(cat "$tmp/route.err"))"
grep -Fq 'list-comments --repo acme/app --number 1760' "$GH_STUB_LOG" && ok || bad "1839c: reads the latest closed unmerged PR ($(cat "$GH_STUB_LOG"))"
DUP_CLOSED=$closed_prs DUP_COMMENTS=$two_fails DUP_EVENTS='[{"event":"labeled","label":{"name":"ready-for-agent"},"created_at":"2026-11-25T05:00:00Z"}]' dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839c: ready-for-agent added after the close lets it start (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_CLOSED=$closed_prs DUP_COMMENTS='[{"body":"Review: FAIL head=a"}]' dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839c: one FAIL does not refuse (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_CLOSED='[{"number":1762,"closed_at":"2026-11-25T03:00:00Z","pull_request":{"merged_at":null},"body":"Closes #1700\nRefs #1748"}]' DUP_COMMENTS=$two_fails dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839c: a PR that only Refs the issue does not refuse it (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_CLOSED=$closed_prs DUP_COMMENTS=$two_fails dup_run "#1748|qa-sdet"
[ "$route_ec" = 0 ] && ok || bad "1839c: a verifier is not refused for two FAILs (ec=$route_ec) $(cat "$tmp/route.err")"

# 1957: work_order.max_workers refuses a hand start at the ceiling; --force-over-cap REASON starts it and is logged.
# The orca-dup stub lists one live worker.
jq '.work_order = {"max_workers": 1}' "$FLEET_WATCH_CONFIG" >"$tmp/fleet-max1.json" 2>/dev/null || echo '{"work_order":{"max_workers":1}}' >"$tmp/fleet-max1.json"
jq '.work_order = {"max_workers": 2}' "$tmp/fleet-max1.json" >"$tmp/fleet-max2.json"
rm -f "$route_state/force-over-cap.log"
FLEET_WATCH_CONFIG="$tmp/fleet-max1.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && grep -Fq 'refused: 1 workers live, at max_workers 1' "$tmp/route.err" && ok || bad "1957: a hand start at max_workers exits 2 (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "1957: a refused start must not reach worker-start" || ok
FLEET_WATCH_CONFIG="$tmp/fleet-max1.json" dup_run "#1748|fullstack-dev" --force-over-cap "merge queue"
[ "$route_ec" = 0 ] && grep -q 'worker-start' "$tmp/orca-route.log" && ok || bad "1957: --force-over-cap starts over the ceiling (ec=$route_ec) $(cat "$tmp/route.err")"
jq -e 'select(.reason == "merge queue" and .live == 1 and .max_workers == 1 and .title == "#1748|fullstack-dev")' "$route_state/force-over-cap.log" >/dev/null 2>&1 \
  && ok || bad "1957: --force-over-cap is logged ($(cat "$route_state/force-over-cap.log" 2>/dev/null))"
FLEET_WATCH_CONFIG="$tmp/fleet-max2.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1957: under max_workers starts (ec=$route_ec) $(cat "$tmp/route.err")"
FLEET_WATCH=1 FLEET_WATCH_CONFIG="$tmp/fleet-max1.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1957: a fleet-watch start skips the hand ceiling (ec=$route_ec) $(cat "$tmp/route.err")"
dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ! grep -q 'max_workers' "$tmp/route.err" && ok || bad "1957: under the default ceiling starts (ec=$route_ec) $(cat "$tmp/route.err")"
# 2695: with no max_workers key, or an invalid one, the ceiling is the fleet-watch.py default 18; work_order null turns it off.
jq 'del(.work_order)' "$tmp/fleet-max1.json" >"$tmp/fleet-nokey.json"
jq '.work_order = {"max_workers": 0}' "$tmp/fleet-max1.json" >"$tmp/fleet-bad.json"
jq '.work_order = null' "$tmp/fleet-max1.json" >"$tmp/fleet-off.json"
DUP_LIVE_N=18 FLEET_WATCH_CONFIG="$tmp/fleet-nokey.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && grep -Fq 'refused: 18 workers live, at max_workers 18' "$tmp/route.err" && ok || bad "2695: no key refuses at the default 18 (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIVE_N=17 FLEET_WATCH_CONFIG="$tmp/fleet-nokey.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "2695: no key starts under the default 18 (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIVE_N=18 FLEET_WATCH_CONFIG="$tmp/fleet-bad.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && grep -Fq 'at max_workers 18' "$tmp/route.err" && ok || bad "2695: an invalid max_workers falls back to 18 (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_LIVE_N=18 FLEET_WATCH_CONFIG="$tmp/fleet-off.json" dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ! grep -q 'max_workers' "$tmp/route.err" && ok || bad "2695: work_order null checks no ceiling (ec=$route_ec) $(cat "$tmp/route.err")"

echo "worker-startup-duplicates: $pass passed, $fail failed"
[ "$fail" = 0 ]
