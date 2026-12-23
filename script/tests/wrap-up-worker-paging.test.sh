#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #2864: worker-list paging in a wrap-up round. A state whose rows end exactly on a page boundary is a whole list, a read
# that fails once is retried, and a read that keeps failing names its page and reason and keeps every worktree.
# Disposable repo; fake orca, gh and lsof only.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d); tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}' ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}' ;;
  *) echo '[]' ;;
esac
FAKE
# Pages like current Orca: nextCursor is top level and absent on the last page, however full that page is.
# FAKE_ROWS retained rows. FAKE_BAD=<kind> spoils the page at cursor 100 for the first FAKE_BAD_TIMES reads.
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}'; exit ;;
  'environment list --json') echo '{"ok":true,"result":{"environments":[]}}'; exit ;;
  'orchestration run-list '*) echo '{"ok":true,"result":{"runs":[]}}'; exit ;;
  'orchestration worker-list '*) ;;
  *) echo '{"ok":true,"result":{"worktrees":[]}}'; exit ;;
esac
echo "$*" >> "$FAKE_DIR/calls"
state='' cursor=0 limit=100
while [ $# -gt 0 ]; do
  case "$1" in --terminal-state) state=$2; shift ;; --cursor) cursor=$2; shift ;; --limit) limit=$2; shift ;; esac
  shift
done
rows=0; [ "$state" != retained ] || rows=${FAKE_ROWS:-0}
if [ "$state" = retained ] && [ "$cursor" = 100 ] && [ -n "${FAKE_BAD:-}" ]; then
  echo x >> "$FAKE_DIR/bad"
  if [ "$(wc -l < "$FAKE_DIR/bad")" -le "${FAKE_BAD_TIMES:-99}" ]; then
    case "$FAKE_BAD" in
      error) echo '{"ok":false,"error":{"code":"runtime_busy","message":"database is locked"}}'; exit 1 ;;
      silent) echo 'socket closed' >&2; exit 1 ;;
      scope) echo '{"ok":true,"result":{"workers":[],"scope":{"source":"bound"}}}'; exit ;;
      shape) echo '{"ok":true,"result":{"workers":[],"truncated":true,"scope":{"source":"all"}}}'; exit ;;
    esac
  fi
fi
jq -nc --argjson rows "$rows" --argjson from "$cursor" --argjson limit "$limit" --arg nocursor "${FAKE_NO_CURSOR:-}" '
  ([$from + $limit, $rows] | min) as $to
  | {ok: true, result: ({scope: {source: "all"}, workers: [range($from; $to) | {dispatchId: "d\(.)", state: "succeeded", liveness: "exited"}]}
      + (if $to < $rows and $nocursor == "" then {nextCursor: "\($to)"} else {} end))}'
FAKE
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/lsof"
chmod +x "$tmp/bin/"*
export FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" HOME="$tmp/home" ORCA_TERMINAL_HANDLE=t-own
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" WRAP_UP_CLONE_ROOT="$tmp/no-clones"
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_EXTRA_BIN='' WORKER_PANE_CLOSE="$tmp/no-pane-close" WRAP_UP_PAGE_RETRY_WAIT=0
git init -q --bare "$tmp/origin"
git init -q -b main "$tmp/repo"
git -C "$tmp/repo" -c user.name=T -c user.email=t@example.invalid commit -qm initial --allow-empty
git -C "$tmp/repo" remote add origin "$tmp/origin"
git -C "$tmp/repo" push -qu origin main

passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); cat "$tmp/output"; fi; }
said() { grep -Fq -- "$1" "$tmp/output"; }
not_said() { ! said "$1"; }
bad_reads() { wc -l < "$tmp/bad" | tr -d ' '; }
# A merged, clean worktree: it goes when the worker list is whole and stays when it is not.
round() {
  [ -d "$tmp/wt" ] || git -C "$tmp/repo" worktree add -q -B merged "$tmp/wt" main
  find "$tmp/wt" "$tmp/repo/.git/worktrees/wt" -exec touch -t 202601010000 {} +
  : > "$tmp/bad"; : > "$tmp/calls"
  bash "$root/script/wrap-up.sh" --worktrees-only --apply --repo "$tmp/repo" > "$tmp/output" 2>&1 || true
}

for rows in 0 36 100 136 200 300; do
  FAKE_ROWS=$rows round
  check "$rows rows are read to the end" not_said 'worker-list paging incomplete'
  check "$rows rows let the merged worktree go" test ! -d "$tmp/wt"
done
# An Orca that cuts a list without a cursor gives the same full page. Nothing proves its end, so everything stays.
FAKE_ROWS=250 FAKE_NO_CURSOR=1 round
check 'a full page that proves no end keeps the worktree' test -d "$tmp/wt"
check 'and names the page and the reason' said 'worker-list read failed on local (state=retained page=1): full page without a cursor'

for bad in error silent shape; do
  FAKE_ROWS=136 FAKE_BAD=$bad FAKE_BAD_TIMES=2 round
  check "a page that fails twice ($bad) is read on the third try" test ! -d "$tmp/wt"
  check "the failed tries are logged ($bad)" said '(state=retained page=2, try 2 of 3)'
  FAKE_ROWS=136 FAKE_BAD=$bad round
  check "a page that keeps failing ($bad) keeps the worktree" test -d "$tmp/wt"
  # The terminal step and the worktree step each read the list.
  check "a page that keeps failing ($bad) is tried 3 times per read" test "$(bad_reads)" -eq 6
done
FAKE_ROWS=136 FAKE_BAD=scope round
check 'a page of one Run only keeps the worktree' test -d "$tmp/wt"
check 'and is not asked for again' test "$(bad_reads)" -eq 2
FAKE_ROWS=136 FAKE_BAD=error round
check 'an Orca error is named' said '(state=retained page=2, try 3 of 3): runtime_busy: database is locked'
FAKE_ROWS=136 FAKE_BAD=silent round
check 'an error with no answer names what the CLI said' said 'try 3 of 3): socket closed'
FAKE_ROWS=136 FAKE_BAD=shape round
check 'a page that is not whole says why' said 'truncated=true'

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
