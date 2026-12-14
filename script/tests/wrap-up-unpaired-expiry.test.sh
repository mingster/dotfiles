#!/usr/bin/env bash
# Unpaired peer dispatch expiry (#2590): a dispatch this host cannot reach because its peer is no longer paired pins its
# worktree until it has been seen unpaired for 7 days. Its first sighting is recorded on --apply; a dry run changes nothing.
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
export WRAP_UP_WORKSPACES_ROOT="$tmp/ws"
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
  'orchestration worker-show --dispatch '*) cat "$FAKE_DIR/show-$4.json"; jq -e '.ok != false' "$FAKE_DIR/show-$4.json" >/dev/null ;;
  'worktree rm --worktree id:'*)
    p=$(jq -r --arg id "${4#id:}" '.result.worktrees[] | select(.id == $id) | .path' "$FAKE_DIR/wts.json")
    git -C "$FAKE_REPO" worktree remove -f -f "$p" ;;
  *) echo '{"ok":true,"result":{"workers":[],"terminals":[],"runs":[],"environments":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca"
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
fail() { echo "FAIL wrap-up-unpaired-expiry: $1"; tail -40 "$tmp/out" "$tmp/err" 2>/dev/null; exit 1; }
has() { grep -Fxq -- "$1" "$tmp/out" || fail "missing line: $1"; }
exists() { git -C "$repo" worktree list --porcelain | grep -Fxq "worktree $tmp/wt/$1"; }

repo="$tmp/repo"; export FAKE_REPO="$repo"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
git -C "$repo" commit -qm initial --allow-empty
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main
# A pushed, clean worktree whose PR is merged: only the unpaired dispatch keeps it.
git -C "$repo" worktree add -qb peer-pinned "$tmp/wt/peer-pinned"
git -C "$tmp/wt/peer-pinned" commit -q --allow-empty -m peer
git -C "$tmp/wt/peer-pinned" push -q origin peer-pinned
git -C "$repo" worktree lock "$tmp/wt/peer-pinned"
printf '[{"number":101,"headRefName":"peer-pinned","headRefOid":"x","state":"MERGED"}]\n' > "$FAKE_DIR/pr-peer-pinned.json"
printf '{"ok":true,"result":{"worktrees":[{"id":"w-main","path":"%s","isMainWorktree":true},{"id":"w-peer","path":"%s"}]}}\n' "$repo" "$tmp/wt/peer-pinned" > "$FAKE_DIR/wts.json"
printf '{"ok":true,"result":{"workers":[{"dispatchId":"d-peer","state":"in_progress","workspace":"repo::%s"}],"page":{"hasMore":false}}}\n' "$tmp/wt/peer-pinned" > "$FAKE_DIR/workers.json"
printf '{"ok":false,"error":{"code":"remote_runtime_unavailable","message":"Unknown environment"}}\n' > "$FAKE_DIR/show-d-peer.json"
seen="$tmp/state/wrap-up-unpaired-seen"
days_ago() { perl -e 'print time - $ARGV[0] * 86400' "$1"; }
run() { bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || true; }

# A dispatch never seen before is kept, and a dry run does not record it.
run --dry-run
has "Kept finished worktree $tmp/wt/peer-pinned (unsettled dispatch)"
[ ! -e "$seen" ] || fail 'a dry run recorded the sighting'

# An apply run keeps it and records the first sighting.
run --apply
has "Kept finished worktree $tmp/wt/peer-pinned (unsettled dispatch)"
grep -q '^d-peer	' "$seen" || fail 'the first sighting was not recorded'
exists peer-pinned || fail 'the worktree was removed on the first sighting'

# Seen unpaired for 6 days: still pinned.
printf 'd-peer\t%s\n' "$(days_ago 6)" > "$seen"
run --dry-run
has "Kept finished worktree $tmp/wt/peer-pinned (unsettled dispatch)"

# Seen unpaired for 8 days: counts as ended, so the merged worktree goes.
printf 'd-peer\t%s\n' "$(days_ago 8)" > "$seen"
run --dry-run
has "Remove finished worktree $tmp/wt/peer-pinned (PR 101 MERGED)"
run --apply
exists peer-pinned && fail 'an expired unpaired dispatch still pins its worktree'

printf 'ok unpaired dispatch: pinned until 7 days, then counted as ended\n'
