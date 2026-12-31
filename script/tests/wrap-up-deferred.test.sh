#!/usr/bin/env bash
# #2586: a spent budget or one timed out lookup is deferred (exit 0, deferred= on the line); a failed command still fails.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh disable=SC1091
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
script="$root/script/wrap-up.sh"
tmp=$(mktemp -d); tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home" "$tmp/bin" "$tmp/gitshim" "$tmp/state"
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); fi; }
has() { grep -Fq -- "$1" "$2"; }
lacks() { ! grep -Fq -- "$1" "$2" 2>/dev/null; }

# FAKE_PR_SLEEP makes the PR lookup time out; FAKE_GIT_FAIL fails matching git calls.
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}' ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}' ;;
  'api --paginate '*)
    [ -z "${FAKE_PROTECTED_EXIT:-}" ] || exit "$FAKE_PROTECTED_EXIT"
    [ -z "${FAKE_PROTECTED_SLEEP:-}" ] || exec sleep "$FAKE_PROTECTED_SLEEP"
    echo '[]' ;;
  'pr list --state open '*)
    [ -z "${FAKE_OPEN_PR_EXIT:-}" ] || exit "$FAKE_OPEN_PR_EXIT"
    [ -z "${FAKE_OPEN_PR_SLEEP:-}" ] || exec sleep "$FAKE_OPEN_PR_SLEEP"
    [ -z "${FAKE_PR_EXIT:-}" ] || exit "$FAKE_PR_EXIT"
    [ -z "${FAKE_PR_SLEEP:-}" ] || exec sleep "$FAKE_PR_SLEEP"
    echo '[]' ;;
  *) [ -z "${FAKE_PR_EXIT:-}" ] || exit "$FAKE_PR_EXIT"; [ -z "${FAKE_PR_SLEEP:-}" ] || exec sleep "$FAKE_PR_SLEEP"; echo '[]' ;;
esac
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') cat "$FAKE_REPO_LIST" ;;
  'worktree list --environment peer'*)
    [ -z "${FAKE_PEER_WT_SLEEP:-}" ] || exec sleep "$FAKE_PEER_WT_SLEEP"
    if [ -n "${FAKE_PEER_WT_JSON:-}" ]; then printf '%s\n' "$FAKE_PEER_WT_JSON"; else echo '{"ok":true,"result":{"worktrees":[]}}'; fi ;;
  'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
  'terminal list'*)
    [ -z "${FAKE_TERMINALS_SLEEP:-}" ] || exec sleep "$FAKE_TERMINALS_SLEEP"
    [ -z "${FAKE_TERMINALS_BAD:-}" ] || { echo '{"ok":false}'; exit 0; }
    echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'environment list'*)
    [ -z "${FAKE_ENV_SLEEP:-}" ] || exec sleep "$FAKE_ENV_SLEEP"
    if [ -n "${FAKE_PEER_ENVS:-}" ]; then echo '{"ok":true,"result":{"environments":[{"id":"peer","name":"peer"}]}}'; else echo '{"ok":true,"result":{"environments":[]}}'; fi ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[]}}' ;;
  *worker-list*)
    [ -z "${FAKE_WORKERS_EXIT:-}" ] || exit "$FAKE_WORKERS_EXIT"
    [ -z "${FAKE_WORKERS_SLEEP:-}" ] || exec sleep "$FAKE_WORKERS_SLEEP"
    echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
  *) echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
REAL_GIT=$(command -v git); export REAL_GIT
cat > "$tmp/gitshim/git" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *"${FAKE_GIT_FAIL:-no-such-call}"*) echo 'fatal: simulated failure' >&2; exit 1 ;;
  *"${FAKE_GIT_SLEEP_MATCH:-no-such-call}"*) exec sleep "${FAKE_GIT_SLEEP:-20}" ;;
esac
exec "$REAL_GIT" "$@"
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca" "$tmp/gitshim/git"

git init -q --bare "$tmp/origin"
git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
git -C "$tmp/repo" config user.email test@example.invalid
git -C "$tmp/repo" config user.name Test
git -C "$tmp/repo" checkout -qb main
echo a > "$tmp/repo/file"; git -C "$tmp/repo" add file; git -C "$tmp/repo" commit -qm initial
git -C "$tmp/repo" push -q -u origin main

apply() { # [NAME=value...]: one manual --apply in the fixture repo; output in $tmp/out, returns its exit code
  env PATH="$tmp/gitshim:$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_EXTRA_BIN= \
    WRAP_UP_CLONE_ROOT="$tmp/none" WRAP_UP_SCRATCH_ROOT="$tmp/none" WRAP_UP_LOOSE_ROOT="$tmp/none" WRAP_UP_ORCA_APP_BIN="$tmp/none" \
    WRAP_UP_RECENT_MIN=0 "$@" bash "$script" --apply --repo "$tmp/repo" > "$tmp/out" 2>&1
}

apply WRAP_UP_CALL_TIMEOUT=2 FAKE_PR_SLEEP=20; status=$?
check 'a timed out PR lookup exits 0' test "$status" -eq 0
check 'a timed out PR lookup is on the deferred= line' has 'deferred=' "$tmp/out"
check 'a timed out PR lookup is not a failure' lacks 'Failures' "$tmp/out"

check 'one timeout is counted once' has 'Deferred (1)' "$tmp/out"

apply WRAP_UP_CALL_TIMEOUT=2 FAKE_PR_SLEEP=20 WRAP_UP_ROUND_LEDGER="$tmp/ledger"
check 'the script writes its deferrals to the round ledger' grep -q "^gh pr list.*timed out" "$tmp/ledger"

# An earlier timeout must not excuse a later unreadable terminal inventory.
apply WRAP_UP_CALL_TIMEOUT=2 FAKE_ENV_SLEEP=20 FAKE_TERMINALS_BAD=1; status=$?
check 'a real failure after a timeout still exits 1' test "$status" -eq 1
check 'and is listed as a failure' has 'terminal inventory incomplete' "$tmp/out"

# A command that itself exits 124 at once did not time out.
apply FAKE_PR_EXIT=124; status=$?
check 'an immediate exit 124 lookup exits 1' test "$status" -eq 1
check 'an immediate exit 124 lookup is a failure' has 'Failures' "$tmp/out"
check 'an immediate exit 124 lookup is not deferred' lacks 'deferred=' "$tmp/out"

apply WRAP_UP_TOTAL_TIMEOUT=0; status=$?
check 'a spent time budget exits 0' test "$status" -eq 0
check 'a spent time budget is on the deferred= line' has 'overall time limit' "$tmp/out"

git -C "$tmp/repo" worktree add -qb stuck "$tmp/stuck"
apply FAKE_GIT_FAIL='worktree remove'; status=$?
check 'a failed worktree remove still exits 1' test "$status" -eq 1
check 'a failed worktree remove is listed as a failure' has 'Failures' "$tmp/out"
apply FAKE_GIT_FAIL='worktree remove' WRAP_UP_CALL_TIMEOUT=2 FAKE_PR_SLEEP=20; status=$?
check 'a failed remove beside a deferral still exits 1' test "$status" -eq 1
git -C "$tmp/repo" worktree remove --force "$tmp/stuck" >/dev/null 2>&1 || true
git -C "$tmp/repo" branch -D stuck >/dev/null 2>&1 || true

# #3373: prune stops caused by a timeout or spent budget are deferred (exit 0, deferred=, no Failures, nothing deleted);
# real lookup failures (and mixed timeout + real failure runs) still fail with exit 1.
mkdir -p "$tmp/agent-state"
mk_prune_branch() { # <name>: branch with its own commit, local and on origin
  git -C "$tmp/repo" show-ref --verify --quiet "refs/heads/$1" && return 0
  git -C "$tmp/repo" branch "$1" main
  git -C "$tmp/repo" checkout -q "$1"
  git -C "$tmp/repo" commit -qm "work on $1" --allow-empty
  git -C "$tmp/repo" checkout -q main
  git -C "$tmp/repo" push -qf origin "$1"
}
local_has() { git -C "$tmp/repo" show-ref --verify --quiet "refs/heads/$1"; }
origin_has() { git -C "$tmp/origin" show-ref --verify --quiet "refs/heads/$1"; }
prune_apply() { apply WRAP_UP_PRUNE_MIN_AGE=0 AGENT_STATE_DIR="$tmp/agent-state" "$@"; }

mk_prune_branch prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_GIT_SLEEP_MATCH='fetch --prune origin'; status=$?
check 'prune: timed out git fetch exits 0' test "$status" -eq 0
check 'prune: timed out git fetch has deferred= line' has 'deferred=' "$tmp/out"
check 'prune: timed out git fetch has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune: timed out git fetch deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=remote WRAP_UP_CALL_TIMEOUT=2 FAKE_PEER_ENVS=1 FAKE_PEER_WT_SLEEP=20; status=$?
check 'prune remote: timed out fleet worktree list exits 0' test "$status" -eq 0
check 'prune remote: timed out fleet worktree list has deferred= line' has 'deferred=' "$tmp/out"
check 'prune remote: timed out fleet worktree list has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune remote: timed out fleet worktree list deletes no origin branch' origin_has prune-victim

mk_prune_branch prune-victim
prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_OPEN_PR_SLEEP=20; status=$?
check 'prune: timed out open PR list exits 0' test "$status" -eq 0
check 'prune: timed out open PR list has deferred= line' has 'deferred=' "$tmp/out"
check 'prune: timed out open PR list has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune: timed out open PR list deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_WORKERS_SLEEP=20; status=$?
check 'prune: timed out worker inventory exits 0' test "$status" -eq 0
check 'prune: timed out worker inventory has deferred= line' has 'deferred=' "$tmp/out"
check 'prune: timed out worker inventory has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune: timed out worker inventory deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_TERMINALS_SLEEP=20; status=$?
check 'prune: timed out terminal inventory exits 0' test "$status" -eq 0
check 'prune: timed out terminal inventory has deferred= line' has 'deferred=' "$tmp/out"
check 'prune: timed out terminal inventory has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune: timed out terminal inventory deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_PROTECTED_SLEEP=20; status=$?
check 'prune: timed out branch protection lookup exits 0' test "$status" -eq 0
check 'prune: timed out branch protection lookup has deferred= line' has 'deferred=' "$tmp/out"
check 'prune: timed out branch protection lookup has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune: timed out branch protection lookup deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=local FAKE_GIT_FAIL='fetch --prune origin'; status=$?
check 'prune: immediate git fetch exit 1 still exits 1' test "$status" -eq 1
check 'prune: immediate git fetch exit 1 is listed in Failures' has 'Failures' "$tmp/out"
check 'prune: immediate git fetch exit 1 deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=remote FAKE_PEER_ENVS=1 FAKE_PEER_WT_JSON='{"ok":false}'; status=$?
check 'prune remote: paired host ok:false still exits 1' test "$status" -eq 1
check 'prune remote: paired host ok:false is listed in Failures' has 'Failures' "$tmp/out"
check 'prune remote: paired host ok:false deletes no origin branch' origin_has prune-victim

mk_prune_branch prune-victim
prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_GIT_SLEEP_MATCH='fetch --prune origin' FAKE_OPEN_PR_EXIT=1; status=$?
check 'prune: real open PR failure beside a git fetch timeout still exits 1' test "$status" -eq 1
check 'prune: real open PR failure beside a git fetch timeout is listed in Failures' has 'Failures' "$tmp/out"
check 'prune: real open PR failure beside a git fetch timeout deletes nothing' local_has prune-victim

prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_CALL_TIMEOUT=2 FAKE_GIT_SLEEP_MATCH='fetch --prune origin' FAKE_TERMINALS_BAD=1; status=$?
check 'prune: real terminal failure beside a git fetch timeout still exits 1' test "$status" -eq 1
check 'prune: real terminal failure beside a git fetch timeout is listed in Failures' has 'Failures' "$tmp/out"

prune_apply WRAP_UP_DAILY_PRUNE=local WRAP_UP_TOTAL_TIMEOUT=0; status=$?
check 'prune: spent time budget exits 0' test "$status" -eq 0
check 'prune: spent time budget has deferred= line' has 'deferred=' "$tmp/out"
check 'prune: spent time budget has no Failures line' lacks 'Failures' "$tmp/out"
check 'prune: spent time budget deletes nothing' local_has prune-victim

# The round: a fake child writes the ledger the way wrap-up does.
cat > "$tmp/child.sh" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_LEDGER:-}" ] || printf '%b\n' "$FAKE_LEDGER" >> "$WRAP_UP_ROUND_LEDGER"
exit "${FAKE_CODE:-0}"
FAKE
mkdir -p "$tmp/repo-a/.agents"; : > "$tmp/repo-a/.agents/head-checks.conf"
jq -n --arg a "$tmp/repo-a" '{ok:true,result:{repos:[{path:$a,kind:"git"}]}}' > "$tmp/repos.json"
log="$tmp/round.log"
round() { # [NAME=value...]
  rm -f "$log"
  env PATH="$tmp/bin:$PATH" WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_SCHEDULED_LOG="$log" WRAP_UP_ORCA_APP_BIN="$tmp/bin" WRAP_UP_EXTRA_BIN= \
    WRAP_UP_SCHEDULED_WRAP_UP="$tmp/child.sh" WRAP_UP_SCHEDULED_LOAD_CMD='echo 1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4' \
    BOARD_DONE_COORDINATOR_CONF="$tmp/none" FAKE_REPO_LIST="$tmp/repos.json" "$@" bash "$script" --scheduled >/dev/null 2>&1
}
streak="$tmp/state/wrap-up-scheduled.failures"

round FAKE_LEDGER='PR lookup\ttimed out'
check 'a deferred child makes an ok round' has 'round ok' "$log"
check 'the round line counts and names it' has 'deferred=1 (PR lookup: timed out)' "$log"
check 'a deferred round leaves no failure streak' test ! -e "$streak"

round FAKE_CODE=124
check 'a hung child killed past its grace still fails the round' has 'round failed' "$log"
check 'and counts on the streak' test "$(cat "$streak" 2>/dev/null)" = 1

round FAKE_CODE=1 FAKE_LEDGER='PR lookup\ttimed out'
check 'a failing child raises the streak' test "$(cat "$streak" 2>/dev/null)" = 2
check 'the failed line keeps the deferred count' has 'deferred=1' "$log"

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
