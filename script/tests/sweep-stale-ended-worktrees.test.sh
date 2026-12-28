#!/usr/bin/env bash
# Tests for >7-day kept ended worktree rescue/removal, fail-closed nested git repo handling, and git worktree prune (#3156).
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
fail() { echo "FAIL sweep-stale-ended-worktrees: $1"; cat "$FAKE_DIR/rm.err" 2>/dev/null; tail -40 "$tmp/out" "$tmp/err" 2>/dev/null; exit 1; }
has() { grep -Fxq -- "$1" "$tmp/out" || fail "missing line: $1"; }
ago() { perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%S.000Z", gmtime(time - $ARGV[0] * 86400))' "$1"; }

repo="$tmp/repo"; export FAKE_REPO="$repo"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
printf 'node_modules\n' > "$repo/.gitignore"
printf 'base\n' > "$repo/app.txt"
git -C "$repo" add .gitignore app.txt; git -C "$repo" commit -qm initial
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main

mk() {
  git -C "$repo" worktree add -qb "$1" "$tmp/wt/$1"
  git -C "$repo" worktree lock "$tmp/wt/$1"
}

for n in stale-dirty-8d stale-unpushed-8d young-dirty-5d stale-open-pr-8d stale-nested-git-8d; do
  mk "$n"
done

# 1. stale-dirty-8d: tracked edit, staged edit, untracked file, AND unpushed commit (8 days old)
echo 'committed-change' > "$tmp/wt/stale-dirty-8d/committed.txt"
git -C "$tmp/wt/stale-dirty-8d" add committed.txt
git -C "$tmp/wt/stale-dirty-8d" commit -qm "local work"
echo 'staged-change' > "$tmp/wt/stale-dirty-8d/staged.txt"
git -C "$tmp/wt/stale-dirty-8d" add staged.txt
echo 'modified-app' >> "$tmp/wt/stale-dirty-8d/app.txt"
echo 'untracked-note' > "$tmp/wt/stale-dirty-8d/note.txt"
mkdir -p "$tmp/wt/stale-dirty-8d/notes/sub"
echo 'subdir-note' > "$tmp/wt/stale-dirty-8d/notes/sub/nested-note.txt"

# 2. stale-unpushed-8d: clean tree with unpushed non-verifier commit (8 days old)
echo 'unpushed' > "$tmp/wt/stale-unpushed-8d/unpushed.txt"
git -C "$tmp/wt/stale-unpushed-8d" add unpushed.txt
git -C "$tmp/wt/stale-unpushed-8d" commit -qm "unpushed commit"

# 3. young-dirty-5d: dirty tree younger than 7 days (5 days old) -> MUST STAY KEPT
echo 'young-edit' >> "$tmp/wt/young-dirty-5d/app.txt"
echo 'young-untracked' > "$tmp/wt/young-dirty-5d/young.txt"

# 4. stale-open-pr-8d: dirty tree 8 days old BUT has an OPEN PR -> MUST STAY KEPT
echo 'open-pr-edit' >> "$tmp/wt/stale-open-pr-8d/app.txt"
printf '[{"number":501,"headRefName":"stale-open-pr-8d","headRefOid":"x","state":"OPEN"}]\n' > "$FAKE_DIR/pr-stale-open-pr-8d.json"

# 5. stale-nested-git-8d: 8 days old with an untracked nested git clone -> MUST FAIL CLOSED AND STAY KEPT
nested="$tmp/wt/stale-nested-git-8d/sub-clone"
git init -q -b main "$nested"
git -C "$nested" config user.email test@example.invalid
git -C "$nested" config user.name Test
echo 'precious-nested-work' > "$nested/work.txt"
git -C "$nested" add work.txt
git -C "$nested" commit -qm "nested commit"

# 6. Prunable missing worktree admin record -> must be pruned by `git worktree prune` on apply
git -C "$repo" worktree add -qb prunable-gone "$tmp/wt/prunable-gone"
rm -rf "$tmp/wt/prunable-gone"
[ -d "$repo/.git/worktrees/prunable-gone" ] || fail "prunable-gone admin entry missing before test"

ended_row() { printf '{"dispatchId":"d-%s","state":"completed","workspace":"repo::%s"}' "$1" "$tmp/wt/$1"; }
{
  printf '{"ok":true,"result":{"workers":['
  ended_row stale-dirty-8d; printf ','
  ended_row stale-unpushed-8d; printf ','
  ended_row young-dirty-5d; printf ','
  ended_row stale-open-pr-8d; printf ','
  ended_row stale-nested-git-8d
  printf '],"page":{"hasMore":false}}}\n'
} > "$FAKE_DIR/workers.json"
show() { printf '{"ok":true,"result":{"dispatch":{"completedAt":"%s"}}}\n' "$2" > "$FAKE_DIR/show-d-$1.json"; }
show stale-dirty-8d "$(ago 8)"
show stale-unpushed-8d "$(ago 8)"
show young-dirty-5d "$(ago 5)"
show stale-open-pr-8d "$(ago 8)"
show stale-nested-git-8d "$(ago 8)"

{
  printf '{"ok":true,"result":{"worktrees":[{"id":"w-main","path":"%s","isMainWorktree":true}' "$repo"
  for n in stale-dirty-8d stale-unpushed-8d young-dirty-5d stale-open-pr-8d stale-nested-git-8d; do
    printf ',{"id":"w-%s","path":"%s"}' "$n" "$tmp/wt/$n"
  done
  printf ']}}\n'
} > "$FAKE_DIR/wts.json"

: > "$FAKE_DIR/rm.log"
run() { bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || true; }
exists() { git -C "$repo" worktree list --porcelain | grep -Fxq "worktree $tmp/wt/$1"; }

# Dry run lists stale >7d worktrees in summary and mutates nothing (no rescue, no removal, no prune).
run --dry-run
has "Stale ended worktree (>7d): $tmp/wt/stale-dirty-8d (uncommitted or untracked files)"
has "Stale ended worktree (>7d): $tmp/wt/stale-unpushed-8d (commits not on the remote)"
has "Kept finished worktree $tmp/wt/young-dirty-5d (uncommitted or untracked files)"
has "Kept finished worktree $tmp/wt/stale-open-pr-8d (uncommitted or untracked files)"
[ ! -s "$FAKE_DIR/rm.log" ] || fail "dry-run removed worktrees: $(cat "$FAKE_DIR/rm.log")"
[ ! -e "$tmp/wt-archive" ] || fail "dry-run wrote rescue archive"
[ -d "$repo/.git/worktrees/prunable-gone" ] || fail "dry-run pruned worktree admin entry"

# Apply rescues and removes >7d stale worktrees, fails closed on nested git clone (leaving no partial rescue dir),
# keeps young (<7d) and open-PR worktrees, and runs git worktree prune.
run --apply
has "Stale ended worktree (>7d): $tmp/wt/stale-dirty-8d (uncommitted or untracked files)"
has "Kept finished worktree $tmp/wt/stale-nested-git-8d (rescue failed)"
has "Kept finished worktree $tmp/wt/young-dirty-5d (uncommitted or untracked files)"
has "Kept finished worktree $tmp/wt/stale-open-pr-8d (uncommitted or untracked files)"

exists stale-dirty-8d && fail "stale-dirty-8d was not removed"
exists stale-unpushed-8d && fail "stale-unpushed-8d was not removed"
exists young-dirty-5d || fail "young-dirty-5d (<7d) must stay kept"
exists stale-open-pr-8d || fail "stale-open-pr-8d (open PR) must stay kept"
exists stale-nested-git-8d || fail "stale-nested-git-8d (nested git repo) must fail closed and stay kept"
[ -f "$nested/work.txt" ] || fail "nested git repo content was lost"
[ ! -e "$tmp/wt-archive/repo_stale-nested-git-8d" ] || fail "failed rescue left archive directory behind"
[ -z "$(find "$tmp/wt-archive" -maxdepth 1 -name '.rescue-tmp-*' 2>/dev/null)" ] || fail "failed rescue left temp directory behind"

# Verify rescued artifacts for stale-dirty-8d and stale-unpushed-8d
dest1="$tmp/wt-archive/repo_stale-dirty-8d"
[ -f "$dest1/metadata.txt" ] && [ -f "$dest1/status.txt" ] && [ -f "$dest1/head.txt" ] || fail "missing metadata in $dest1"
grep -Fq 'modified-app' "$dest1/tracked.patch" || fail "tracked.patch missing modified-app"
grep -Fq 'staged-change' "$dest1/staged.patch" || fail "staged.patch missing staged-change"
grep -Fq 'untracked-note' "$dest1/untracked/note.txt" || fail "untracked/note.txt missing"
grep -Fq 'subdir-note' "$dest1/untracked/notes/sub/nested-note.txt" || fail "untracked/notes/sub/nested-note.txt missing"
[ "$(find "$dest1/patches" -name '*.patch' | wc -l | tr -d ' ')" -eq 1 ] || fail "stale-dirty-8d unpushed commit patch missing"

dest2="$tmp/wt-archive/repo_stale-unpushed-8d"
[ "$(find "$dest2/patches" -name '*.patch' | wc -l | tr -d ' ')" -eq 1 ] || fail "stale-unpushed-8d patch missing"
grep -Fq 'unpushed.txt' "$dest2/patches"/*.patch || fail "stale-unpushed-8d patch missing content"

# Verify git worktree prune removed prunable-gone admin entry
[ ! -d "$repo/.git/worktrees/prunable-gone" ] || fail "git worktree prune did not remove prunable-gone"

echo "ok sweep-stale-ended-worktrees: 8d rescued+removed, nested git failed closed, <7d and open-PR kept, pruned"
