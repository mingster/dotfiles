#!/usr/bin/env bash
# Tests for worktree-setup.sh: a stale worktree reaches origin/main, the main checkout stays untouched,
# and node_modules is linked to the shared store entry only when it is missing (#2217).
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../worktree-setup.sh"
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
# shellcheck source=lib/git-identity.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/git-identity.sh"
use_test_git_identity "$tmp"
mkdir "$tmp/bin"
printf '#!/bin/sh\necho "$*" >> "$BUN_LOG"\nmkdir -p node_modules\n' > "$tmp/bin/bun"
chmod +x "$tmp/bin/bun"
export BUN_LOG="$tmp/bun.log" PATH="$tmp/bin:$PATH" NODE_MODULES_STORE="$tmp/store"

g() { git -C "$1" "${@:2}" >/dev/null; }
git init -q -b main "$tmp/origin"
echo '{}' > "$tmp/origin/package.json"; echo lock1 > "$tmp/origin/bun.lock"; g "$tmp/origin" add -A; g "$tmp/origin" commit -qm one
git clone -q "$tmp/origin" "$tmp/main"
echo two > "$tmp/origin/f"; g "$tmp/origin" add -A; g "$tmp/origin" commit -qm two
new=$(git -C "$tmp/origin" rev-parse HEAD)
echo dirty > "$tmp/main/package.json"   # dirty, stale main checkout
before=$(git -C "$tmp/main" rev-parse HEAD)
# Orca creates the worktree from the stale origin/main.
git -C "$tmp/main" worktree add -q "$tmp/wt" -b w origin/main

: > "$BUN_LOG"
(cd "$tmp/wt" && bash "$script") && ok || bad "hook exits 0"
[ "$(git -C "$tmp/wt" rev-parse HEAD)" = "$new" ] && ok || bad "worktree reaches fresh origin/main"
[ "$(git -C "$tmp/main" rev-parse HEAD)" = "$before" ] && ok || bad "main checkout HEAD unchanged"
[ "$(cat "$tmp/main/package.json")" = dirty ] && ok || bad "dirty main file untouched"
[ "$(wc -l < "$BUN_LOG" | tr -d ' ')" = 1 ] && ok || bad "install ran once"
[ -d "$tmp/wt/node_modules" ] && [ ! -L "$tmp/wt/node_modules" ] && ok || bad "node_modules is a real folder"
[ -d "$tmp/store/$(cat "$tmp/wt/node_modules/.node-modules-store-key" 2>/dev/null)/node_modules" ] && ok || bad "the clone comes from a store entry"

# node_modules present: no second install
(cd "$tmp/wt" && bash "$script") && ok || bad "second run exits 0"
[ "$(wc -l < "$BUN_LOG" | tr -d ' ')" = 1 ] && ok || bad "no install when node_modules exists"

# a worktree with its own commit is not moved
echo mine > "$tmp/wt/mine"; g "$tmp/wt" add -A; g "$tmp/wt" commit -qm mine
echo three > "$tmp/origin/f"; g "$tmp/origin" commit -qam three
mine=$(git -C "$tmp/wt" rev-parse HEAD)
(cd "$tmp/wt" && bash "$script") && ok || bad "diverged run exits 0"
[ "$(git -C "$tmp/wt" rev-parse HEAD)" = "$mine" ] && ok || bad "own commits kept"

# a project in a subfolder (package.json under web/) gets its install there
mkdir "$tmp/wt/web"; echo '{}' > "$tmp/wt/web/package.json"; echo lockweb > "$tmp/wt/web/bun.lock"
(cd "$tmp/wt" && bash "$script") && ok || bad "subfolder run exits 0"
[ -f "$tmp/wt/web/node_modules/.node-modules-store-key" ] && ok || bad "web/ cloned from its entry"
[ "$(wc -l < "$BUN_LOG" | tr -d ' ')" = 2 ] && ok || bad "one install for web/"

# a repo with .githooks/commit-msg gets core.hooksPath; one without is left alone
[ -z "$(git -C "$tmp/wt" config core.hooksPath)" ] && ok || bad "no hooksPath without .githooks"
mkdir "$tmp/wt/.githooks"; printf '#!/bin/sh\n' > "$tmp/wt/.githooks/commit-msg"; chmod +x "$tmp/wt/.githooks/commit-msg"
(cd "$tmp/wt" && bash "$script") && ok || bad "hooks run exits 0"
[ "$(git -C "$tmp/wt" config core.hooksPath)" = .githooks ] && ok || bad "core.hooksPath set"

# 1464: an unknown argument exits 2 before any git or install step; --git-only still works
git -C "$tmp/wt" config --unset core.hooksPath
echo four > "$tmp/origin/f"; g "$tmp/origin" commit -qam four
head_wt=$(git -C "$tmp/wt" rev-parse HEAD)
rm -rf "$tmp/wt/web/node_modules"; : > "$BUN_LOG"
(cd "$tmp/wt" && bash "$script" --help >"$tmp/rej.out" 2>&1); ec=$?
[ "$ec" = 2 ] && ok || bad "unknown argument exits 2 (got $ec)"
grep -q '^Usage:' "$tmp/rej.out" && ok || bad "unknown argument prints usage"
[ ! -s "$BUN_LOG" ] && [ ! -d "$tmp/wt/web/node_modules" ] && ok || bad "unknown argument runs no install"
[ -z "$(git -C "$tmp/wt" config core.hooksPath)" ] && ok || bad "unknown argument changes no git config"
(cd "$tmp/wt" && bash "$script" --git-only) && ok || bad "--git-only exits 0"
[ ! -s "$BUN_LOG" ] && ok || bad "--git-only skips the install"

echo "worktree-setup: $pass passed, $fail failed"
[ "$fail" = 0 ]
