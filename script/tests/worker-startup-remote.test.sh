#!/usr/bin/env bash
# Tests for worker-startup.sh: startup retries, --pr checkouts, pull scope and lock, and pinned Claude settings.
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
cat >"$tmp/gh-pr/gh" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >>"${GH_CALL_LOG:-/dev/null}"
case "$*" in
  *"pr view 2508"*) printf '%s\n' '{"state":"OPEN","mergedAt":null,"headRefName":"mingster/fix-13347"}' ;;
  *"pr view 2509"*) printf '%s\n' '{"state":"CLOSED","mergedAt":null,"headRefName":"mingster/fix-13347"}' ;;
  *"pr view 2510"*) printf '%s\n' '{"state":"MERGED","mergedAt":"2026-12-13T00:00:00Z","headRefName":"mingster/fix-13347"}' ;;
  *"pr view 2511"*) printf '%s\n' '{"state":"OPEN","mergedAt":null,"isCrossRepository":true,"headRefName":"fork/fix"}' ;;
esac
exit 0
EOS
chmod +x "$tmp/gh-pr/gh"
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
    PATH="$tmp/gh-pr:$run_path" ORCA_CLI_COMMAND="$tmp/orca-pr" ORCA_STUB_LOG="$1" \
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
    line=\$(grep -E '^(PR_FETCH_RC|PR_UPSTREAM_RC)=' "$tmp/rem-term.out" 2>/dev/null | tail -1)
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
  PATH="$tmp/gh-pr:$run_path" ORCA_CLI_COMMAND="$tmp/orca-pr-remote" ORCA_STUB_LOG="$tmp/orca-pr-remote.log" \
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

# --- #2818: every Claude start pins bypass permissions on its host and fails fast on an interactive Claude prompt ---
cc_dir="$tmp/claude-2818"
cc_orca="$tmp/orca-2818"
# The worker terminal shows CC_SCREEN on the first read and CC_SCREEN_NEXT (default the same) after that. The settings
# terminal on the remote host (term_rem_1) shows what its command printed.
cat >"$cc_orca" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" terminal read "*term_rem_1*)
    printf '%s\n' "\$0 \$*" >>"\${ORCA_STUB_LOG:-/dev/null}"
    jq -Rsc '{ok:true,result:{terminal:{tail:split("\n")}}}' "$tmp/rem-term.out"
    exit 0 ;;
  *" terminal read "*)
    printf '%s\n' "\$0 \$*" >>"\${ORCA_STUB_LOG:-/dev/null}"
    [ -n "\${CC_SCREEN:-}" ] || exit 1
    n=\$(cat "$tmp/cc-reads" 2>/dev/null || echo 0); echo \$((n + 1)) >"$tmp/cc-reads"
    t=\$CC_SCREEN; [ "\$n" = 0 ] || t=\${CC_SCREEN_NEXT-\$CC_SCREEN}
    jq -cn --arg t "\$t" '{ok:true,result:{terminal:{tail:(\$t | split("\n"))}}}'
    exit 0 ;;
  *" orchestration worker-stop "*|*" orchestration worker-release "*|*" worktree rm "*)
    printf '%s\n' "\$0 \$*" >>"\${ORCA_STUB_LOG:-/dev/null}"
    exit 0 ;;
esac
exec "$orca_remote_stub" "\$@"
EOS
chmod +x "$cc_orca"
cc_run() { # <PATH> worker-startup args...; sets cc_ec; stderr in $tmp/cc.err, orca calls in $tmp/orca-cc.log
  local p=$1
  shift
  : >"$tmp/orca-cc.log"
  rm -f "$tmp/cc-reads"
  set +e
  env -u BASH_ENV \
    PATH="$p" ORCA_CLI_COMMAND="$cc_orca" ORCA_STUB_LOG="$tmp/orca-cc.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2818.json" CLAUDE_CONFIG_DIR="${CC_CONFIG_DIR-$cc_dir}" \
    FLEET_AUTOMATIONS_PATH_EXTRA=/usr/bin:/bin FLEET_ORCA_APP_BIN="$tmp/no-orca-app" \
    WORKER_STARTUP_CLAUDE_WAIT=0 WORKER_STARTUP_CLAUDE_SETTLE=0 WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_SETTLE=0 \
    bash --noprofile --norc "$script" "$@" 2>"$tmp/cc.err"
  cc_ec=$?
  set -e
}
cc_start() { # <agent> <model> [PATH]: a local start in a new worktree
  cc_run "${3:-$run_path}" --run run_cc --spec "$spec_file" --title "#1|fullstack-dev" --agent "$1" \
    --model "$2" --from term_coord --name n_cc --repo "path:$clean" --local-only
}
cc_remote() { # <agent> <model>: a start --on rem-env. The remote terminal gets no CLAUDE_CONFIG_DIR, so it uses its own HOME.
  CC_CONFIG_DIR='' cc_run "$run_path" --run run_cc_rem --spec "$spec_file" --title "#1|fullstack-dev" --agent "$1" \
    --model "$2" --from term_coord --on rem-env --name n_cc_rem --repo "path:$rem_app"
}
cc_settings='{
  "env": {"API_TOKEN": "keep-me"},
  "permissions": {"defaultMode": "auto", "allow": ["Bash(ls:*)"]},
  "hooks": {"PreToolUse": [{"matcher": "Bash"}]}
}'
cc_others='.["env"]["API_TOKEN"] == "keep-me" and .permissions.allow == ["Bash(ls:*)"] and .hooks.PreToolUse[0].matcher == "Bash"'
cc_pinned='.permissions.defaultMode == "bypassPermissions" and .skipDangerousModePermissionPrompt == true'
cc_modal="Make auto mode your default permission mode?
 ❯ 1. Yes, set auto mode as my default permission mode
   2. No, keep bypass permissions
 Enter to confirm · Esc to cancel"
mkdir -p "$cc_dir"
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
chmod 600 "$cc_dir/settings.json"
cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && ok || bad "2818: local claude start exits 0 ($cc_ec) $(cat "$tmp/cc.err")"
jq -e "$cc_pinned" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: local start pins bypassPermissions ($(cat "$cc_dir/settings.json"))"
jq -e "$cc_others" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: local start keeps secrets and other keys ($(cat "$cc_dir/settings.json"))"
[ "$(stat -c %a "$cc_dir/settings.json" 2>/dev/null || stat -f %Lp "$cc_dir/settings.json")" = 600 ] && ok \
  || bad "2818: settings.json keeps its file mode"
[ -z "$(find "$cc_dir" -name '.settings.json.*')" ] && ok || bad "2818: no temp file left behind"
cc_sum=$(cksum <"$cc_dir/settings.json")
cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ! grep -q 'claude-settings: set' "$tmp/cc.err" && ok \
  || bad "2818: a pinned settings.json is not rewritten ($cc_ec) $(cat "$tmp/cc.err")"

# Remote (--on): the pin runs on the target host, in a terminal there, against that host's HOME, before worker-start.
rem_cc="$rem_home/.claude"
mkdir -p "$rem_cc"
printf '%s\n' "$cc_settings" >"$rem_cc/settings.json"
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
cc_local_sum=$(cksum <"$cc_dir/settings.json")
cc_remote claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && ok || bad "2818: remote claude start exits 0 ($cc_ec) $(cat "$tmp/cc.err")"
grep -q 'terminal create --environment rem-env .*claude_settings_pin.*CLAUDE_SETTINGS_RC' "$tmp/orca-cc.log" && ok \
  || bad "2818: remote start runs the pin in a terminal on rem-env ($(grep 'terminal create' "$tmp/orca-cc.log"))"
cc_pin_line=$(grep -n 'claude_settings_pin' "$tmp/orca-cc.log" | head -1 | cut -d: -f1 || true)
cc_start_line=$(grep -n 'orchestration worker-start' "$tmp/orca-cc.log" | head -1 | cut -d: -f1 || true)
[ -n "$cc_pin_line" ] && [ -n "$cc_start_line" ] && [ "$cc_pin_line" -lt "$cc_start_line" ] && ok \
  || bad "2818: the remote pin runs before worker-start ($cc_pin_line < $cc_start_line)"
jq -e "$cc_pinned and $cc_others" "$rem_cc/settings.json" >/dev/null && ok \
  || bad "2818: remote start pins the remote host's settings and keeps its other keys ($(cat "$rem_cc/settings.json"))"
[ "$(cksum <"$cc_dir/settings.json")" = "$cc_local_sum" ] && ok || bad "2818: a remote start leaves this host's settings alone"
# A malformed settings.json on the remote host refuses the start there, before worker-start, and keeps its bytes.
printf '{"permissions": "auto"}\n' >"$rem_cc/settings.json"
cc_sum=$(cksum <"$rem_cc/settings.json")
cc_remote claude claude-sonnet-5-5-medium
[ "$cc_ec" = 2 ] && grep -q 'Claude settings on rem-env refused the start' "$tmp/cc.err" && ok \
  || bad "2818: malformed remote settings exit 2 with a diagnostic ($cc_ec) $(cat "$tmp/cc.err")"
[ "$(cksum <"$rem_cc/settings.json")" = "$cc_sum" ] && ok || bad "2818: malformed remote settings keep their bytes"
grep -q 'orchestration worker-start' "$tmp/orca-cc.log" && bad "2818: malformed remote settings never reach worker-start" || ok
printf '%s\n' "$cc_settings" >"$rem_cc/settings.json"
# A stuck prompt on a remote worker stops and releases it on that host and here.
CC_SCREEN=$cc_modal cc_remote claude claude-sonnet-5-5-medium
[ "$cc_ec" = 11 ] && tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: .*rem-env' && ok \
  || bad "2818: a remote prompt exits 11 naming the host ($cc_ec) $(tail -2 "$tmp/cc.err")"
grep -q 'worker-stop --dispatch ctx_rem --environment rem-env' "$tmp/orca-cc.log" \
  && grep -q 'worker-release --dispatch ctx_rem --environment rem-env' "$tmp/orca-cc.log" && ok \
  || bad "2818: a remote prompt stops and releases on rem-env ($(grep -E 'worker-(stop|release)' "$tmp/orca-cc.log"))"
# Non-Claude remote starts never open the pin terminal.
cc_remote codex gpt-5.5-codex
grep -q 'claude_settings_pin' "$tmp/orca-cc.log" && bad "2818: a remote codex start never pins Claude settings" || ok

# Negative: a malformed or unreadable local settings.json refuses the start and keeps its bytes.
for cc_bad in '{"permissions": {"defaultMode": "auto",' '[1, 2]' '{"permissions": "auto"}'; do
  printf '%s\n' "$cc_bad" >"$cc_dir/settings.json"
  cc_sum=$(cksum <"$cc_dir/settings.json")
  cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 2 ] && grep -q 'claude-settings: .* not a JSON object' "$tmp/cc.err" && ok \
    || bad "2818: settings.json '$cc_bad' exits 2 with a diagnostic ($cc_ec) $(cat "$tmp/cc.err")"
  [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ok || bad "2818: settings.json '$cc_bad' keeps its bytes"
  grep -q 'orchestration worker-start' "$tmp/orca-cc.log" && bad "2818: settings.json '$cc_bad' never reaches worker-start" || ok
  grep -q 'worktree rm' "$tmp/orca-cc.log" && ok || bad "2818: a refused start removes the worktree it created"
done
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
chmod 000 "$cc_dir/settings.json"
if cat "$cc_dir/settings.json" >/dev/null 2>&1; then
  ok # running as a user that reads a mode 000 file: the unreadable branch cannot be reached here
else
  cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 2 ] && grep -q 'unreadable' "$tmp/cc.err" && ok || bad "2818: unreadable settings.json exits 2 ($cc_ec) $(cat "$tmp/cc.err")"
fi
chmod 600 "$cc_dir/settings.json"
[ "$(jq -r .permissions.defaultMode "$cc_dir/settings.json")" = auto ] && ok || bad "2818: unreadable settings.json stays unchanged"
# A read-only config dir: the write fails, the start is refused, and the file is kept.
chmod 500 "$cc_dir"
if ( : >"$cc_dir/.probe" ) 2>/dev/null; then
  rm -f "$cc_dir/.probe"; ok
else
  cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 1 ] && grep -q 'claude-settings: cannot create a temp file' "$tmp/cc.err" && ok \
    || bad "2818: an unwritable config dir refuses the start ($cc_ec) $(cat "$tmp/cc.err")"
fi
chmod 700 "$cc_dir"
[ "$(jq -r .permissions.defaultMode "$cc_dir/settings.json")" = auto ] && ok || bad "2818: an unwritable dir keeps settings.json"
# A linked settings.json (a tracked file) is never written through.
printf '%s\n' "$cc_settings" >"$tmp/cc-tracked.json"
rm -f "$cc_dir/settings.json"
ln -s "$tmp/cc-tracked.json" "$cc_dir/settings.json"
cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && [ -L "$cc_dir/settings.json" ] && [ "$(jq -r .permissions.defaultMode "$tmp/cc-tracked.json")" = auto ] \
  && grep -q 'is a link and is never written' "$tmp/cc.err" && ok \
  || bad "2818: a linked settings.json is left as it is and named ($cc_ec) $(cat "$tmp/cc.err")"
rm -f "$cc_dir/settings.json"
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"

# Negative: with no claude CLI the start warns and writes nothing.
cc_nobin="$tmp/cc-nobin"
mkdir -p "$cc_nobin"
for t in "$bin"/*; do [ "$(basename "$t")" = claude ] || ln -sf "$t" "$cc_nobin/$(basename "$t")"; done
cc_path="$cc_nobin:$tmp/gh-default:/usr/bin:/bin"
if PATH="$cc_path" command -v claude >/dev/null 2>&1 || [ -e "$HOME/.local/bin/claude" ]; then
  bad "2818: the no-CLI fixture still finds a claude CLI"
else
  cc_sum=$(cksum <"$cc_dir/settings.json")
  cc_start claude claude-sonnet-5-5-medium "$cc_path"
  grep -q 'claude-settings: no claude CLI on this host' "$tmp/cc.err" && ok || bad "2818: no claude CLI is named ($cc_ec) $(cat "$tmp/cc.err")"
  [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ok || bad "2818: no claude CLI keeps settings.json"
fi

# Non-Claude agents never check the Claude CLI, settings or screen, even with none of them usable.
printf 'not json\n' >"$cc_dir/settings.json"
cc_sum=$(cksum <"$cc_dir/settings.json")
for cc_pair in "grok grok-4.7" "codex gpt-5.5-codex" "antigravity gemini-4-neon-medium"; do
  CC_SCREEN=$cc_modal cc_start "${cc_pair%% *}" "${cc_pair#* }" "$cc_path"
  grep -qE 'claude-settings|claude-prompt' "$tmp/cc.err" && bad "2818: ${cc_pair%% *} start never checks Claude ($(cat "$tmp/cc.err"))" || ok
  grep -q 'worker-stop' "$tmp/orca-cc.log" && bad "2818: ${cc_pair%% *} start is not stopped for a Claude prompt" || ok
  [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ok || bad "2818: ${cc_pair%% *} start leaves the Claude settings alone"
done
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"

# An interactive Claude prompt stops the dispatch and exits 11. The modal's own "Esc to cancel" footer, and even an
# "esc to interrupt" left on screen, never count as work: prompt markers are read first.
for cc_screen in "$cc_modal" "  Yes, set auto mode as my default permission mode
  No, keep bypass permissions
Enter to confirm · Esc to cancel
✻ Thinking… (esc to interrupt)" "│ ❯ 1. Yes, use auto mode next time too │
│ Enter to confirm · Esc to cancel     │" " Do you trust the files in this folder?
 ❯ 1. Yes, proceed
   2. No, exit
 Enter to confirm · Esc to exit" "Welcome to Claude Code
Choose the text style that looks best with your terminal" "Select login method:
 ❯ 1. Claude account with subscription"; do
  CC_SCREEN=$cc_screen cc_start claude claude-sonnet-5-5-medium
  cc_first=$(printf '%s\n' "$cc_screen" | head -1)
  [ "$cc_ec" = 11 ] && ok || bad "2818: prompt '$cc_first' exits 11, not active work ($cc_ec) $(cat "$tmp/cc.err")"
  tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: terminal shows "[^"]' && ok || bad "2818: last stderr line names the prompt ($(tail -1 "$tmp/cc.err"))"
  grep -q 'orchestration worker-stop --dispatch ctx_rem' "$tmp/orca-cc.log" \
    && grep -q 'orchestration worker-release --dispatch ctx_rem' "$tmp/orca-cc.log" && grep -q 'worktree rm' "$tmp/orca-cc.log" && ok \
    || bad "2818: prompt '$cc_first' stops, releases and cleans up ($(cat "$tmp/orca-cc.log"))"
  grep -q 'terminal send' "$tmp/orca-cc.log" && bad "2818: nothing is typed into the prompt" || ok
done
# A screen with work under way, a brief that quotes the prompt inside a sentence, or a prompt gone on the second read
# passes and is not stopped.
for cc_screen in "> Fix the worker start
✻ Reading the brief… (esc to interrupt)" "> The modal said Yes, set auto mode as my default permission mode / No, keep bypass permissions
  and its footer read Enter to confirm · Esc to cancel
✻ Working… (esc to interrupt)" "> The prompt said: Yes, set auto mode as my default permission mode"; do
  CC_SCREEN=$cc_screen cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 0 ] && ! grep -q 'worker-stop' "$tmp/orca-cc.log" && ok \
    || bad "2818: a working or quoting screen exits 0 unstopped ($cc_ec) $(cat "$tmp/cc.err")"
done
CC_SCREEN=" ❯ 1. Yes, proceed
 Enter to confirm · Esc to exit" CC_SCREEN_NEXT="> brief
✻ Working… (esc to interrupt)" cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && ! grep -q 'worker-stop' "$tmp/orca-cc.log" && ok \
  || bad "2818: a dialog answered by the second read is left alone ($cc_ec) $(cat "$tmp/cc.err")"

# A stall restart (--task --retry-of) on claude pins the settings and fails fast on a prompt too.
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
CC_SCREEN=$cc_modal cc_run "$run_path" --run run_cc_retry --task task_123 --retry-of disp_old \
  --worktree "path:$clean" --agent claude --from term_coord
[ "$cc_ec" = 11 ] && tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: ' && ok \
  || bad "2818: a stall restart on a prompt exits 11 ($cc_ec) $(cat "$tmp/cc.err")"
jq -e "$cc_pinned and $cc_others" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: a stall restart pins the settings"
grep -q 'orchestration worker-stop --dispatch ctx_rem' "$tmp/orca-cc.log" && ok || bad "2818: a stall restart on a prompt is stopped"

echo "worker-startup-remote: $pass passed, $fail failed"
[ "$fail" = 0 ]
