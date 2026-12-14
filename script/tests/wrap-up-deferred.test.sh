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
  'api --paginate '*) echo '[]' ;;
  *) [ -z "${FAKE_PR_EXIT:-}" ] || exit "$FAKE_PR_EXIT"; [ -z "${FAKE_PR_SLEEP:-}" ] || exec sleep "$FAKE_PR_SLEEP"; echo '[]' ;;
esac
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') cat "$FAKE_REPO_LIST" ;;
  'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
  'terminal list'*) [ -z "${FAKE_TERMINALS_BAD:-}" ] || { echo '{"ok":false}'; exit 0; }; echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'environment list'*) [ -z "${FAKE_ENV_SLEEP:-}" ] || exec sleep "$FAKE_ENV_SLEEP"; echo '{"ok":true,"result":{"environments":[]}}' ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[]}}' ;;
  *) echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
REAL_GIT=$(command -v git); export REAL_GIT
cat > "$tmp/gitshim/git" <<'FAKE'
#!/usr/bin/env bash
case "$*" in *"${FAKE_GIT_FAIL:-no-such-call}"*) echo 'fatal: simulated failure' >&2; exit 1 ;; esac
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
