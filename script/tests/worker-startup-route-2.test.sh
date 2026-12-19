#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 2: failed starts, live and duplicate workers, dotfiles first, and closing a failed PR.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
setup_fail_start
ghbin="$tmp/ghbin"
mkdir -p "$ghbin"
: >"$ghbin/gh"; chmod +x "$ghbin/gh"  # each section writes its own gh stub
spec_saved=$(cat "$spec_file")
run_path_saved=$run_path
export GH_STUB_LOG="$tmp/gh-stub.log"
# The coordinator host is "thishost" for these cases.
cat >"$bin/hostname" <<'EOS'
#!/bin/sh
if [ "${1:-}" = "-s" ]; then
  printf '%s\n' thishost
else
  printf '%s\n' thishost.local
fi
EOS
chmod +x "$bin/hostname"
set -e

fail_start "$tmp/orca-fail.log" --name n1 --repo "path:$clean"
[ "$fail_ec" = 7 ] && ok || bad "failed worker-start keeps its exit code ($fail_ec)"
grep -Fq "worktree rm --worktree path:$wt_proof --force" "$tmp/orca-fail.log" && ok || bad "failed start removes the worktree it created ($(cat "$tmp/orca-fail.log"))"
fail_start "$tmp/orca-fail-given.log" --worktree-path "$wt_proof"
[ "$fail_ec" = 7 ] && ok || bad "failed start on a given worktree keeps its exit code ($fail_ec)"
grep -Fq 'worktree rm' "$tmp/orca-fail-given.log" && bad "failed start removed a worktree it did not create" || ok

# A qa-sdet start for a PR that already has a live verifier warns on stderr and still starts (#1222).
orca_live_stub="$tmp/orca-live"
cat >"$orca_live_stub" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" orchestration worker-list "*)
    printf '%s\\n' "\$*" >>"$tmp/live-list.log"
    echo '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_live1","taskId":"task_v1","liveness":"live","terminalState":"active"},{"dispatchId":"ctx_live2","taskId":"task_b1","liveness":"live","terminalState":"active"},{"dispatchId":"ctx_rem1","taskId":"task_r1","dispatchStatus":"dispatched","workerState":"ready","terminalState":null},{"dispatchId":"ctx_done1","taskId":"task_d1","dispatchStatus":"completed","workerState":"succeeded","terminalState":null}]}}'
    exit 0 ;;
  *" orchestration task-list "*)
    echo '{"ok":true,"result":{"tasks":[{"id":"task_v1","title":"#9|qa-sdet|verify PR 77","spec":"Role: qa-sdet. Verify this open PR at head abc1234def the way a user would."},{"id":"task_b1","title":"#78|fullstack-dev"},{"id":"task_r1","title":"#1262|qa-sdet|verify 1263"},{"id":"task_d1","title":"#1300|qa-sdet|verify 1301"}]}}'
    exit 0 ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$orca_live_stub"
live_verifier_run() { # <title> [extra args...]
  : >"$tmp/orca-live.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_live_stub" ORCA_STUB_LOG="$tmp/orca-live.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
    PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" WORKER_STARTUP_STATE="$route_state" \
    bash --noprofile --norc "$script" --run run_route --spec "${LIVE_SPEC:-$spec_file}" --title "$1" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --repo "path:$clean" "${@:2}" >"$tmp/live.out" 2>"$tmp/live.err"
  live_ec=$?
  set -e
}
# #1839 (owner Q4 A) replaces #1222's warn-and-go for the same issue: a second live qa-sdet on #9 is refused with exit 2.
live_verifier_run "#9|qa-sdet|verify PR 77" --name verify-77
[ "$live_ec" = 2 ] && ok || bad "1839: a second live qa-sdet on the same issue exits 2 (ec=$live_ec) $(cat "$tmp/live.err")"
grep -Fq 'refused: #9 already has live qa-sdet worker ctx_live1' "$tmp/live.err" && ok || bad "1839: refusal names the live dispatch ($(cat "$tmp/live.err"))"
grep -q 'worker-start' "$tmp/orca-live.log" && bad "1839: a refused duplicate must not reach worker-start" || ok
# A verifier under another issue for the same PR still only warns (#1222).
live_verifier_run "#99|qa-sdet|verify PR 77" --name verify-77
[ "$live_ec" = 0 ] && ok || bad "a duplicate verifier start still goes on (ec=$live_ec) $(cat "$tmp/live.err")"
grep -Fq 'worker-startup: warning: live verifier ctx_live1 (#9|qa-sdet|verify PR 77) is already running for PR #77' "$tmp/live.err" && ok || bad "duplicate verifier should warn naming the live dispatch ($(cat "$tmp/live.err"))"
grep -q 'ctx_live2' "$tmp/live.err" && bad "a live builder must not be named" || ok
grep -q 'worker-start' "$tmp/orca-live.log" && ok || bad "the duplicate verifier should still reach worker-start"
# 1960: a second verifier for the same PR and head is refused (exit 2); another head starts; --allow-overlap overrides.
printf 'Refs acme/app#77\n\nVerify this open PR at head abc1234def5678 the way a user would.\n\n%s\n' "$(cat "$spec_file")" >"$tmp/verify-same-head.md"
printf 'Refs acme/app#77\n\nVerify this open PR at head 0f0f0f0f the way a user would.\n\n%s\n' "$(cat "$spec_file")" >"$tmp/verify-new-head.md"
LIVE_SPEC="$tmp/verify-same-head.md" live_verifier_run "#99|qa-sdet|verify PR 77" --name verify-77
[ "$live_ec" = 2 ] && ok || bad "1960: a second verifier for the same PR and head exits 2 (ec=$live_ec) $(cat "$tmp/live.err")"
grep -Fq 'refused: live verifier ctx_live1 (#9|qa-sdet|verify PR 77) already holds PR #77 at head abc1234' "$tmp/live.err" && ok || bad "1960: the refusal names the live verifier and head ($(cat "$tmp/live.err"))"
grep -q 'worker-start' "$tmp/orca-live.log" && bad "1960: a refused verifier must not reach worker-start" || ok
LIVE_SPEC="$tmp/verify-new-head.md" live_verifier_run "#99|qa-sdet|verify PR 77" --name verify-77
[ "$live_ec" = 0 ] && grep -q 'worker-start' "$tmp/orca-live.log" && ok || bad "1960: a verifier for a new head starts (ec=$live_ec) $(cat "$tmp/live.err")"
LIVE_SPEC="$tmp/verify-same-head.md" live_verifier_run "#99|qa-sdet|verify PR 77" --name verify-77 --allow-overlap "owner asked"
[ "$live_ec" = 0 ] && grep -Fq 'allow-overlap: live verifier ctx_live1' "$tmp/live.err" && ok || bad "1960: --allow-overlap starts a second verifier and says so (ec=$live_ec) $(cat "$tmp/live.err")"
live_verifier_run "#99|qa-sdet|standing" --name verify-78
grep -q 'warning: live verifier' "$tmp/live.err" && bad "a verifier for another PR must not warn ($(cat "$tmp/live.err"))" || ok
live_verifier_run "#79|fullstack-dev" --name verify-77
grep -q 'warning: live verifier' "$tmp/live.err" && bad "a builder start must not warn" || ok

# 1271: a remote live verifier (terminalState null) titled with a bare "verify <pr>" warns, a finished one does not.
: >"$tmp/live-list.log"
live_verifier_run "#1264|qa-sdet|verify 1263" --name verify-1263
grep -Fq 'worker-startup: warning: live verifier ctx_rem1 (#1262|qa-sdet|verify 1263) is already running for PR #1263' "$tmp/live.err" && ok || bad "remote live verifier with a bare verify title should warn ($(cat "$tmp/live.err"))"
grep -- '--run' "$tmp/live-list.log" | grep -q -- '--terminal-state'  && bad "warn_live_verifier must not filter by --terminal-state" || ok
live_verifier_run "#1300|qa-sdet|verify 1301" --name verify-1301
grep -q 'ctx_done1' "$tmp/live.err" && bad "a completed verifier must not warn" || ok
live_verifier_run "#1263|qa-sdet"
grep -Fq 'ctx_rem1' "$tmp/live.err" && ok || bad "a verifier titled by its PR number only should warn ($(cat "$tmp/live.err"))"

# 1271: a verifier start never removes ready-for-agent from the issue it refs.
cat >"$bin/gh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/gh.log"
EOS
chmod +x "$bin/gh"
: >"$tmp/gh.log"
live_verifier_run "#99|qa-sdet|verify PR 77" --name verify-77
grep -q 'issue edit' "$tmp/gh.log" && bad "qa-sdet start must not edit issue labels ($(cat "$tmp/gh.log"))" || ok
rm -f "$bin/gh"

# Hand dispatch obeys the start order: a builder for another repo is refused while a ready dotfiles issue waits (#1286).
run_path="$ghbin:$run_path_saved"
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$*" in *"--json labels --jq"*) [ -n "${GH_STUB_VIEW:-}" ] || exit 0 ;; esac # the size check reads the labels (#2434)
[ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
view_default='{"labels":[],"title":"feat: x"}'
case "$1 $2" in
  "issue list") printf '%s\n' "$GH_STUB_ISSUES" ;;
  "api repos/"*) case "$*" in *"--jq .state"*) printf '%s\n' "${GH_STUB_BLOCKER_STATE:-CLOSED}" ;; *) exit 1 ;; esac ;;
  "issue view") case "$*" in *"--json labels --jq"*) ;; *) [ "${GH_STUB_VIEW_FAIL:-}" != 1 ] || exit 1 ;; esac
    case "$*" in *"--json state"*) printf '%s\n' "${GH_STUB_BLOCKER_STATE:-CLOSED}" ;; *) printf '%s\n' "${GH_STUB_VIEW:-$view_default}" ;; esac ;;
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
esac
EOS
ready_issue='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a project builder should be refused while a dotfiles issue is ready (ec=$route_ec)"
grep -Fq 'dotfiles issue #5 is ready and not started' "$tmp/route.err" && ok || bad "refusal should name the waiting issue ($(cat "$tmp/route.err"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused start must not reach worker-start" || ok
grep -Fq -- 'issue list --repo acme/dots --label ready-for-agent' "$GH_STUB_LOG" && ok || bad "the check should read the dotfiles repo ($(cat "$GH_STUB_LOG"))"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --skip-dotfiles-first "owner asked for this one"
[ "$route_ec" = 0 ] && ok || bad "--skip-dotfiles-first should start anyway (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'skip-dotfiles-first' "$tmp/route.err" && grep -Fq 'owner asked for this one' "$tmp/route.err" && ok || bad "the skip reason should be logged ($(cat "$tmp/route.err"))"
grep -q 'issue list --repo acme/dots .*--json [a-z,]*comments' "$GH_STUB_LOG" && ok || bad "2047: the check should ask for comments ($(cat "$GH_STUB_LOG"))"
# 2047: a ready dotfiles issue with no acceptance criteria is never started by fleet-watch, so it does not hold a start back.
unaccepted='[{"number":5,"body":"no criteria","comments":[{"body":"a note"}],"labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
GH_STUB_ISSUES=$unaccepted DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "2047: a ready issue with no acceptance must not refuse a start (ec=$route_ec) $(cat "$tmp/route.err")"
commented='[{"number":5,"body":"no criteria","comments":[{"body":"## Agent Brief\n\n**Acceptance criteria:**\n- [ ] x"}],"labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
GH_STUB_ISSUES=$commented DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "2047: acceptance in a comment still goes first (ec=$route_ec)"
held='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"blocked"}]},{"number":6,"labels":[{"name":"needs-triage"}]}]'
GH_STUB_ISSUES=$held DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a held or unready dotfiles issue must not block a start (ec=$route_ec) $(cat "$tmp/route.err")"
# 1823: a ready dotfiles issue whose `Blocked by #N` is open does not hold a start back; a closed blocker still does.
blocked='[{"number":5,"body":"Blocked by #4\n## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
GH_STUB_BLOCKER_STATE=OPEN GH_STUB_ISSUES=$blocked DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a ready issue with an open blocker must not refuse a start (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_BLOCKER_STATE=CLOSED GH_STUB_ISSUES=$blocked DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a ready issue whose blocker is closed must still refuse (ec=$route_ec)"
GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "no ready dotfiles issue should let the start go on (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a P0 or bug project issue starts before a waiting dotfiles P2 (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW_FAIL=1 GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a failed gh issue view must not block the start (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P0"}]}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a waiting dotfiles P0 still goes before a project P0 (ec=$route_ec)"
# #1818: the red main and red gate tier ranks ahead of P0 and bug in any repo, as issue_scan_queue_key does.
GH_STUB_VIEW='{"labels":[{"name":"P1"}],"title":"main red: 123"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P0"}],"title":"fix: y"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a project main red fixer starts before a waiting dotfiles P0 (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P1"}],"title":"red gate: shellcheck"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"bug"}],"title":"fix: y"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a project red gate fixer starts before a waiting dotfiles bug (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P1"}],"title":"red gate: shellcheck"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a waiting dotfiles P1 red gate fixer goes before a project P0 (ec=$route_ec)"
GH_STUB_VIEW='{"labels":[{"name":"P1"}],"title":"main red: 456"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P1"}],"title":"main red: 123"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a waiting dotfiles main red fixer goes before a project main red fixer (ec=$route_ec)"
printf 'Refs acme/dots#9\n\n# fullstack-dev - issue 9\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#9|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a dotfiles builder is never refused by the order rule (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs acme/app#7950\n\n# qa-sdet - verify 7950\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a non-builder start must not wait for dotfiles (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_FAIL=1 GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a failed gh call must not block the start (ec=$route_ec) $(cat "$tmp/route.err")"
# #1778: a dotfiles issue fleet-watch could not start (placement or host cap) in its last 15 minutes does not hold back other repos.
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
deferred_state="$tmp/fleet-watch-deferred.json"
printf '{"dotfiles_deferred":{"5":%s}}\n' "$(date +%s)" >"$deferred_state"
FLEET_WATCH_STATE=$deferred_state GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a dotfiles issue deferred this pass must not block another repo (ec=$route_ec) $(cat "$tmp/route.err")"
printf '{"dotfiles_deferred":{"5":%s}}\n' "$(( $(date +%s) - 3600 ))" >"$deferred_state"
FLEET_WATCH_STATE=$deferred_state GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a deferral older than 15 minutes must not lift the dotfiles first rule (ec=$route_ec)"
printf '{"dotfiles_deferred":{"6":%s}}\n' "$(date +%s)" >"$deferred_state"
FLEET_WATCH_STATE=$deferred_state GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a deferral of another dotfiles issue must not lift the rule for issue 5 (ec=$route_ec)"
# #1778: a hand start with `Refs: #n` (no repo) claims the issue in the repo of the start, not the repo of the shell.
claim_repo="$tmp/claim-repo"
git init -q "$claim_repo"
git -C "$claim_repo" remote add origin git@github.com:acme/widgets.git
printf 'Refs: #7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --repo "path:$claim_repo"
[ "$route_ec" = 0 ] && ok || bad "a Refs: #n start should go on (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fxq -- 'issue edit 7950 -R acme/widgets --remove-label ready-for-agent --add-label status:進行中 --remove-label needs-triage' "$GH_STUB_LOG" && ok || bad "Refs: #n should claim in the --repo of the start ($(cat "$GH_STUB_LOG"))"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
# A started issue gets the in flight board label, and the gate runs before the start.
: >"$GH_STUB_LOG"
GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
grep -Fxq -- 'issue edit 7950 -R acme/app --remove-label ready-for-agent --add-label status:進行中 --remove-label needs-triage' "$GH_STUB_LOG" && ok || bad "a started issue should get status:進行中 ($(cat "$GH_STUB_LOG"))"
: >"$GH_STUB_LOG"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --skip-dotfiles-first "test"
grep -Fxq -- 'issue edit 5 --repo acme/dots --add-label status:接下來' "$GH_STUB_LOG" && ok || bad "the label gate should run at a hand start ($(cat "$GH_STUB_LOG"))"

# A successful start logs one duration_s line for team-audit.sh --report (#1330).
rm -f "$route_state/durations.log"
GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --skip-dotfiles-first "test"
grep -qE '^[0-9TZ:-]+ worker-startup run=run_route duration_s=[0-9]+$' "$route_state/durations.log" 2>/dev/null && ok || bad "a successful start should log duration_s ($(cat "$route_state/durations.log" 2>&1))"
grep -qE '^worker-startup run=run_route duration_s=[0-9]+$' "$tmp/route.err" && ok || bad "a successful start should print duration_s on stderr"


# 1839: one live worker per (repo, issue, role class). A bundle covers every #N on its Issues: and Refs: lines.
dup_gh="$tmp/dup-gh"
mkdir -p "$dup_gh"
cat >"$dup_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "pr list")
    case "$*" in
      *"--state closed"*) printf '%s\n' "${DUP_CLOSED:-[]}" | jq -r "${@: -1}" ;;
      *) printf '[]\n' | jq -r "${@: -1}" ;;
    esac ;;
  "pr view") printf '%s\n' "${DUP_COMMENTS:-{\"comments\":[]}}" | jq -r "${@: -1}" ;;
  "api "*) printf '%s\n' "${DUP_EVENTS:-[]}" | jq -r "${@: -1}" ;;
esac
exit 0
EOS
chmod +x "$dup_gh/gh"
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
two_fails='{"comments":[{"body":"Review: FAIL head=a model=x\nbad"},{"body":"Verdict: FAIL head=b\nworse"},{"body":"Review: PASS"}]}'
closed_prs='[{"number":1760,"closedAt":"2026-11-25T03:00:00Z","mergedAt":null,"body":"Closes acme/app#1748"},{"number":1700,"closedAt":"2026-11-20T03:00:00Z","mergedAt":null,"body":"Closes #1748"},{"number":1761,"closedAt":"2026-11-25T04:00:00Z","mergedAt":"2026-11-25T04:00:00Z","body":"Closes #1748"}]'
DUP_CLOSED=$closed_prs DUP_COMMENTS=$two_fails DUP_EVENTS='[{"event":"labeled","label":{"name":"needs-triage"},"created_at":"2026-11-25T03:00:05Z"}]' dup_run "#1748|fullstack-dev"
[ "$route_ec" = 2 ] && ok || bad "1839c: two FAILs then a close refuses a builder (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'refused: last PR #1760 closed after two FAILs; relabel needs-triage' "$tmp/route.err" && ok || bad "1839c: refusal names the PR and needs-triage ($(cat "$tmp/route.err"))"
grep -Fq 'pr view 1760 -R acme/app' "$GH_STUB_LOG" && ok || bad "1839c: reads the latest closed unmerged PR ($(cat "$GH_STUB_LOG"))"
DUP_CLOSED=$closed_prs DUP_COMMENTS=$two_fails DUP_EVENTS='[{"event":"labeled","label":{"name":"ready-for-agent"},"created_at":"2026-11-25T05:00:00Z"}]' dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839c: ready-for-agent added after the close lets it start (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_CLOSED=$closed_prs DUP_COMMENTS='{"comments":[{"body":"Review: FAIL head=a"}]}' dup_run "#1748|fullstack-dev"
[ "$route_ec" = 0 ] && ok || bad "1839c: one FAIL does not refuse (ec=$route_ec) $(cat "$tmp/route.err")"
DUP_CLOSED='[{"number":1762,"closedAt":"2026-11-25T03:00:00Z","mergedAt":null,"body":"Closes #1700\nRefs #1748"}]' DUP_COMMENTS=$two_fails dup_run "#1748|fullstack-dev"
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

# 1839: a start whose dispatch exists although a later step failed prints the dispatch and exits 0 (#10098).
sed 's#^  \*" orchestration task-list "\*|\*" orchestration worker-list "\*)#  *" orchestration worker-list "*) printf "%s\\n" "{\\"ok\\":true,\\"result\\":{\\"workers\\":[{\\"dispatchId\\":\\"ctx_late\\",\\"state\\":\\"ready\\",\\"liveness\\":\\"live\\",\\"terminalState\\":\\"active\\",\\"workspace\\":\\"repo::$WT_PROOF\\"}]}}"; exit 0 ;;\n  *" orchestration task-list "*)#' \
  "$orca_fail_stub" >"$tmp/orca-late"
chmod +x "$tmp/orca-late"
run_path=$run_path_dup_saved
orca_fail_stub="$tmp/orca-late" fail_start "$tmp/orca-late.log" --name n1 --repo "path:$clean"
[ "$fail_ec" = 0 ] && ok || bad "1839: a failed start with a live dispatch exits 0 ($fail_ec) $(cat "$tmp/orca-late.log")"
grep -Fq 'worktree rm' "$tmp/orca-late.log" && bad "1839: a started dispatch keeps its worktree" || ok
late_out=$(env -u BASH_ENV PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-late" ORCA_STUB_LOG=/dev/null \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n1 --repo "path:$clean" 2>&1) || true
grep -Fq 'dispatch ctx_late exists although a later start step failed (exit 7)' <<<"$late_out" && ok || bad "1839: names the dispatch ($late_out)"
# A reused worktree whose live worker was there before the start is not this start's dispatch: the failure stands.
orca_fail_stub="$tmp/orca-late" fail_start "$tmp/orca-late.log" --worktree-path "$wt_proof"
[ "$fail_ec" = 7 ] && ok || bad "1839: an older live worker in a reused worktree does not turn a failed start into success ($fail_ec)"

# 1839: --close-after-fails closes the PR with the lesson and relabels every linked issue needs-triage.
close_gh="$tmp/close-gh"
mkdir -p "$close_gh"
cat >"$close_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "pr view") printf '%s\n' '{"body":"Closes #1748\nFixes acme/other#13\nRefs #1700\nBuilder: x"}' | jq -r "${@: -1}" ;;
  "pr close") [ -z "${CLOSE_FAIL:-}" ] || exit 1 ;;
esac
exit 0
EOS
chmod +x "$close_gh/gh"
printf 'Two failed Reviews; redesign.\n' >"$tmp/lesson.md"
: >"$GH_STUB_LOG"
close_out=$(PATH="$close_gh:$run_path" bash "$script" --close-after-fails --repo acme/app --pr 1760 --comment-file "$tmp/lesson.md" 2>&1); close_ec=$?
[ "$close_ec" = 0 ] && ok || bad "1839: close helper exits 0 ($close_ec) $close_out"
grep -Fxq 'pr close 1760 -R acme/app --comment Two failed Reviews; redesign.' "$GH_STUB_LOG" && ok || bad "1839: close helper closes the PR with the lesson ($(cat "$GH_STUB_LOG"))"
grep -Fxq 'issue edit 1748 -R acme/app --remove-label ready-for-agent --add-label needs-triage' "$GH_STUB_LOG" && ok || bad "1839: the closed issue goes to needs-triage ($(cat "$GH_STUB_LOG"))"
grep -Fxq 'issue edit 13 -R acme/other --remove-label ready-for-agent --add-label needs-triage' "$GH_STUB_LOG" && ok || bad "1839: a Fixes issue in another repo is relabeled there ($(cat "$GH_STUB_LOG"))"
grep -q '^issue edit 1700 ' "$GH_STUB_LOG" && bad "1839: a Refs parent is not relabeled ($(cat "$GH_STUB_LOG"))" || ok
: >"$GH_STUB_LOG"
CLOSE_FAIL=1 PATH="$close_gh:$run_path" bash "$script" --close-after-fails --repo acme/app --pr 1760 --comment-file "$tmp/lesson.md" >/dev/null 2>&1 && bad "1839: a failed close exits non-zero" || ok
grep -q '^issue edit' "$GH_STUB_LOG" && bad "1839: a failed close relabels nothing" || ok
printf '%s\n' "$dup_spec_saved" >"$spec_file"

echo "worker-startup-route-2: $pass passed, $fail failed"
[ "$fail" = 0 ]
