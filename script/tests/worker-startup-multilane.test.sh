#!/usr/bin/env bash
# Tests for worker-startup.sh (#3185):
# - multi-lane non-starvation dotfiles-first guard (live dotfiles worker / FLEET_WATCH multi-lane vs 0 active refusal)
# - single-writer role-agnostic startup lock across build/ops roles (fullstack-dev vs release-manager)
# - cross-role live duplicate, live terminal title scan, and status:進行中 + live dispatch collision gate (exit 2)
# - live Allowed files and open-PR file-overlap refusal across builder and ops roles (exit 2, --allow-overlap override)
# - worker-preamble.py fail-closed propagation, --repo repo-relative skill paths, and line-1 worker.md on PR/SKILL briefs
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
setup_hand_start_fixtures
set -e

run_path="$ghbin:$run_path_saved"
export FLEET_WATCH_LOG_PATH="$tmp/fleet-watch.log"
export WORKER_STARTUP_LOCK_DIR="$tmp/multilane-locks"
mkdir -p "$WORKER_STARTUP_LOCK_DIR"

# Multi-lane test orca stub controlled via env vars:
# ML_WORKERS, ML_FLEET_WORKERS, ML_FLEET_PAGE2, ML_FLEET_PAGE2_CURSOR, ML_FLEET_PAGE2_FAIL,
# ML_FLEET_STATE_ONLY, ML_FLEET_RELEASED_PAGES, ML_FLEET_FAIL_STATE, ML_FLEET_INVALID_STATE,
# ML_FLEET_REPEAT_CURSOR_STATE, ML_FLEET_INFINITE_STATE,
# ML_FLEET_INFINITE_CURSOR, ML_CURSOR_COUNT_FILE,
# ML_FLEET_UNFILTERED_P1, ML_FLEET_UNFILTERED_FAIL, ML_FLEET_UNFILTERED_NULL_ALL_PAGES,
# ML_UNFILTERED_COUNT_FILE, ML_TASKS, ML_TERMINALS, ML_START_SLEEP, ML_REPO_LIST
cat >"$tmp/orca-ml" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
printf '%s\n' "\$0 \$*" >>"\$log"
case " \$* " in
  *" orchestration worker-list "*)
    if [[ " \$* " != *" --run "* ]]; then
      limit=""
      cursor=""
      tstate=""
      has_cursor=0
      prev=""
      for arg in "\$@"; do
        case "\$prev" in
          --limit) limit="\$arg" ;;
          --cursor) cursor="\$arg"; has_cursor=1 ;;
          --terminal-state) tstate="\$arg" ;;
        esac
        prev="\$arg"
      done
      if [ -n "\$limit" ] && [ "\$limit" -gt 100 ] 2>/dev/null; then
        printf '%s\n' '{"ok":false,"error":{"code":"invalid_argument","message":"Too big: expected number to be <=100"}}'
        exit 1
      fi
      if [ -z "\$tstate" ]; then
        if [ -n "\${ML_UNFILTERED_COUNT_FILE:-}" ]; then
          un=0
          [ -f "\$ML_UNFILTERED_COUNT_FILE" ] && un=\$(cat "\$ML_UNFILTERED_COUNT_FILE")
          un=\$((un + 1))
          printf '%s\n' "\$un" >"\$ML_UNFILTERED_COUNT_FILE"
        fi
        case "\${ML_FLEET_UNFILTERED_FAIL:-}" in
          1)
            printf '%s\n' '{"ok":false,"error":{"code":"internal_error","message":"unfiltered boom"}}'
            exit 1 ;;
          json)
            printf '%s\n' '{not valid json'
            exit 0 ;;
          okfalse)
            printf '%s\n' '{"ok":false,"error":{"code":"internal_error","message":"unfiltered ok false"}}'
            exit 0 ;;
        esac
        if [ "\$has_cursor" = 0 ] && [ -n "\${ML_FLEET_UNFILTERED_P1:-}" ]; then
          printf '%s\n' "\$ML_FLEET_UNFILTERED_P1"
          exit 0
        fi
        if [ "\${ML_FLEET_UNFILTERED_NULL_ALL_PAGES:-}" = 1 ]; then
          page=1
          [ "\$has_cursor" = 1 ] && page=\${cursor#unull_}
          if [ "\$page" -lt "\${ML_FLEET_RELEASED_PAGES:-52}" ]; then
            printf '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_unull_%s","taskId":"task_u","workerState":"stopped","dispatchStatus":"failed","terminalState":null}],"nextCursor":"unull_%s"}}\n' "\$page" "\$((page + 1))"
          else
            printf '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_unull_%s","taskId":"task_u","workerState":"stopped","dispatchStatus":"failed","terminalState":null}]}}\n' "\$page"
          fi
          exit 0
        fi
      fi
      if [ -n "\${ML_FLEET_RELEASED_PAGES:-}" ] && { [ -z "\$tstate" ] || [ "\$tstate" = released ]; }; then
        page=1
        if [ "\$has_cursor" = 1 ]; then
          page=\${cursor#rel_}
        fi
        if [ "\$page" -lt "\$ML_FLEET_RELEASED_PAGES" ]; then
          printf '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_rel_%s","taskId":"task_rel","state":"completed","liveness":"settled","terminalState":"released"}],"nextCursor":"rel_%s"}}\n' "\$page" "\$((page + 1))"
        else
          printf '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_rel_%s","taskId":"task_rel","state":"completed","liveness":"settled","terminalState":"released"}]}}\n' "\$page"
        fi
        exit 0
      fi
      if [ -n "\${ML_FLEET_FAIL_STATE:-}" ] && [ "\$tstate" = "\$ML_FLEET_FAIL_STATE" ]; then
        printf '%s\n' '{"ok":false,"error":{"code":"internal_error","message":"state boom"}}'
        exit 1
      fi
      if [ -n "\${ML_FLEET_INVALID_STATE:-}" ] && [ "\$tstate" = "\$ML_FLEET_INVALID_STATE" ]; then
        printf '%s\n' '{not valid json'
        exit 0
      fi
      if [ -n "\${ML_FLEET_REPEAT_CURSOR_STATE:-}" ] && [ "\$tstate" = "\$ML_FLEET_REPEAT_CURSOR_STATE" ]; then
        printf '%s\n' '{"ok":true,"result":{"workers":[],"nextCursor":"cur_repeat"}}'
        exit 0
      fi
      if [ "\${ML_FLEET_INFINITE_CURSOR:-}" = 1 ] && { [ -z "\${ML_FLEET_INFINITE_STATE:-}" ] || [ "\$tstate" = "\$ML_FLEET_INFINITE_STATE" ]; }; then
        cnt_file="\${ML_CURSOR_COUNT_FILE:-$tmp/ml-cursor-count}"
        n=0
        [ -f "\$cnt_file" ] && n=\$(cat "\$cnt_file")
        n=\$((n + 1))
        printf '%s\n' "\$n" >"\$cnt_file"
        printf '{"ok":true,"result":{"workers":[],"nextCursor":"cur_%s"}}\n' "\$n"
        exit 0
      fi
      if [ -n "\${ML_FLEET_STATE_ONLY:-}" ] && [ "\$tstate" != "\$ML_FLEET_STATE_ONLY" ]; then
        printf '%s\n' '{"ok":true,"result":{"workers":[]}}'
        exit 0
      fi
      if [ "\$has_cursor" = 1 ]; then
        if [ "\${ML_FLEET_PAGE2_FAIL:-}" = 1 ]; then
          printf '%s\n' '{"ok":false,"error":{"code":"internal_error","message":"page 2 boom"}}'
          exit 1
        fi
        if [ -n "\${ML_FLEET_PAGE2_CURSOR:-}" ] && [ "\$cursor" = "\$ML_FLEET_PAGE2_CURSOR" ]; then
          if [ -n "\${ML_FLEET_PAGE2:-}" ]; then
            printf '%s\n' "\$ML_FLEET_PAGE2"
          else
            printf '%s\n' '{"ok":true,"result":{"workers":[]}}'
          fi
          exit 0
        fi
        printf '%s\n' '{"ok":false,"error":{"code":"invalid_argument","message":"unknown cursor"}}'
        exit 1
      fi
      if [ -n "\${ML_FLEET_WORKERS:-}" ]; then
        printf '%s\n' "\$ML_FLEET_WORKERS"
        exit 0
      fi
    fi
    if [ -n "\${ML_WORKERS:-}" ]; then
      printf '%s\n' "\$ML_WORKERS"
    else
      printf '%s\n' '{"ok":true,"result":{"workers":[]}}'
    fi
    exit 0 ;;
  *" orchestration task-list "*)
    if [ -n "\${ML_TASKS:-}" ]; then
      printf '%s\n' "\$ML_TASKS"
    else
      printf '%s\n' '{"ok":true,"result":{"tasks":[]}}'
    fi
    exit 0 ;;
  *" terminal list "*)
    if [ -n "\${ML_TERMINALS:-}" ]; then
      printf '%s\n' "\$ML_TERMINALS"
    else
      printf '%s\n' '{"ok":true,"result":{"terminals":[]}}'
    fi
    exit 0 ;;
  *" worktree list "*)
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    exit 0 ;;
  *" repo list "*)
    if [ -n "\${ML_REPO_LIST:-}" ]; then
      printf '%s\n' "\$ML_REPO_LIST"
      exit 0
    fi ;;
  *" orchestration worker-start "*)
    [ -z "\${ML_START_SLEEP:-}" ] || sleep "\$ML_START_SLEEP"
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_ml_new","taskId":"task_ml_new","runId":"run_ml","state":"ready","agent":"claude","model":"claude-sonnet-5-5-medium","mode":"terminal","terminal":"term_ml_new","workspace":"repo::'"$wt_proof"'"}}'
    exit 0 ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-ml"

# Richer gh stub supporting issue labels, status:進行中 list, open PR list, and ready dotfiles list.
ml_gh="$tmp/ml-gh"
mkdir -p "$ml_gh"
cat >"$ml_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "issue list")
    case "$*" in
      *"--label status:進行中"*|*"--label"*"status:進行中"*)
        printf '%s\n' "${ML_INFLIGHT_ISSUES:-[]}" ;;
      *"--label ready-for-agent"*)
        printf '%s\n' "${GH_STUB_ISSUES:-[]}" ;;
      *)
        printf '[]\n' ;;
    esac ;;
  "issue view")
    case "$*" in
      *"--json labels --jq"*)
        if [ -n "${ML_ISSUE_LABELS:-}" ]; then
          printf '%s\n' "$ML_ISSUE_LABELS"
        fi ;;
      *"--json body -q .body"*|*"--json body --jq .body"*)
        printf '%s\n' "${ML_ISSUE_BODY:-}" ;;
      *"--json state"*)
        printf '%s\n' "${GH_STUB_BLOCKER_STATE:-CLOSED}" ;;
      *)
        printf '%s\n' "${GH_STUB_VIEW:-{\"labels\":[],\"title\":\"feat: x\"}}" ;;
    esac ;;
  "pr list")
    case "$*" in
      *"--state open"*)
        printf '%s\n' "${ML_OPEN_PRS:-[]}" ;;
      *"--state closed"*|*"--state merged"*)
        printf '[]\n' | jq -r "${@: -1}" ;;
      *)
        printf '[]\n' ;;
    esac ;;
  "pr view")
    printf '%s\n' "${ML_PR_VIEW:-{\"state\":\"OPEN\",\"mergedAt\":null,\"headRefName\":\"mingster/fix-3185\",\"isCrossRepository\":false}}" ;;
  "api repos/"*)
    case "$*" in
      *"--jq .state"*) printf '%s\n' "${GH_STUB_BLOCKER_STATE:-CLOSED}" ;;
      *) printf '[]\n' ;;
    esac ;;
esac
exit 0
EOS
chmod +x "$ml_gh/gh"

cat >"$ml_gh/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1" in
  list-issues)
    case "$*" in
      *"--label ready-for-agent"*)
        printf '%s\n' "${GH_STUB_ISSUES:-[]}" ;;
      *)
        printf '[]\n' ;;
    esac ;;
  get-issue)
    if [ -n "${ML_ISSUE_LABELS:-}" ]; then
      printf '%s\n' "$ML_ISSUE_LABELS" | jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {labels: ., title: "feat: x"}'
    else
      printf '%s\n' "${GH_STUB_VIEW:-{\"labels\":[],\"title\":\"feat: x\"}}"
    fi ;;
  list-pulls)
    case "$*" in
      *"--state open"*)
        printf '%s\n' "${ML_OPEN_PRS:-[]}" ;;
      *)
        printf '[]\n' ;;
    esac ;;
  get-pull)
    printf '%s\n' "${ML_PR_VIEW:-{\"state\":\"open\",\"merged\":false,\"merged_at\":null,\"head\":{\"ref\":\"mingster/fix-3185\",\"repo\":{\"full_name\":\"acme/app\"}},\"base\":{\"repo\":{\"full_name\":\"acme/app\"}}}}" ;;
  list-comments|list-check-runs|search-issues)
    printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$ml_gh/gh-rest"

ml_path="$ml_gh:$run_path_saved"
export GH_REST_CLI="$ml_gh/gh-rest"
ml_run() { # <title> <spec> [extra args...]
  local t=$1 s=$2
  shift 2
  : >"$tmp/orca-ml.log"
  : >"$GH_STUB_LOG"
  set +e
  env -u BASH_ENV \
    PATH="$ml_path" GH_REST_CLI="$ml_gh/gh-rest" ORCA_CLI_COMMAND="$tmp/orca-ml" ORCA_STUB_LOG="$tmp/orca-ml.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
    PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
    WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
    WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" \
    bash --noprofile --norc "$script" --run run_ml --spec "$s" --title "$t" \
    --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name nml --repo "${ML_REPO_ARG:-path:$clean}" "$@" \
    >"$tmp/ml.out" 2>"$tmp/ml.err"
  ml_ec=$?
  set -e
}

make_brief() { # <out_file> <ref> <allowed_line> [extra]
  cat >"$1" <<EOF
Refs $2

Grill approved: owner "go" 2026-12-29

## Acceptance
- [ ] Complete task.
- [ ] Failure path: refuse invalid input with non-zero exit.

## Allowed files
- $3

## Out of scope
- Unrelated files.

## Verify
Run bash script/checks-local.sh.
${4:-}
EOF
}

app_spec="$tmp/app-spec.md"
make_brief "$app_spec" "acme/app#7950" "src/feature.ts"

# ============================================================================
# 1. Multi-lane non-starvation dotfiles-first guard
# ============================================================================

# 1a. Failure path: ready dotfiles issue waits, ZERO active dotfiles workers, no FLEET_WATCH multi-lane, no --skip-dotfiles-first -> REFUSED.
DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" -ne 0 ] && ok || bad "1a: 0 active dotfiles workers + ready dotfiles issue must be refused (ec=$ml_ec)"
grep -Fq 'dotfiles issue #5 is ready and not started' "$tmp/ml.err" && ok || bad "1a: refusal names waiting dotfiles issue ($(cat "$tmp/ml.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-ml.log" && bad "1a: refused start must not reach worker-start" || ok

# 1b. Failure path under plain FLEET_WATCH=1 with ZERO active dotfiles workers and no multi-lane dotfiles lane active -> still REFUSED.
FLEET_WATCH=1 DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" -ne 0 ] && ok || bad "1b: FLEET_WATCH=1 with 0 active/scheduled dotfiles must still refuse (ec=$ml_ec)"

# 1c. Allowed parallel lane (a): at least one live dotfiles worker in the run -> non-dotfiles builder starts WITHOUT --skip-dotfiles-first.
dot_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_dot1","taskId":"task_dot1","state":"ready","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/dots/issue-4"}]}}'
dot_tasks='{"ok":true,"result":{"tasks":[{"id":"task_dot1","title":"#4|fullstack-dev","spec":"Refs acme/dots#4\n## Allowed files\n- script/other.sh\n"}]}}'
ML_WORKERS="$dot_workers" ML_TASKS="$dot_tasks" DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" = 0 ] && ok || bad "1c: active dotfiles worker in run allows parallel non-dotfiles lane without override (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -q 'orchestration worker-start' "$tmp/orca-ml.log" && ok || bad "1c: parallel non-dotfiles lane reached worker-start"

# 1d. Allowed parallel lane (a-fleet): live dotfiles worker in ANOTHER run (fleet-wide worker-list) -> non-dotfiles builder starts without override.
dot_fleet_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_dot_fleet","taskId":"task_other_run","state":"running","liveness":"live","terminalState":"active","repo":"acme/dots","workspace":"acme/dots::/tmp/workspaces/dots/issue-6"}]}}'
ML_FLEET_WORKERS="$dot_fleet_workers" DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" = 0 ] && ok || bad "1d: fleet-wide live dotfiles worker allows parallel non-dotfiles lane (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 1e. Exited/settled dotfiles worker does NOT count as active -> still REFUSED.
dead_dot_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_dot_dead","taskId":"task_dot1","state":"completed","liveness":"exited","terminalState":"released"}]}}'
ML_WORKERS="$dead_dot_workers" ML_TASKS="$dot_tasks" DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" -ne 0 ] && ok || bad "1e: exited dotfiles worker must not unlock parallel non-dotfiles lane (ec=$ml_ec)"

# 1f. Allowed parallel lane (b): FLEET_WATCH=1 multi-lane fill pass where dotfiles lane is scheduled/active -> starts without override.
FLEET_WATCH=1 FLEET_WATCH_MULTILANE=1 DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" = 0 ] && ok || bad "1f: FLEET_WATCH=1 multi-lane fill pass allows parallel non-dotfiles lane (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 1g. Allowed parallel lane (b-state): FLEET_WATCH=1 with fresh dotfiles_lane_scheduled_at in state file -> starts without override.
ml_state="$tmp/fw-ml-state.json"
printf '{"dotfiles_lane_scheduled_at":%s}\n' "$(date +%s)" >"$ml_state"
FLEET_WATCH=1 FLEET_WATCH_STATE="$ml_state" DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" = 0 ] && ok || bad "1g: FLEET_WATCH=1 with fresh dotfiles_lane_scheduled_at allows non-dotfiles lane (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 1h. Explicit --skip-dotfiles-first REASON still works when 0 dotfiles workers are running.
DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec" --skip-dotfiles-first "explicit owner override"
[ "$ml_ec" = 0 ] && grep -Fq 'explicit owner override' "$tmp/ml.err" \
  && ok || bad "1h: --skip-dotfiles-first REASON still overrides when 0 dotfiles active (ec=$ml_ec) $(cat "$tmp/ml.err")"

# ============================================================================
# 2. Single-writer per issue across all implementation roles + role-agnostic lock
# ============================================================================

ops_spec="$tmp/ops-spec.md"
make_brief "$ops_spec" "acme/app#3180" "script/fleet-watch.py"

# 2a. Cross-role duplicate: live #3180|release-manager refuses #3180|fullstack-dev (exit 2, no worktree create).
rm_live_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_rm3180","taskId":"task_rm3180","state":"ready","liveness":"live","terminalState":"active"}]}}'
rm_live_tasks='{"ok":true,"result":{"tasks":[{"id":"task_rm3180","title":"#3180|release-manager","spec":"Refs acme/app#3180\n## Allowed files\n- script/fleet-watch.py\n"}]}}'
ML_WORKERS="$rm_live_workers" ML_TASKS="$rm_live_tasks" DOTFILES_REPO=off \
  ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "2a: fullstack-dev on issue held by live release-manager must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'already has live release-manager worker ctx_rm3180' "$tmp/ml.err" && ok || bad "2a: refusal names live release-manager worker ($(cat "$tmp/ml.err"))"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "2a: refused duplicate must not create worktree" || ok

# 2b. Symmetric cross-role duplicate: live #3180|fullstack-dev refuses #3180|release-manager (exit 2).
fs_live_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_fs3180","taskId":"task_fs3180","state":"ready","liveness":"live","terminalState":"active"}]}}'
fs_live_tasks='{"ok":true,"result":{"tasks":[{"id":"task_fs3180","title":"#3180|fullstack-dev","spec":"Refs acme/app#3180\n## Allowed files\n- script/fleet-watch.py\n"}]}}'
ML_WORKERS="$fs_live_workers" ML_TASKS="$fs_live_tasks" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "2b: release-manager on issue held by live fullstack-dev must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'already has live fullstack-dev worker ctx_fs3180' "$tmp/ml.err" && ok || bad "2b: refusal names live fullstack-dev worker ($(cat "$tmp/ml.err"))"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "2b: refused duplicate must not create worktree" || ok

# 2c. Role-agnostic startup lock: concurrent #3180|release-manager and #3180|fullstack-dev race -> exactly one wins, other exits 2.
rm -rf "${WORKER_STARTUP_LOCK_DIR:?}"/*
: >"$tmp/orca-race-a.log"
: >"$tmp/orca-race-b.log"
env -u BASH_ENV \
  PATH="$ml_path" ORCA_CLI_COMMAND="$tmp/orca-ml" ORCA_STUB_LOG="$tmp/orca-race-a.log" \
  ML_START_SLEEP=3 FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
  WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
  WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" DOTFILES_REPO=off \
  bash --noprofile --norc "$script" --run run_ml --spec "$ops_spec" --title "#3180|release-manager" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_rm --repo "path:$clean" \
  >"$tmp/race-a.out" 2>"$tmp/race-a.err" &
pid_rm=$!
for _ in $(seq 1 100); do
  [ "$(find "$WORKER_STARTUP_LOCK_DIR" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ] && break
  sleep 0.1
done
DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
ec_fs_race=$ml_ec
err_fs_race=$(cat "$tmp/ml.err")
wait "$pid_rm"
ec_rm_race=$?
[ "$ec_rm_race" = 0 ] && ok || bad "2c: first writer role (#3180|release-manager) succeeds (ec=$ec_rm_race) $(cat "$tmp/race-a.err")"
[ "$ec_fs_race" = 2 ] && ok || bad "2c: racing second writer role (#3180|fullstack-dev) exits 2 (ec=$ec_fs_race) $err_fs_race"
grep -Fq 'startup lock already held' <<<"$err_fs_race" && ok || bad "2c: racing writer refused by role-agnostic startup lock ($err_fs_race)"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "2c: refused racing writer must not create worktree" || ok

# ============================================================================
# 3. Atomic pre-dispatch live terminal scan & status:進行中 + live dispatch check
# ============================================================================

# 3a. Live terminal title matching #3180|release-manager in the same repo refuses #3180|fullstack-dev before worktree creation (exit 2).
term_hit='{"ok":true,"result":{"terminals":[{"handle":"term_live3180","title":"#3180|release-manager","status":"running","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
ML_TERMINALS="$term_hit" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "3a: live terminal #3180|release-manager must refuse #3180|fullstack-dev with exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'term_live3180' "$tmp/ml.err" && ok || bad "3a: refusal names live terminal handle ($(cat "$tmp/ml.err"))"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "3a: live terminal refusal must happen before worktree create" || ok

# 3b. Exited terminal #3180|release-manager does NOT refuse a fresh start.
term_dead='{"ok":true,"result":{"terminals":[{"handle":"term_dead3180","title":"#3180|release-manager","status":"exited","worktreePath":"/tmp/wt-3180"}]}}'
ML_TERMINALS="$term_dead" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "3b: exited terminal must not block start (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 3c. Issue carrying status:進行中 with a live cross-run dispatch (workspace issue-3180) refuses with exit 2 before worktree creation.
claimed_fleet_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_cross_3180","taskId":"task_other","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/app/issue-3180"}]}}'
ML_ISSUE_LABELS=$'status:進行中\nP1' ML_FLEET_WORKERS="$claimed_fleet_workers" DOTFILES_REPO=off \
  ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "3c: status:進行中 with live cross-run dispatch must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'status:進行中' "$tmp/ml.err" && grep -Fq 'ctx_cross_3180' "$tmp/ml.err" \
  && ok || bad "3c: refusal names status:進行中 and live dispatch ($(cat "$tmp/ml.err"))"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "3c: claimed live dispatch refusal must happen before worktree create" || ok

# 3d. Stale status:進行中 with ZERO live dispatches does NOT block a restart.
ML_ISSUE_LABELS=$'status:進行中\nP1' DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "3d: stale status:進行中 with 0 live dispatches allows restart (ec=$ml_ec) $(cat "$tmp/ml.err")"

# ============================================================================
# 4. Live Allowed files & open-PR file-overlap check across builder and ops roles
# ============================================================================

overlap_spec="$tmp/overlap-spec.md"
make_brief "$overlap_spec" "acme/app#3185" "script/worker-startup.sh"

# 4a. Live worker on #3181 (release-manager) holding script/worker-startup.sh refuses #3185|fullstack-dev with exit 2 naming #3181 and the file.
live_3181_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_live3181","taskId":"task_3181","state":"ready","liveness":"live","terminalState":"active"}]}}'
live_3181_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|release-manager","spec":"Refs acme/app#3181\n## Allowed files\n- script/worker-startup.sh\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_3181_tasks" DOTFILES_REPO=off \
  ml_run "#3185|fullstack-dev" "$overlap_spec"
[ "$ml_ec" = 2 ] && ok || bad "4a: overlapping Allowed files with live worker must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq '#3181' "$tmp/ml.err" && grep -Fq 'script/worker-startup.sh' "$tmp/ml.err" \
  && ok || bad "4a: refusal names colliding #3181 and script/worker-startup.sh ($(cat "$tmp/ml.err"))"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "4a: overlapping start must not create worktree" || ok

# 4b. Ops role (#3185|release-manager) is ALSO refused on overlapping Allowed files with live #3181|fullstack-dev (exit 2).
live_3181_fs_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- script/worker-startup.sh\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_3181_fs_tasks" DOTFILES_REPO=off \
  ml_run "#3185|release-manager" "$overlap_spec"
[ "$ml_ec" = 2 ] && ok || bad "4b: release-manager with overlapping Allowed files must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq '#3181' "$tmp/ml.err" && grep -Fq 'script/worker-startup.sh' "$tmp/ml.err" \
  && ok || bad "4b: release-manager refusal names #3181 and file ($(cat "$tmp/ml.err"))"

# 4c. Open PR file-overlap refuses both fullstack-dev and release-manager with exit 2 naming colliding PR #3199 and path.
open_prs_json='[{"number":3199,"body":"Closes #3181","files":[{"path":"script/worker-startup.sh"}]}]'
ML_OPEN_PRS="$open_prs_json" DOTFILES_REPO=off ml_run "#3185|release-manager" "$overlap_spec"
[ "$ml_ec" = 2 ] && ok || bad "4c: open PR touching Allowed file must refuse release-manager with exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq '#3199' "$tmp/ml.err" && grep -Fq 'script/worker-startup.sh' "$tmp/ml.err" \
  && ok || bad "4c: open PR refusal names #3199 and script/worker-startup.sh ($(cat "$tmp/ml.err"))"
grep -q 'worktree create' "$tmp/orca-ml.log" && bad "4c: open PR overlap must not create worktree" || ok

# 4d. --allow-overlap REASON overrides both live-worker Allowed-files overlap and open-PR overlap.
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_3181_fs_tasks" ML_OPEN_PRS="$open_prs_json" DOTFILES_REPO=off \
  ml_run "#3185|release-manager" "$overlap_spec" --allow-overlap "stacked on #3181"
[ "$ml_ec" = 0 ] && grep -Fq 'stacked on #3181' "$tmp/ml.err" \
  && ok || bad "4d: --allow-overlap REASON overrides file overlap (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 4e. Different repo with the same Allowed file path does NOT collide.
live_other_repo_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs other/repo#3181\n## Allowed files\n- script/worker-startup.sh\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_other_repo_tasks" DOTFILES_REPO=off \
  ml_run "#3185|release-manager" "$overlap_spec"
[ "$ml_ec" = 0 ] && ok || bad "4e: same Allowed file in another repo must not collide (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 4f. Next.js route-group parens (#3237): sibling route-group files under storeAdmin/(dashboard)/[storeId]/(routes)/ do NOT collide.
ui_extra=$'\nUX reviewed: exempt (overlap test fixture)\nMobile parity: web-only (overlap test fixture)\nCheck at 390x844 phone viewport.'
rg_rsvp_spec="$tmp/rg-rsvp-spec.md"
make_brief "$rg_rsvp_spec" "acme/app#3237" "web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/rsvp/x.ts" "$ui_extra"
live_rg_fd_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/front-desk/y.ts\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_rg_fd_tasks" DOTFILES_REPO=off \
  ml_run "#3237|fullstack-dev" "$rg_rsvp_spec"
[ "$ml_ec" = 0 ] && ok || bad "4f: sibling Next.js route-group files must not collide (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 4g. Next.js route-group parens (#3237): web/src/app/(root)/a.tsx goes ahead beside web/src/app/storeAdmin/(dashboard)/b.tsx.
rg_root_a_spec="$tmp/rg-root-a-spec.md"
make_brief "$rg_root_a_spec" "acme/app#3238" "web/src/app/(root)/a.tsx" "$ui_extra"
live_rg_admin_b_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- web/src/app/storeAdmin/(dashboard)/b.tsx\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_rg_admin_b_tasks" DOTFILES_REPO=off \
  ml_run "#3238|fullstack-dev" "$rg_root_a_spec"
[ "$ml_ec" = 0 ] && ok || bad "4g: (root)/a.tsx must not collide with storeAdmin/(dashboard)/b.tsx (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 4h. Negative path (#3237): exact same route-group file in both briefs is still refused with exit 2 naming the file.
live_rg_same_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/rsvp/x.ts\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_rg_same_tasks" DOTFILES_REPO=off \
  ml_run "#3237|fullstack-dev" "$rg_rsvp_spec"
[ "$ml_ec" = 2 ] && ok || bad "4h: identical route-group file must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/rsvp/x.ts' "$tmp/ml.err" \
  && ok || bad "4h: refusal names the colliding route-group file ($(cat "$tmp/ml.err"))"

# 4i. Negative path (#3237): folder entry web/src/app/(root)/ still refuses a start for a file below it.
rg_root_child_spec="$tmp/rg-root-child-spec.md"
make_brief "$rg_root_child_spec" "acme/app#3239" "web/src/app/(root)/checkout/a.tsx" "$ui_extra"
live_rg_folder_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- web/src/app/(root)/\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_rg_folder_tasks" DOTFILES_REPO=off \
  ml_run "#3239|fullstack-dev" "$rg_root_child_spec"
[ "$ml_ec" = 2 ] && ok || bad "4i: folder web/src/app/(root)/ must refuse file below it with exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'web/src/app/(root)/checkout/a.tsx' "$tmp/ml.err" \
  && ok || bad "4i: folder overlap refusal names child file ($(cat "$tmp/ml.err"))"

# 4j. Negative path (#3237): whole entry wrapped in parens (web/src/lib/a.ts) still collides with web/src/lib/a.ts.
lib_a_spec="$tmp/lib-a-spec.md"
make_brief "$lib_a_spec" "acme/app#3240" "web/src/lib/a.ts"
live_wrapped_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- (web/src/lib/a.ts)\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_wrapped_tasks" DOTFILES_REPO=off \
  ml_run "#3240|fullstack-dev" "$lib_a_spec"
[ "$ml_ec" = 2 ] && ok || bad "4j: wrapped (web/src/lib/a.ts) must collide with web/src/lib/a.ts (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'web/src/lib/a.ts' "$tmp/ml.err" \
  && ok || bad "4j: wrapped entry refusal names web/src/lib/a.ts ($(cat "$tmp/ml.err"))"

# 4k. Trailing closing paren (#3237): stripped when unmatched (prose) and preserved when partnered (route-group folder name).
live_unmatched_close_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- (see web/src/app/(root)/a.tsx)\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_unmatched_close_tasks" DOTFILES_REPO=off \
  ml_run "#3238|fullstack-dev" "$rg_root_a_spec"
[ "$ml_ec" = 2 ] && grep -Fq 'web/src/app/(root)/a.tsx' "$tmp/ml.err" \
  && ok || bad "4k-unmatched: unmatched trailing ) in prose must strip and collide (ec=$ml_ec) $(cat "$tmp/ml.err")"

rg_dir_no_slash_spec="$tmp/rg-dir-no-slash-spec.md"
make_brief "$rg_dir_no_slash_spec" "acme/app#3241" "web/src/app/(root)" "$ui_extra"
live_rg_dir_no_slash_tasks='{"ok":true,"result":{"tasks":[{"id":"task_3181","title":"#3181|fullstack-dev","spec":"Refs acme/app#3181\n## Allowed files\n- web/src/app/(root)\n"}]}}'
ML_WORKERS="$live_3181_workers" ML_TASKS="$live_rg_dir_no_slash_tasks" DOTFILES_REPO=off \
  ml_run "#3241|fullstack-dev" "$rg_dir_no_slash_spec"
[ "$ml_ec" = 2 ] && grep -Fq 'overlap: web/src/app/(root) ' "$tmp/ml.err" \
  && ok || bad "4k-matched: partnered trailing ) in web/src/app/(root) must be preserved (ec=$ml_ec) $(cat "$tmp/ml.err")"

# ============================================================================
# 5. worker-preamble.py fail-closed, --repo resolution, and line-1 worker.md
# ============================================================================

# 5a. Fail-closed: missing kickoff file (worker.md absent from repo, HOME, and dotfiles) stops startup immediately.
broken_home="$tmp/broken-home"
mkdir -p "$broken_home/.agents/skills/poteto-mode" "$broken_home/.agents/skills/orca-adapter"
printf 'poteto skill\n' >"$broken_home/.agents/skills/poteto-mode/SKILL.md"
printf 'orca adapter\n' >"$broken_home/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
make_repo "$broken_home/dotfiles" "$tmp/broken-dotfiles.git"
: >"$tmp/orca-ml.log"
set +e
env -u BASH_ENV \
  HOME="$broken_home" DOTFILES="$broken_home/dotfiles" DOTFILES_DIR="$broken_home/dotfiles" \
  PATH="$ml_path" ORCA_CLI_COMMAND="$tmp/orca-ml" ORCA_STUB_LOG="$tmp/orca-ml.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
  WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
  WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" DOTFILES_REPO=off \
  bash --noprofile --norc "$script" --run run_ml --spec "$app_spec" --title "#7950|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name nbroken --repo "path:$clean" \
  >"$tmp/broken.out" 2>"$tmp/broken.err"
ec_broken=$?
set -e
[ "$ec_broken" -ne 0 ] && ok || bad "5a: missing worker.md must stop startup non-zero (ec=$ec_broken)"
grep -Fq 'missing required pstack kickoff file' "$tmp/broken.err" && ok || bad "5a: stderr explains missing kickoff file ($(cat "$tmp/broken.err"))"
grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" && bad "5a: missing kickoff file must not reach worktree create or worker-start" || ok

# 5b. --repo resolution: when target repo has .agents/skills/..., worker-startup passes --repo and emits repo-relative paths.
rel_repo="$tmp/rel-repo"
make_repo "$rel_repo" "$tmp/rel-repo.git"
mkdir -p "$rel_repo/.agents/skills/poteto-mode" "$rel_repo/.agents/skills/orca-adapter" "$rel_repo/.claude/agents"
printf 'repo worker\n' >"$rel_repo/.agents/skills/poteto-mode/worker.md"
printf 'repo skill\n' >"$rel_repo/.agents/skills/poteto-mode/SKILL.md"
printf 'repo adapter\n' >"$rel_repo/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
printf 'repo dev\n' >"$rel_repo/.claude/agents/fullstack-dev.md"
git -C "$rel_repo" add .agents .claude
git -C "$rel_repo" commit -qm skills
git -C "$rel_repo" push -q origin main
printf '{"hosts":[],"repos":["%s"]}\n' "$rel_repo" >"$tmp/fleet-rel.json"

# Capture the exact --spec argument handed to worker-start in a file.
cat >"$tmp/orca-cap" <<EOS
#!/usr/bin/env bash
if [[ " \$* " == *" orchestration worker-start "* ]]; then
  prev=
  for a in "\$@"; do
    if [ "\$prev" = "--spec" ]; then
      printf '%s\n' "\$a" >"$tmp/captured-spec.txt"
      break
    fi
    prev=\$a
  done
fi
exec "$tmp/orca-ml" "\$@"
EOS
chmod +x "$tmp/orca-cap"

cap_run() { # <title> <spec> [extra args...]
  local t=$1 s=$2
  shift 2
  rm -f "$tmp/captured-spec.txt"
  : >"$tmp/orca-ml.log"
  set +e
  env -u BASH_ENV \
    PATH="$ml_path" GH_REST_CLI="$ml_gh/gh-rest" ORCA_CLI_COMMAND="$tmp/orca-cap" ORCA_STUB_LOG="$tmp/orca-ml.log" \
    FLEET_PULL_CONFIG="$tmp/fleet-rel.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
    PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
    WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
    WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" DOTFILES_REPO=off \
    bash --noprofile --norc "$script" --run run_ml --spec "$s" --title "$t" \
    --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name ncap --repo "${CAP_REPO:-path:$rel_repo}" "$@" \
    >"$tmp/cap.out" 2>"$tmp/cap.err"
  cap_ec=$?
  set -e
}

cap_run "#7950|fullstack-dev" "$app_spec"
[ "$cap_ec" = 0 ] && [ -f "$tmp/captured-spec.txt" ] && ok || bad "5b: repo-relative start exits 0 (ec=$cap_ec) $(cat "$tmp/cap.err")"
[ "$(sed -n '1p' "$tmp/captured-spec.txt")" = "Worker role: fullstack-dev" ] && ok || bad "5b: line 1 keeps Worker role stamp (got: $(sed -n '1p' "$tmp/captured-spec.txt"))"
[ "$(sed -n '2p' "$tmp/captured-spec.txt")" = "Read .agents/skills/poteto-mode/worker.md before anything else." ] \
  && ok || bad "5b: worker.md uses repo-relative path right after role stamp (got: $(sed -n '2p' "$tmp/captured-spec.txt"))"
grep -Fxq -- '- .agents/skills/poteto-mode/SKILL.md' "$tmp/captured-spec.txt" \
  && grep -Fxq -- '- .agents/skills/orca-adapter/ORCA-ADAPTER.md' "$tmp/captured-spec.txt" \
  && ok || bad "5b: SKILL.md and ORCA-ADAPTER.md use repo-relative paths"

# 5c. PR-branch start: worker.md stays above "You are on PR #N's branch ...".
git -C "$rel_repo" checkout -q -b mingster/fix-3185
echo change >>"$rel_repo/README"
git -C "$rel_repo" commit -qam pr-change
git -C "$rel_repo" push -q -u origin mingster/fix-3185
git -C "$rel_repo" checkout -q main
git -C "$rel_repo" branch -q -D mingster/fix-3185
git -C "$rel_repo" remote set-url origin git@github.com:acme/rel.git
git -C "$rel_repo" config url."$tmp/rel-repo.git".insteadOf git@github.com:acme/rel.git
ML_PR_VIEW='{"state":"OPEN","mergedAt":null,"headRefName":"mingster/fix-3185","isCrossRepository":false}' \
  ML_REPO_LIST="$(printf '{"ok":true,"result":{"repos":[{"id":"repo_rel","path":"%s"}]}}' "$rel_repo")" \
  cap_run "#3185|fullstack-dev" "$app_spec" --pr 3185
[ "$cap_ec" = 0 ] && [ -f "$tmp/captured-spec.txt" ] && ok || bad "5c: PR-branch start exits 0 (ec=$cap_ec) $(cat "$tmp/cap.err")"
[ "$(sed -n '1p' "$tmp/captured-spec.txt")" = "Worker role: fullstack-dev" ] && ok || bad "5c: PR-branch line 1 keeps Worker role stamp (got: $(sed -n '1p' "$tmp/captured-spec.txt"))"
[ "$(sed -n '2p' "$tmp/captured-spec.txt")" = "Read .agents/skills/poteto-mode/worker.md before anything else." ] \
  && ok || bad "5c: PR-branch keeps worker.md above PR branch line (got: $(sed -n '2p' "$tmp/captured-spec.txt"))"
grep -Fq "You are on PR #3185's branch mingster/fix-3185." "$tmp/captured-spec.txt" \
  && ok || bad "5c: PR-branch line still included below worker.md"

# 5d. Brief that already mentions poteto-mode/SKILL.md and ORCA-ADAPTER.md in prose STILL gets worker.md on line 1 (after role stamp) and full preamble.
prose_spec="$tmp/prose-spec.md"
cat >"$prose_spec" <<'EOF'
Refs acme/app#7951

Grill approved: owner "go" 2026-12-29

Update `poteto-mode/SKILL.md` and `ORCA-ADAPTER.md` documentation links.

## Acceptance
- [ ] Verify SKILL.md and ORCA-ADAPTER.md paths.

## Allowed files
- src/feature.ts

## Out of scope
- Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
cap_run "#7951|fullstack-dev" "$prose_spec"
[ "$cap_ec" = 0 ] && [ -f "$tmp/captured-spec.txt" ] && ok || bad "5d: prose brief mentioning SKILL/ADAPTER starts (ec=$cap_ec) $(cat "$tmp/cap.err")"
[ "$(sed -n '2p' "$tmp/captured-spec.txt")" = "Read .agents/skills/poteto-mode/worker.md before anything else." ] \
  && ok || bad "5d: prose brief mentioning SKILL/ADAPTER still gets worker.md first (got: $(sed -n '2p' "$tmp/captured-spec.txt"))"
grep -Fxq -- 'Read these files before any work:' "$tmp/captured-spec.txt" \
  && ok || bad "5d: prose brief still gets full kickoff header"

# 5e. Brief that already starts with a skill header (without worker.md) gets worker.md prepended right above it.
header_spec="$tmp/header-spec.md"
cat >"$header_spec" <<'EOF'
Read these files before any work:
- .agents/skills/poteto-mode/SKILL.md
- .agents/skills/orca-adapter/ORCA-ADAPTER.md

Refs acme/app#7952

Grill approved: owner "go" 2026-12-29

## Acceptance
- [ ] Complete task.
- [ ] Failure path: refuse invalid input with non-zero exit.

## Allowed files
- src/feature.ts

## Out of scope
- Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
cap_run "#7952|fullstack-dev" "$header_spec"
[ "$cap_ec" = 0 ] && [ -f "$tmp/captured-spec.txt" ] && ok || bad "5e: pre-headed brief without worker.md starts (ec=$cap_ec) $(cat "$tmp/cap.err")"
[ "$(sed -n '2p' "$tmp/captured-spec.txt")" = "Read .agents/skills/poteto-mode/worker.md before anything else." ] \
  && ok || bad "5e: pre-headed brief gets worker.md prepended above header (got: $(sed -n '2p' "$tmp/captured-spec.txt"))"
[ "$(grep -c '^Read these files before any work:$' "$tmp/captured-spec.txt")" = 1 ] \
  && ok || bad "5e: pre-headed brief does not duplicate skill header"

# 5f. Short brief that starts with worker.md but omits SKILL/ADAPTER still gets the full skill list below worker.md.
short_worker_spec="$tmp/short-worker-spec.md"
cat >"$short_worker_spec" <<'EOF'
Read .agents/skills/poteto-mode/worker.md before anything else.

Refs acme/app#7953

Grill approved: owner "go" 2026-12-29

## Acceptance
- [ ] Complete task.
- [ ] Failure path: refuse invalid input with non-zero exit.

## Allowed files
- src/feature.ts

## Out of scope
- Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
cap_run "#7953|fullstack-dev" "$short_worker_spec"
[ "$cap_ec" = 0 ] && [ -f "$tmp/captured-spec.txt" ] && ok || bad "5f: short worker.md-only brief starts (ec=$cap_ec) $(cat "$tmp/cap.err")"
[ "$(sed -n '2p' "$tmp/captured-spec.txt")" = "Read .agents/skills/poteto-mode/worker.md before anything else." ] \
  && ok || bad "5f: short worker.md-only brief keeps worker.md first (got: $(sed -n '2p' "$tmp/captured-spec.txt"))"
grep -Fxq -- '- .agents/skills/poteto-mode/SKILL.md' "$tmp/captured-spec.txt" \
  && ok || bad "5f: short worker.md-only brief still gets skill list"

# ============================================================================
# 6. Regression tests: realistic dead terminals, cross-project isolation,
#    post-placement brief failure exit code, and /tmp HOME brief-lint hygiene
# ============================================================================

# 6a. Disconnected/exited terminal (liveness=exited, connected=false, no status) does NOT block restart.
term_disc='{"ok":true,"result":{"terminals":[{"handle":"term_disc3180","title":"#3180|fullstack-dev","liveness":"exited","connected":false,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
ML_TERMINALS="$term_disc" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "6a: disconnected/exited terminal without status must not block restart (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 6b. Lingering pane whose worker already completed does NOT block a new start (agentTerminalHandle, resource.terminalHandle, and terminal).
done_worker='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_done3180","taskId":"task_done3180","state":"completed","liveness":"settled","terminalState":"released","terminal":"term_done3180"}]}}'
term_linger='{"ok":true,"result":{"terminals":[{"handle":"term_done3180","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
ML_WORKERS="$done_worker" ML_TERMINALS="$term_linger" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "6b: lingering pane of completed worker (terminal) must not block restart (ec=$ml_ec) $(cat "$tmp/ml.err")"

# Cross-run completed worker reporting agentTerminalHandle (real Orca schema) with open pane must not block restart.
done_agent_handle='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_done_ah","taskId":"task_other","state":"completed","liveness":"settled","terminalState":"retained","agentTerminalHandle":"term_ah3180"}]}}'
term_ah='{"ok":true,"result":{"terminals":[{"handle":"term_ah3180","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
ML_FLEET_STATE_ONLY=retained ML_FLEET_WORKERS="$done_agent_handle" ML_TERMINALS="$term_ah" DOTFILES_REPO=off ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "6b-ah: lingering pane of completed cross-run worker (agentTerminalHandle) must not block restart (ec=$ml_ec) $(cat "$tmp/ml.err")"
states_ok=1
for st in active reclaimable retained release_pending release_unknown; do
  grep -Eq "orchestration worker-list --include-remote --terminal-state $st --limit 100 --json" "$tmp/orca-ml.log" || states_ok=0
done
[ "$states_ok" = 1 ] && ! grep -Eq 'orchestration worker-list --include-remote --terminal-state released' "$tmp/orca-ml.log" \
  && ok || bad "6b-ah: fleet-wide worker-list queries non-released terminal states with --limit 100 and skips released"

# Completed worker reporting resource.terminalHandle (real Orca schema) with open pane must not block restart.
done_res_handle='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_done_rh","taskId":"task_other","state":"succeeded","liveness":"settled","terminalState":"reclaimable","resource":{"terminalHandle":"term_rh3180"}}]}}'
term_rh='{"ok":true,"result":{"terminals":[{"handle":"term_rh3180","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
ML_FLEET_STATE_ONLY=reclaimable ML_FLEET_WORKERS="$done_res_handle" ML_TERMINALS="$term_rh" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "6b-rh: lingering pane of completed worker (resource.terminalHandle) must not block restart (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 6c. Cross-run worker or terminal in ANOTHER project (/workspaces/other-project/issue-3180) or with unresolvable repo does NOT block acme/app#3180.
other_proj_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_other_proj","taskId":"task_other","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/other-project/issue-3180"},{"dispatchId":"ctx_unknown_repo","taskId":"task_unknown","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/tmp/unknown/b3180"}]}}'
other_proj_terms='{"ok":true,"result":{"terminals":[{"handle":"term_other_proj","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/other-project/issue-3180"},{"handle":"term_unknown_repo","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/unmapped/wt-3180"}]}}'
ML_FLEET_WORKERS="$other_proj_workers" ML_TERMINALS="$other_proj_terms" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "6c: worker/terminal in another or unknown project must not block acme/app#3180 (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 6d. Cross-run untitled verifier worktree (verify-3180) does NOT block acme/app#3180|fullstack-dev.
other_verify_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_verify3180","taskId":"task_v","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/app/verify-3180"}]}}'
ML_FLEET_WORKERS="$other_verify_workers" DOTFILES_REPO=off ml_run "#3180|fullstack-dev" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "6d: cross-run verifier worktree must not block builder (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 6e. Failed build_brief_spec AFTER placement claim exits non-zero (never 0) even when unrecord_placed_claim succeeds.
post_fail_home="$tmp/post-fail-home"
mkdir -p "$post_fail_home/.agents/skills/poteto-mode" "$post_fail_home/.agents/skills/orca-adapter"
printf 'worker\n' >"$post_fail_home/.agents/skills/poteto-mode/worker.md"
printf 'skill\n' >"$post_fail_home/.agents/skills/poteto-mode/SKILL.md"
printf 'adapter\n' >"$post_fail_home/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
make_repo "$post_fail_home/dotfiles" "$tmp/post-fail-dotfiles.git"
# Stub pick-stub that deletes worker.md right before resolve_builder_provider rebuilds the brief after placement.
cat >"$tmp/pick-delete-worker.py" <<EOS
#!/usr/bin/env python3
import json, os
try:
    os.remove("$post_fail_home/.agents/skills/poteto-mode/worker.md")
except FileNotFoundError:
    pass
print(json.dumps({"selected": {"provider": "claude", "model": "sonnet", "cli_args": ["--model", "sonnet"]}}))
EOS
: >"$tmp/orca-ml.log"
set +e
env -u BASH_ENV \
  HOME="$post_fail_home" DOTFILES="$post_fail_home/dotfiles" DOTFILES_DIR="$post_fail_home/dotfiles" \
  PATH="$ml_path" ORCA_CLI_COMMAND="$tmp/orca-ml" ORCA_STUB_LOG="$tmp/orca-ml.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-delete-worker.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
  WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" DOTFILES_REPO=off \
  bash --noprofile --norc "$script" --run run_ml --spec "$app_spec" --title "#7950|fullstack-dev" \
  --from term_coord --name npostfail --repo "path:$clean" \
  >"$tmp/postfail.out" 2>"$tmp/postfail.err"
ec_postfail=$?
set -e
[ "$ec_postfail" -ne 0 ] && ok || bad "6e: post-placement build_brief_spec failure must exit non-zero, never 0 (ec=$ec_postfail)"
grep -q 'orchestration worker-start' "$tmp/orca-ml.log" && bad "6e: failed post-placement brief rebuild must not reach worker-start" || ok

# 6f. HOME under /tmp (Linux CI layout) does NOT trigger brief-lint R16 /tmp/ scratch directive on injected kickoff paths.
tmp_root=$(mktemp -d /tmp/ws-ci-root.XXXXXX)
tmp_home="$tmp_root/pinned-home"
mkdir -p "$tmp_home/.agents/skills/poteto-mode" "$tmp_home/.agents/skills/orca-adapter"
printf 'worker\n' >"$tmp_home/.agents/skills/poteto-mode/worker.md"
printf 'skill\n' >"$tmp_home/.agents/skills/poteto-mode/SKILL.md"
printf 'adapter\n' >"$tmp_home/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
make_repo "$tmp_home/dotfiles" "$tmp_root/tmp-home-dotfiles.git"
cp "$app_spec" "$tmp_root/app-spec.md"
: >"$tmp/orca-ml.log"
set +e
env -u BASH_ENV \
  HOME="$tmp_home" DOTFILES="$tmp_home/dotfiles" DOTFILES_DIR="$tmp_home/dotfiles" \
  PATH="$ml_path" ORCA_CLI_COMMAND="$tmp/orca-ml" ORCA_STUB_LOG="$tmp/orca-ml.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
  WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
  WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" DOTFILES_REPO=off \
  bash --noprofile --norc "$script" --run run_ml --spec "$tmp_root/app-spec.md" --title "#7950|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name ntmphome --repo "path:$clean" \
  >"$tmp/tmphome.out" 2>"$tmp/tmphome.err"
ec_tmphome=$?
set -e
rm -rf "$tmp_root"
[ "$ec_tmphome" = 0 ] && ok || bad "6f: HOME under /tmp must not trigger brief-lint R16 on injected preamble (ec=$ec_tmphome) $(cat "$tmp/tmphome.err")"

# 6g. Non-dotfiles worker whose brief prose mentions "Refs acme/dots#4" mid-line must NOT unlock the parallel lane.
prose_other_workers='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_other_prose","taskId":"task_other_prose","state":"ready","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/app/issue-99"}]}}'
prose_other_tasks='{"ok":true,"result":{"tasks":[{"id":"task_other_prose","title":"#99|fullstack-dev","spec":"Refs acme/app#99\nSee note mentioning Refs acme/dots#4 inline.\n"}]}}'
ML_WORKERS="$prose_other_workers" ML_TASKS="$prose_other_tasks" DOTFILES_REPO=acme/dots GH_STUB_ISSUES="$ready_issue" \
  ml_run "#7950|fullstack-dev" "$app_spec"
[ "$ml_ec" -ne 0 ] && ok || bad "6g: inline prose mention of dotfiles Ref in non-dotfiles worker must not unlock parallel lane (ec=$ml_ec)"

# ============================================================================
# 7. Fleet worker-list pagination (--limit 100, nextCursor, 50-page cap, fail-closed)
# ============================================================================

p1_next='{"ok":true,"result":{"workers":[],"nextCursor":"c2"}}'

# 7a. Live #3180|fullstack-dev from another run on page 2 of active only, no matching terminal title -> #3180|release-manager exits 2, no worker-start.
p2_live_3180='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_p2_live3180","taskId":"task_other_run","title":"#3180|fullstack-dev","repo":"acme/app","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/app/issue-3180"}]}}'
ML_FLEET_STATE_ONLY=active ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2="$p2_live_3180" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "7a: live #3180|fullstack-dev on page 2 of active must refuse #3180|release-manager with exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'ctx_p2_live3180' "$tmp/ml.err" && ok || bad "7a: refusal names page-2 live dispatch ($(cat "$tmp/ml.err"))"
grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" && bad "7a: page-2 duplicate must not create worktree or reach worker-start" || ok

# 7b. Finished worker on page 2 of retained only, with its terminal still open and titled #3180|fullstack-dev -> start succeeds.
p2_done_3180='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_p2_done3180","taskId":"task_other_run","state":"completed","liveness":"settled","terminalState":"retained","agentTerminalHandle":"term_p2_done"}]}}'
term_p2_done='{"ok":true,"result":{"terminals":[{"handle":"term_p2_done","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
ML_FLEET_STATE_ONLY=retained ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2="$p2_done_3180" ML_TERMINALS="$term_p2_done" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "7b: finished worker on page 2 of retained with open terminal must not block restart (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 7c. Failure path: page 2 fails -> exit 2, no worker-start; --allow-overlap REASON overrides on hand start; FLEET_WATCH=1 still refused.
ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2_FAIL=1 DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "7c: page 2 failure must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -Fq 'fleet worker list' "$tmp/ml.err" && ok || bad "7c: refusal says fleet worker list could not be read ($(cat "$tmp/ml.err"))"
grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" && bad "7c: page 2 failure must not create worktree or reach worker-start" || ok

ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2_FAIL=1 DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec" --allow-overlap "manual recovery"
[ "$ml_ec" = 0 ] && grep -Fq 'manual recovery' "$tmp/ml.err" \
  && ok || bad "7c-allow: hand start with --allow-overlap overrides failed page 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"

FLEET_WATCH=1 ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2_FAIL=1 DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec" --allow-overlap "auto should fail"
[ "$ml_ec" = 2 ] && ok || bad "7c-fw: FLEET_WATCH=1 must still refuse failed page 2 even with --allow-overlap (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -q 'orchestration worker-start' "$tmp/orca-ml.log" && bad "7c-fw: FLEET_WATCH=1 failed page 2 must not reach worker-start" || ok
"$PYTHON" - "$root/script/fleet-watch.py" "$tmp/ml.err" <<'PY' \
  && ok || bad "7c-fw: fleet-watch start_gate_refusal must treat failed fleet read as transient ($(cat "$tmp/ml.err"))"
import ast, re, sys
src = open(sys.argv[1], encoding="utf-8").read()
err = open(sys.argv[2], encoding="utf-8").read()
ns = {"re": re}
for node in ast.parse(src).body:
    is_re = isinstance(node, ast.Assign) and any(
        isinstance(t, ast.Name) and t.id == "_OVERLAP_CHECK_ERROR_RE" for t in node.targets
    )
    is_fn = isinstance(node, ast.FunctionDef) and node.name in {
        "transient_overlap_refusal",
        "start_gate_refusal",
    }
    if is_re or is_fn:
        exec(compile(ast.Module(body=[node], type_ignores=[]), sys.argv[1], "exec"), ns)
if not ns["start_gate_refusal"](err):
    sys.exit("expected transient refusal")
if ns["start_gate_refusal"]("worker-startup: refused: brief missing required field"):
    sys.exit("unrelated refusal must return False")
PY

# 7c-allow-run: on a hand start with --allow-overlap and a failed fleet page 2, same-run duplicate check still runs and refuses.
ML_WORKERS="$fs_live_workers" ML_TASKS="$fs_live_tasks" ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2_FAIL=1 DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec" --allow-overlap "manual recovery"
# --allow-overlap also allows the duplicate, so assert the warning says active run is still checked (not skipped) and task-list ran.
[ "$ml_ec" = 0 ] && grep -Fq 'checking active run and terminals only' "$tmp/ml.err" \
  && grep -q 'orchestration task-list' "$tmp/orca-ml.log" \
  && ok || bad "7c-allow-run: hand start with --allow-overlap still checks active run (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 7d. Failure path: infinite cursor -> exit 2, and the read stops within 50 pages.
rm -f "$tmp/ml-cursor-count"
ML_FLEET_INFINITE_CURSOR=1 ML_CURSOR_COUNT_FILE="$tmp/ml-cursor-count" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && ok || bad "7d: infinite cursor must exit 2 (ec=$ml_ec) $(cat "$tmp/ml.err")"
cur_pages=0
[ -f "$tmp/ml-cursor-count" ] && cur_pages=$(cat "$tmp/ml-cursor-count")
[ "$cur_pages" -gt 0 ] && [ "$cur_pages" -le 50 ] \
  && ok || bad "7d: infinite cursor must stop within 50 pages (got $cur_pages)"
grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" && bad "7d: infinite cursor must not create worktree or reach worker-start" || ok

# 7e. live_issue_numbers includes an issue whose live worker is on page 2, and passes no --live-issues when page 2 fails.
cat >"$tmp/overlap-cap-cli.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$tmp/overlap-args.txt"
exit 0
EOS
chmod +x "$tmp/overlap-cap-cli.sh"

rm -f "$tmp/overlap-args.txt"
p2_live_3181='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_p2_3181","taskId":"task_other_run","title":"#3181|fullstack-dev","repo":"acme/app","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/tmp/workspaces/app/issue-3181"}]}}'
ISSUE_OVERLAP_CLI="$tmp/overlap-cap-cli.sh" ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2="$p2_live_3181" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 0 ] && [ -f "$tmp/overlap-args.txt" ] && ok || bad "7e: page-2 live_issue_numbers run exits 0 (ec=$ml_ec) $(cat "$tmp/ml.err")"
[ -f "$tmp/overlap-args.txt" ] && grep -qx -- '--live-issues' "$tmp/overlap-args.txt" && grep -q '3181' "$tmp/overlap-args.txt" \
  && ok || bad "7e: live_issue_numbers includes issue #3181 from page 2 ($([ -f "$tmp/overlap-args.txt" ] && tr '\n' ' ' <"$tmp/overlap-args.txt" || echo missing))"

rm -f "$tmp/overlap-args.txt"
ISSUE_OVERLAP_CLI="$tmp/overlap-cap-cli.sh" ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2_FAIL=1 DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec" --allow-overlap "check overlap fallback"
[ "$ml_ec" = 0 ] && [ -f "$tmp/overlap-args.txt" ] && ok || bad "7e-fail: page-2 fail reaches overlap check with --allow-overlap (ec=$ml_ec) $(cat "$tmp/ml.err")"
grep -qx -- '--live-issues' "$tmp/overlap-args.txt" \
  && bad "7e-fail: failed page 2 must pass no --live-issues ($(tr '\n' ' ' <"$tmp/overlap-args.txt"))" || ok

# 7f. ORCA_TERMINAL_HANDLE is cleared on fleet-wide worker-list calls (so Orca does not scope results to the caller's run).
cat >"$tmp/orca-handle-guard" <<EOS
#!/usr/bin/env bash
if [[ " \$* " == *" orchestration worker-list "* ]] && [[ " \$* " != *" --run "* ]]; then
  if [ -n "\${ORCA_TERMINAL_HANDLE:-}" ]; then
    printf '%s\n' '{"ok":true,"result":{"workers":[]}}'
    exit 0
  fi
fi
exec "$tmp/orca-ml" "\$@"
EOS
chmod +x "$tmp/orca-handle-guard"
: >"$tmp/orca-ml.log"
set +e
env -u BASH_ENV ORCA_TERMINAL_HANDLE=term_caller_bound \
  ML_FLEET_WORKERS="$p1_next" ML_FLEET_PAGE2_CURSOR=c2 ML_FLEET_PAGE2="$p2_live_3180" \
  PATH="$ml_path" ORCA_CLI_COMMAND="$tmp/orca-handle-guard" ORCA_STUB_LOG="$tmp/orca-ml.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
  WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
  WORKER_STARTUP_LOCK_DIR="$WORKER_STARTUP_LOCK_DIR" DOTFILES_REPO=off \
  bash --noprofile --norc "$script" --run run_ml --spec "$ops_spec" --title "#3180|release-manager" \
  --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name nhandle --repo "path:$clean" \
  >"$tmp/ml.out" 2>"$tmp/ml.err"
ml_ec=$?
set -e
[ "$ml_ec" = 2 ] && grep -Fq 'ctx_p2_live3180' "$tmp/ml.err" \
  && ok || bad "7f: fleet-wide worker-list clears ORCA_TERMINAL_HANDLE so cross-run page-2 duplicate is seen (ec=$ml_ec) $(cat "$tmp/ml.err")"

# 7g. >5,000 released workers (52 pages if unfiltered/released) are skipped and never hit the 50-page cap (#3210).
rm -f "$tmp/ml-unfiltered-count"
ML_FLEET_RELEASED_PAGES=52 ML_UNFILTERED_COUNT_FILE="$tmp/ml-unfiltered-count" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 0 ] && ok || bad "7g: 52 pages of released history must be skipped without hitting 50-page cap (ec=$ml_ec) $(cat "$tmp/ml.err")"
un_pages=0
[ -f "$tmp/ml-unfiltered-count" ] && un_pages=$(cat "$tmp/ml-unfiltered-count")
# fleet_worker_pages runs twice per start (refuse_live_duplicate and live_issue_numbers): 1 unfiltered page each, no --cursor.
! grep -Eq 'orchestration worker-list --include-remote --terminal-state released' "$tmp/orca-ml.log" \
  && grep -Eq 'orchestration worker-list --include-remote --limit 100 --json' "$tmp/orca-ml.log" \
  && ! grep -Eq 'orchestration worker-list --include-remote --limit 100 --json --cursor' "$tmp/orca-ml.log" \
  && [ "$un_pages" -eq 2 ] \
  && ok || bad "7g: fleet worker-list must skip released and stop unfiltered after 1 page per call (un_pages=$un_pages)"

# 7h. Finished open-terminal workers in each non-released non-active state (reclaimable, retained, release_pending, release_unknown) unblock restart.
for st in reclaimable retained release_pending release_unknown; do
  st_worker='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_done_'"$st"'","taskId":"task_other","state":"completed","liveness":"settled","terminalState":"'"$st"'","agentTerminalHandle":"term_open_'"$st"'"}]}}'
  st_term='{"ok":true,"result":{"terminals":[{"handle":"term_open_'"$st"'","title":"#3180|fullstack-dev","liveness":"alive","connected":true,"worktreePath":"/tmp/workspaces/app/issue-3180"}]}}'
  ML_FLEET_STATE_ONLY="$st" ML_FLEET_WORKERS="$st_worker" ML_TERMINALS="$st_term" DOTFILES_REPO=off \
    ml_run "#3180|release-manager" "$ops_spec"
  [ "$ml_ec" = 0 ] && ok || bad "7h ($st): finished open-terminal worker in $st must not block restart (ec=$ml_ec) $(cat "$tmp/ml.err")"
done

# 7i. fleet_worker_pages deduplicates by dispatchId across state queries while keeping workers without string dispatchId.
cat >"$tmp/orca-dedup" <<'EOS'
#!/usr/bin/env bash
tstate=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--terminal-state" ] && tstate="$arg"
  prev="$arg"
done
case "$tstate" in
  active) printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_dup","state":"running"},{"dispatchId":"ctx_a"}]}}' ;;
  retained) printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_dup","state":"completed"},{"dispatchId":"ctx_r"}]}}' ;;
  release_unknown) printf '%s\n' '{"ok":true,"result":{"workers":[{"state":"unknown"},{"dispatchId":123}]}}' ;;
  *) printf '%s\n' '{"ok":true,"result":{"workers":[]}}' ;;
esac
EOS
chmod +x "$tmp/orca-dedup"
dedup_fn=$(awk '/^fleet_worker_pages\(\) \{/,/^\}/' "$script")
dedup_out=$(orca="$tmp/orca-dedup" python3="$PYTHON" bash -c "$dedup_fn; fleet_worker_pages")
"$PYTHON" - "$dedup_out" <<'PY' \
  && ok || bad "7i: fleet_worker_pages deduplicates by dispatchId across state queries ($dedup_out)"
import json, sys
ws = json.loads(sys.argv[1])["result"]["workers"]
ids = [w.get("dispatchId") for w in ws]
sys.exit(0 if ids == ["ctx_dup", "ctx_a", "ctx_r", None, 123] else 1)
PY

# 7j. Negative paths on non-active state queries: failure, invalid JSON, repeated cursor, and 50-page cap all exit 2.
ML_FLEET_FAIL_STATE=retained DOTFILES_REPO=off ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && grep -Fq 'fleet worker list' "$tmp/ml.err" \
  && ! grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" \
  && ok || bad "7j-fail: retained query failure must exit 2 before worktree create (ec=$ml_ec) $(cat "$tmp/ml.err")"

ML_FLEET_INVALID_STATE=release_unknown DOTFILES_REPO=off ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && grep -Fq 'fleet worker list' "$tmp/ml.err" \
  && ! grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" \
  && ok || bad "7j-json: release_unknown invalid JSON must exit 2 before worktree create (ec=$ml_ec) $(cat "$tmp/ml.err")"

ML_FLEET_REPEAT_CURSOR_STATE=reclaimable DOTFILES_REPO=off ml_run "#3180|release-manager" "$ops_spec"
[ "$ml_ec" = 2 ] && grep -Fq 'fleet worker list' "$tmp/ml.err" \
  && ! grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" \
  && ok || bad "7j-repeat: reclaimable repeated cursor must exit 2 before worktree create (ec=$ml_ec) $(cat "$tmp/ml.err")"

rm -f "$tmp/ml-cursor-count"
ML_FLEET_INFINITE_CURSOR=1 ML_FLEET_INFINITE_STATE=release_pending ML_CURSOR_COUNT_FILE="$tmp/ml-cursor-count" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
cur_pages=0
[ -f "$tmp/ml-cursor-count" ] && cur_pages=$(cat "$tmp/ml-cursor-count")
[ "$ml_ec" = 2 ] && [ "$cur_pages" -eq 50 ] \
  && ! grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" \
  && ok || bad "7j-cap: release_pending infinite cursor must exit 2 at 50 pages (ec=$ml_ec, pages=$cur_pages) $(cat "$tmp/ml.err")"

# 7k. Live remote worker with terminalState:null on unfiltered page 1 (absent from all --terminal-state filtered queries)
# is detected by refuse_live_duplicate (exit 2) and live_issue_numbers, even with 52 pages of released history (#3210).
remote_null_p1='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_remote_null","taskId":"task_remote_3180","title":"#3180|fullstack-dev","repo":"acme/app","workerState":"ready","dispatchStatus":"dispatched","agentTerminalHandle":null,"terminalState":null,"resource":null,"server":{"environmentId":"env-b","name":"host-b","asOf":"2026-12-29T06:00:00Z"}}],"nextCursor":"rel_2"}}'
rm -f "$tmp/ml-unfiltered-count"
ML_FLEET_STATE_ONLY=none ML_FLEET_RELEASED_PAGES=52 ML_FLEET_UNFILTERED_P1="$remote_null_p1" \
  ML_UNFILTERED_COUNT_FILE="$tmp/ml-unfiltered-count" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
un_pages=0
[ -f "$tmp/ml-unfiltered-count" ] && un_pages=$(cat "$tmp/ml-unfiltered-count")
[ "$ml_ec" = 2 ] && grep -Fq 'ctx_remote_null' "$tmp/ml.err" \
  && ! grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" \
  && [ "$un_pages" -eq 2 ] \
  && ok || bad "7k-dup: remote terminalState:null worker must refuse duplicate with exit 2 and stop unfiltered at page 2 (ec=$ml_ec, un_pages=$un_pages) $(cat "$tmp/ml.err")"

other_issue_spec="$tmp/other-issue-spec.md"
make_brief "$other_issue_spec" "acme/app#3190" "script/other.sh"
rm -f "$tmp/overlap-args.txt" "$tmp/ml-unfiltered-count"
ISSUE_OVERLAP_CLI="$tmp/overlap-cap-cli.sh" ML_FLEET_STATE_ONLY=none ML_FLEET_RELEASED_PAGES=52 \
  ML_FLEET_UNFILTERED_P1="$remote_null_p1" ML_UNFILTERED_COUNT_FILE="$tmp/ml-unfiltered-count" DOTFILES_REPO=off \
  ml_run "#3190|release-manager" "$other_issue_spec"
un_pages=0
[ -f "$tmp/ml-unfiltered-count" ] && un_pages=$(cat "$tmp/ml-unfiltered-count")
# fleet_worker_pages runs twice per start (refuse_live_duplicate and live_issue_numbers): 2 unfiltered pages each, never rel_3.
[ "$ml_ec" = 0 ] && [ -f "$tmp/overlap-args.txt" ] \
  && grep -qx -- '--live-issues' "$tmp/overlap-args.txt" && grep -q '3180' "$tmp/overlap-args.txt" \
  && ! grep -Fq -- '--cursor rel_3' "$tmp/orca-ml.log" \
  && [ "$un_pages" -eq 4 ] \
  && ok || bad "7k-live: live_issue_numbers must include remote terminalState:null issue #3180 (ec=$ml_ec, un_pages=$un_pages, args=$([ -f "$tmp/overlap-args.txt" ] && tr '\n' ' ' <"$tmp/overlap-args.txt" || echo missing)) $(cat "$tmp/ml.err")"

# When every unfiltered page contains a terminalState:null row, unfiltered stops cleanly at 5 pages per call (10 across both scans).
rm -f "$tmp/ml-unfiltered-count"
ML_FLEET_STATE_ONLY=none ML_FLEET_RELEASED_PAGES=52 ML_FLEET_UNFILTERED_NULL_ALL_PAGES=1 \
  ML_UNFILTERED_COUNT_FILE="$tmp/ml-unfiltered-count" DOTFILES_REPO=off \
  ml_run "#3180|release-manager" "$ops_spec"
un_pages=0
[ -f "$tmp/ml-unfiltered-count" ] && un_pages=$(cat "$tmp/ml-unfiltered-count")
[ "$ml_ec" = 0 ] && ! grep -Fq -- '--cursor unull_6' "$tmp/orca-ml.log" && [ "$un_pages" -eq 10 ] \
  && ok || bad "7k-cap: unfiltered query must stop cleanly at 5 pages per call when null rows persist (ec=$ml_ec, un_pages=$un_pages) $(cat "$tmp/ml.err")"

# 7l. Unfiltered query errors (CLI failure, invalid JSON, ok:false) fail closed with exit 2 before worktree create.
for mode in 1 json okfalse; do
  ML_FLEET_UNFILTERED_FAIL="$mode" DOTFILES_REPO=off ml_run "#3180|release-manager" "$ops_spec"
  [ "$ml_ec" = 2 ] && grep -Fq 'fleet worker list' "$tmp/ml.err" \
    && ! grep -q 'worktree create\|orchestration worker-start' "$tmp/orca-ml.log" \
    && ok || bad "7l-$mode: unfiltered query failure ($mode) must exit 2 before worktree create (ec=$ml_ec) $(cat "$tmp/ml.err")"
done

# 7m. Unfiltered and filtered rows with the same dispatchId merge richer/non-null fields instead of dropping them.
cat >"$tmp/orca-merge" <<'EOS'
#!/usr/bin/env bash
tstate=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--terminal-state" ] && tstate="$arg"
  prev="$arg"
done
case "$tstate" in
  active) printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_m","state":"running","terminalState":"active","agentTerminalHandle":null}]}}' ;;
  "") printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_m","state":null,"workerState":"ready","dispatchStatus":"dispatched","terminalState":null,"agentTerminalHandle":"term_m","server":{"name":"host-b"}}]}}' ;;
  *) printf '%s\n' '{"ok":true,"result":{"workers":[]}}' ;;
esac
EOS
chmod +x "$tmp/orca-merge"
merge_fn=$(awk '/^fleet_worker_pages\(\) \{/,/^\}/' "$script")
merge_out=$(orca="$tmp/orca-merge" python3="$PYTHON" bash -c "$merge_fn; fleet_worker_pages")
"$PYTHON" - "$merge_out" <<'PY' \
  && ok || bad "7m: fleet_worker_pages merges richer non-null fields across filtered and unfiltered rows ($merge_out)"
import json, sys
ws = json.loads(sys.argv[1])["result"]["workers"]
if len(ws) != 1:
    sys.exit(1)
w = ws[0]
ok = (
    w.get("dispatchId") == "ctx_m"
    and w.get("state") == "running"
    and w.get("workerState") == "ready"
    and w.get("dispatchStatus") == "dispatched"
    and w.get("terminalState") == "active"
    and w.get("agentTerminalHandle") == "term_m"
    and w.get("server") == {"name": "host-b"}
)
sys.exit(0 if ok else 1)
PY

echo "worker-startup-multilane: $pass passed, $fail failed"
[ "$fail" = 0 ]
