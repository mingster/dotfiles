#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# No network: run the transported remote script locally (stub ssh) with a fake package manager that records installs.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
heavy=$(cd "$here/.." && pwd)/remote-heavy.sh
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
export HOME="$tmp/home"; mkdir -p "$HOME" "$tmp/bin" "$tmp/lane"
pass=0; fail=0
check() { if [ "$2" = ok ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }

# The fake git: lanes are plain folders. ls-files lists the lockfile, so the store build copies it; there is no repo,
# so the store names the project after the folder and adds no exclude.
cat > "$tmp/bin/git" <<'STUB'
#!/bin/sh
case "$*" in
  *ls-files*) printf 'bun.lock\0' ;;
  *--git-common-dir*|*--is-inside-work-tree*|*--show-prefix*) exit 1 ;;
  *rev-parse*) echo fixture-sha ;;
esac
exit 0
STUB
printf '#!/bin/sh\nshift\nexec /bin/sh -c "$*"\n' > "$tmp/bin/ssh"
printf '#!/bin/sh\nshift 3\nexec "$@"\n' > "$tmp/gate"
# The fake installer counts runs and creates node_modules, like a real install.
printf '#!/bin/sh\necho "$1" >> "$INSTALL_LOG"\nmkdir -p node_modules\nexit "${INSTALL_EXIT:-0}"\n' > "$tmp/bin/bun"
chmod +x "$tmp/bin/git" "$tmp/bin/ssh" "$tmp/gate" "$tmp/bin/bun"
export INSTALL_LOG="$tmp/installs"
store="$HOME/.node-modules-store"
printf 'lock v1\n' > "$tmp/lane/bun.lock"

run_heavy() {
  PATH="$tmp/bin:$PATH" bash "$heavy" --host fixture --repo-dir checkout --dir "$tmp/lane" --gate "$tmp/gate" -- sh -c 'test -d node_modules' >"$tmp/out" 2>&1
}
installs() { [ -f "$INSTALL_LOG" ] && wc -l < "$INSTALL_LOG" | tr -d ' ' || echo 0; }
entries() { find "$store" -mindepth 2 -maxdepth 2 -type d ! -path '*/retired/*' ! -name '.*' | wc -l | tr -d ' '; }

# T9 (#2217): the remote run links node_modules to the remote host's store with the same helper.
if grep -q 'lib/node-modules-store.sh' "$heavy"; then check "the remote script carries the store helper" ok; else check "the remote script carries the store helper" bad; fi
run_heavy; rc=$?
if [ "$rc" -eq 0 ] && [ "$(installs)" = 1 ]; then check "a checkout with no install is installed before the step" ok; else check "a checkout with no install is installed before the step" bad; fi
case "$(cat "$tmp/lane/node_modules/.node-modules-store-key" 2>/dev/null)" in ?*/?*) check "node_modules is a clone from the remote store" ok ;; *) check "node_modules is a clone from the remote store" bad ;; esac
run_heavy
if [ "$(installs)" = 1 ]; then check "an unchanged lockfile does not reinstall" ok; else check "an unchanged lockfile does not reinstall" bad; fi
printf 'lock v2\n' > "$tmp/lane/bun.lock"
run_heavy
if [ "$(installs)" = 2 ] && [ "$(entries)" = 2 ]; then check "a changed lockfile builds a second entry" ok; else check "a changed lockfile builds a second entry" bad; fi
chmod -R u+w "$tmp/lane/node_modules"; rm -rf "$tmp/lane/node_modules"
run_heavy
if [ "$(installs)" = 2 ] && [ -f "$tmp/lane/node_modules/.node-modules-store-key" ]; then check "a missing node_modules clones again with no install" ok; else check "a missing node_modules clones again with no install" bad; fi
printf 'lock v3\n' > "$tmp/lane/bun.lock"
INSTALL_EXIT=1 run_heavy; rc=$?
if [ "$rc" -ne 0 ] && [ "$(entries)" = 2 ] && [ -z "$(find "$store" -name '.tmp-*')" ]; then check "a failed install exits non zero and leaves no entry" ok; else check "a failed install exits non zero and leaves no entry" bad; fi
# A real node_modules from before the store whose stamp no longer matches moves to retired/, never deleted.
chmod -R u+w "$tmp/lane/node_modules"; rm -rf "$tmp/lane/node_modules"; mkdir "$tmp/lane/node_modules"; echo keep > "$tmp/lane/node_modules/marker"
printf 'lock v1\n' > "$tmp/lane/bun.lock"; echo stale > "$tmp/lane/.remote-heavy-lock-sha"
run_heavy
if [ -f "$tmp/lane/node_modules/.node-modules-store-key" ] && grep -qs keep "$store"/retired/*/node_modules/marker; then check "an old real folder is moved to retired/" ok; else check "an old real folder is moved to retired/" bad; fi

# Two runs on one host never share an install log (#1599). Lane b fails after lane a has started writing.
export TMPDIR="$tmp/tmpd"; mkdir -p "$TMPDIR" "$tmp/lane-a" "$tmp/lane-b"
printf 'lock-a\n' > "$tmp/lane-a/bun.lock"; printf 'lock-b\n' > "$tmp/lane-b/bun.lock"
cat > "$tmp/bin/bun" <<'STUB'
#!/bin/sh
case "$(cat bun.lock)" in
  lock-b)
    for i in $(seq 1 3); do echo "LOG-B-$i"; done; : > "$SYNC/b-wrote"
    for i in $(seq 1 100); do [ -f "$SYNC/a-wrote" ] && break; sleep 0.1; done
    exit 1 ;;
  lock-a)
    for i in $(seq 1 100); do [ -f "$SYNC/b-wrote" ] && break; sleep 0.1; done; echo "LOG-A-line"; : > "$SYNC/a-wrote"
    for i in $(seq 1 100); do [ -f "$SYNC/b-done" ] && break; sleep 0.1; done
    mkdir -p node_modules; exit 0 ;;
esac
STUB
chmod +x "$tmp/bin/bun"
export SYNC="$tmp/sync"; mkdir -p "$SYNC"
heavy_lane() { PATH="$tmp/bin:$PATH" bash "$heavy" --host fixture --repo-dir checkout --dir "$tmp/$1" --gate "$tmp/gate" -- true >"$tmp/out-$1" 2>&1; echo $? > "$tmp/rc-$1"; }
heavy_lane lane-a & pa=$!
heavy_lane lane-b; : > "$SYNC/b-done"; wait "$pa"
if [ "$(cat "$tmp/rc-lane-b")" != 0 ] && [ "$(cat "$tmp/rc-lane-a")" = 0 ]; then check "concurrent runs: the failing one exits non zero, the other succeeds" ok; else check "concurrent runs: the failing one exits non zero, the other succeeds" bad; fi
if grep -q LOG-B-3 "$tmp/out-lane-b" && ! grep -q LOG-A "$tmp/out-lane-b"; then check "the failure tail shows only its own install output" ok; else check "the failure tail shows only its own install output" bad; fi
if [ -z "$(ls -A "$TMPDIR")" ]; then check "no install log is left in the temp dir" ok; else check "no install log is left in the temp dir" bad; fi
unset TMPDIR

# Schema in the key (#1725, #2217): a lockfile in the sub dir is found, an unchanged head skips, a schema only change
# links its own entry, and the project's postinstall (which generates the client) runs after each new link.
mkdir -p "$tmp/lane-s/web/prisma"
printf 'lock\n' > "$tmp/lane-s/web/bun.lock"; printf 'model A {}\n' > "$tmp/lane-s/web/prisma/schema.prisma"
printf '{"scripts":{"postinstall":"prisma generate"}}\n' > "$tmp/lane-s/web/package.json"
cat > "$tmp/bin/bun" <<'STUB'
#!/bin/sh
if [ "$1" = run ]; then echo "$2" >> "$GEN_LOG"; echo "postinstall: boom-line"; exit "${POSTINSTALL_EXIT:-0}"; fi
echo install >> "$INSTALL_LOG"; mkdir -p node_modules
STUB
chmod +x "$tmp/bin/bun"
export GEN_LOG="$tmp/gens"; : > "$INSTALL_LOG"; : > "$GEN_LOG"
run_sub() { PATH="$tmp/bin:$PATH" bash "$heavy" --host fixture --repo-dir checkout --dir "$tmp/lane-s" --sub web --gate "$tmp/gate" -- true >"$tmp/out" 2>&1; }
count() { wc -l < "$1" | tr -d ' '; }
run_sub
if [ "$(count "$INSTALL_LOG")" = 1 ] && [ "$(count "$GEN_LOG")" = 1 ] && [ -f "$tmp/lane-s/web/node_modules/.node-modules-store-key" ]; then check "a lockfile in the sub dir is found: builds once and runs the postinstall" ok; else check "a lockfile in the sub dir is found: builds once and runs the postinstall" bad; fi
run_sub
if [ "$(count "$INSTALL_LOG")" = 1 ] && [ "$(count "$GEN_LOG")" = 1 ]; then check "an unchanged head skips install and postinstall" ok; else check "an unchanged head skips install and postinstall" bad; fi
first=$(cat "$tmp/lane-s/web/node_modules/.node-modules-store-key")
printf 'model A {}\nmodel B {}\n' > "$tmp/lane-s/web/prisma/schema.prisma"
run_sub
if [ "$(cat "$tmp/lane-s/web/node_modules/.node-modules-store-key")" != "$first" ] && [ -d "$store/$first/node_modules" ] && [ "$(count "$GEN_LOG")" = 2 ]; then check "a schema only change links a new entry and keeps the old one" ok; else check "a schema only change links a new entry and keeps the old one" bad; fi
# A failing postinstall fails the run and drops the new clone, so the next run tries again.
printf 'model C {}\n' > "$tmp/lane-s/web/prisma/schema.prisma"
POSTINSTALL_EXIT=1 run_sub; rc=$?
if [ "$rc" -ne 0 ]; then check "a failing postinstall exits non zero" ok; else check "a failing postinstall exits non zero" bad; fi
if grep -q 'postinstall: boom-line' "$tmp/out"; then check "a failing postinstall prints its log line" ok; else check "a failing postinstall prints its log line" bad; fi
if [ ! -e "$tmp/lane-s/web/node_modules" ]; then check "a failing postinstall leaves no clone" ok; else check "a failing postinstall leaves no clone" bad; fi
run_sub
if [ -f "$tmp/lane-s/web/node_modules/.node-modules-store-key" ] && [ "$(count "$GEN_LOG")" = 4 ]; then check "the next run clones and runs the postinstall again" ok; else check "the next run clones and runs the postinstall again" bad; fi

echo "remote-heavy-install: $pass passed, $fail failed"
[ "$fail" -eq 0  ]
