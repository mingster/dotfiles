#!/usr/bin/env bash
# Tests for lib/node-modules-store.sh (#2217) with real git worktrees and a fake bun: one entry per dependency key,
# cloned into each worktree, built once under a lock, never visible half built, never changed by a worktree, hidden from git.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
# shellcheck source=lib/git-identity.sh
. "$here/lib/git-identity.sh"
use_test_git_identity "$tmp"
# shellcheck source=../lib/node-modules-store.sh
. "$here/../lib/node-modules-store.sh"
export NODE_MODULES_STORE="$tmp/store" BUN_LOG="$tmp/bun.log" PATH="$tmp/bin:$PATH"
store=$NODE_MODULES_STORE
mkdir "$tmp/bin"
# The fake bun: install writes a package (slowly when BUN_SLOW is set, running BUN_DURING when set) or fails with INSTALL_EXIT; add writes into
# node_modules like a real add, so a read only entry makes it fail.
cat > "$tmp/bin/bun" <<'STUB'
#!/bin/sh
case "$1" in
  install)
    echo "install $PWD" >> "$BUN_LOG"
    [ -z "${INSTALL_EXIT:-}" ] || { echo "error: fake install failed"; exit "$INSTALL_EXIT"; }
    mkdir -p node_modules/pkg node_modules/.cache
    [ -z "${BUN_SLOW:-}" ] || sleep "$BUN_SLOW"
    [ -z "${BUN_DURING:-}" ] || sh -c "$BUN_DURING"
    cp bun.lock node_modules/pkg/index.js ;;
  add)
    mkdir node_modules/"$2" 2>/dev/null || { echo "EACCES: Permission denied"; exit 1; } ;;
esac
STUB
chmod +x "$tmp/bin/bun"
installs() { [ -f "$BUN_LOG" ] && wc -l < "$BUN_LOG" | tr -d ' ' || echo 0; }
entries() { find "$store/repo-web" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l | tr -d ' '; }
g() { git -C "$1" "${@:2}" >/dev/null; }
stampof() { cat "$1/node_modules/.node-modules-store-key" 2>/dev/null; }

git init -q -b main "$tmp/repo"
mkdir -p "$tmp/repo/web/prisma"
echo '{}' > "$tmp/repo/web/package.json"; echo lock1 > "$tmp/repo/web/bun.lock"
echo 'model A {}' > "$tmp/repo/web/prisma/schema.prisma"
g "$tmp/repo" add -A; g "$tmp/repo" commit -qm one
g "$tmp/repo" worktree add -q --detach "$tmp/wt1"
g "$tmp/repo" worktree add -q --detach "$tmp/wt2"
g "$tmp/repo" worktree add -q --detach "$tmp/wt3"

# T1: the first worktree builds its key's entry; a second with the same lockfile links to it with no install.
nm_store_link "$tmp/wt1/web" 2>/dev/null && ok || bad "T1 first link exits 0"
key1=$(nm_store_key "$tmp/wt1/web")
[ ! -L "$tmp/wt1/web/node_modules" ] && [ "$(stampof "$tmp/wt1/web")" = "repo-web/$key1" ] && ok || bad "T1 node_modules is a real folder cloned from <store>/repo-web/<key>"
[ "$(cat "$tmp/wt1/web/node_modules/pkg/index.js")" = lock1 ] && ok || bad "T1 the clone holds the entry's packages"
nm_store_link "$tmp/wt2/web" 2>/dev/null && ok || bad "T1 second link exits 0"
[ "$(stampof "$tmp/wt2/web")" = "$(stampof "$tmp/wt1/web")" ] && ok || bad "T1 both worktrees clone one entry"
[ "$(installs)" = 1 ] && ok || bad "T1 one install for two worktrees ($(installs))"
nm_store_link "$tmp/wt2/web" 2>/dev/null && [ "$(installs)" = 1 ] && ok || bad "T1 a linked worktree is left alone"
[ -f "$store/repo-web/$key1/web/package.json" ] || [ -f "$store/repo-web/$key1/package.json" ] && ok || bad "T1 the entry holds the project files beside node_modules"

# T8: the link is invisible to git, through an exclude shared by every worktree of the repo.
[ -z "$(git -C "$tmp/wt1" status --porcelain)" ] && ok || bad "T8 git status is empty in a linked worktree"
[ -z "$(git -C "$tmp/wt2" status --porcelain)" ] && ok || bad "T8 git status is empty in the second worktree"
[ "$(grep -cxF /web/node_modules "$tmp/repo/.git/info/exclude")" = 1 ] && ok || bad "T8 one exclude line"

# T2: a different lockfile gets its own entry and leaves the first unchanged.
before=$(cd "$store/repo-web/$key1" && find . -type f -exec cat {} + | nm_store_sum)
echo lock2 > "$tmp/wt3/web/bun.lock"
nm_store_link "$tmp/wt3/web" 2>/dev/null && ok || bad "T2 link exits 0"
[ "$(entries)" = 2 ] && ok || bad "T2 a second entry ($(entries))"
[ "$(cat "$tmp/wt3/web/node_modules/pkg/index.js")" = lock2 ] && ok || bad "T2 the new entry has the new lockfile's packages"
[ "$(cd "$store/repo-web/$key1" && find . -type f -exec cat {} + | nm_store_sum)" = "$before" ] && ok || bad "T2 the first entry is unchanged"

# T3: the same lockfile with another Prisma schema gets its own entry.
git -C "$tmp/wt3" checkout -q -- web/bun.lock
echo 'model B {}' > "$tmp/wt3/web/prisma/schema.prisma"
[ "$(nm_store_key "$tmp/wt3/web")" != "$key1" ] && ok || bad "T3 the schema is part of the key"
nm_store_link "$tmp/wt3/web" 2>/dev/null && [ "$(entries)" = 3 ] && ok || bad "T3 a schema change gives a third entry ($(entries))"

# T6: a lockfile change in a linked worktree relinks it at the next link call (worker startup), old entry kept.
echo lock6 > "$tmp/wt2/web/bun.lock"
nm_store_link "$tmp/wt2/web" 2>/dev/null && ok || bad "T6 relink exits 0"
[ "$(cat "$tmp/wt2/web/node_modules/pkg/index.js")" = lock6 ] && ok || bad "T6 the worktree follows its new lockfile"
[ "$(stampof "$tmp/wt1/web")" = "repo-web/$key1" ] && [ -d "$store/repo-web/$key1/node_modules" ] && ok || bad "T6 the sibling keeps its entry"
grep -qsx "repo-web/$key1" "$store"/retired/repo-web-*/node_modules/.node-modules-store-key && ok || bad "T6 the old clone moves to retired/, never deleted"
git -C "$tmp/wt2" checkout -q -- web/bun.lock
nm_store_link "$tmp/wt2/web" 2>/dev/null

# T7: bun add in one worktree changes only its own clone; the entry and the sibling's clone stay byte identical.
before=$(cd "$store/repo-web/$key1" && find . -exec ls -ld {} + | nm_store_sum)
sib=$(cd "$tmp/wt1/web/node_modules" && find . -type f -exec cat {} + | nm_store_sum)
(cd "$tmp/wt2/web" && bun add newpkg >/dev/null 2>&1) && ok || bad "T7 bun add in a worktree succeeds in its own clone"
[ -d "$tmp/wt2/web/node_modules/newpkg" ] && ok || bad "T7 the new package lands in that worktree"
[ ! -e "$store/repo-web/$key1/node_modules/newpkg" ] && [ ! -e "$tmp/wt1/web/node_modules/newpkg" ] && ok || bad "T7 no package written into the entry or the sibling"
[ "$(cd "$store/repo-web/$key1" && find . -exec ls -ld {} + | nm_store_sum)" = "$before" ] && ok || bad "T7 the entry is byte identical"
[ "$(cd "$tmp/wt1/web/node_modules" && find . -type f -exec cat {} + | nm_store_sum)" = "$sib" ] && ok || bad "T7 the sibling's clone is byte identical"
[ -w "$store/repo-web/$key1/node_modules/.cache" ] && ok || bad "T7 the .cache dot folder stays writable for postinstall"
[ -w "$store/repo-web/$key1/node_modules/pkg/index.js" ] && ok || bad "T7 package files keep their mode, so copies of them stay writable"
[ ! -w "$store/repo-web/$key1/node_modules/pkg" ] && ok || bad "T7 package folders are read only"

# T5: a failed build leaves no entry, no link and no temp folder, and exits non zero with the install error.
g "$tmp/repo" worktree add -q --detach "$tmp/wt5"
echo lock5 > "$tmp/wt5/web/bun.lock"
n=$(entries)
INSTALL_EXIT=3 nm_store_link "$tmp/wt5/web" 2>"$tmp/t5.err"; rc=$?
[ "$rc" != 0 ] && ok || bad "T5 a failed build exits non zero"
grep -q 'fake install failed' "$tmp/t5.err" && ok || bad "T5 the install error is shown"
[ "$(entries)" = "$n" ] && ok || bad "T5 no entry"
[ ! -e "$tmp/wt5/web/node_modules" ] && [ ! -L "$tmp/wt5/web/node_modules" ] && ok || bad "T5 no link"
[ -z "$(find "$store" -maxdepth 2 -name '.tmp-*' -o -maxdepth 2 -name '.lock-*')" ] && ok || bad "T5 no temp folder or lock left"

# T4: two setups for one key at once build once, both link, and the entry is never visible half built.
g "$tmp/repo" worktree add -q --detach "$tmp/wt4a"
g "$tmp/repo" worktree add -q --detach "$tmp/wt4b"
echo lock4 > "$tmp/wt4a/web/bun.lock"; echo lock4 > "$tmp/wt4b/web/bun.lock"
key4=$(nm_store_key "$tmp/wt4a/web")
n=$(installs)
: > "$tmp/t4.half"
( for _ in $(seq 1 60); do
    if [ -d "$store/repo-web/$key4" ] && [ ! -f "$store/repo-web/$key4/node_modules/pkg/index.js" ]; then echo half >> "$tmp/t4.half"; fi
    sleep 0.05
  done ) & watcher=$!
BUN_SLOW=1 nm_store_link "$tmp/wt4a/web" 2>/dev/null & pa=$!
BUN_SLOW=1 nm_store_link "$tmp/wt4b/web" 2>/dev/null; rb=$?
wait "$pa"; ra=$?
wait "$watcher"
[ "$ra" = 0 ] && [ "$rb" = 0 ] && ok || bad "T4 both setups exit 0 ($ra $rb)"
[ "$(installs)" = $((n + 1)) ] && ok || bad "T4 one build for two setups ($n -> $(installs))"
[ "$(stampof "$tmp/wt4a/web")" = "repo-web/$key4" ] \
  && [ "$(stampof "$tmp/wt4b/web")" = "repo-web/$key4" ] && ok || bad "T4 both clone the one entry"
[ ! -s "$tmp/t4.half" ] && ok || bad "T4 no half built entry was visible"

# A stale lock from a builder that died is taken over.
g "$tmp/repo" worktree add -q --detach "$tmp/wts"
echo locks > "$tmp/wts/web/bun.lock"
keys=$(nm_store_key "$tmp/wts/web")
mkdir "$store/repo-web/.lock-$keys"; echo 999999 > "$store/repo-web/.lock-$keys/pid"
nm_store_link "$tmp/wts/web" 2>/dev/null && [ -n "$(stampof "$tmp/wts/web")" ] && ok || bad "a dead builder's lock is taken over"

# Two builders both took over a dead lock: the other one finishes its entry while this one installs. This one discards
# its copy and clones the first entry, leaving no temp folder in the store or inside the entry.
g "$tmp/repo" worktree add -q --detach "$tmp/wtd"
echo lockd > "$tmp/wtd/web/bun.lock"
keyd=$(nm_store_key "$tmp/wtd/web")
entd="$store/repo-web/$keyd"
BUN_DURING="mkdir -p '$entd/node_modules/pkg' && echo first > '$entd/node_modules/pkg/index.js'" \
  nm_store_link "$tmp/wtd/web" 2>/dev/null && ok || bad "the later builder exits 0"
[ "$(cat "$entd/node_modules/pkg/index.js")" = first ] && ok || bad "the first builder's entry is kept"
[ "$(cat "$tmp/wtd/web/node_modules/pkg/index.js")" = first ] && ok || bad "the later builder clones the first entry"
[ -z "$(find "$store/repo-web" -maxdepth 2 -name ".tmp-$keyd.*")" ] && ok || bad "the later builder's copy is discarded"

# A real folder stays without --relink-real; with it, the folder moves to retired/ and is never deleted.
g "$tmp/repo" worktree add -q --detach "$tmp/wtr"
mkdir "$tmp/wtr/web/node_modules"; echo mine > "$tmp/wtr/web/node_modules/marker"
nm_store_link "$tmp/wtr/web" 2>/dev/null && [ -z "$(stampof "$tmp/wtr/web")" ] && ok || bad "a real folder stays by default"
nm_store_link --relink-real "$tmp/wtr/web" 2>/dev/null && [ -n "$(stampof "$tmp/wtr/web")" ] && ok || bad "--relink-real clones"
grep -qs mine "$store"/retired/repo-web-*/node_modules/marker && ok || bad "the real folder is kept in retired/"

# A symbolic link from the first store version is replaced by a clone; the link is only a link, so nothing is retired.
g "$tmp/repo" worktree add -q --detach "$tmp/wtl"
ln -s "$store/repo-web/$key1/node_modules" "$tmp/wtl/web/node_modules"
nm_store_link "$tmp/wtl/web" 2>/dev/null && [ ! -L "$tmp/wtl/web/node_modules" ] && [ "$(stampof "$tmp/wtl/web")" = "repo-web/$key1" ] && ok || bad "a legacy link becomes a clone"

# Where the filesystem cannot clone, a full copy is made and reported.
mkdir "$tmp/nocow"
printf '#!/bin/sh\ncase " $* " in *" -c "*|*--reflink*) exit 1 ;; esac\nexec /bin/cp "$@"\n' > "$tmp/nocow/cp"
chmod +x "$tmp/nocow/cp"
g "$tmp/repo" worktree add -q --detach "$tmp/wtc"
PATH="$tmp/nocow:$PATH" nm_store_link "$tmp/wtc/web" 2>"$tmp/nocow.err" && [ "$(stampof "$tmp/wtc/web")" = "repo-web/$key1" ] && ok || bad "no clone support still copies"
grep -q 'cannot clone, making a full copy' "$tmp/nocow.err" && ok || bad "the full copy is reported"
[ -w "$tmp/wtc/web/node_modules/pkg" ] && ok || bad "the copy is writable"
[ -z "$(find "$tmp/wtc/web" -maxdepth 1 -name '.node_modules.store-tmp.*')" ] && ok || bad "no clone temp folder is left"

# #2281: a read only temp tree (what an interrupted clone leaves) is removed.
mkdir -p "$tmp/rotmp/a/b"; echo x > "$tmp/rotmp/a/b/f"; chmod -R a-w "$tmp/rotmp"
nm_store_rm_tmp "$tmp/rotmp" && [ ! -e "$tmp/rotmp" ] && ok || bad "a read only temp tree is removed"

# #2281: a TERM during the clone removes the temp folder. The fake cp copies, makes the copy read only, then signals.
g "$tmp/repo" worktree add -q --detach "$tmp/wti"
mkdir "$tmp/sig"
cat > "$tmp/sig/cp" <<'STUB'
#!/bin/sh
/bin/cp "$@" || exit 1
for last; do :; done
case "$last" in *store-tmp*) chmod -R a-w "$last"; kill -TERM "$PPID" ;; esac
STUB
chmod +x "$tmp/sig/cp"
rc=0; PATH="$tmp/sig:$PATH" bash -c '. "$1"; nm_store_link "$2"; echo survived' _ "$here/../lib/node-modules-store.sh" "$tmp/wti/web" \
  >"$tmp/sig.out" 2>&1 || rc=$?
[ "$rc" = 143 ] && ! grep -q survived "$tmp/sig.out" && ok || bad "a TERM during the clone stops the caller ($rc)"
[ -z "$(find "$tmp/wti/web" -maxdepth 1 -name '.node_modules.store-tmp.*')" ] && ok || bad "an interrupted clone leaves no temp folder"

# #2281: the caller's TERM trap is back, and runs, after a successful nm_store_link.
g "$tmp/repo" worktree add -q --detach "$tmp/wtk"
bash -c '. "$1"; trap "echo caller-term > \"$3\"; exit 0" TERM; nm_store_link "$2" || exit 1; kill -TERM $$; sleep 1' \
  _ "$here/../lib/node-modules-store.sh" "$tmp/wtk/web" "$tmp/term.out" 2>/dev/null
[ "$(stampof "$tmp/wtk/web")" = "repo-web/$key1" ] && [ "$(cat "$tmp/term.out" 2>/dev/null)" = caller-term ] && ok \
  || bad "the caller's TERM trap runs after a successful link"

# #2281: a failed stamp write (a folder already named like the stamp in the entry) returns 1, leaves no temp folder,
# and leaves the worktree's node_modules as it was.
g "$tmp/repo" worktree add -q --detach "$tmp/wtbad"
echo locks > "$tmp/wtbad/web/bun.lock"
keys=$(nm_store_key "$tmp/wtbad/web")
NODE_MODULES_STORE="$tmp/store2" nm_store_link "$tmp/wtbad/web" 2>/dev/null # builds the entry for this key
chmod u+w "$tmp/store2/repo-web/$keys/node_modules"; mkdir "$tmp/store2/repo-web/$keys/node_modules/.node-modules-store-key"
rm -rf "$tmp/wtbad/web/node_modules"; mkdir "$tmp/wtbad/web/node_modules"; echo old > "$tmp/wtbad/web/node_modules/marker"
echo repo-web/old > "$tmp/wtbad/web/node_modules/.node-modules-store-key"
rc=0; NODE_MODULES_STORE="$tmp/store2" nm_store_link "$tmp/wtbad/web" 2>"$tmp/stamp.err" || rc=$?
[ "$rc" != 0 ] && ok || bad "a failed stamp write returns non-zero"
[ -z "$(find "$tmp/wtbad/web" -maxdepth 1 -name '.node_modules.store-tmp.*')" ] && ok || bad "a failed stamp write leaves no temp folder"
[ "$(cat "$tmp/wtbad/web/node_modules/marker" 2>/dev/null)" = old ] && [ "$(stampof "$tmp/wtbad/web")" = repo-web/old ] && ok \
  || bad "a failed stamp write leaves node_modules unchanged"
grep -q 'could not write the stamp' "$tmp/stamp.err" && ok || bad "the failed stamp write is reported"

# No lockfile: nothing is linked and the call succeeds.
mkdir "$tmp/nolock"; echo '{}' > "$tmp/nolock/package.json"
nm_store_link "$tmp/nolock" 2>/dev/null && [ ! -e "$tmp/nolock/node_modules" ] && ok || bad "no lockfile links nothing"

echo "node-modules-store: $pass passed, $fail failed"
[ "$fail" = 0 ]
