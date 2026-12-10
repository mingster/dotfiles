#!/usr/bin/env bash
# #2406: git only branch prune for a host with no Orca. Temp repos and a fake gh; no network.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/git-identity.sh
. "$root/script/tests/lib/git-identity.sh"
script="$root/script/prune-merged-branches.sh"
tmp=$(mktemp -d); tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
use_test_git_identity "$tmp"
passed=0; failed=0
check() { if "${@:2}"; then echo "ok: $1"; passed=$((passed+1)); else echo "FAIL: $1"; failed=$((failed+1)); sed 's/^/  | /' "$tmp/out"; fi; }
has() { grep -qF -- "$1" "$tmp/out"; }
branch() { git -C "$repo" show-ref --verify --quiet "refs/heads/$1"; }
gone() { ! branch "$1"; }

mkdir -p "$tmp/bin"
# Fake gh: "<branch> <sha>" lines in $FAKE_MERGED are the merged PR heads.
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_GH_FAIL:-}" ] || exit 1
while [ $# -gt 0 ]; do [ "$1" != --head ] || head=$2; shift; done
awk -v b="$head" '$1 == b { print $2 }' "$FAKE_MERGED"
FAKE
chmod +x "$tmp/bin/gh"

commit() { git -C "$1" commit -q --allow-empty -m "$2"; }
setup() {
  rm -rf "$tmp/home" "$tmp/origin.git"
  home="$tmp/home"; repo="$home/projects/app"
  mkdir -p "$home/projects" "$home/agent-state"
  git init -q --bare -b main "$tmp/origin.git"
  git clone -q "$tmp/origin.git" "$repo" 2>/dev/null
  git -C "$repo" checkout -q -B main
  commit "$repo" one; git -C "$repo" push -q origin main
  local b
  for b in merged archive/old staging feature/main checked-out; do git -C "$repo" branch "$b"; done
  for b in unmerged squashed moved; do git -C "$repo" checkout -q -b "$b" main; commit "$repo" "$b"; done
  git -C "$repo" checkout -q main
  commit "$repo" two; git -C "$repo" push -q origin main
  git -C "$repo" worktree add -q "$tmp/home/wt" checked-out
  : > "$tmp/home/wt/uncommitted"
  git -C "$repo" worktree add -q --detach "$tmp/home/vanished"; rm -rf "$tmp/home/vanished"
  { echo "squashed $(git -C "$repo" rev-parse squashed)"; echo "moved $(git -C "$repo" rev-parse main)"; } > "$tmp/merged"
  printf 'coordinator other\nprune-repo projects/app\n' > "$home/agent-state/coordinator.conf"
}
prune() { rc=0; env -u AGENT_STATE_DIR HOME="$home" PATH="$tmp/bin:$PATH" FAKE_MERGED="$tmp/merged" FAKE_GH_FAIL="${GH_FAIL:-}" bash "$script" "$@" > "$tmp/out" 2>&1 || rc=$?; }

setup; prune
check 'dry run exits 0' test "$rc" -eq 0
check 'dry run names the merged branch' has 'would delete merged'
check 'dry run deletes nothing' branch merged
check 'dry run writes no restore log' test ! -e "$home/agent-state/branch-prune"
check 'dry run keeps the stale worktree record' bash -c 'git -C "$1" worktree list | grep -q vanished' _ "$repo"

setup; sha=$(git -C "$repo" rev-parse merged); prune --apply
check 'apply exits 0' test "$rc" -eq 0
check 'a branch in origin/main goes' gone merged
check 'a squash merged PR head goes' gone squashed
check 'an unmerged branch stays' branch unmerged
check 'a branch that moved past its merged PR head stays' branch moved
check 'a checked out branch stays' branch checked-out
check 'its dirty worktree stays' test -e "$home/wt/uncommitted"
check 'main stays' branch main
check 'staging stays' branch staging
check 'a name ending in main stays' branch feature/main
check 'archive branches stay' branch archive/old
check 'the restore log names the branch and sha' grep -q "$(printf 'local\tmerged\t%s' "$sha")" "$home/agent-state/branch-prune/$(date +%F).log"
check 'the stale worktree record is pruned' bash -c '! git -C "$1" worktree list | grep -q vanished' _ "$repo"
check 'the summary counts what went' has 'prune-merged-branches: deleted=2'

setup; GH_FAIL=1 prune --apply
check 'without gh the squashed branch stays' branch squashed
check 'without gh the merged branch goes' gone merged

setup; git -C "$repo" remote set-url origin "$tmp/missing.git"; prune --apply
check 'a failed fetch deletes nothing' branch merged
check 'a failed fetch exits 1' test "$rc" -eq 1

setup; : > "$home/agent-state/branch-prune"; prune --apply
check 'an unwritable restore log deletes nothing' branch merged
check 'an unwritable restore log exits 1' test "$rc" -eq 1

setup; rm "$home/agent-state/coordinator.conf"; prune --apply
check 'no prune-repo list deletes nothing' branch merged
check 'no prune-repo list says so' has 'no prune-repo'

setup; prune --bogus
check 'a bad argument exits 2' test "$rc" -eq 2

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
