#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #2625: the daily round runs bin/git_clear.sh in every git repo Orca lists. A live worker stops it, a second worktree gets a
# gentler gc, a dry run and a --scheduled round run nothing, and the commits named in the prune's restore log survive it.
# Disposable repos; fake orca, gh, brew, bun and cleaners only. git is real, behind a wrapper that logs gc and remote prune.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
# A detached weekly cleanup can still write here, so a failed remove is retried, never fatal.
trap 'for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT
mkdir -p "$tmp/bin" "$tmp/home/Library/Logs" "$tmp/state" "$tmp/agent-state/branch-prune"
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') cat "$FAKE_DIR/repos.json" ;;
  'orchestration worker-list '*)
    if [ -n "${FAKE_WORKERS_FAIL:-}" ]; then
      echo x >> "$FAKE_DIR/worker-fails"
      if [ "$(wc -l < "$FAKE_DIR/worker-fails")" -le "$FAKE_WORKERS_FAIL" ]; then echo '{"ok":false,"error":{"code":"runtime_busy","message":"database is locked"}}'; exit 1; fi
    fi
    sleep "${FAKE_WORKERS_SLEEP:-0}"
    state='' cursor=''
    while [ $# -gt 0 ]; do case "$1" in --terminal-state) state=$2; shift ;; --cursor) cursor=$2; shift ;; esac; shift; done
    # The unfiltered list stands for its newest page: it never shows the rows below, which only a filter finds.
    f="$FAKE_DIR/workers-${state:-newest}${cursor:+-$cursor}.json"
    if [ -f "$f" ]; then cat "$f"; else echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}'; fi ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
for tool in brew bun gh; do printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/$tool"; done
cat > "$tmp/bin/git" <<FAKE
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in 'gc '*|'remote prune') printf '%s: git %s\n' "\$(pwd -P)" "\$*" >> "$tmp/git.log"; [ "\${1:-}" != gc ] || [ -z "\${FAKE_GC_RC:-}" ] || exit "\$FAKE_GC_RC" ;; esac
exec $(printf %q "$(command -v git)") "\$@"
FAKE
printf '#!/usr/bin/env bash\necho "child ${@: -1}" >> "$FAKE_DIR/order"\n' > "$tmp/child.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/noop.sh"
# The stand-in for bin/git_clear.sh logs the repo it runs in.
printf '#!/usr/bin/env bash\necho "clear $(pwd -P)" >> "$FAKE_DIR/order"\nsleep "${FAKE_CLEAR_SLEEP:-0}"\n' > "$tmp/clear.sh"
chmod +x "$tmp/bin/"* "$tmp/"*.sh
export FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" HOME="$tmp/home" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_DAILY_LOG="$tmp/round.log" WRAP_UP_SCHEDULED_LOG="$tmp/scheduled.log"
export WRAP_UP_EXTRA_BIN='' WRAP_UP_ORCA_APP_BIN="$tmp/no-app" WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces" AGENT_STATE_DIR="$tmp/agent-state"
export WRAP_UP_PAGE_RETRY_WAIT=0
export WRAP_UP_LOW_DISK_GB=0 WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
export WRAP_UP_SCHEDULED_WRAP_UP="$tmp/child.sh" WRAP_UP_NEXT_PRUNE="$tmp/noop.sh" WRAP_UP_WEEKLY_CLEAN="$tmp/noop.sh"

g() { local r=$1; shift; git -C "$tmp/$r" -c user.name=Test -c user.email=test@example.invalid "$@"; }
git init -q --bare -b main "$tmp/origin"
for r in conf plain; do
  git init -q -b main "$tmp/$r"
  g "$r" commit -qm "first in $r" --allow-empty
  g "$r" remote add origin "$tmp/origin"
done
g conf push -q origin main
mkdir -p "$tmp/conf/.agents"; : > "$tmp/conf/.agents/head-checks.conf"
list_repos() { printf '%s\n' "$@" | jq -R '{path: ., kind: "git"}' | jq -s '{ok:true,result:{repos:(. + [{path:"/nowhere/folder",kind:"folder"}])}}' > "$tmp/repos.json"; }
list_repos "$tmp/conf" "$tmp/plain"
worker() { # <file suffix> <path> [extra jq]: one live worker in that list
  jq -n --arg p "$2" '{ok:true,result:{scope:{source:"all"},workers:[{dispatchId:"d1",state:"ready",liveness:"live",workspace:("id::" + $p)}]}} | '"${3:-.}" > "$tmp/workers-$1.json"
}
no_workers() { rm -f "$tmp"/workers-*.json; }

passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); cat "$tmp/output" "$tmp/round.log" "$tmp/order" "$tmp/git.log" "$tmp/round-detail.log" 2>/dev/null || true; fi; }
wrap() { : > "$tmp/order"; : > "$tmp/git.log"; : > "$tmp/round.log"; : > "$tmp/round-detail.log"; rm -f "$tmp/state/"*.failures; rc=0; bash "$root/script/wrap-up.sh" "$@" > "$tmp/output" 2>&1 || rc=$?; }
in_order() { grep -Fqx -- "$1" "$tmp/order"; }
not_cleared() { ! grep -Fqx -- "clear $tmp/$1" "$tmp/order" && ! grep -Fq -- "$tmp/$1: git" "$tmp/git.log"; }
git_ran() { grep -Fqx -- "$1" "$tmp/git.log"; }
detail_has() { grep -Fq -- "$1" "$tmp/round-detail.log"; }
round_has() { grep -E 'round (ok|failed)' "$tmp/round.log" | grep -Fq -- "$1"; }
has_commit() { git -C "$tmp/$1" cat-file -e "$2" 2>/dev/null; }
lacks_commit() { ! has_commit "$@"; }
export WRAP_UP_GIT_CLEAR="$tmp/clear.sh"

wrap --daily
check 'a repo with head-checks.conf is cleared' in_order "clear $tmp/conf"
check 'a repo without head-checks.conf is cleared too' in_order "clear $tmp/plain"
check 'the clear runs after the worktree cleanup' test "$(head -n1 "$tmp/order")" = "child $tmp/conf"
check 'only the two git repos are cleared' test "$(grep -c '^clear' "$tmp/order")" -eq 2
check 'the round line counts them' round_has 'git_clear=2/2'
check 'the round is ok' test "$rc" -eq 0

wrap --scheduled
check 'a --scheduled round still runs the repo child' in_order "child $tmp/conf"
check 'a --scheduled round clears nothing' bash -c '! grep -q "^clear" "$1" && ! test -s "$2"' _ "$tmp/order" "$tmp/git.log"

wrap --daily --dry-run
check 'a dry run clears nothing' bash -c '! grep -q "^clear" "$1" && ! test -s "$2"' _ "$tmp/order" "$tmp/git.log"
check 'a dry run lists the clear' grep -Fqx -- "[dry-run] git clear $tmp/plain: git_clear.sh" "$tmp/output"

# Live workers. Each list that can hold one is read, and only the worker's own repo is skipped.
for state in newest active retained release_unknown; do
  no_workers; worker "$state" "$tmp/plain"
  wrap --daily
  check "a live worker ($state) stops the clear in its repo" not_cleared plain
  check "a live worker ($state) is named in the daily log" detail_has "Skip git clear $tmp/plain: live worker in $tmp/plain"
  check "a live worker ($state) leaves the other repo to be cleared" in_order "clear $tmp/conf"
done
no_workers; worker retained "$tmp/elsewhere" '.result.nextCursor = "two"'; worker retained-two "$tmp/plain"
wrap --daily
check 'a live worker on a later page stops the clear' not_cleared plain
no_workers; worker active "$tmp/plain" '.result.workers[0].state = "succeeded"'
wrap --daily
check 'an ended worker does not stop the clear' in_order "clear $tmp/plain"
no_workers; worker active '' '.result.workers[0] |= del(.workspace)'
wrap --daily
check 'a live worker with no path stops every clear' bash -c '! grep -q "^clear" "$1"' _ "$tmp/order"
no_workers
FAKE_WORKERS_FAIL=2 wrap --daily
check 'a worker list that fails twice is read on the third try' in_order "clear $tmp/conf"
rm -f "$tmp/worker-fails"
FAKE_WORKERS_FAIL=999 wrap --daily
check 'an unreadable worker list stops every clear' bash -c '! grep -q "^clear" "$1" && ! test -s "$2"' _ "$tmp/order" "$tmp/git.log"
check 'an unreadable worker list is logged' detail_has "Skip git clear $tmp/conf: live worker list unreadable"
check 'the failing page and its reason are logged' detail_has 'worker-list read failed on local (state=newest page=1, try 3 of 3): runtime_busy: database is locked'
check 'it is tried 3 times for each repo' test "$(wc -l < "$tmp/worker-fails" | tr -d ' ')" -eq 6
worker active "$tmp/elsewhere" '.result.scope.source = "bound"'
wrap --daily
check 'a list of one Run only stops every clear' bash -c '! grep -q "^clear" "$1"' _ "$tmp/order"
worker active "$tmp/elsewhere" 'del(.result.scope)'
wrap --daily
check 'a list that does not name its scope stops every clear' bash -c '! grep -q "^clear" "$1"' _ "$tmp/order"
no_workers

# A second worktree.
g conf worktree add -q -b side "$tmp/conf-side" main
wrap --daily --dry-run
check 'a dry run with a second worktree runs no gc' bash -c '! test -s "$1"' _ "$tmp/git.log"
wrap --daily
check 'a second worktree keeps git_clear.sh away' bash -c '! grep -Fqx "$1" "$2"' _ "clear $tmp/conf" "$tmp/order"
check 'a second worktree gets the gentler gc' git_ran "$tmp/conf: git gc --prune=1.day.ago"
check 'a second worktree gets the origin prune' git_ran "$tmp/conf: git remote prune origin"
check 'a second worktree never gets --prune=now' bash -c '! grep -Fq -- "--prune=now" "$1"' _ "$tmp/git.log"
worker active "$tmp/conf-side"
wrap --daily
check 'a live worker in the second worktree stops the gentler gc too' not_cleared conf
no_workers
FAKE_GC_RC=3 wrap --daily
check 'a failed gc fails the round' round_has "git clear $tmp/conf exit 3"
g conf worktree remove "$tmp/conf-side"

# Time.
FAKE_CLEAR_SLEEP=30 WRAP_UP_GIT_CLEAR_LIMIT=10 wrap --daily
check 'a clear out of time is deferred' round_has "git clear $tmp/conf: timed out"
check 'a clear out of time does not fail the round' test "$rc" -eq 0
WRAP_UP_SCHEDULED_ROUND_LIMIT=15 wrap --daily
check 'a spent round budget skips the clear' not_cleared conf
check 'a spent round budget is logged' detail_has "Skip git clear $tmp/conf: round budget spent"
FAKE_WORKERS_SLEEP=20 WRAP_UP_SCHEDULED_ROUND_LIMIT=30 wrap --daily
check 'a slow worker list stays inside the round budget' test "$(sed -n 's/.*round ok: repos=1 seconds=\([0-9]*\).*/\1/p' "$tmp/round.log")" -le 35
check 'a slow worker list stops the clear' bash -c '! grep -q "^clear" "$1"' _ "$tmp/order"

# The real bin/git_clear.sh. Two branches were deleted: one is in the restore log, the other is in no log.
unset WRAP_UP_GIT_CLEAR
for b in logged unlogged; do
  g plain checkout -q -b "$b" main
  g plain commit -qm "work on $b" --allow-empty
done
logged=$(g plain rev-parse logged); unlogged=$(g plain rev-parse unlogged)
g plain checkout -q main
g plain branch -q -D logged unlogged
g plain reflog expire --expire=now --all
# The gc keeps objects of the last hour, so the deleted work is made older, then a commit is written as a worker would do now.
age() { find "$tmp/plain/.git/objects" -type f -exec touch -t 202601010000 {} +; }
age
fresh=$(g plain commit-tree -m 'being written' "$(g plain rev-parse 'main^{tree}')")
log="$tmp/agent-state/branch-prune/2026-12-16.log"
printf 'time\thost\t%s\tlocal\tlogged\t%s\n' "$tmp/plain" "$logged" > "$log"
wrap --daily
check 'the real script runs the aggressive gc with an hour of grace' git_ran "$tmp/plain: git gc --prune=1.hour.ago --aggressive"
check 'a round never runs --prune=now' bash -c '! grep -Fq -- "--prune=now" "$1"' _ "$tmp/git.log"
check 'an object written just now survives' has_commit plain "$fresh"
check 'the real script prunes origin' git_ran "$tmp/plain: git remote prune origin"
check 'a commit in the restore log survives' has_commit plain "$logged"
check 'a commit in no log goes' lacks_commit plain "$unlogged"
check 'a commit of another repo gets no ref' test -z "$(git -C "$tmp/conf" for-each-ref refs/wrap-up-restore)"
wrap --daily
check 'a second round keeps it and stays ok' has_commit plain "$logged"
check 'the second round is ok' test "$rc" -eq 0
FAKE_GC_RC=3 wrap --daily
check 'a failed aggressive gc is not hidden by the origin prune' round_has "git clear $tmp/plain exit 3"
rm -f "$log"; age
wrap --daily
check 'the commit goes once its log is gone' lacks_commit plain "$logged"
check 'and so does its ref' test -z "$(git -C "$tmp/plain" for-each-ref refs/wrap-up-restore)"

# Run by hand, the script still drops everything at once.
: > "$tmp/git.log"
(cd "$tmp/plain" && bash "$root/bin/git_clear.sh") > "$tmp/output" 2>&1
check 'a run by hand keeps --prune=now' git_ran "$tmp/plain: git gc --prune=now --aggressive"

# The restore refs cannot be written: no gc.
printf 'time\thost\t%s\tlocal\tmain\t%s\n' "$tmp/plain" "$(g plain rev-parse main)" > "$log"
rm -rf "$tmp/plain/.git/refs/wrap-up-restore"; : > "$tmp/plain/.git/refs/wrap-up-restore"
wrap --daily
check 'no gc when the restore refs cannot be written' not_cleared plain
check 'and the round fails' round_has "git clear $tmp/plain: restore refs failed"
rm -f "$tmp/plain/.git/refs/wrap-up-restore" "$log"

# Repos that are not what the list says.
g plain remote remove origin
list_repos "$tmp/missing" "$tmp/plain"
wrap --daily
check 'a listed path that is gone is skipped' detail_has "Skip git clear $tmp/missing: not a readable git repo"
check 'a repo with no origin still gets its gc' git_ran "$tmp/plain: git gc --prune=1.hour.ago --aggressive"
check 'neither fails the round' test "$rc" -eq 0
FAKE_GC_RC=3 wrap --daily
check 'a failed gc in a repo with no origin fails the round' round_has "git clear $tmp/plain exit 3"

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
