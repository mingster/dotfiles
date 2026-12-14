#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #2590: a scheduled round that spends its worktree budget leaves a cursor at the worktree it stopped on, and the next
# round starts there, so the worktrees at the end of the list are reached. The main checkout is always handled first.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d); tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}'; exit 0 ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}'; exit 0 ;;
esac
echo '[]'
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'environment list --json') echo '{"ok":true,"result":{"environments":[]}}' ;;
  'orchestration run-list '*) echo '{"ok":true,"result":{"runs":[],"page":{"hasMore":false}}}' ;;
  *) echo '{"ok":true,"result":{"workers":[],"worktrees":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/lsof"
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" HOME="$tmp/home"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export WRAP_UP_SCRATCH_ROOT="$tmp/scratch" WRAP_UP_LOOSE_ROOT="$tmp/loose" WRAP_UP_CLONE_ROOT="$tmp/clones"
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_SCHEDULED_CHILD=1 WRAP_UP_SKIP_HOST_WIDE=1 WRAP_UP_RECENT_MIN=0
export WRAP_UP_ARCHIVE_DIR="$tmp/archive" WRAP_UP_WT_ARCHIVE_ROOT="$tmp/wt-archive"
git init -q --bare "$tmp/origin"
git init -q -b main "$tmp/repo"
git -C "$tmp/repo" config user.email test@example.invalid
git -C "$tmp/repo" config user.name Test
git -C "$tmp/repo" commit -qm initial --allow-empty
git -C "$tmp/repo" remote add origin "$tmp/origin"
git -C "$tmp/repo" push -qu origin main
for n in a b c; do
  git -C "$tmp/repo" worktree add -q -b "cursor-$n" "$tmp/wts/$n" main
  git -C "$tmp/repo" push -q origin "cursor-$n"
  touch -t 202601010000 "$(git -C "$tmp/wts/$n" rev-parse --absolute-git-dir)/HEAD"
done
cd "$tmp/repo"
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); fi; }
# Worktree paths in the order the walk sees them: main first, then the rest as git lists them.
paths=()
while IFS= read -r p; do paths+=("$(cd "$p" && pwd -P)"); done < <(git -C "$tmp/repo" worktree list --porcelain | sed -n 's/^worktree //p')
main_wt=${paths[0]}; first=${paths[1]}; second=${paths[2]}
cursor_file=$WRAP_UP_STATE_DIR/wrap-up-worktree-cursor.${main_wt//\//_}
# The walk order the run reports: every worktree line names its path, the first one named is the first one visited.
visited_order() { grep -o "$tmp/wts/[a-z]" "$1" | awk '!seen[$0]++'; }

# 1. Budget spent from the start: the walk stops at the first worktree and saves it.
rm -rf "$WRAP_UP_STATE_DIR"
WRAP_UP_WORKTREE_BUDGET=0 bash "$root/script/wrap-up.sh" --apply > "$tmp/out1" 2>&1 || true
check 'a spent budget saves a cursor' test -s "$cursor_file"
check 'the cursor names the first worktree the walk stopped on' test "$(cat "$cursor_file")" = "$first"

# 2. The next round resumes at the saved worktree and walks the rest from there.
printf '%s\n' "$second" > "$cursor_file"
WRAP_UP_WORKTREE_BUDGET=0 bash "$root/script/wrap-up.sh" --apply > "$tmp/out2" 2>&1 || true
check 'the next round starts at the saved worktree' test "$(visited_order "$tmp/out2" | head -1)" = "$tmp/wts/${second##*/}"
check 'the cursor stays on the worktree the budget stopped on' test "$(cat "$cursor_file")" = "$second"

# 3. A cursor for a worktree that no longer exists starts the walk from the top.
printf '%s\n' "$tmp/wts/gone" > "$cursor_file"
WRAP_UP_WORKTREE_BUDGET=0 bash "$root/script/wrap-up.sh" --apply > "$tmp/out3" 2>&1 || true
check 'a stale cursor starts from the first worktree' test "$(cat "$cursor_file")" = "$first"

# 4. Unlimited budget: the walk resumes at the cursor, wraps to the top, and clears the cursor when it finishes.
printf '%s\n' "$second" > "$cursor_file"
bash "$root/script/wrap-up.sh" --apply > "$tmp/out4" 2>&1 || true
check 'a finished walk starts at the saved worktree' test "$(visited_order "$tmp/out4" | head -1)" = "$tmp/wts/${second##*/}"
check 'a finished walk visits the worktrees before the cursor too' test "$(visited_order "$tmp/out4" | wc -l | tr -d ' ')" -eq 3
check 'a finished walk clears the cursor' test ! -s "$cursor_file"

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
