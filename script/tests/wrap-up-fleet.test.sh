#!/usr/bin/env bash
# #2972: wrap-up-fleet.sh clears idle build and test output in check worktrees and main checkouts, and dead review locks.
# Real git repos and a real lsof for a held folder; everything else is a fixture under a temp HOME. The web/.next step has its
# own tests in fleet-toolchain-check-probe.test.sh and wrap-up-daily-budget.test.sh.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
script="$here/../wrap-up-fleet.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
sleep 600 & live=$!
held=''
trap 'kill "$live" $held 2>/dev/null; chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
# shellcheck source=lib/git-identity.sh
. "$here/lib/git-identity.sh"
use_test_git_identity "$tmp"
export HOME="$tmp/home"
unset WRAP_UP_PROJECTS_ROOT WRAP_UP_NEXT_ROOT WRAP_UP_WORKSPACES_ROOT
ws="$HOME/orca/workspaces" projects="$HOME/projects"
app="$projects/app" slot="$ws/app/_checks" slot2="$ws/app/_checks-2" work="$ws/app/feature"
common=(.next web/.next test-results web/test-results playwright-report web/playwright-report node_modules/.cache web/node_modules/.cache)
android=(android/.gradle android/app/build mobile/android/.gradle mobile/android/app/build)

pass=0 fail=0
check() { if "${@:2}"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1"; sed 's/^/  | /' "$tmp/out"; fi; }
has() { grep -qF -- "$1" "$tmp/out"; }
not() { ! "$@"; }
all_there() { local d=$1 p; shift; for p in "$@"; do [ -d "$d/$p" ] || { echo "missing $d/$p"; return 1; }; done; }
all_gone() { local d=$1 p; shift; for p in "$@"; do [ ! -e "$d/$p" ] || { echo "left $d/$p"; return 1; }; done; }
ago() { local at=$(($(date +%s) - $1 * 60)); touch -t "$(date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$at" +%Y%m%d%H%M.%S)" "$2"; }
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$tmp/$1"; chmod +x "$tmp/$1"; }

output() { # <checkout> <dir...>: build output with a read only folder inside
  local d=$1 p; shift
  for p in "$@"; do mkdir -p "$d/$p/deep"; echo x > "$d/$p/deep/f"; chmod 555 "$d/$p/deep"; done
}
fixture() {
  chmod -R u+w "$HOME" 2>/dev/null; rm -rf "$HOME"
  mkdir -p "$app/.agents" "$app/web" "$ws/app"
  printf 'node_modules\n.next/\ntest-results/\nplaywright-report/\n.gradle/\n/android/app/build/\n/mobile/android/app/build/\n' > "$app/.gitignore"
  : > "$app/.agents/head-checks.conf"; echo code > "$app/web/page.ts"
  git -C "$app" init -q -b main; git -C "$app" add -A; git -C "$app" commit -qm base
  git -C "$app" worktree add -q --detach "$slot"; git -C "$app" worktree add -q --detach "$slot2"
  git -C "$app" worktree add -q --detach "$work"
  output "$app" "${common[@]}" "${android[@]}"
  output "$slot" "${common[@]}" "${android[@]}"; output "$slot2" "${common[@]}"; output "$work" test-results web/test-results
  fake ps 'echo /sbin/launchd'; fake lsof 'printf "p1\nn/\n"; [ -z "${FAKE_OPEN:-}" ] || printf "n%s\n" "$FAKE_OPEN"'
}
# /bin/bash is 3.2 on macOS, the oldest shell this has to run under.
prune() { WRAP_UP_NEXT_PS="$tmp/ps" WRAP_UP_NEXT_LSOF="${LSOF:-$tmp/lsof}" /bin/bash "$script" "$@" "$ws" > "$tmp/out" 2>&1; rc=$?; }
prune_all() { WRAP_UP_PROJECTS_ROOT="$projects" prune "$@"; }

# A dry run lists everything, changes nothing and takes no lock.
fixture; prune_all --dry-run
check 'dry run exits 0' test "$rc" = 0
check 'dry run deletes nothing' all_there "$app" "${common[@]}" "${android[@]}"
check 'dry run deletes nothing in a slot' all_there "$slot" "${common[@]}"
for p in "$app/web/.next" "$app/android/app/build" "$slot/test-results" "$slot2/web/node_modules/.cache"; do
  check "dry run lists $p" has "Remove idle output $p"
done
check 'dry run leaves no lock' test ! -e "$slot.lock"

fixture; prune_all --apply
check 'apply exits 0' test "$rc" = 0
check 'apply clears a main checkout' all_gone "$app" "${common[@]}" "${android[@]}"
check 'apply clears both check worktrees' all_gone "$slot" "${common[@]}"
check 'apply clears the numbered check worktree' all_gone "$slot2" "${common[@]}"
check 'android output goes only in main checkouts' all_there "$slot" "${android[@]}"
check 'node_modules itself stays' all_there "$app" node_modules web/node_modules
check 'sources stay' test -f "$app/web/page.ts" -a -f "$slot/web/page.ts"
check 'a worker worktree keeps its test output' all_there "$work" test-results web/test-results
check 'the slot locks are released' test ! -e "$slot.lock" -a ! -e "$slot2.lock"

# Main checkouts are touched only when the caller names their root, and only managed ones.
fixture; prune --apply
check 'without WRAP_UP_PROJECTS_ROOT a main checkout is left alone' all_there "$app" "${common[@]}" "${android[@]}"
fixture; rm "$app/.agents/head-checks.conf"; git -C "$app" commit -qam unmanaged; prune_all --apply
check 'an unmanaged repo is left alone' all_there "$app" "${common[@]}"

# In use: a file held in an output folder, or a process working from its package folder.
fixture; FAKE_OPEN="$app/web/.next/trace" prune_all --apply
check 'an open file keeps the output of its package' all_there "$app" web/.next web/test-results
check 'and says so' has "skip $app/web/.next: a process is using it"
check 'and of the checkout around it' all_there "$app" .next android/app/build
check 'a package beside it still goes' all_gone "$app" mobile/android/.gradle mobile/android/app/build
fixture; FAKE_OPEN="$slot2/web" prune_all --apply
check 'a process working in web keeps the output of web' all_there "$slot2" web/.next web/test-results web/node_modules/.cache
fixture; FAKE_OPEN="$app-other/web/.next/f" prune_all --apply
check 'an open file in a sibling with a longer name holds nothing' all_gone "$app" "${common[@]}"

# A next process elsewhere no longer stops everything, but then the whole checkout must be free.
fixture; fake ps 'echo "next dev"'; FAKE_OPEN="$app" prune_all --apply
check 'an unrelated next process does not stop a free checkout' all_gone "$slot" "${common[@]}"
check 'a next process keeps a checkout something runs in' all_there "$app" "${common[@]}"
fixture; fake ps 'exit 1'; FAKE_OPEN="$app" prune_all --apply
check 'an unreadable process list counts as a running next' all_there "$app" "${common[@]}"

# lsof missing or failing proves nothing.
fixture; LSOF="$tmp/none" prune_all --apply
check 'no lsof keeps everything' all_there "$app" "${common[@]}"
check 'no lsof keeps the slots' all_there "$slot" "${common[@]}"
fixture; fake lsof 'exit 2'; prune_all --apply
check 'a failing lsof keeps everything' all_there "$app" "${common[@]}"
if command -v lsof >/dev/null 2>&1; then
  fixture; (cd "$app/web/test-results" && exec sleep 600) & held=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do lsof -a -p "$held" -d cwd -Fn 2>/dev/null | grep -q test-results && break; sleep 1; done
  LSOF=lsof prune_all --apply
  check 'a real process in an output folder keeps it' all_there "$app" web/test-results
  kill "$held"; wait "$held" 2>/dev/null; held=''
fi

# The slot lock.
fixture; mkdir "$slot.lock"; echo "$live" > "$slot.lock/pid"; ago 600 "$slot.lock"; prune_all --apply
check 'a live lock keeps the whole check worktree' all_there "$slot" "${common[@]}"
check 'a live lock stays' test "$(cat "$slot.lock/pid")" = "$live"
check 'the other slot still goes' all_gone "$slot2" "${common[@]}"
fixture; mkdir "$slot.lock"; prune_all --apply
check 'a new lock with no pid yet counts as held' all_there "$slot" "${common[@]}"
fixture; mkdir "$slot.lock"; echo 999999 > "$slot.lock/pid"; prune_all --apply
check 'a dead lock is taken over' all_gone "$slot" "${common[@]}"
check 'and released' test ! -e "$slot.lock"
# The lock is held while the output is removed: the fake lsof runs in the middle of it.
fixture; fake lsof "cat '$slot.lock/pid' >> '$tmp/seen' 2>/dev/null; printf 'p1\nn/\n'"; : > "$tmp/seen"; prune_all --apply
check 'the slot lock is held during the clean' test -s "$tmp/seen"

# Uncommitted edits, tracked or not ignored output, and links.
fixture; echo edit >> "$app/web/page.ts"; echo edit >> "$slot/web/page.ts"; prune_all --apply
check 'uncommitted edits keep a main checkout' all_there "$app" "${common[@]}"
check 'uncommitted edits keep a check worktree' all_there "$slot" "${common[@]}"
fixture; echo note > "$app/note.txt"; mkdir "$app/web/api"; output "$app/web/api" test-results
echo golden > "$app/test-results/golden"; git -C "$app" add -f test-results/golden; git -C "$app" commit -qm golden; prune_all --apply
check 'an untracked file stays and does not block' test -f "$app/note.txt" -a ! -e "$app/web/.next"
check 'output with a tracked file in it stays' test -f "$app/test-results/golden"
check 'a folder deeper than one level is not searched' all_there "$app" web/api/test-results
fixture; printf 'node_modules\n' > "$app/.gitignore"; git -C "$app" commit -qam ignore; prune_all --apply
check 'output git does not ignore stays' all_there "$app" .next web/test-results
fixture; mkdir -p "$tmp/ext/.cache/deep"; chmod -R u+w "$app/web"; rm -rf "$app/web/node_modules" "$app/web/.next"
ln -s "$tmp/ext" "$app/web/node_modules"; ln -s "$tmp/ext" "$app/web/.next"; prune_all --apply
check 'a link is never followed' all_there "$tmp/ext" .cache/deep
check 'a linked output folder stays' test -L "$app/web/.next"

# Review locks: dead holder and over 2 hours old goes; a live holder, a young lock, a link or another name stays.
locks() {
  fixture; l="$ws/app/_review-pr"
  mkdir "${l}1-aaa.lock" "${l}2-bbb.lock" "${l}3-ccc.lock" "${l}4-ddd.lock" "$ws/app/_db-host.lock" "$tmp/linked" 2>/dev/null
  echo 999999 | tee "${l}1-aaa.lock/pid" "${l}3-ccc.lock/pid" "$ws/app/_db-host.lock/pid" > "$tmp/linked/pid"
  echo "$live" > "${l}2-bbb.lock/pid"; ln -s "$tmp/linked" "${l}5-eee.lock"
  ago 130 "${l}1-aaa.lock"; ago 9000 "${l}2-bbb.lock"; ago 110 "${l}3-ccc.lock"; ago 130 "${l}4-ddd.lock"
  ago 130 "$ws/app/_db-host.lock"; ago 130 "$tmp/linked"
}
locks; prune --dry-run
check 'dry run lists the dead review lock' has "Remove review lock ${l}1-aaa.lock"
check 'dry run keeps it' test -d "${l}1-aaa.lock"
locks; LSOF="$tmp/none" prune --apply
check 'a dead review lock over 2 hours old goes, also with no lsof' test ! -e "${l}1-aaa.lock"
check 'a live review lock stays at any age' test "$(cat "${l}2-bbb.lock/pid")" = "$live"
check 'and says so' has "keep review lock ${l}2-bbb.lock"
check 'a dead review lock under 2 hours old stays' test -d "${l}3-ccc.lock"
check 'an old review lock with no pid goes' test ! -e "${l}4-ddd.lock"
check 'a linked review lock stays' test -L "${l}5-eee.lock" -a -f "$tmp/linked/pid"
check 'another lock is not touched' test -d "$ws/app/_db-host.lock"
check 'no renamed lock is left behind' not compgen -G "$ws/app/*.stale.*"

# No workspaces root: nothing at the file system root is searched, and the main checkouts are still cleaned.
fixture; chmod -R u+w "$ws"; rm -rf "$ws"; prune_all --apply
check 'a missing workspaces root still cleans the main checkouts' all_gone "$app" "${common[@]}"
check 'and exits 0' test "$rc" = 0

echo "wrap-up-fleet: $pass passed, $fail failed"
[ "$fail" = 0 ]
