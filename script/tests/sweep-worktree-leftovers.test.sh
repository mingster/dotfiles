#!/usr/bin/env bash
# Unregistered worktree leftovers and Orca trash cleanup (#2363), run through the public wrap-up CLI.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
cleanup() { chmod u+rwx "$tmp"/workspaces/proj/aaa-* "$tmp"/workspaces/proj/reg-broken 2>/dev/null || true; chmod -R u+w "$tmp" 2>/dev/null || true; rm -rf "$tmp"; }
trap cleanup EXIT

export HOME="$tmp/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 WRAP_UP_RECENT_MIN=0
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" WRAP_UP_CLONE_ROOT="$tmp/no-clones"
export WRAP_UP_ORCA_APP_BIN="$tmp/no-app" WRAP_UP_STATE_DIR="$tmp/state" FAKE_DIR="$tmp/fake"
export WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces"
mkdir -p "$tmp/bin" "$HOME" "$FAKE_DIR" "$WRAP_UP_WORKSPACES_ROOT/proj" "$tmp/outside"

cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}'; exit 0 ;;
  *) echo '[]'; exit 0 ;;
esac
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'worktree list --json') cat "$FAKE_DIR/wts.json" ;;
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'orchestration worker-list'*) echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
  'worktree rm --worktree id:'*) echo "$*" >> "$FAKE_DIR/rm.log" ;;
  *) echo '{"ok":true,"result":{"workers":[],"terminals":[],"runs":[],"environments":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca"
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own

fail() {
  echo "FAIL sweep-worktree-leftovers: $1"
  tail -40 "$tmp/out" "$tmp/err" 2>/dev/null || true
  exit 1
}
has() { grep -Fxq -- "$1" "$tmp/out" || fail "missing stdout line: $1"; }
stamp_min() { perl -MPOSIX -e 'print strftime("%Y%m%d%H%M", localtime(time - $ARGV[0] * 60))' "$1"; }
age_tree() { local p=$1 mins=$2; chmod -R u+w "$p"; find "$p" -exec touch -h -t "$(stamp_min "$mins")" {} +; }

repo="$WRAP_UP_WORKSPACES_ROOT/proj/main-repo"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
echo init > "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -qm initial
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main

# Shared read-only store outside workspaces root (must never be touched or made writable).
store="$tmp/outside/store/pkg"
mkdir -p "$store"
echo 'module.exports = 1' > "$store/index.js"
chmod a-w "$store" "$tmp/outside/store"

# Helper: build an unregistered leftover directory with a broken .git file and read-only store temp folder.
mk_leftover() { # <dir> <tmp-id> [with-store-link]
  local d=$1 tid=$2 link=${3:-0}
  mkdir -p "$d/web/.node_modules.store-tmp.$tid/pkg"
  printf 'gitdir: %s/.git/worktrees/%s\n' "$repo" "$(basename "$d")" > "$d/.git"
  echo 'x' > "$d/web/.node_modules.store-tmp.$tid/pkg/index.js"
  if [ "$link" = 1 ]; then ln -s "$tmp/outside/store" "$d/web/node_modules"; fi
  chmod a-w "$d/web/.node_modules.store-tmp.$tid/pkg" "$d/web/.node_modules.store-tmp.$tid"
}

# 1. Unregistered leftover (in Orca list) with .git file, node_modules link, and read-only store-tmp folder.
lo_ro="$WRAP_UP_WORKSPACES_ROOT/proj/leftover-ro"
mk_leftover "$lo_ro" 46202 1

# Unregistered leftover on disk only (Orca record already gone).
lo_disk="$WRAP_UP_WORKSPACES_ROOT/proj/leftover-disk"
mk_leftover "$lo_disk" 46203 0

# 2. Unregistered leftover holding another file (must be kept).
lo_files="$WRAP_UP_WORKSPACES_ROOT/proj/leftover-files"
mk_leftover "$lo_files" 46204 0
echo 'keep me' > "$lo_files/web/notes.txt"

# 3. Orca trash: old (> 1 hour) vs new (< 1 hour) vs mixed (old dir with one new file).
trash_old="$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-old-1111"
mkdir -p "$trash_old/web/.node_modules.store-tmp.33214/pkg"
echo 'old' > "$trash_old/web/.node_modules.store-tmp.33214/pkg/index.js"
# Symlink inside trash pointing to a read-only target outside workspaces root.
trash_escape_target="$tmp/outside/trash-escape-target"
mkdir -p "$trash_escape_target"
echo 'safe' > "$trash_escape_target/keep.txt"
chmod a-w "$trash_escape_target"
ln -s "$trash_escape_target" "$trash_old/escape"
age_tree "$trash_old" 120
chmod a-w "$trash_old/web/.node_modules.store-tmp.33214/pkg" "$trash_old/web/.node_modules.store-tmp.33214"

trash_new="$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-new-2222"
mkdir -p "$trash_new/web/.node_modules.store-tmp.33215/pkg"
echo 'new' > "$trash_new/web/.node_modules.store-tmp.33215/pkg/index.js"
chmod a-w "$trash_new/web/.node_modules.store-tmp.33215/pkg" "$trash_new/web/.node_modules.store-tmp.33215"

trash_mixed="$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-mixed-3333"
mkdir -p "$trash_mixed/web/.node_modules.store-tmp.33216/pkg"
echo 'old' > "$trash_mixed/web/.node_modules.store-tmp.33216/pkg/index.js"
age_tree "$trash_mixed" 120
echo 'fresh' > "$trash_mixed/fresh.txt"
chmod a-w "$trash_mixed/web/.node_modules.store-tmp.33216/pkg" "$trash_mixed/web/.node_modules.store-tmp.33216"

# 4. Unsafe paths for the path guard.
# (a) Outside workspaces root.
outside_lo="$tmp/outside/proj/out-leftover"
mk_leftover "$outside_lo" 90001 0

# (b) Symlink inside workspaces root pointing outside.
sym_target="$tmp/outside/sym-target"
mk_leftover "$sym_target" 90002 0
sym_lo="$WRAP_UP_WORKSPACES_ROOT/proj/sym-leftover"
ln -s "$sym_target" "$sym_lo"

# (c) Symlinked repo folder pointing outside workspaces root (with leftover + old trash inside).
sym_repo_real="$tmp/outside/sym-repo-real"
mk_leftover "$sym_repo_real/wt-in-symrepo" 90003 0
mkdir -p "$sym_repo_real/.orca-trash-in-symrepo/pkg"
echo 'x' > "$sym_repo_real/.orca-trash-in-symrepo/pkg/a"
age_tree "$sym_repo_real/.orca-trash-in-symrepo" 120
chmod a-w "$sym_repo_real/.orca-trash-in-symrepo/pkg"
ln -s "$sym_repo_real" "$WRAP_UP_WORKSPACES_ROOT/sym-repo"

# (d) Symlinked .orca-trash-* pointing outside workspaces root.
trash_sym_target="$tmp/outside/trash-sym-target"
mkdir -p "$trash_sym_target/pkg"
echo 'x' > "$trash_sym_target/pkg/a"
age_tree "$trash_sym_target" 120
chmod a-w "$trash_sym_target/pkg" "$trash_sym_target"
ln -s "$trash_sym_target" "$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-sym"

# (e) Main checkout spoofed with isMainWorktree:false (plus real isMainWorktree:true), and a leftover nested inside it.
mkdir -p "$repo/ro-marker"
chmod a-w "$repo/ro-marker"
main_nested_lo="$repo/nested-leftover"
mk_leftover "$main_nested_lo" 90004 0

# (f) Path with .. traversal leaving workspaces root.
dotdot_lo="$WRAP_UP_WORKSPACES_ROOT/proj/leftover-files/../../../outside/proj/out-leftover"

# (g) A registered worktree whose .git file is temporarily broken must NOT be treated as unregistered.
reg_broken="$WRAP_UP_WORKSPACES_ROOT/proj/reg-broken"
git -C "$repo" worktree add -qb reg-broken "$reg_broken"
git -C "$repo" worktree lock "$reg_broken"
rm -rf "$reg_broken/README.md"
printf 'gitdir: %s/.git/worktrees/does-not-exist\n' "$repo" > "$reg_broken/.git"

jq -n \
  --arg main "$repo" \
  --arg main_nested "$main_nested_lo" \
  --arg lo_ro "$lo_ro" \
  --arg lo_files "$lo_files" \
  --arg outside_lo "$outside_lo" \
  --arg dotdot_lo "$dotdot_lo" \
  --arg sym_lo "$sym_lo" \
  --arg sym_repo_wt "$WRAP_UP_WORKSPACES_ROOT/sym-repo/wt-in-symrepo" \
  --arg reg_broken "$reg_broken" '
  {ok: true, result: {worktrees: [
    {id: "w-main", path: $main, isMainWorktree: true},
    {id: "w-main-spoof", path: $main, isMainWorktree: false},
    {id: "w-main-nested", path: $main_nested},
    {id: "w-lo-ro", path: $lo_ro},
    {id: "w-lo-files", path: $lo_files},
    {id: "w-outside", path: $outside_lo},
    {id: "w-dotdot", path: $dotdot_lo},
    {id: "w-sym", path: $sym_lo},
    {id: "w-sym-repo", path: $sym_repo_wt},
    {id: "w-reg-broken", path: $reg_broken}
  ]}}' > "$FAKE_DIR/wts.json"

: > "$FAKE_DIR/rm.log"
run_wrap() {
  rc=0
  bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || rc=$?
}

# Dry-run: prints Remove ... for leftovers and old trash, changes nothing.
run_wrap --dry-run
[ "$rc" -eq 0 ] || fail "dry-run exited $rc"
has "Remove finished worktree $lo_ro (unregistered leftover)"
has "Remove finished worktree $lo_disk (unregistered leftover)"
has "Kept finished worktree $lo_files (unregistered, has files)"
has "Remove Orca trash $trash_old (older than 1 hour)"
has "Kept Orca trash $trash_new (newer than 1 hour)"
has "Kept Orca trash $trash_mixed (newer than 1 hour)"
[ -d "$lo_ro" ] && [ ! -w "$lo_ro/web/.node_modules.store-tmp.46202/pkg" ] || fail 'dry-run modified leftover-ro'
[ -d "$lo_disk" ] && [ ! -w "$lo_disk/web/.node_modules.store-tmp.46203/pkg" ] || fail 'dry-run modified leftover-disk'
[ -d "$trash_old" ] && [ ! -w "$trash_old/web/.node_modules.store-tmp.33214/pkg" ] || fail 'dry-run modified trash_old'
[ ! -s "$FAKE_DIR/rm.log" ] || fail 'dry-run called orca worktree rm'
[ ! -e "$WRAP_UP_STATE_DIR/worktree-removals.log" ] || fail 'dry-run wrote worktree-removals.log'
echo 'ok dry-run lists unregistered leftovers and old Orca trash without changing anything'

# Log write failure keeps unregistered leftovers untouched.
mkdir -p "$WRAP_UP_STATE_DIR/worktree-removals.log"
run_wrap --apply
rmdir "$WRAP_UP_STATE_DIR/worktree-removals.log"
[ -d "$lo_ro" ] && [ ! -w "$lo_ro/web/.node_modules.store-tmp.46202/pkg" ] || fail 'log write failure still modified leftover-ro'
has "Kept finished worktree $lo_ro (removal log write failed)"
[ ! -s "$FAKE_DIR/rm.log" ] || fail 'log write failure still dropped Orca record'
echo 'ok failed removal log write keeps unregistered leftover untouched'

# Recreate trash_old if the log-failure run already removed it (trash does not use worktree-removals.log).
if [ ! -d "$trash_old" ]; then
  mkdir -p "$trash_old/web/.node_modules.store-tmp.33214/pkg"
  echo 'old' > "$trash_old/web/.node_modules.store-tmp.33214/pkg/index.js"
  ln -s "$trash_escape_target" "$trash_old/escape"
  age_tree "$trash_old" 120
  chmod a-w "$trash_old/web/.node_modules.store-tmp.33214/pkg" "$trash_old/web/.node_modules.store-tmp.33214"
fi

# Apply: removes leftovers + old trash, keeps leftovers with files, newer trash, and all unsafe paths.
run_wrap --apply
[ "$rc" -eq 0 ] || fail "apply exited $rc"
[ ! -e "$lo_ro" ] || fail 'leftover-ro was not removed'
[ ! -e "$lo_disk" ] || fail 'leftover-disk was not removed'
has "Removed finished worktree $lo_ro"
has "Removed finished worktree $lo_disk"
grep -Fxq 'worktree rm --worktree id:w-lo-ro --force' "$FAKE_DIR/rm.log" || fail 'Orca record for leftover-ro was not dropped'
[ "$(wc -l < "$FAKE_DIR/rm.log" | tr -d ' ')" = 1 ] || fail "unexpected orca rm calls: $(cat "$FAKE_DIR/rm.log")"

# Log lines written for both leftovers.
log="$WRAP_UP_STATE_DIR/worktree-removals.log"
[ -f "$log" ] || fail 'worktree-removals.log missing'
awk -F '\t' -v p="$lo_ro" '$2 == p && $3 == "(unregistered)" && $6 == "UNREGISTERED" { f = 1 } END { exit !f }' "$log" \
  || fail "missing log line for leftover-ro: $(cat "$log")"
awk -F '\t' -v p="$lo_disk" '$2 == p && $3 == "(unregistered)" && $6 == "UNREGISTERED" { f = 1 } END { exit !f }' "$log" \
  || fail "missing log line for leftover-disk: $(cat "$log")"
echo 'ok apply removes unregistered leftovers with read-only store temp folders, drops Orca record, and logs removals'

# Unregistered leftover with other files is kept.
[ -f "$lo_files/web/notes.txt" ] || fail 'leftover-files was deleted'
has "Kept finished worktree $lo_files (unregistered, has files)"
echo 'ok unregistered leftover holding another file is kept with exact message'

# Orca trash: old removed, new and mixed kept.
[ ! -e "$trash_old" ] || fail 'old Orca trash was not removed'
has "Removed Orca trash $trash_old"
[ -d "$trash_new" ] || fail 'new Orca trash was removed'
[ -d "$trash_mixed" ] || fail 'mixed-age Orca trash was removed'
has "Kept Orca trash $trash_new (newer than 1 hour)"
has "Kept Orca trash $trash_mixed (newer than 1 hour)"
echo 'ok old Orca trash is removed and newer Orca trash is kept'

# Path guard: store, main checkout, outside path, symlinks leaving root, and registered worktree are all untouched.
[ -f "$store/index.js" ] && [ ! -w "$store" ] || fail 'shared store behind node_modules symlink was touched'
[ -f "$trash_escape_target/keep.txt" ] && [ ! -w "$trash_escape_target" ] || fail 'symlink target inside Orca trash was touched'
[ -d "$repo/ro-marker" ] && [ ! -w "$repo/ro-marker" ] || fail 'main checkout was touched'
[ -d "$main_nested_lo" ] && [ ! -w "$main_nested_lo/web/.node_modules.store-tmp.90004/pkg" ] || fail 'leftover nested inside main checkout was touched'
[ -d "$outside_lo" ] && [ ! -w "$outside_lo/web/.node_modules.store-tmp.90001/pkg" ] || fail 'path outside workspaces root was touched'
[ -L "$sym_lo" ] && [ -d "$sym_target" ] && [ ! -w "$sym_target/web/.node_modules.store-tmp.90002/pkg" ] || fail 'symlink leaving workspaces root was touched'
[ -L "$WRAP_UP_WORKSPACES_ROOT/sym-repo" ] && [ -d "$sym_repo_real/wt-in-symrepo" ] && [ ! -w "$sym_repo_real/wt-in-symrepo/web/.node_modules.store-tmp.90003/pkg" ] || fail 'symlinked repo leftover was touched'
[ -d "$sym_repo_real/.orca-trash-in-symrepo" ] && [ ! -w "$sym_repo_real/.orca-trash-in-symrepo/pkg" ] || fail 'symlinked repo Orca trash was touched'
[ -L "$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-sym" ] && [ -d "$trash_sym_target" ] && [ ! -w "$trash_sym_target/pkg" ] || fail 'symlinked Orca trash was touched'
[ -d "$reg_broken" ] || fail 'registered worktree with broken .git was deleted'
! grep -Eq '(^|[^[:alnum:]_])sudo([^[:alnum:]_]|$)' "$root/script/sweep-finished-worktrees.sh" || fail 'sweep script uses sudo'
echo 'ok path guard leaves main checkout, outside paths, symlink escapes, and registered worktrees untouched, with no sudo'

# 5. Removal that still fails after chmod warns with exact path, keeps exit status unchanged, and carries on to the next item.
mkdir -p "$WRAP_UP_WORKSPACES_ROOT/ro-parent"
stuck_lo="$WRAP_UP_WORKSPACES_ROOT/ro-parent/stuck-leftover"
next_lo="$WRAP_UP_WORKSPACES_ROOT/proj/next-leftover"
mk_leftover "$stuck_lo" 70001 0
mk_leftover "$next_lo" 70002 0
stuck_trash="$WRAP_UP_WORKSPACES_ROOT/ro-parent/.orca-trash-stuck-4444"
next_trash="$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-next-5555"
mkdir -p "$stuck_trash/pkg" "$next_trash/pkg"
echo 'x' > "$stuck_trash/pkg/a"
echo 'x' > "$next_trash/pkg/a"
age_tree "$stuck_trash" 120
age_tree "$next_trash" 120
chmod a-w "$stuck_trash/pkg" "$next_trash/pkg"
# Read-only parent stops rm -rf from unlinking stuck-leftover and .orca-trash-stuck even after chmod -R u+w on each child.
chmod a-w "$WRAP_UP_WORKSPACES_ROOT/ro-parent"

jq -n \
  --arg main "$repo" \
  --arg stuck "$stuck_lo" \
  --arg next "$next_lo" '
  {ok: true, result: {worktrees: [
    {id: "w-main", path: $main, isMainWorktree: true},
    {id: "w-stuck", path: $stuck},
    {id: "w-next", path: $next}
  ]}}' > "$FAKE_DIR/wts.json"
: > "$FAKE_DIR/rm.log"

run_wrap --apply
chmod u+w "$WRAP_UP_WORKSPACES_ROOT/ro-parent"
[ "$rc" -eq 0 ] || fail "failed leftover/trash removal changed exit status to $rc"
[ -e "$stuck_lo" ] || fail 'stuck leftover unexpectedly disappeared'
[ ! -e "$next_lo" ] || fail 'wrap-up did not carry on to next-leftover'
grep -Fxq 'worktree rm --worktree id:w-next --force' "$FAKE_DIR/rm.log" || fail 'Orca record for next-leftover was not dropped'
! grep -Fxq 'worktree rm --worktree id:w-stuck --force' "$FAKE_DIR/rm.log" || fail 'Orca record for stuck-leftover was dropped despite failed delete'
[ "$(grep -Fc -- "$stuck_lo" "$tmp/err")" = 1 ] || fail "expected one warning line with exact path $stuck_lo in stderr: $(cat "$tmp/err")"
[ -e "$stuck_trash" ] || fail 'stuck Orca trash unexpectedly disappeared'
[ ! -e "$next_trash" ] || fail 'wrap-up did not carry on to next Orca trash'
[ "$(grep -Fc -- "$stuck_trash" "$tmp/err")" = 1 ] || fail "expected one warning line with exact path $stuck_trash in stderr: $(cat "$tmp/err")"
echo 'ok removal still failing after chmod warns once with exact path, keeps exit 0, and carries on'

# 6. Unsearchable folders (chmod 000 / 400) are skipped or kept; the run carries on and exits 0 (#2363).
locked_000="$WRAP_UP_WORKSPACES_ROOT/proj/aaa-locked-000"
locked_400="$WRAP_UP_WORKSPACES_ROOT/proj/aaa-locked-400"
locked_listed="$WRAP_UP_WORKSPACES_ROOT/proj/aaa-locked-listed"
mk_leftover "$locked_000" 80001 0
mk_leftover "$locked_400" 80002 0
mk_leftover "$locked_listed" 80003 0
after_lo="$WRAP_UP_WORKSPACES_ROOT/proj/zzz-after-locked"
mk_leftover "$after_lo" 80004 0
after_trash="$WRAP_UP_WORKSPACES_ROOT/proj/.orca-trash-after-locked-6666"
mkdir -p "$after_trash/pkg"
echo 'x' > "$after_trash/pkg/a"
age_tree "$after_trash" 120
chmod 000 "$locked_000" "$locked_listed"
chmod 400 "$locked_400"
# A registered worktree that cannot be entered is still listed by git.
chmod 000 "$reg_broken"
jq -n --arg main "$repo" --arg listed "$locked_listed" '
  {ok: true, result: {worktrees: [
    {id: "w-main", path: $main, isMainWorktree: true},
    {id: "w-locked", path: $listed}
  ]}}' > "$FAKE_DIR/wts.json"
: > "$FAKE_DIR/rm.log"
run_wrap --apply
chmod u+rwx "$locked_000" "$locked_400" "$locked_listed" "$reg_broken"
[ "$rc" -eq 0 ] || fail "unsearchable folder changed exit status to $rc"
has "Kept finished worktree $locked_listed (unreadable)"
[ ! -e "$after_lo" ] || fail 'leftover after the unsearchable folder was not removed'
[ ! -e "$after_trash" ] || fail 'Orca trash after the unsearchable folder was not removed'
for d in "$locked_000" "$locked_400" "$locked_listed" "$reg_broken"; do
  [ -f "$d/.git" ] || fail "unsearchable folder $d was touched"
done
echo 'ok unsearchable folders are left alone and later leftovers and old Orca trash are still cleaned'

# 7. A trailing slash on a symlink inside <workspaces root>/<repo>/ does not get past the symlink check.
int_target="$WRAP_UP_WORKSPACES_ROOT/proj/int-target"
mk_leftover "$int_target" 80005 0
int_link="$WRAP_UP_WORKSPACES_ROOT/proj/int-link"
ln -s "$int_target" "$int_link"
: > "$tmp/sweep-mains"
for raw in "$int_link/" "$int_link//"; do
  # shellcheck disable=SC2034,SC1091
  if (. "$root/script/sweep-finished-worktrees.sh"; sweep_ws_real=$WRAP_UP_WORKSPACES_ROOT; sweep_safe_workspace_dir "$raw"); then
    fail "sweep_safe_workspace_dir accepted symlink path $raw"
  fi
done
# shellcheck disable=SC2034,SC1091
(. "$root/script/sweep-finished-worktrees.sh"; sweep_ws_real=$WRAP_UP_WORKSPACES_ROOT; sweep_safe_workspace_dir "$int_target/") \
  || fail 'sweep_safe_workspace_dir rejected a real folder with a trailing slash'
echo 'ok trailing slash symlink path is rejected'
