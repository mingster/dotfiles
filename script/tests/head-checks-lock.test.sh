#!/usr/bin/env bash
# head-checks.sh lock_acquire: a pid-less fresh lock is held, a pid-less old or dead-pid lock is taken over once.
# checks_own_path and sweep_dead_runs (#3038): only this repo's own run and cache directories may be deleted.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck disable=SC1091
. "$root/script/tests/lib/asdf-pin.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
# shellcheck disable=SC1090
eval "$(sed -n '/^lock_acquire() {/,/^}/p' "$root/script/head-checks.sh")"
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

l="$work/fresh.lock"; mkdir "$l"
if lock_acquire "$l"; then bad "fresh pid-less lock respected"; else ok "fresh pid-less lock respected"; fi
[ -d "$l" ] && [ ! -e "$l/pid" ] && ok "fresh pid-less lock left in place" || bad "fresh pid-less lock left in place"

l="$work/old.lock"; mkdir "$l"; touch -t 202001010000 "$l"
if lock_acquire "$l" && [ -d "$l" ]; then ok "old pid-less lock taken over"; else bad "old pid-less lock taken over"; fi
ls "$work" | grep -q 'stale' && bad "stale dir cleaned up" || ok "stale dir cleaned up"

l="$work/dead.lock"; mkdir "$l"; ( exit 0 ) & dead=$!; wait "$dead"; echo "$dead" > "$l/pid"
if lock_acquire "$l" && [ ! -e "$l/pid" ]; then ok "dead pid lock taken over"; else bad "dead pid lock taken over"; fi
if lock_acquire "$l"; then bad "second taker loses once taken"; else ok "second taker loses once taken"; fi

l="$work/live.lock"; mkdir "$l"; echo "$$" > "$l/pid"
if lock_acquire "$l"; then bad "live pid lock held"; else [ "$lock_holder" = "$$" ] && ok "live pid lock held" || bad "live pid lock holder reported"; fi

for fn in checks_own_path checks_remove sweep_dead_runs; do
  range='/^'$fn'() {/,/^}/p' # set before the eval: bash 3.2 misreads the braces inside nested double quotes
  # shellcheck disable=SC1090
  eval "$(sed -n "$range" "$root/script/head-checks.sh")"
done
HOME="$work/home" name=app repo="$work/not-a-repo"
ws="$HOME/orca/workspaces/app" cache="$HOME/orca/workspaces/app/_checks-nm-cache"
sum=$(printf '%064d' 0)
owned() { if checks_own_path "$2"; then ok "$1"; else bad "$1"; fi; }
refused() { mkdir -p "$2"; if checks_own_path "$2" || checks_remove "$2"; then bad "$1"; elif [ -d "$2" ]; then ok "$1"; else bad "$1 (deleted)"; fi; }
mkdir -p "$ws/_checks-run-$dead-aB1" "$cache/web-$sum" "$cache/.tmp-$dead-aB1" "$work/outside"
owned "guard takes a run worktree" "$ws/_checks-run-$dead-aB1"
owned "guard takes a cache entry" "$cache/web-$sum"
owned "guard takes a staging directory" "$cache/.tmp-$dead-aB1"
refused "guard rejects the workspace directory" "$ws"
refused "guard rejects the cache directory itself" "$cache"
refused "guard rejects an old pool worktree" "$ws/_checks-2"
refused "guard rejects a run name without a random part" "$ws/_checks-run-$dead"
refused "guard rejects a path below a run worktree" "$ws/_checks-run-$dead-aB1/web"
refused "guard rejects dot dot" "$ws/_checks-run-$dead-aB1/../../other"
refused "guard rejects another repo" "$HOME/orca/workspaces/other/_checks-run-$dead-aB1"
refused "guard rejects a cache name without a hash" "$cache/web"
ln -s "$work/outside" "$ws/_checks-run-$dead-link"
refused "guard rejects a symlink" "$ws/_checks-run-$dead-link"

mkdir "$ws/_checks-run-$$-live" "$ws/_checks-run-1-init"
sweep_dead_runs
if [ -e "$ws/_checks-run-$dead-aB1" ] || [ -e "$cache/.tmp-$dead-aB1" ]; then bad "sweep removes a dead pid's directories"; else ok "sweep removes a dead pid's directories"; fi
if [ -d "$ws/_checks-run-$$-live" ]; then ok "sweep keeps a live pid's worktree"; else bad "sweep keeps a live pid's worktree"; fi
if [ -d "$ws/_checks-run-1-init" ]; then ok "sweep keeps the worktree of another user's live pid"; else bad "sweep keeps the worktree of another user's live pid"; fi
if [ -d "$cache/web-$sum" ] && [ -d "$ws/_checks-2" ] && [ -L "$ws/_checks-run-$dead-link" ] && [ -d "$work/outside" ]; then ok "sweep keeps entries, pool worktrees and symlinks"; else bad "sweep keeps entries, pool worktrees and symlinks"; fi
mv "$cache" "$work/real-cache"; ln -s "$work/real-cache" "$cache"
if checks_own_path "$cache/web-$sum"; then bad "guard rejects a symlinked cache directory"; else ok "guard rejects a symlinked cache directory"; fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
