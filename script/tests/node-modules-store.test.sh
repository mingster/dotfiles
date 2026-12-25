#!/usr/bin/env bash
# Tests for lib/node-modules-store.sh (#2217) with real git worktrees and a fake bun: one entry per dependency key,
# cloned into each worktree, built once under a lock, never visible half built, never changed by a worktree, hidden from git.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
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
# The fake bun: install writes a package (held at BUN_HOLD until that directory's release file appears, running
# BUN_DURING when set) or fails with INSTALL_EXIT; add writes into node_modules like a real add, so a read only entry makes it fail.
cat > "$tmp/bin/bun" <<'STUB'
#!/bin/sh
case "$1" in
  install)
    echo "install $PWD" >> "$BUN_LOG"
    [ -z "${INSTALL_EXIT:-}" ] || { echo "error: fake install failed"; exit "$INSTALL_EXIT"; }
    mkdir -p node_modules/pkg node_modules/.cache
    if [ -n "${BUN_HOLD:-}" ]; then
      mkdir -p "$BUN_HOLD"
      echo held > "$BUN_HOLD/ready"
      _i=0
      while [ ! -f "$BUN_HOLD/release" ]; do
        _i=$((_i + 1))
        [ "$_i" -le 4000 ] || exit 1
        sleep 0.05
      done
    fi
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
# The build holds inside bun until the other setup sleeps on the live lock, so a slow start cannot miss the overlap.
g "$tmp/repo" worktree add -q --detach "$tmp/wt4a"
g "$tmp/repo" worktree add -q --detach "$tmp/wt4b"
echo lock4 > "$tmp/wt4a/web/bun.lock"; echo lock4 > "$tmp/wt4b/web/bun.lock"
key4=$(nm_store_key "$tmp/wt4a/web")
n=$(installs)
hold=$tmp/t4hold
mkdir "$hold"
: > "$tmp/t4.half"
sleep() {
  if [ -d "$store/repo-web/.lock-$key4" ] && [ ! -d "$store/repo-web/$key4/node_modules" ]; then
    sh -c 'echo $PPID' >> "$hold/waiting"
  fi
  command sleep "$@"
}
( _w=0
  while [ ! -f "$hold/a.rc" ] || [ ! -f "$hold/b.rc" ]; do
    if [ -d "$store/repo-web/$key4" ] && [ ! -f "$store/repo-web/$key4/node_modules/pkg/index.js" ]; then echo half >> "$tmp/t4.half"; fi
    _w=$((_w + 1))
    [ "$_w" -le 2400 ] || break
    sleep 0.05
  done ) & watcher=$!
( sh -c 'echo $PPID' > "$hold/a.pid"; BUN_HOLD=$hold nm_store_link "$tmp/wt4a/web" >/dev/null 2>&1; echo $? > "$hold/a.rc" ) & pa=$!
( sh -c 'echo $PPID' > "$hold/b.pid"; BUN_HOLD=$hold nm_store_link "$tmp/wt4b/web" >/dev/null 2>&1; echo $? > "$hold/b.rc" ) & pb=$!
synced=0
_i=0
while [ "$_i" -lt 1200 ]; do
  _i=$((_i + 1))
  if [ ! -s "$hold/a.pid" ] || [ ! -s "$hold/b.pid" ] || [ ! -s "$hold/ready" ]; then sleep 0.05; continue; fi
  [ "$(installs)" = $((n + 1)) ] || break
  ap=$(cat "$hold/a.pid"); bp=$(cat "$hold/b.pid")
  if grep -qxF "$ap" "$hold/waiting" 2>/dev/null || grep -qxF "$bp" "$hold/waiting" 2>/dev/null; then synced=1; break; fi
  sleep 0.05
done
: > "$hold/release"
wait "$pa" "$pb" "$watcher"
unset -f sleep
ra=$(cat "$hold/a.rc" 2>/dev/null || echo missing); rb=$(cat "$hold/b.rc" 2>/dev/null || echo missing)
[ "$ra" = 0 ] && [ "$rb" = 0 ] && ok || bad "T4 both setups exit 0 ($ra $rb)"
[ "$synced" = 1 ] && ok || bad "T4 the second setup waited while the first build held the lock"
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

# #2386: nm_store_prune. HOME is a temp folder, so the real store is out of reach.
unset NODE_MODULES_STORE_RETIRED_MINUTES NM_STORE_LSOF WRAP_UP_WORKSPACES_ROOT WRAP_UP_PROJECTS_ROOT WRAP_UP_ORCA_RH_ROOT
ago() { # <minutes> <path>...: set the mtime that many minutes back (BSD date, else GNU date)
  local at=$(($(date +%s) - $1 * 60)) stamp
  stamp=$(date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null) || stamp=$(date -d "@$at" +%Y%m%d%H%M.%S)
  shift; touch -h -t "$stamp" "$@"
}
k1=111111111111111111111111 k2=222222222222222222222222 k3=333333333333333333333333 k4=444444444444444444444444
k5=555555555555555555555555 k6=666666666666666666666666
ph="$tmp/ph"; ps="$ph/store"; p="$ps/proj"
sleep 600 & live=$!
fixture() {
  chmod -R u+w "$ph" 2>/dev/null; rm -rf "$ph"
  mkdir -p "$p" "$ps/retired/old/node_modules/pkg" "$ps/retired/recent/node_modules" "$ps/empty" "$ps/.dotproj"
  local k
  for k in $k1 $k2 $k3 $k4 $k5; do mkdir -p "$p/$k/node_modules/pkg"; echo x > "$p/$k/node_modules/pkg/index.js"; done
  mkdir -p "$p/notakey" "$p/.tmp-$k6.old" "$p/.tmp-$k6.new" "$p/.tmp-$k5.busy" "$p/.tmp-$k6.ro/node_modules/pkg"
  : > "$p/.tmp-$k6.old.log"; : > "$p/.tmp-$k6.new.log"; : > "$p/.tmp-$k5.busy.log"
  mkdir "$p/.lock-$k5" "$p/.lock-dead" "$p/.lock-nopid" "$p/.lock-fresh" "$p/.lock-alive"
  echo "$live" > "$p/.lock-$k5/pid"; echo "$live" > "$p/.lock-alive/pid"
  echo 999999 > "$p/.lock-dead/pid"; echo 999999 > "$p/.lock-fresh/pid"
  chmod -R a-w "$p/$k3/node_modules" "$p/.tmp-$k6.ro/node_modules" "$ps/retired/old/node_modules"
  ago 100 "$p/$k1"; ago 200 "$p/$k2"; ago 300 "$p/$k3"; ago 400 "$p/$k4"; ago 500 "$p/$k5" "$p/notakey"
  ago 90 "$p/.tmp-$k6.old" "$p/.tmp-$k6.old.log" "$p/.tmp-$k5.busy" "$p/.tmp-$k5.busy.log" "$p/.tmp-$k6.ro" \
    "$p/.lock-$k5" "$p/.lock-dead" "$p/.lock-nopid" "$p/.lock-alive"
  ago 16 "$ps/retired/old"; ago 13 "$ps/retired/recent"
}
prune() { rc=0; ( HOME=${PH:-$ph} NODE_MODULES_STORE=${PS:-$ps}; nm_store_prune "$@" ) > "$tmp/prune.out" 2>&1 || rc=$?; }
snapshot() { find "$ph" -exec ls -ld {} + | nm_store_sum; }
gone="$p/$k2 $p/$k3 $p/$k4 $p/.tmp-$k6.old $p/.tmp-$k6.old.log $p/.tmp-$k6.ro $p/.lock-dead $p/.lock-nopid $ps/retired/old"
stay="$p/$k1 $p/$k5 $p/notakey $p/.tmp-$k6.new $p/.tmp-$k6.new.log $p/.tmp-$k5.busy $p/.tmp-$k5.busy.log
  $p/.lock-$k5 $p/.lock-fresh $p/.lock-alive $ps/retired/recent"

fixture; before=$(snapshot)
for mode in --dry-run ''; do
  prune $mode
  [ "$rc" = 0 ] && [ "$(snapshot)" = "$before" ] && ok || bad "prune dry run (${mode:-default}) changes nothing ($rc)"
  for f in $gone; do grep -qF "would remove $f (" "$tmp/prune.out" && ok || bad "prune dry run lists $f"; done
  for f in $stay; do ! grep -qF "would remove $f (" "$tmp/prune.out" && ok || bad "prune dry run does not list $f"; done
done
prune --apply
[ "$rc" = 0 ] && ok || { bad "prune apply exits 0 ($rc)"; cat "$tmp/prune.out"; }
for f in $gone; do [ ! -e "$f" ] && ok || bad "prune removes $f"; done
for f in $stay; do [ -e "$f" ] && ok || bad "prune keeps $f"; done
[ -z "$(find "$p" -maxdepth 1 -name '.tmp-*.prune*')" ] && ok || bad "prune leaves no renamed key behind"
kill "$live"; wait "$live" 2>/dev/null
prune --apply
[ ! -e "$p/$k5" ] && [ ! -e "$p/.lock-$k5" ] && [ ! -e "$p/.tmp-$k5.busy" ] && [ -d "$p/$k1" ] && ok \
  || bad "once the builder dies its old lock, temp folder and old key go"

# A project whose keys are all under 15 minutes old (a checkout may be cloning one right now), empty folders and a missing store are fine.
chmod -R u+w "$ph"; rm -rf "$ph"; mkdir -p "$ps/empty" "$ps/retired" "$ps/two/$k1" "$ps/two/$k2"
prune --apply
[ "$rc" = 0 ] && [ ! -s "$tmp/prune.out" ] && [ -d "$ps/two/$k1" ] && [ -d "$ps/two/$k2" ] && ok || bad "nothing to prune is quiet ($rc)"
PS="$ph/none" prune --apply; [ "$rc" = 0 ] && ok || bad "a missing store is fine ($rc)"
prune --bogus; [ "$rc" = 64 ] && ok || bad "an unknown argument is refused ($rc)"

# Links anywhere from HOME down to the store, or at an entry: refused, and the target keeps everything.
for at in '' /a /a/store; do
  fixture; mkdir "$ph/a"; mv "$ps" "$ph/a/store"
  rm -rf "$tmp/ext"; mv "$ph$at" "$tmp/ext"; ln -s "$tmp/ext" "$ph$at"
  before=$(find "$tmp/ext" | nm_store_sum)
  PS="$ph/a/store" prune --apply
  [ "$rc" = 2 ] && grep -qF "$ph$at is a link" "$tmp/prune.out" && [ "$(find "$tmp/ext" | nm_store_sum)" = "$before" ] && ok \
    || bad "a link at HOME$at is refused ($rc)"
  rm -f "$ph$at"; chmod -R u+w "$tmp/ext"
done
for at in proj retired proj/$k4 proj/.tmp-$k6.old proj/.lock-dead retired/old; do
  fixture; chmod -R u+w "$ps"; rm -rf "$tmp/ext"; mv "$ps/$at" "$tmp/ext"; ln -s "$tmp/ext" "$ps/$at"
  mkdir -p "$tmp/ext/inside"; ago 20000 "$tmp/ext" "$ps/$at"
  before=$(find "$tmp/ext" | nm_store_sum)
  prune --apply
  [ "$rc" = 2 ] && [ -L "$ps/$at" ] && [ "$(find "$tmp/ext" | nm_store_sum)" = "$before" ] && ok || bad "a linked $at is refused ($rc)"
done
fixture
for bad_root in "$ph" "$ph/" "$tmp/store" "$ph/store/../store"; do
  before=$(find "$bad_root" | nm_store_sum)
  PS="$bad_root" prune --apply
  [ "$rc" = 2 ] && [ "$(find "$bad_root" | nm_store_sum)" = "$before" ] && ok || bad "a store at $bad_root is refused ($rc)"
done
chmod -R u+w "$ph"

# #2835: the retired/ age is NODE_MODULES_STORE_RETIRED_MINUTES, and an entry a process holds open stays.
r="$ps/retired"
retired_fixture() {
  chmod -R u+w "$ph" 2>/dev/null; rm -rf "$ph"
  mkdir -p "$r/two-hours/node_modules" "$r/half-hour/node_modules"
  ago 120 "$r/two-hours"; ago 30 "$r/half-hour"
}
retired_fixture; prune --apply
[ "$rc" = 0 ] && [ ! -e "$r/two-hours" ] && [ ! -e "$r/half-hour" ] && ok || bad "the default removes entries over 15 minutes ($rc)"
retired_fixture
NODE_MODULES_STORE_RETIRED_MINUTES=60 prune --dry-run
grep -qF "would remove $r/two-hours (" "$tmp/prune.out" && ! grep -qF "$r/half-hour" "$tmp/prune.out" \
  && [ -d "$r/two-hours" ] && ok || bad "a 60 minute dry run reports the old entry only and removes nothing"
NODE_MODULES_STORE_RETIRED_MINUTES=60 prune --apply
[ "$rc" = 0 ] && [ ! -e "$r/two-hours" ] && [ -d "$r/half-hour" ] && ok || bad "60 minutes removes 2 hours and keeps 30 minutes ($rc)"
retired_fixture; ago 10 "$r/half-hour"; NODE_MODULES_STORE_RETIRED_MINUTES=soon prune --apply
[ ! -e "$r/two-hours" ] && [ -d "$r/half-hour" ] && ok || bad "a value that is not a number falls back to 15 minutes"

# The fake lsof lists one open path (FAKE_OPEN), by its resolved name as the real one does.
cat > "$tmp/bin/fake-lsof" <<'STUB'
#!/bin/sh
printf 'p1\nn/\n'
[ -z "${FAKE_OPEN:-}" ] || printf 'n%s\n' "$FAKE_OPEN"
exit "${FAKE_LSOF_RC:-0}"
STUB
chmod +x "$tmp/bin/fake-lsof"
for held in two-hours two-hours/node_modules/addon.node; do
  retired_fixture; real=$(cd -P "$r" && pwd -P)
  for mode in --dry-run --apply; do
    FAKE_OPEN="$real/$held" NM_STORE_LSOF="$tmp/bin/fake-lsof" NODE_MODULES_STORE_RETIRED_MINUTES=60 prune $mode
    [ "$rc" = 0 ] && [ -d "$r/two-hours" ] && grep -qF "keep $r/two-hours (in use)" "$tmp/prune.out" \
      && ! grep -qF "remove $r/two-hours" "$tmp/prune.out" && ok || bad "an open $held is kept in $mode ($rc)"
  done
done
retired_fixture; real=$(cd -P "$r" && pwd -P)
FAKE_OPEN="$real/two-hours-other/f" NM_STORE_LSOF="$tmp/bin/fake-lsof" NODE_MODULES_STORE_RETIRED_MINUTES=60 prune --apply
[ ! -e "$r/two-hours" ] && ok || bad "an open sibling with a longer name does not hold the entry"
retired_fixture
FAKE_LSOF_RC=1 NM_STORE_LSOF="$tmp/bin/fake-lsof" NODE_MODULES_STORE_RETIRED_MINUTES=60 prune --apply
[ "$rc" = 2 ] && [ -d "$r/two-hours" ] && grep -qF 'cannot list open files' "$tmp/prune.out" && ok || bad "a failed lsof keeps the entry ($rc)"
NM_STORE_LSOF="$tmp/no-such-lsof" NODE_MODULES_STORE_RETIRED_MINUTES=60 prune --apply
[ "$rc" = 0 ] && [ ! -e "$r/two-hours" ] && ok || bad "with no lsof the age alone decides ($rc)"
# The real lsof sees a working directory inside an entry.
if command -v lsof >/dev/null 2>&1; then
  retired_fixture; (cd "$r/two-hours/node_modules" && exec sleep 600) & held=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do lsof -a -p "$held" -d cwd -Fn 2>/dev/null | grep -q two-hours && break; sleep 1; done
  NODE_MODULES_STORE_RETIRED_MINUTES=60 prune --apply
  [ -d "$r/two-hours" ] && ok || bad "a real process working in an entry keeps it"
  kill "$held"; wait "$held" 2>/dev/null
fi

# #2972: a key a checkout references stays, however old: by the stamp of its clone, by a legacy link, or by its lockfile alone.
refs_fixture() {
  chmod -R u+w "$ph" 2>/dev/null; rm -rf "$ph"
  local ws="$ph/orca/workspaces/app" main="$ph/projects/app" out="$ph/elsewhere/tree"
  mkdir -p "$ws/feature/web/node_modules" "$ws/legacy" "$main" "$ph/orca-rh/run" "$ph/elsewhere"
  echo "app-web/$k2" > "$ws/feature/web/node_modules/.node-modules-store-key"
  ln -s "$ps/app/$k3/node_modules" "$ws/legacy/node_modules"
  echo lock-main > "$main/bun.lock"; lk=$(nm_store_key "$main")
  g "$main" init -q; g "$main" add bun.lock; g "$main" commit -qm base
  g "$main" worktree add -q --detach "$out"; echo lock-out > "$out/bun.lock"; ok_out=$(nm_store_key "$out")
  for k in $k1 $k2 $k3 $k4 "$lk" "$ok_out"; do mkdir -p "$ps/app/$k/node_modules/pkg"; echo x > "$ps/app/$k/node_modules/pkg/f"; done
  chmod -R a-w "$ps/app/$k4/node_modules"
  ago 100 "$ps/app/$k1"; ago 5000 "$ps/app/$k2"; ago 5000 "$ps/app/$k3"; ago 200 "$ps/app/$k4"; ago 5000 "$ps/app/$lk"; ago 5000 "$ps/app/$ok_out"
}
refs_fixture; prune --apply
[ "$rc" = 0 ] && [ ! -e "$ps/app/$k4" ] && ok || { bad "an unreferenced key that is not the newest goes ($rc)"; cat "$tmp/prune.out"; }
for k in "$k1 newest" "$k2 clone-stamp" "$k3 legacy-link" "$lk main-checkout-lockfile" "$ok_out worktree-elsewhere-lockfile"; do
  [ -d "$ps/app/${k%% *}/node_modules/pkg" ] && ok || bad "prune keeps the key: ${k#* }"
done
refs_fixture; chmod 000 "$ph/projects"; prune --apply; chmod 755 "$ph/projects"
if [ "$(id -u)" != 0 ]; then
  [ "$rc" = 2 ] && [ -d "$ps/app/$k4" ] && grep -qF 'cannot list checkouts' "$tmp/prune.out" && ok || bad "an unreadable checkout root keeps every key ($rc)"
fi
refs_fixture; real=$(cd -P "$ps" && pwd -P)
FAKE_OPEN="$real/app/$k4/node_modules/pkg/f" NM_STORE_LSOF="$tmp/bin/fake-lsof" prune --apply
[ "$rc" = 0 ] && [ -d "$ps/app/$k4" ] && grep -qF "keep $ps/app/$k4 (in use)" "$tmp/prune.out" && ok || bad "a key a process holds open stays ($rc)"
FAKE_LSOF_RC=1 NM_STORE_LSOF="$tmp/bin/fake-lsof" prune --apply
[ "$rc" = 2 ] && [ -d "$ps/app/$k4" ] && ok || bad "a failed lsof keeps the key ($rc)"
chmod -R u+w "$ph"

echo "node-modules-store: $pass passed, $fail failed"
[ "$fail" = 0 ]
