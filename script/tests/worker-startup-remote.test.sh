#!/usr/bin/env bash
# Tests for worker-startup.sh: startup retries, --pr checkouts, and pull scope and lock.
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export FLEET_WATCH_LOG_PATH
# A claude start pins Claude settings (#2818): never the live Claude config of the shell running these tests.
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
setup_shard_fixtures
setup_remote_fixtures
clean_bare="$tmp/clean.git"
set -e

# 1221: a worker that vanishes at startup is started once more; a healthy or non-startup failure is not retried.
cat >"$tmp/orca-retry" <<'EOS'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >>"$RETRY_LOG"
case "$*" in
  *"worktree create"*)
    printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"${AGY_WT:?}\"}}}"
    ;;
  *"orchestration worker-start"*)
    n=$(grep -c 'orchestration worker-start' "$RETRY_LOG")
    if [ "$RETRY_MODE" = exit_first ] && [ "$n" = 1 ]; then
      echo 'terminal_exited at agent_readiness' >&2
      exit 1
    fi
    printf '{"ok":true,"result":{"dispatchId":"ctx_r%s","taskId":"task_r","runId":"run_r","state":"ready","terminal":"term_r"}}\n' "$n"
    ;;
  *"orchestration worker-show"*)
    if [ "$RETRY_MODE" = ready_then_vanish ] && [[ "$*" == *ctx_r1* ]]; then
      c=$(grep -c 'orchestration worker-show' "$RETRY_LOG")
      if [ "$c" -lt 2 ]; then
        echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"ready","stage":"agent_readiness"}}'
      else
        echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"failed","stage":"agent_readiness","lastError":"timeout"}}'
      fi
    elif [ "$RETRY_MODE" = vanish_first ] && [[ "$*" == *ctx_r1* ]]; then
      echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"failed","stage":{"detail":"agent_readiness"},"lastError":"terminal_exited"}}'
    elif [ "$RETRY_MODE" = other_failure ]; then
      echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"failed","lastError":"budget exhausted"}}'
    else
      echo '{"ok":true,"result":{"state":"ready","liveness":"live","terminal":"term_r"}}'
    fi
    ;;
  *"orchestration worker-release"*) echo '{"ok":true,"result":{}}' ;;
  *"orchestration task-list"*|*"orchestration worker-list"*) echo '{"ok":true,"result":{"tasks":[],"workers":[]}}' ;;
  *"terminal read"*) echo '{"ok":true,"result":{"terminal":{"tail":[]}}}' ;;
  *) printf 'unexpected orca: %s\n' "$*" >&2; exit 99 ;;
esac
EOS
chmod +x "$tmp/orca-retry"
retry_run() { # <mode>
  : >"$tmp/orca-retry.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-retry" RETRY_LOG="$tmp/orca-retry.log" RETRY_MODE="$1" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" WORKER_STARTUP_READINESS_WAIT=2 \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" AGY_WT="$wt_proof" \
    bash --noprofile --norc "$script" --run run_r --spec "$spec_file" --title "#1|fullstack-dev" \
    --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name nretry --repo "path:$clean" >"$tmp/retry.out" 2>"$tmp/retry.err"
  retry_ec=$?
  set -e
  retry_starts=$(grep -c 'orchestration worker-start' "$tmp/orca-retry.log" || true)
}
retry_run vanish_first
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 2 ] && ok || bad "dispatch that failed at startup is started once more (ec=$retry_ec starts=$retry_starts) $(cat "$tmp/retry.err")"
grep -q 'orchestration worker-release --dispatch ctx_r1' "$tmp/orca-retry.log" && ok || bad "failed startup dispatch is released before the retry"
grep 'orchestration worker-start' "$tmp/orca-retry.log" | sed -n 2p | grep -q -- '--task task_r --retry-of ctx_r1' && ok || bad "startup retry reuses the task (--task task_r --retry-of ctx_r1)"
grep 'orchestration worker-start' "$tmp/orca-retry.log" | sed -n 2p | grep -q -- '--task-title' && bad "startup retry must not create a second task" || ok
retry_run ready_then_vanish
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 2 ] && ok || bad "ready then agent_readiness timeout is retried once (ec=$retry_ec starts=$retry_starts) $(cat "$tmp/retry.err")"
retry_run exit_first
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 2 ] && ok || bad "worker-start exiting with terminal_exited is retried once (ec=$retry_ec starts=$retry_starts)"
retry_run healthy
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 1 ] && ok || bad "healthy start is not retried (ec=$retry_ec starts=$retry_starts)"
retry_run other_failure
[ "$retry_starts" = 1 ] && ok || bad "failure that is not a startup exit is not retried (starts=$retry_starts)"

# 1270: a remote start that reports ready and then fails at startup is released and retried once on the same task.
cat >"$tmp/orca-remote-retry" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" orchestration worker-start "*)
    printf '%s\n' "\$(printf '%s ' "\$@" | tr '\n' ' ')" >>"$tmp/remote-retry.log"
    n=\$(grep -c . "$tmp/remote-retry.log")
    printf '{"ok":true,"result":{"dispatchId":"ctx_rr%s","taskId":"task_rr","state":"ready","terminal":"term_rr"}}\n' "\$n"
    ;;
  *" orchestration worker-show "*)
    if [[ "\$*" == *ctx_rr1* ]]; then
      echo '{"ok":true,"result":{"state":"failed","stage":"agent_readiness","lastError":"agent_not_in_foreground"}}'
    else
      echo '{"ok":true,"result":{"state":"running","terminal":"term_rr"}}'
    fi
    ;;
  *" orchestration worker-release "*)
    printf '%s\n' "\$*" >>"$tmp/remote-release.log"
    echo '{"ok":true,"result":{}}'
    ;;
  *) exec "$orca_remote_stub" "\$@" ;;
esac
EOS
chmod +x "$tmp/orca-remote-retry"
: >"$tmp/remote-retry.log"; : >"$tmp/remote-release.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-remote-retry" ORCA_STUB_LOG="$tmp/orca-rem-retry.log" WORKER_STARTUP_READINESS_WAIT=2 \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_rem_retry --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" >"$tmp/rem-retry.out" 2>"$tmp/rem-retry.err"
ec_rem_retry=$?
set -e
[ "$ec_rem_retry" = 0 ] && ok || bad "remote startup retry exits 0 ($ec_rem_retry) $(cat "$tmp/rem-retry.err")"
[ "$(grep -c . "$tmp/remote-retry.log")" = 2 ] && ok || bad "remote startup failure starts twice ($(cat "$tmp/remote-retry.log"))"
grep -q -- '--dispatch ctx_rr1 --environment rem-env' "$tmp/remote-release.log" && ok || bad "failed remote dispatch is released on its environment ($(cat "$tmp/remote-release.log"))"
sed -n 2p "$tmp/remote-retry.log" | grep -q -- '--task task_rr --retry-of ctx_rr1' && ok || bad "remote retry reuses the task ($(sed -n 2p "$tmp/remote-retry.log"))"
sed -n 2p "$tmp/remote-retry.log" | grep -q -- '--task-title' && bad "remote retry must not create a second task" || ok

# #2508: --pr checks out the open PR branch, refuses a closed or merged PR, and refuses a branch a live worker already has.
# owner/name resolves through an Orca repo whose origin slug is mingster/dotfiles. Fetch uses a local bare
# repo via insteadOf, so the test never talks to GitHub. git on this host is outside /usr/bin.
pr_checkout=$tmp/pr-checkout
pr_origin=$tmp/pr-origin.git
make_repo "$pr_checkout" "$pr_origin"
git -C "$pr_checkout" checkout -q -b mingster/fix-13347
echo branch >>"$pr_checkout/README"
git -C "$pr_checkout" commit -qam branch
git -C "$pr_checkout" push -q origin mingster/fix-13347
git -C "$pr_checkout" checkout -q main
git -C "$pr_checkout" remote set-url origin git@github.com:mingster/dotfiles.git
git -C "$pr_checkout" config url."$pr_origin".insteadOf git@github.com:mingster/dotfiles.git
ln -sfn "$(command -v git)" "$bin/git"
mkdir -p "$tmp/gh-pr"
cat >"$tmp/gh-pr/gh-rest" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >>"${GH_CALL_LOG:-/dev/null}"
case "$*" in
  *"get-pull"*"--number 2508"*) printf '%s\n' '{"state":"open","merged":false,"merged_at":null,"head":{"ref":"mingster/fix-13347","repo":{"full_name":"mingster/dotfiles"}},"base":{"repo":{"full_name":"mingster/dotfiles"}}}' ;;
  *"get-pull"*"--number 2509"*) printf '%s\n' '{"state":"closed","merged":false,"merged_at":null,"head":{"ref":"mingster/fix-13347","repo":{"full_name":"mingster/dotfiles"}},"base":{"repo":{"full_name":"mingster/dotfiles"}}}' ;;
  *"get-pull"*"--number 2510"*) printf '%s\n' '{"state":"closed","merged":true,"merged_at":"2026-12-13T00:00:00Z","head":{"ref":"mingster/fix-13347","repo":{"full_name":"mingster/dotfiles"}},"base":{"repo":{"full_name":"mingster/dotfiles"}}}' ;;
  *"get-pull"*"--number 2511"*) printf '%s\n' '{"state":"open","merged":false,"merged_at":null,"head":{"ref":"fork/fix","repo":{"full_name":"other/dotfiles"}},"base":{"repo":{"full_name":"mingster/dotfiles"}}}' ;;
  get-issue*) printf '{"labels":[],"title":""}\n' ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$tmp/gh-pr/gh-rest"
cat >"$tmp/orca-pr" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" worktree list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    if [ -n "\${PR_WT_JSON:-}" ]; then printf '%s\n' "\$PR_WT_JSON"; else printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'; fi
    exit 0
    ;;
  *" orchestration worker-list "*)
    if [ -n "\${PR_WORKERS_JSON:-}" ]; then
      printf '%s\n' "\$0 \$*" >>"\$log"
      printf '%s\n' "\$PR_WORKERS_JSON"
      exit 0
    fi
    ;;
  *" orchestration worker-start "*)
    if [ "\${PR_START_FAIL:-}" = 1 ]; then
      printf '%s\n' "\$0 \$*" >>"\$log"
      printf '%s\n' '{"ok":false,"error":{"code":"runtime_error","message":"branch mingster/fix-13347 is already used"}}'
      exit 1
    fi
    ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-pr"
pr_run() { # <log> <err> <run-id> <title> <pr>
  : >"$1"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" GH_REST_CLI="$tmp/gh-pr/gh-rest" ORCA_CLI_COMMAND="$tmp/orca-pr" ORCA_STUB_LOG="$1" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$script" --run "$3" --spec "$spec_file" --title "$4" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name "n_$3" --repo mingster/dotfiles --pr "$5" >"$2.out" 2>"$2"
  pr_ec=$?
  set -e
}
pr_run "$tmp/orca-pr-open.log" "$tmp/pr-open.err" run_pr_open "#2508|fullstack-dev" 2508
[ "$pr_ec" = 0 ] && ok || bad "--pr on an open PR exits 0 ($pr_ec) $(cat "$tmp/pr-open.err")"
pr_create=$(grep 'worktree create' "$tmp/orca-pr-open.log" || true)
printf '%s\n' "$pr_create" | grep -q -- '--branch mingster/fix-13347' \
  && printf '%s\n' "$pr_create" | grep -q -- '--base-branch origin/mingster/fix-13347' \
  && printf '%s\n' "$pr_create" | grep -q -- '--repo id:repo_fx_pr-checkout' \
  && ! printf '%s\n' "$pr_create" | grep -q 'path:mingster/dotfiles' \
  && ok || bad "--pr on an open PR checks out that branch from the Orca repo id ($pr_create)"
grep -q "You are on PR #2508's branch mingster/fix-13347" "$tmp/orca-pr-open.log" \
  && grep -q 'Do not open a new PR' "$tmp/orca-pr-open.log" \
  && ok || bad "--pr brief tells the builder to push to the PR branch ($(grep 'worker-start' "$tmp/orca-pr-open.log" | head -1))"
cat >"$tmp/orca-pr-remote" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" worktree list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    exit 0
    ;;
  *" terminal read "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    line=\$(grep -E '^(PR_FETCH_RC|PR_UPSTREAM_RC|DISK_PREFLIGHT_RC)=' "$tmp/rem-term.out" 2>/dev/null | tail -1)
    [ -n "\$line" ] || line='PR_FETCH_RC=1'
    printf '%s\n' "{\"ok\":true,\"result\":{\"terminal\":{\"tail\":[\"\$line\"]}}}"
    exit 0
    ;;
esac
exec "$orca_remote_stub" "\$@"
EOS
chmod +x "$tmp/orca-pr-remote"
: >"$tmp/orca-pr-remote.log"
: >"$tmp/rem-term.out"
if git -C "$pr_checkout" rev-parse --verify -q refs/remotes/origin/mingster/fix-13347 >/dev/null; then
  git -C "$pr_checkout" update-ref -d refs/remotes/origin/mingster/fix-13347
fi
set +e
env -u BASH_ENV \
  PATH="$run_path" GH_REST_CLI="$tmp/gh-pr/gh-rest" ORCA_CLI_COMMAND="$tmp/orca-pr-remote" ORCA_STUB_LOG="$tmp/orca-pr-remote.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_pr_remote --spec "$spec_file" --title "#2508|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on host-remote --name n_pr_remote --repo mingster/dotfiles --pr 2508 >"$tmp/pr-remote.out" 2>"$tmp/pr-remote.err"
pr_ec=$?
set -e
[ "$pr_ec" = 0 ] && ok || bad "--pr on a remote host exits 0 ($pr_ec) $(cat "$tmp/pr-remote.err")"
pr_remote_create=$(grep 'worktree create' "$tmp/orca-pr-remote.log" || true)
printf '%s\n' "$pr_remote_create" | grep -q -- '--environment host-remote' \
  && printf '%s\n' "$pr_remote_create" | grep -q -- '--branch mingster/fix-13347' \
  && printf '%s\n' "$pr_remote_create" | grep -q -- '--base-branch origin/mingster/fix-13347' \
  && printf '%s\n' "$pr_remote_create" | grep -q -- '--repo id:repo_fx_pr-checkout' \
  && ! printf '%s\n' "$pr_remote_create" | grep -q 'path:mingster/dotfiles' \
  && ok || bad "--pr on a remote host checks out that branch there ($pr_remote_create)"
fetch_at=$(grep -n 'fetch --quiet origin' "$tmp/orca-pr-remote.log" | head -1 | cut -d: -f1 || true)
create_at=$(grep -n 'worktree create' "$tmp/orca-pr-remote.log" | head -1 | cut -d: -f1 || true)
[ -n "$fetch_at" ] && [ -n "$create_at" ] && [ "$fetch_at" -lt "$create_at" ] \
  && grep 'fetch --quiet origin' "$tmp/orca-pr-remote.log" | head -1 | grep -q -- '--environment host-remote' \
  && grep 'fetch --quiet origin' "$tmp/orca-pr-remote.log" | head -1 | grep -q 'mingster/fix-13347' \
  && git -C "$pr_checkout" rev-parse --verify -q refs/remotes/origin/mingster/fix-13347 >/dev/null \
  && ok || bad "remote --pr fetches the PR branch on the target host before worktree create (fetch=$fetch_at create=$create_at)"
upstream_at=$(grep -n 'set-upstream-to' "$tmp/orca-pr-remote.log" | head -1 | cut -d: -f1 || true)
[ -n "$upstream_at" ] || bad "set_pr_upstream did not run on the remote host"
if [ -n "$upstream_at" ]; then
  after=$(tail -n +"$((upstream_at + 1))" "$tmp/orca-pr-remote.log")
  read_at=$(printf '%s\n' "$after" | grep -n 'terminal read' | head -1 | cut -d: -f1 || true)
  close_at=$(printf '%s\n' "$after" | grep -n 'terminal close' | head -1 | cut -d: -f1 || true)
  [ -n "$read_at" ] && [ -n "$close_at" ] && [ "$read_at" -lt "$close_at" ] \
    && ok || bad "set_pr_upstream closes the helper before the git command finishes (read=$read_at close=$close_at)"
fi
pr_run "$tmp/orca-pr-closed.log" "$tmp/pr-closed.err" run_pr_closed "#2509|fullstack-dev" 2509
[ "$pr_ec" != 0 ] && ok || bad "closed PR --pr should refuse ($pr_ec)"
grep -q 'PR #2509 is closed' "$tmp/pr-closed.err" && ok || bad "closed PR refusal names the PR ($(cat "$tmp/pr-closed.err"))"
grep -q 'worktree create' "$tmp/orca-pr-closed.log" && bad "closed PR must not create a worktree" || ok
pr_run "$tmp/orca-pr-merged.log" "$tmp/pr-merged.err" run_pr_merged "#2510|fullstack-dev" 2510
[ "$pr_ec" != 0 ] && ok || bad "merged PR --pr should refuse ($pr_ec)"
grep -q 'PR #2510 is merged' "$tmp/pr-merged.err" && ok || bad "merged PR refusal names the PR ($(cat "$tmp/pr-merged.err"))"
grep -q 'worktree create' "$tmp/orca-pr-merged.log" && bad "merged PR must not create a worktree" || ok
PR_WT_JSON='{"ok":true,"result":{"worktrees":[{"path":"/abs/live-pr","branch":"refs/heads/mingster/fix-13347","isArchived":false}]}}'
PR_WORKERS_JSON='{"ok":true,"result":{"tasks":[{"id":"task_live","title":"#99|fullstack-dev"}],"workers":[{"dispatchId":"ctx_live","taskId":"task_live","title":"#99|fullstack-dev","workspace":"repo::/abs/live-pr","state":"running","liveness":"live","terminalState":"active"}]}}'
export PR_WT_JSON PR_WORKERS_JSON
pr_run "$tmp/orca-pr-live.log" "$tmp/pr-live.err" run_pr_live "#2508|fullstack-dev" 2508
unset PR_WT_JSON PR_WORKERS_JSON
[ "$pr_ec" != 0 ] && ok || bad "live PR branch should refuse ($pr_ec)"
grep -q 'ctx_live' "$tmp/pr-live.err" && grep -q '#99|fullstack-dev' "$tmp/pr-live.err" \
  && ok || bad "live branch refusal names the worker ($(cat "$tmp/pr-live.err"))"
grep -q 'worktree create' "$tmp/orca-pr-live.log" && bad "a live PR branch must not create a worktree" || ok
PR_START_FAIL=1
export PR_START_FAIL
pr_run "$tmp/orca-pr-err.log" "$tmp/pr-err.err" run_pr_err "#2508|fullstack-dev" 2508
unset PR_START_FAIL
grep -q 'branch mingster/fix-13347 is already used' "$tmp/pr-err.err" \
  && ok || bad "runtime_error from a start prints its message ($(cat "$tmp/pr-err.err"))"
pr_run "$tmp/orca-pr-fork.log" "$tmp/pr-fork.err" run_pr_fork "#2511|fullstack-dev" 2511
[ "$pr_ec" = 2 ] && ok || bad "fork PR --pr should exit 2 ($pr_ec) $(cat "$tmp/pr-fork.err")"
grep -q 'PR #2511 is from a fork' "$tmp/pr-fork.err" && ok || bad "fork PR refusal names the PR ($(cat "$tmp/pr-fork.err"))"
grep -q 'worktree create' "$tmp/orca-pr-fork.log" && bad "a fork PR must not create a worktree" || ok

# --- #2704: a --run start pulls only the host the worker lands on ---
scope="$tmp/scope-app" scope_bare="$tmp/scope-app.git"
make_repo "$scope" "$scope_bare"
printf '{"hosts":["host-a","host-b"],"repos":["%s"]}\n' "$scope" >"$tmp/fleet-scope.json"
scope_tip() { git --git-dir="$scope_bare" rev-parse refs/heads/main; }
scope_head() { git -C "$scope" rev-parse HEAD; }
scope_run() { # <orca stub> <worker-startup args...>; sets scope_ec
  local stub=$1; shift
  : >"$tmp/orca-scope.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$stub" ORCA_STUB_LOG="$tmp/orca-scope.log" FLEET_PULL_TTL_SEC=0 \
    FLEET_PULL_CONFIG="$tmp/fleet-scope.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$script" --run run_scope --spec "$spec_file" --title "#1|fullstack-dev" --agent claude \
    --model claude-sonnet-5-5-medium --from term_coord --name n_scope --repo "path:$rem_app" "$@" >"$tmp/scope.out" 2>"$tmp/scope.err"
  scope_ec=$?
  set -e
}
origin_commit "$scope_bare"
origin_commit "$rem_app_bare"
scope_before=$(scope_head)
scope_run "$orca_remote_stub" --on rem-env
[ "$scope_ec" = 0 ] && ok || bad "2704: --on start exits 0 ($scope_ec) $(cat "$tmp/scope.err")"
[ "$(scope_head)" = "$scope_before" ] && ok || bad "2704: --on start must not pull the coordinator checkout"
[ "$(git -C "$rem_app" rev-parse HEAD)" = "$(git --git-dir="$rem_app_bare" rev-parse refs/heads/main)" ] && ok \
  || bad "2704: --on start pulls the target host"
FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" scope_run "$orca_remote_stub" --repo id:local-app-id
[ "$scope_ec" = 0 ] && grep -q 'worker starts on host-remote' "$tmp/scope.err" && ok \
  || bad "2704: an auto-placed remote start skips the coordinator pull ($scope_ec) $(cat "$tmp/scope.err")"
[ "$(scope_head)" = "$scope_before" ] && ok || bad "2704: auto-placed remote start must not pull the coordinator checkout"

# The target host cannot pull (diverged): no worker starts
git -C "$rem_app" commit -q --allow-empty -m local-only
origin_commit "$rem_app_bare"
scope_run "$orca_remote_stub" --on rem-env
[ "$scope_ec" != 0 ] && ok || bad "2704: a target host that cannot pull stops the start"
grep -q 'orchestration worker-start' "$tmp/orca-scope.log" && bad "2704: no worker-start on a stale target" || ok
git -C "$rem_app" reset -q --hard origin/main

scope_run "$orca_remote_stub" --on rem-env --force-pull
[ "$scope_ec" = 0 ] && [ "$(scope_head)" = "$(scope_tip)" ] && ok || bad "2704: --force-pull pulls the coordinator too ($scope_ec)"
origin_commit "$scope_bare"
scope_run "$orca_stub"
[ "$scope_ec" = 0 ] && [ "$(scope_head)" = "$(scope_tip)" ] && ok || bad "2704: a local start pulls this host ($scope_ec) $(cat "$tmp/scope.err")"

# A local pull that fails after placement starts nothing and drops the recent-start claim
printf '#!/bin/sh\necho "host-primary cores=8 load=1.0 1.0 1.0"\n' >"$tmp/load-scope-local.sh"
chmod +x "$tmp/load-scope-local.sh"
git -C "$scope" commit -q --allow-empty -m local-only
origin_commit "$scope_bare"
mkdir -p "$tmp/scope-recent"
WORKER_PLACEMENT_RECENT_FILE="$tmp/scope-recent/recent.json" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  FLEET_LOAD_SCRIPT="$tmp/load-scope-local.sh" scope_run "$orca_stub"
[ "$scope_ec" != 0 ] && grep -q 'not fast-forward' "$tmp/scope.err" && ok || bad "2704: a failed local pull stops the start ($scope_ec) $(cat "$tmp/scope.err")"
grep -q 'orchestration worker-start' "$tmp/orca-scope.log" && bad "2704: no worker-start after a failed local pull" || ok
grep -q 'host=host-primary' "$tmp/scope.out" && [ -s "$tmp/scope-recent/recent.json" ] \
  && ! grep -q host-primary "$tmp/scope-recent/recent.json" && ok \
  || bad "2704: a failed local pull drops the claim ($(cat "$tmp/scope.out" "$tmp/scope-recent/recent.json" 2>&1))"
git -C "$scope" reset -q --hard "$scope_before"

# fleet-pull.sh --host: one host only. The ssh stub logs the host and fails for host-b.
mkdir -p "$tmp/scope-bin"
cat >"$tmp/scope-bin/ssh" <<EOS
#!/bin/sh
while [ "\$1" = -o ]; do shift 2; done
echo "\$1" >>"$tmp/scope-ssh.log"
cat >/dev/null
[ "\$1" != host-b ] || exit 255
EOS
chmod +x "$tmp/scope-bin/ssh"
host_pull() { # <fleet-pull args...>; sets scope_ec
  : >"$tmp/scope-ssh.log"
  set +e
  PATH="$tmp/scope-bin:$PATH" AGENT_STATE_DIR="$tmp/no-state" SECRETS_GATE="$tmp/no-gate" FLEET_PULL_CONFIG="$tmp/fleet-scope.json" \
    bash "$here/../fleet-pull.sh" "$@" >"$tmp/scope-pull.out" 2>&1
  scope_ec=$?
  set -e
}
host_pull --host host-a
[ "$scope_ec" = 0 ] && [ "$(cat "$tmp/scope-ssh.log")" = host-a ] && [ "$(scope_head)" = "$scope_before" ] && ok \
  || bad "2704: --host host-a pulls only host-a ($scope_ec) $(cat "$tmp/scope-pull.out")"
host_pull --host host-b
[ "$scope_ec" != 0 ] && grep -q 'fail host-b .*unreachable host' "$tmp/scope-pull.out" && ok \
  || bad "2704: an unreachable --host fails ($scope_ec) $(cat "$tmp/scope-pull.out")"
for bad_args in "--host nope" "--host host" "--host" "--host host-a --host host-b"; do
  # shellcheck disable=SC2086
  host_pull $bad_args
  [ "$scope_ec" = 2 ] && [ ! -s "$tmp/scope-ssh.log" ] && [ "$(scope_head)" = "$scope_before" ] && ok \
    || bad "2704: fleet-pull $bad_args exits 2 and pulls nothing ($scope_ec) $(cat "$tmp/scope-pull.out")"
done
host_pull --host local
[ "$scope_ec" = 0 ] && [ ! -s "$tmp/scope-ssh.log" ] && [ "$(scope_head)" = "$(scope_tip)" ] && ok \
  || bad "2704: --host local pulls only this host ($scope_ec) $(cat "$tmp/scope-pull.out")"
host_pull
[ "$scope_ec" != 0 ] && [ "$(tr '\n' ' ' <"$tmp/scope-ssh.log")" = "host-a host-b " ] && ok \
  || bad "2704: no --host still pulls every host ($scope_ec) $(cat "$tmp/scope-pull.out")"

# #2702: one start at a time pulls a checkout. A held lock refuses with 4 (try again next pass) and pulls nothing.
set +e
lock_pull() { PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet.json" bash "$script" --host-check; }
origin_commit "$clean_bare"
lock_before=$(git -C "$clean" rev-parse HEAD)
"$python3_real" -c '
import fcntl, sys, time
fh = open(sys.argv[1], "w")
fcntl.flock(fh, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(60)
' "$clean/.git/fleet-pull.lock" "$tmp/lock-held" &
lock_holder=$!
for _ in $(seq 1 100); do [ -e "$tmp/lock-held" ] && break; sleep 0.1; done
FLEET_PULL_LOCK_WAIT_SEC=1 lock_pull >"$tmp/lock.out" 2>&1
lock_ec=$?
[ "$lock_ec" = 4 ] && grep -q 'pull lock busy' "$tmp/lock.out" && [ "$(git -C "$clean" rev-parse HEAD)" = "$lock_before" ] && ok \
  || bad "2702: a held pull lock exits 4 and pulls nothing ($lock_ec) $(cat "$tmp/lock.out")"
# A start that waits gets the lock once the holder dies, though the lock file stays: nothing to clean up.
lock_pull >"$tmp/lock2.out" 2>&1 &
lock_waiter=$!
sleep 1
kill -9 "$lock_holder"
wait "$lock_holder" 2>/dev/null
wait "$lock_waiter"
lock_ec=$?
[ "$lock_ec" = 0 ] && [ "$(git -C "$clean" rev-parse HEAD)" = "$(git --git-dir="$clean_bare" rev-parse refs/heads/main)" ] && ok \
  || bad "2702: a dead holder frees the pull lock ($lock_ec) $(cat "$tmp/lock2.out")"
# Three starts at the same time all pull the same checkout without a git lock error.
origin_commit "$clean_bare"
lock_pids=()
for n in 1 2 3; do lock_pull >"$tmp/lock-par$n.out" 2>&1 & lock_pids+=($!); done
lock_ec=0
for n in "${lock_pids[@]}"; do wait "$n" || lock_ec=1; done
[ "$lock_ec" = 0 ] && [ "$(git -C "$clean" rev-parse HEAD)" = "$(git --git-dir="$clean_bare" rev-parse refs/heads/main)" ] && ok \
  || bad "2702: three overlapping pulls all succeed $(cat "$tmp"/lock-par?.out)"

echo "worker-startup-remote: $pass passed, $fail failed"
[ "$fail" = 0 ]
