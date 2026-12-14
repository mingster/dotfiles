#!/usr/bin/env bash
# Finished worktree sweep, archive first (#2590): a verify, rebuild or publish worktree whose local-only commits are
# its last copy is archived (format-patch and git status) before removal, when its dispatch ended over 72 hours ago,
# its tree is clean and it has no open PR. An archive that fails keeps it. Every other worktree keeps its reason.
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
fail() { echo "FAIL sweep-finished-worktrees-archive: $1"; cat "$FAKE_DIR/rm.err" 2>/dev/null; tail -40 "$tmp/out" "$tmp/err" 2>/dev/null; exit 1; }
has() { grep -Fxq -- "$1" "$tmp/out" || fail "missing line: $1"; }
ago() { perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%S.000Z", gmtime(time - $ARGV[0] * 86400))' "$1"; }

repo="$tmp/repo"; export FAKE_REPO="$repo"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
printf 'node_modules\n' > "$repo/.gitignore"
git -C "$repo" add .gitignore; git -C "$repo" commit -qm initial
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main
# A worktree on <name> with one commit that is never pushed, so it is the last copy of that work. Locked, as the sweep's own cases are.
mk() {
  git -C "$repo" worktree add -qb "$1" "$tmp/wt/$1"
  echo "$1" > "$tmp/wt/$1/$1.txt"; git -C "$tmp/wt/$1" add "$1.txt"; git -C "$tmp/wt/$1" commit -qm "$1"
  git -C "$repo" worktree lock "$tmp/wt/$1"
}
for n in verify-old verify-fail verify-recent verify-open verify-dirty build-old verify-id publish-old rebuild-old; do mk "$n"; done
# Dispatches: <name> ended <days ago> (or running). Each row names its worktree by workspace.
ended_row() { printf '{"dispatchId":"d-%s","state":"completed","workspace":"repo::%s"}' "$1" "$tmp/wt/$2"; }
{
  printf '{"ok":true,"result":{"workers":['
  ended_row old verify-old; printf ','
  ended_row fail verify-fail; printf ','
  ended_row recent verify-recent; printf ','
  ended_row open verify-open; printf ','
  ended_row dirty verify-dirty; printf ','
  ended_row build build-old; printf ','
  ended_row publish publish-old; printf ','
  ended_row rebuild rebuild-old; printf ','
  printf '{"dispatchId":"d-id","state":"completed","worktreeId":"w-verify-id"}'
  printf '],"page":{"hasMore":false}}}\n'
} > "$FAKE_DIR/workers.json"
show() { printf '{"ok":true,"result":{"dispatch":{"completedAt":"%s"}}}\n' "$2" > "$FAKE_DIR/show-d-$1.json"; }
show old "$(ago 5)"; show fail "$(ago 5)"; show recent "$(ago 1)"; show open "$(ago 5)"; show dirty "$(ago 5)"; show build "$(ago 5)"; show publish "$(ago 5)"; show rebuild "$(ago 5)"; show id "$(ago 5)"
printf '[{"number":120,"headRefName":"verify-open","headRefOid":"x","state":"OPEN"}]\n' > "$FAKE_DIR/pr-verify-open.json"
echo dirty > "$tmp/wt/verify-dirty/untracked.txt"
{
  printf '{"ok":true,"result":{"worktrees":[{"id":"w-main","path":"%s","isMainWorktree":true}' "$repo"
  for n in verify-old verify-fail verify-recent verify-open verify-dirty build-old verify-id publish-old rebuild-old; do printf ',{"id":"w-%s","path":"%s"}' "$n" "$tmp/wt/$n"; done
  printf ']}}\n'
} > "$FAKE_DIR/wts.json"
: > "$FAKE_DIR/rm.log"
run() { bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || true; }
exists() { git -C "$repo" worktree list --porcelain | grep -Fxq "worktree $tmp/wt/$1"; }

# Dry run: the old verifier is named with its archive step, and nothing changes.
run --dry-run
has "Remove finished worktree $tmp/wt/verify-old (dispatch settled; archives local commits first)"
has "Kept finished worktree $tmp/wt/verify-recent (commits not on the remote)"
has "Kept finished worktree $tmp/wt/build-old (commits not on the remote)"
has "Kept finished worktree $tmp/wt/verify-dirty (uncommitted or untracked files)"
[ ! -s "$FAKE_DIR/rm.log" ] || fail "a dry run removed: $(cat "$FAKE_DIR/rm.log")"
[ ! -e "$tmp/wt-archive" ] || fail 'a dry run wrote an archive'

# The archive root is a plain file, so the archive cannot be written: the old verifier stays.
rm -rf "$tmp/wt-archive"; : > "$tmp/wt-archive"
WRAP_UP_WT_ARCHIVE_ROOT="$tmp/wt-archive" run --apply
has "Kept finished worktree $tmp/wt/verify-old (archive failed)"
exists verify-old || fail 'a failed archive removed verify-old'
[ ! -s "$FAKE_DIR/rm.log" ] || fail "a failed archive removed: $(cat "$FAKE_DIR/rm.log")"
rm -f "$tmp/wt-archive"

# Apply: the archive is written first, checked, and only then the worktree is removed.
run --apply
exists verify-old && fail 'verify-old was not removed'
# A worktree named only by id, and the publish and rebuild roles, are archived and removed the same way.
for n in verify-id publish-old rebuild-old; do
  exists "$n" && fail "$n was not removed"
  [ -f "$tmp/wt-archive/repo_$n/status.txt" ] || fail "$n has no archive"
done
dest="$tmp/wt-archive/repo_verify-old"
[ "$(find "$dest/patches" -name '*.patch' | wc -l | tr -d ' ')" -eq 1 ] || fail 'the archive has no patch for the local commit'
[ -f "$dest/status.txt" ] || fail 'the archive has no status file'
grep -Fq 'verify-old.txt' "$dest/patches"/*.patch || fail 'the patch does not carry the commit'
git -C "$repo" rev-parse --verify -q refs/heads/verify-old >/dev/null || fail 'the branch was deleted'

# Protected: the recent, open-PR, dirty and non-verifier worktrees stay with their commits.
for n in verify-recent verify-open verify-dirty build-old; do exists "$n" || fail "$n was removed"; done
[ ! -e "$tmp/wt-archive/repo_verify-recent" ] || fail 'a recent verifier was archived'
printf 'ok sweep archive: verify-old archived then removed, protected worktrees kept\n'
