#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #2592: sync_checkouts, the git only step that opens wrap-up.sh --daily, against throwaway origin and clone pairs.
# Covers script/lib/sync-checkouts.sh (the changed test selector maps the library to this file).
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
wrap_up="$root/script/wrap-up.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@example.invalid
export WRAP_UP_STATE_DIR="$tmp/state" AGENT_STATE_DIR="$tmp/agent-state" BOARD_DONE_COORDINATOR_CONF="$tmp/coordinator.conf"
export WRAP_UP_DAILY_LOG="$tmp/round.log" WRAP_UP_SCHEDULED_CORES_CMD='echo 4' WRAP_UP_SCHEDULED_LOAD_WAIT=0 WRAP_UP_SCHEDULED_LOAD_RETRIES=0
mkdir -p "$HOME" "$tmp/bin"
# A fake orca that is not ready ends the round right after the sync.
printf '#!/bin/sh\necho "{}"\n' > "$tmp/bin/orca"
chmod +x "$tmp/bin/orca"
export WRAP_UP_ORCA_APP_BIN="$tmp/bin" WRAP_UP_EXTRA_BIN=
# A daily round that reaches its end cleans caches and prunes node versions: never let it reach the real tools.
for tool in brew bun asdf gh; do
  printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$tool"
  chmod +x "$tmp/bin/$tool"
done
export PATH="$tmp/bin:$PATH"
unset BUN_INSTALL BUN_INSTALL_CACHE_DIR HOMEBREW_CACHE WRAP_UP_ISSUE_REPO

pass=0 fail=0
check() {
  local desc=$1
  shift
  if "$@"; then pass=$((pass + 1)); echo "ok   $desc"; else fail=$((fail + 1)); echo "FAIL $desc"; fi
}
has() { grep -qF -- "$2" <<<"$1"; }
head_of() { git -C "$1" rev-parse HEAD; }
commit() { echo "$3" > "$1/$2"; git -C "$1" add "$2"; git -C "$1" commit -qm "$3"; }
# <name>: a bare origin, a writer clone and the checkout under test at $tmp/<name>, one commit behind.
pair() {
  git init -q --bare -b main "$tmp/$1.git"
  git clone -q "$tmp/$1.git" "$tmp/$1.writer" 2>/dev/null
  git -C "$tmp/$1.writer" checkout -q -b main 2>/dev/null
  commit "$tmp/$1.writer" file one
  git -C "$tmp/$1.writer" push -q origin main
  git clone -q "$tmp/$1.git" "$tmp/$1"
  commit "$tmp/$1.writer" file two
  git -C "$tmp/$1.writer" push -q origin main
}
reset_case() {
  rm -rf "$tmp"/agent-state* "$tmp"/managed* "$tmp/state" "$tmp/round.log"
  pair agent-state
  printf 'coordinator elsewhere\n' > "$tmp/coordinator.conf"
}
sync() { out=$(bash "$wrap_up" --sync-checkouts "$@" 2>&1); rc=$?; }
tip() { git -C "$tmp/$1.git" rev-parse main; }
state_has() { compgen -G "$tmp/state/agent-state-*.$1" >/dev/null; }

reset_case
sync
check 'peer behind is fast forwarded' test "$(head_of "$tmp/agent-state")" = "$(tip agent-state)"
check 'peer behind reports no deferral' test "$rc" -eq 0 -a ! -e "$tmp/state/agent-state-sync.rounds"

reset_case
echo local-edit > "$tmp/agent-state/file"
before=$(head_of "$tmp/agent-state")
sync
check 'dirty peer is not moved' test "$(head_of "$tmp/agent-state")" = "$before" -a "$(cat "$tmp/agent-state/file")" = local-edit
check 'dirty peer writes a patch and no bundle' eval 'state_has patch && ! state_has bundle'
check 'patch holds the edit' grep -qx '+local-edit' "$tmp"/state/agent-state-*.patch
check 'dirty peer is deferred' has "$out" 'deferred agent-state dirty (patch '
check 'first round is not stuck' test "$rc" -eq 0
sync
check 'second round in that state is stuck' test "$rc" -eq 1
git -C "$tmp/agent-state" checkout -q -- file
sync
check 'a clean round ends the streak' test "$rc" -eq 0 -a ! -e "$tmp/state/agent-state-sync.rounds"

reset_case
commit "$tmp/agent-state" local mine
before=$(head_of "$tmp/agent-state") origin_before=$(tip agent-state)
sync
check 'diverged peer is not moved' test "$(head_of "$tmp/agent-state")" = "$before"
check 'diverged peer never pushes' test "$(tip agent-state)" = "$origin_before"
check 'diverged peer is deferred' has "$out" 'deferred agent-state diverged (bundle '
git clone -q "$tmp/agent-state.git" "$tmp/agent-state.restore"
check 'bundle restores the local commit' git -C "$tmp/agent-state.restore" fetch -q "$(echo "$tmp"/state/agent-state-*.bundle)" HEAD
check 'bundle tip is the local commit' test "$(git -C "$tmp/agent-state.restore" rev-parse FETCH_HEAD)" = "$before"

reset_case
git -C "$tmp/agent-state" checkout -q -b side
sync
check 'clean checkout off main is deferred' has "$out" 'deferred agent-state off-main'

reset_case
echo new > "$tmp/agent-state/untracked"
sync
check 'untracked files do not block the fast forward' test "$(head_of "$tmp/agent-state")" = "$(tip agent-state)"

# #2992: origin/main starts tracking a path the peer already holds as an untracked file.
moved_dir="$tmp/state/agent-state-untracked-$(date +%Y-%m-%d)"
upstream_adds() { # <path>...
  local p
  for p in "$@"; do
    mkdir -p "$(dirname "$tmp/agent-state.writer/$p")"
    commit "$tmp/agent-state.writer" "$p" theirs
  done
  git -C "$tmp/agent-state.writer" push -q origin main
}
# [<path>...]: a peer holding the untracked file "plain", which origin/main now tracks along with each <path>.
collide() {
  reset_case
  echo mine > "$tmp/agent-state/plain"
  upstream_adds plain "$@"
  before=$(head_of "$tmp/agent-state")
}
# The move was refused: the file is still in the checkout, which stays behind and is deferred as before.
refused() {
  has "$out" 'deferred agent-state fast forward failed' && [ "$(cat "$tmp/agent-state/plain")" = mine ] \
    && [ "$(head_of "$tmp/agent-state")" = "$before" ]
}

reset_case
mkdir -p "$tmp/agent-state/dir" "$tmp/state"
echo mine > "$tmp/agent-state/blocker"
echo mine-deep > "$tmp/agent-state/dir/deep"
echo other > "$tmp/agent-state/untracked"
echo 1 > "$tmp/state/agent-state-sync.rounds"
upstream_adds blocker dir/deep
sync
check 'colliding untracked files are moved aside and the peer is fast forwarded' \
  test "$(head_of "$tmp/agent-state")" = "$(tip agent-state)" -a "$(cat "$tmp/agent-state/blocker")" = theirs
check 'moved files keep their content and relative path' \
  test "$(cat "$moved_dir/blocker" 2>/dev/null)" = mine -a "$(cat "$moved_dir/dir/deep" 2>/dev/null)" = mine-deep
check 'an untracked file that does not collide stays' test "$(cat "$tmp/agent-state/untracked")" = other -a ! -e "$moved_dir/untracked"
check 'each moved path is logged' eval 'has "$out" "moved untracked blocker" && has "$out" "moved untracked dir/deep"'
check 'the recovery ends the streak' test "$rc" -eq 0 -a ! -e "$tmp/state/agent-state-sync.rounds"

collide zlink
echo target > "$tmp/target"
ln -s "$tmp/target" "$tmp/agent-state/zlink"
sync
check 'an untracked symlink in the way refuses the move' refused
check 'the symlink and its target are untouched' test -L "$tmp/agent-state/zlink" -a "$(cat "$tmp/target")" = target
check 'a refused move saves nothing' test ! -e "$moved_dir"
sync
check 'a refused move counts toward the streak' test "$rc" -eq 1

collide
mkdir -p "$tmp/state"
echo keep > "$moved_dir"
sync
check 'a backup folder that cannot be made refuses the move' eval 'refused && [ "$(cat "$moved_dir")" = keep ]'

collide
mkdir -p "$tmp/state" "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$moved_dir"
sync
check 'a symlinked backup folder refuses the move' eval 'refused && [ -z "$(ls -A "$tmp/elsewhere")" ]'

collide
mkdir -p "$moved_dir"
echo earlier > "$moved_dir/plain"
sync
check 'a copy saved earlier is never overwritten' eval 'refused && [ "$(cat "$moved_dir/plain")" = earlier ]'

collide 'od"d'
echo mine > "$tmp/agent-state/od\"d"
sync
check 'a name git has to quote refuses the move' eval 'refused && [ "$(cat "$tmp/agent-state/od\"d")" = mine ]'

collide
echo local-edit > "$tmp/agent-state/file"
sync
check 'a dirty peer keeps its untracked file' \
  eval 'has "$out" "deferred agent-state dirty (patch " && [ "$(cat "$tmp/agent-state/plain")" = mine ] && [ ! -e "$moved_dir" ]'

collide
commit "$tmp/agent-state" local mine
sync
check 'a diverged peer keeps its untracked file' \
  eval 'has "$out" "deferred agent-state diverged (bundle " && [ "$(cat "$tmp/agent-state/plain")" = mine ] && [ ! -e "$moved_dir" ]'

collide
git -C "$tmp/agent-state" fetch -q origin main
sync --dry-run
check 'dry run moves no untracked file' test "$(cat "$tmp/agent-state/plain")" = mine -a ! -e "$moved_dir"

reset_case
printf 'coordinator %s\n' "$(hostname -s 2>/dev/null || uname -n | cut -d. -f1)" > "$tmp/coordinator.conf"
before=$(head_of "$tmp/agent-state")
sync
check 'coordinator skips agent-state' test "$(head_of "$tmp/agent-state")" = "$before"
check 'coordinator says so' has "$out" 'coordinator, skipped'

reset_case
pair managed-clean
pair managed-dirty
pair managed-side
echo edit > "$tmp/managed-dirty/file"
git -C "$tmp/managed-side" checkout -q -b side
printf 'prune-repo %s\n' "$tmp/managed-clean" "$tmp/managed-dirty" "$tmp/managed-side" >> "$tmp/coordinator.conf"
dirty_before=$(head_of "$tmp/managed-dirty") side_before=$(head_of "$tmp/managed-side") agent_before=$(head_of "$tmp/agent-state")
sync --dry-run
check 'dry run moves nothing' test "$(head_of "$tmp/agent-state")" = "$agent_before" -a "$(head_of "$tmp/managed-clean")" != "$(tip managed-clean)"
sync
check 'clean managed main is fast forwarded' test "$(head_of "$tmp/managed-clean")" = "$(tip managed-clean)"
check 'dirty managed main is kept' test "$(head_of "$tmp/managed-dirty")" = "$dirty_before" -a "$(cat "$tmp/managed-dirty/file")" = edit
check 'managed checkout off main is kept' test "$(head_of "$tmp/managed-side")" = "$side_before"
check 'kept checkouts are reported' has "$out" 'kept main managed-dirty (not on main or dirty)'

# The daily round: the sync runs even when load or Orca ends the round, and two stuck rounds count a failure.
reset_case
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 99' WRAP_UP_LOW_DISK_GB=0
bash "$wrap_up" --daily >/dev/null 2>&1
check 'daily round syncs before the Orca and load checks' test "$(head_of "$tmp/agent-state")" = "$(tip agent-state)"

reset_case
echo local-edit > "$tmp/agent-state/file"
bash "$wrap_up" --daily >/dev/null 2>&1
check 'round log carries the deferral' grep -q 'sync: deferred agent-state dirty (patch ' "$tmp/round.log"
check 'one round adds no failure streak' test ! -e "$tmp/state/wrap-up-daily.failures"
bash "$wrap_up" --daily >/dev/null 2>&1
check 'two rounds add to the failure streak' test "$(cat "$tmp/state/wrap-up-daily.failures" 2>/dev/null)" = 1

# A round that reaches its end: one deferral in the result line, and only a listed repo child is told the pull is done.
reset_case
echo local-edit > "$tmp/agent-state/file"
pair managed-listed
pair managed-other
for r in managed-listed managed-other; do mkdir -p "$tmp/$r/.agents"; touch "$tmp/$r/.agents/head-checks.conf"; done
printf 'prune-repo %s\n' "$tmp/managed-listed" >> "$tmp/coordinator.conf"
jq -n --arg a "$tmp/managed-listed" --arg b "$tmp/managed-other" '{ok:true,result:{repos:[{path:$a,kind:"git"},{path:$b,kind:"git"}]}}' > "$tmp/repos.json"
cat > "$tmp/bin/orca" <<FAKE
#!/bin/sh
case "\$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') cat "$tmp/repos.json" ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
cat > "$tmp/child.sh" <<FAKE
#!/bin/sh
echo "\$3 synced=\${WRAP_UP_MAIN_SYNCED:-0}" >> "$tmp/children"
FAKE
printf '#!/bin/sh\nexit 0\n' > "$tmp/noop.sh"
chmod +x "$tmp/noop.sh"
WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_WRAP_UP="$tmp/child.sh" WRAP_UP_WEEKLY_CLEAN="$tmp/noop.sh" \
  WRAP_UP_NEXT_PRUNE="$tmp/noop.sh" WRAP_UP_WORKSPACES_ROOT="$tmp/none" bash "$wrap_up" --daily >/dev/null 2>&1
line=$(grep 'round ok' "$tmp/round.log")
check 'result line carries the deferral once' test "$(grep -o 'deferred agent-state dirty' <<<"$line" | wc -l | tr -d ' ')" = 1
check 'listed repo child skips the pull' grep -qx "$tmp/managed-listed synced=1" "$tmp/children"
check 'unlisted repo child still pulls' grep -qx "$tmp/managed-other synced=0" "$tmp/children"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
