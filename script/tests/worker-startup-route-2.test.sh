#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 2: failed starts, live verifiers, claim labels, and closing a failed PR.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
setup_fail_start
setup_hand_start_fixtures
make_repo "$tmp/wt-proof-main" "$tmp/wt-proof.git"
rm -rf "$wt_proof"
git -C "$tmp/wt-proof-main" worktree add -q -b feat/wt-proof "$wt_proof" main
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

# 1271 / #3334: a verifier start on an issue already in progress makes no label call.
cat >"$bin/gh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/gh.log"
EOS
chmod +x "$bin/gh"
cat >"$bin/gh-rest" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  get-issue) printf '{"number":99,"state":"OPEN","labels":[{"name":"status:進行中"},{"name":"P2"}],"title":"feat: x"}\n' ;;
  *) printf '[]\n' ;;
esac
EOS
chmod +x "$bin/gh-rest"
: >"$tmp/gh.log"
GH_REST_CLI="$bin/gh-rest" live_verifier_run "#99|qa-sdet|verify PR 77" --name verify-77
grep -q 'issue edit' "$tmp/gh.log" && bad "verifier start on in-progress issue must not edit issue labels ($(cat "$tmp/gh.log"))" || ok
rm -f "$bin/gh" "$bin/gh-rest"

run_path="$ghbin:$run_path_saved"
export GH_REST_CLI="$ghbin/gh-rest"
# #1778 / #3334: a hand start with `Refs: #n` (no repo) claims the issue in the repo of the start, not the repo of the shell.
claim_repo="$tmp/claim-repo"
make_repo "$claim_repo" "$tmp/claim-repo.git"
git -C "$claim_repo" remote set-url origin git@github.com:acme/widgets.git
git -C "$claim_repo" config url."$tmp/claim-repo.git".insteadOf git@github.com:acme/widgets.git
printf 'Refs: #7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
ready_view='{"number":7950,"state":"OPEN","labels":[{"name":"ready-for-agent"},{"name":"P2"}],"title":"feat: x"}'
: >"$GH_STUB_LOG"
GH_STUB_VIEW=$ready_view GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --repo "path:$claim_repo"
[ "$route_ec" = 0 ] && ok || bad "a Refs: #n start should go on (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fxq -- 'issue edit 7950 --repo acme/widgets --add-label status:進行中 --remove-label ready-for-agent' "$GH_STUB_LOG" && ok || bad "Refs: #n should claim in the --repo of the start ($(cat "$GH_STUB_LOG"))"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
# A started issue gets the in flight state label through issue_state.py, and the gate runs before the start.
: >"$GH_STUB_LOG"
GH_STUB_VIEW=$ready_view GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
grep -Fxq -- 'issue edit 7950 --repo acme/app --add-label status:進行中 --remove-label ready-for-agent' "$GH_STUB_LOG" && ok || bad "a started issue should get status:進行中 ($(cat "$GH_STUB_LOG"))"
: >"$GH_STUB_LOG"
unlabeled_issue='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[]}]'
GH_STUB_VIEW=$ready_view GH_STUB_ISSUES=$unlabeled_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --skip-dotfiles-first "test"
grep -Fxq -- 'issue edit 5 --repo acme/dots --add-label needs-triage,P2' "$GH_STUB_LOG" && ok || bad "the label gate should run at a hand start ($(cat "$GH_STUB_LOG"))"
grep -q 'status:接下來' "$GH_STUB_LOG" && bad "the label gate must not add retired status:接下來 ($(cat "$GH_STUB_LOG"))" || ok

# A successful start logs one duration_s line for team-audit.sh --report (#1330).
rm -f "$route_state/durations.log"
GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --skip-dotfiles-first "test"
grep -qE '^[0-9TZ:-]+ worker-startup run=run_route duration_s=[0-9]+$' "$route_state/durations.log" 2>/dev/null && ok || bad "a successful start should log duration_s ($(cat "$route_state/durations.log" 2>&1))"
grep -qE '^worker-startup run=run_route duration_s=[0-9]+$' "$tmp/route.err" && ok || bad "a successful start should print duration_s on stderr"

# 1839: a start whose dispatch exists although a later step failed prints the dispatch and exits 0 (#10098).
sed 's#^  \*" orchestration task-list "\*|\*" orchestration worker-list "\*)#  *" orchestration worker-list "*) printf "%s\\n" "{\\"ok\\":true,\\"result\\":{\\"workers\\":[{\\"dispatchId\\":\\"ctx_late\\",\\"state\\":\\"ready\\",\\"liveness\\":\\"live\\",\\"terminalState\\":\\"active\\",\\"workspace\\":\\"repo::$WT_PROOF\\"}]}}"; exit 0 ;;\n  *" orchestration task-list "*)#' \
  "$orca_fail_stub" >"$tmp/orca-late"
chmod +x "$tmp/orca-late"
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

# 1839 / #3334: --close-after-fails closes the PR with the lesson and leaves each linked issue with only needs-triage.
close_gh="$tmp/close-gh"
mkdir -p "$close_gh"
cat >"$close_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "pr close") [ -z "${CLOSE_FAIL:-}" ] || exit 1 ;;
esac
exit 0
EOS
chmod +x "$close_gh/gh"
cat >"$close_gh/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1" in
  get-pull) printf '%s\n' '{"body":"Closes #1748\nFixes acme/other#13\nResolves #1749\nRefs #1700\nBuilder: x"}' ;;
  get-issue)
    case " $* " in
      *"--number 1748"*) printf '%s\n' '{"number":1748,"state":"OPEN","labels":[{"name":"status:進行中"},{"name":"P2"}]}' ;;
      *"--number 1749"*) printf '%s\n' '{"number":1749,"state":"OPEN","labels":[{"name":"status:進行中"},{"name":"needs-triage"},{"name":"P2"}]}' ;;
      *"--number 13"*) printf '%s\n' '{"number":13,"state":"OPEN","labels":[{"name":"status:進行中"},{"name":"ready-for-agent"},{"name":"status:接下來"},{"name":"P1"}]}' ;;
      *) printf '%s\n' '{"number":0,"state":"OPEN","labels":[]}' ;;
    esac ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$close_gh/gh-rest"
printf 'Two failed Reviews; redesign.\n' >"$tmp/lesson.md"
: >"$GH_STUB_LOG"
close_out=$(PATH="$close_gh:$run_path" GH_REST_CLI="$close_gh/gh-rest" bash "$script" --close-after-fails --repo acme/app --pr 1760 --comment-file "$tmp/lesson.md" 2>&1); close_ec=$?
[ "$close_ec" = 0 ] && ok || bad "1839: close helper exits 0 ($close_ec) $close_out"
grep -Fxq 'pr close 1760 -R acme/app --comment Two failed Reviews; redesign.' "$GH_STUB_LOG" && ok || bad "1839: close helper closes the PR with the lesson ($(cat "$GH_STUB_LOG"))"
grep -Fxq 'issue edit 1748 --repo acme/app --add-label needs-triage --remove-label status:進行中' "$GH_STUB_LOG" && ok || bad "3334: closed issue gets only needs-triage and drops status:進行中 ($(cat "$GH_STUB_LOG"))"
grep -Fxq 'issue edit 1749 --repo acme/app --remove-label status:進行中' "$GH_STUB_LOG" && ok || bad "3334: dual status:進行中 + needs-triage issue drops status:進行中 leaving only needs-triage ($(cat "$GH_STUB_LOG"))"
grep -Fxq 'issue edit 13 --repo acme/other --add-label needs-triage --remove-label ready-for-agent,status:進行中,status:接下來' "$GH_STUB_LOG" && ok || bad "3334: Fixes issue in another repo drops all other states and retired labels ($(cat "$GH_STUB_LOG"))"
grep -q '^issue edit 1700 ' "$GH_STUB_LOG" && bad "1839: a Refs parent is not relabeled ($(cat "$GH_STUB_LOG"))" || ok
: >"$GH_STUB_LOG"
CLOSE_FAIL=1 PATH="$close_gh:$run_path" GH_REST_CLI="$close_gh/gh-rest" bash "$script" --close-after-fails --repo acme/app --pr 1760 --comment-file "$tmp/lesson.md" >/dev/null 2>&1 && bad "1839: a failed close exits non-zero" || ok
grep -q '^issue edit' "$GH_STUB_LOG" && bad "1839: a failed close relabels nothing" || ok

echo "worker-startup-route-2: $pass passed, $fail failed"
[ "$fail" = 0 ]
