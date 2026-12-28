#!/usr/bin/env bash
# Stale (>7d) kept ended worktrees rescue, removal, daily summary listing, and git worktree prune (#3156).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 WRAP_UP_RECENT_MIN=0
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" WRAP_UP_CLONE_ROOT="$tmp/no-clones"
export WRAP_UP_ORCA_APP_BIN="$tmp/no-app" WRAP_UP_STATE_DIR="$tmp/state" FAKE_DIR="$tmp/fake"
export WRAP_UP_WT_ARCHIVE_ROOT="$tmp/wt-archive" WRAP_UP_WORKSPACES_ROOT="$tmp/ws"
mkdir -p "$tmp/bin" "$HOME" "$FAKE_DIR" "$tmp/wt" "$tmp/ws"

cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}'; exit 0 ;;
  'pr list --state all --head '*|'pr list --state all --search '*) f="$FAKE_DIR/pr-$6.json" ;;
  *) echo '[]'; exit 0 ;;
esac
[ -f "$f" ] || { echo '[]'; exit 0; }
cat "$f"
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'worktree list --json') cat "$FAKE_DIR/wts.json" ;;
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'orchestration worker-list'*) cat "$FAKE_DIR/workers.json" ;;
  'orchestration worker-show --dispatch '*) cat "$FAKE_DIR/show-$4.json" ;;
  'worktree rm --worktree id:'*)
    echo "$*" >> "$FAKE_DIR/rm.log"
    p=$(jq -r --arg id "${4#id:}" '.result.worktrees[] | select(.id == $id) | .path' "$FAKE_DIR/wts.json")
    git -C "$FAKE_REPO" worktree remove -f -f "$p" 2>> "$FAKE_DIR/rm.err" ;;
  *) echo '{"ok":true,"result":{"workers":[],"terminals":[],"runs":[],"environments":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca"
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
fail() { echo "FAIL sweep-stale-ended-worktrees: $1"; cat "$FAKE_DIR/rm.err" 2>/dev/null; tail -50 "$tmp/out" "$tmp/err" 2>/dev/null; exit 1; }
has() { grep -Fq -- "$1" "$tmp/out" || fail "missing output: $1"; }
ago() { perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%S.000Z", gmtime(time - $ARGV[0] * 86400))' "$1"; }

repo="$tmp/repo"; export FAKE_REPO="$repo"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
printf 'node_modules\n' > "$repo/.gitignore"
echo 'base-line' > "$repo/base.txt"
git -C "$repo" add .gitignore base.txt; git -C "$repo" commit -qm initial
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main

mk() {
  git -C "$repo" worktree add -qb "$1" "$tmp/wt/$1"
  echo "$1" > "$tmp/wt/$1/$1.txt"; git -C "$tmp/wt/$1" add "$1.txt"; git -C "$tmp/wt/$1" commit -qm "$1"
  git -C "$repo" worktree lock "$tmp/wt/$1"
}
for n in stale-dirty-8d stale-unpushed-8d stale-nested-git-8d young-dirty-5d stale-open-8d; do mk "$n"; done

# stale-dirty-8d: tracked edit, staged edit, untracked file, and unpushed commit.
echo 'tracked-edit' >> "$tmp/wt/stale-dirty-8d/base.txt"
echo 'staged-content' > "$tmp/wt/stale-dirty-8d/staged.txt"
git -C "$tmp/wt/stale-dirty-8d" add staged.txt
echo 'untracked-notes' > "$tmp/wt/stale-dirty-8d/notes.txt"

# stale-nested-git-8d: 8 days old, but holds an untracked nested git clone -> rescue MUST fail closed and keep it.
git init -q -b main "$tmp/wt/stale-nested-git-8d/subclone"
echo 'nested-work' > "$tmp/wt/stale-nested-git-8d/subclone/work.txt"

# young-dirty-5d: dirty but only 5 days old (< 7d) -> MUST stay untouched.
echo 'young-edit' >> "$tmp/wt/young-dirty-5d/base.txt"

# stale-open-8d: 8 days old and dirty, but has an OPEN PR -> MUST stay untouched.
echo 'open-edit' >> "$tmp/wt/stale-open-8d/base.txt"

# Orphaned git worktree metadata whose directory was already deleted -> git worktree prune must clear it.
git -C "$repo" worktree add -qb ghost-wt "$tmp/wt/ghost-wt"
rm -rf "$tmp/wt/ghost-wt"
[ -d "$repo/.git/worktrees/ghost-wt" ] || fail "setup: ghost-wt metadata missing"

ended_row() { printf '{"dispatchId":"d-%s","state":"completed","workspace":"repo::%s"}' "$1" "$tmp/wt/$1"; }
{
  printf '{"ok":true,"result":{"workers":['
  ended_row stale-dirty-8d; printf ','
  ended_row stale-unpushed-8d; printf ','
  ended_row stale-nested-git-8d; printf ','
  ended_row young-dirty-5d; printf ','
  ended_row stale-open-8d
  printf '],"page":{"hasMore":false}}}\n'
} > "$FAKE_DIR/workers.json"

show() { printf '{"ok":true,"result":{"dispatch":{"completedAt":"%s"}}}\n' "$2" > "$FAKE_DIR/show-d-$1.json"; }
show stale-dirty-8d "$(ago 8)"
show stale-unpushed-8d "$(ago 8)"
show stale-nested-git-8d "$(ago 8)"
show young-dirty-5d "$(ago 5)"
show stale-open-8d "$(ago 8)"
printf '[{"number":200,"headRefName":"stale-open-8d","headRefOid":"x","state":"OPEN"}]\n' > "$FAKE_DIR/pr-stale-open-8d.json"

{
  printf '{"ok":true,"result":{"worktrees":[{"id":"w-main","path":"%s","isMainWorktree":true}' "$repo"
  for n in stale-dirty-8d stale-unpushed-8d stale-nested-git-8d young-dirty-5d stale-open-8d; do
    printf ',{"id":"w-%s","path":"%s"}' "$n" "$tmp/wt/$n"
  done
  printf ']}}\n'
} > "$FAKE_DIR/wts.json"

: > "$FAKE_DIR/rm.log"
run() { bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || true; }
exists() { git -C "$repo" worktree list --porcelain | grep -Fxq "worktree $tmp/wt/$1"; }

# 1. Dry run: lists stale >7d ended worktrees in summary, mutates nothing.
run --dry-run
has "Stale kept ended worktree (>7d): $tmp/wt/stale-dirty-8d (uncommitted files and unpushed commits)"
has "Stale kept ended worktree (>7d): $tmp/wt/stale-unpushed-8d (commits not on the remote)"
has "Kept finished worktree $tmp/wt/young-dirty-5d (uncommitted or untracked files)"
has "Kept finished worktree $tmp/wt/stale-open-8d (open PR)"
[ ! -s "$FAKE_DIR/rm.log" ] || fail "dry run removed: $(cat "$FAKE_DIR/rm.log")"
[ ! -e "$tmp/wt-archive" ] || fail "dry run wrote rescue archive"
[ -d "$repo/.git/worktrees/ghost-wt" ] || fail "dry run pruned ghost-wt"

# 2. Fail-closed rescue failure: blocked archive root keeps stale-dirty-8d.
rm -rf "$tmp/wt-archive"; : > "$tmp/wt-archive"
WRAP_UP_WT_ARCHIVE_ROOT="$tmp/wt-archive" run --apply
has "Kept finished worktree $tmp/wt/stale-dirty-8d (rescue failed)"
exists stale-dirty-8d || fail "failed rescue removed stale-dirty-8d"
[ ! -s "$FAKE_DIR/rm.log" ] || fail "failed rescue removed worktree: $(cat "$FAKE_DIR/rm.log")"
rm -f "$tmp/wt-archive"

# Recreate ghost-wt metadata since apply above ran git worktree prune.
git -C "$repo" worktree add -qb ghost-wt-2 "$tmp/wt/ghost-wt-2"
rm -rf "$tmp/wt/ghost-wt-2"
[ -d "$repo/.git/worktrees/ghost-wt-2" ] || fail "setup: ghost-wt-2 metadata missing"

# 3. Apply: lists in summary, rescues edits + patches, removes 8d ended worktrees, keeps nested-git/<7d/open PR, prunes ghost metadata.
run --apply
has "Stale kept ended worktree (>7d): $tmp/wt/stale-dirty-8d"
has "Rescued stale worktree $tmp/wt/stale-dirty-8d to "
has "Kept finished worktree $tmp/wt/stale-nested-git-8d (rescue failed)"
has "stale ended worktrees (>7d): 3 listed"
exists stale-dirty-8d && fail "stale-dirty-8d was not removed"
exists stale-unpushed-8d && fail "stale-unpushed-8d was not removed"
exists stale-nested-git-8d || fail "stale-nested-git-8d (untracked nested git repo) was wrongly removed"
[ -f "$tmp/wt/stale-nested-git-8d/subclone/work.txt" ] || fail "nested git clone contents were lost"
exists young-dirty-5d || fail "young-dirty-5d (<7d) was wrongly removed"
exists stale-open-8d || fail "stale-open-8d (open PR) was wrongly removed"
[ ! -d "$repo/.git/worktrees/ghost-wt-2" ] || fail "git worktree prune did not clean ghost-wt-2"

dest="$tmp/wt-archive/repo_stale-dirty-8d"
[ -f "$dest/tracked.patch" ] && grep -Fq 'tracked-edit' "$dest/tracked.patch" || fail "tracked.patch missing edit"
[ -f "$dest/staged.patch" ] && grep -Fq 'staged-content' "$dest/staged.patch" || fail "staged.patch missing staged file"
[ -f "$dest/untracked/notes.txt" ] && grep -Fq 'untracked-notes' "$dest/untracked/notes.txt" || fail "untracked file missing"
[ "$(find "$dest/patches" -name '*.patch' | wc -l | tr -d ' ')" -eq 1 ] || fail "unpushed commit patch missing"
[ -f "$dest/status.txt" ] && [ -s "$dest/head.txt" ] && [ -s "$dest/branch.txt" ] || fail "metadata files missing"

dest_u="$tmp/wt-archive/repo_stale-unpushed-8d"
[ "$(find "$dest_u/patches" -name '*.patch' | wc -l | tr -d ' ')" -eq 1 ] || fail "stale-unpushed-8d commit patch missing"

printf 'ok sweep-stale-ended-worktrees: 8d ended dirty/unpushed rescued+removed, <7d and open PR kept, worktree prune ran\n'
