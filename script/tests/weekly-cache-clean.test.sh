#!/usr/bin/env bash
# #2219, #2384, #2385: weekly cache cleanup. Everything runs in a temp HOME with fake npm, ps, orca, uname and xcrun.
set -euo pipefail
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd)
script="$root/script/weekly-cache-clean.sh"
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
unset NODE_MODULES_STORE # every case uses the temp HOME's default store, never the host's
fails=0
check() { local name=$1; shift; if "$@"; then echo "ok: $name"; else echo "FAIL: $name"; fails=$((fails+1)); sed 's/^/  | /' "$tmp/output"; fi; }
has() { grep -qF -- "$1" "$tmp/output"; }
procs() { local age=$1 p; shift; for p in "$@"; do printf '   %s %s\n' "$age" "$p"; done > "$tmp/ps"; }

mkdir -p "$tmp/bin"
cat > "$tmp/bin/npm" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_NPM_LOG"
exit "${FAKE_NPM_RC:-0}"
EOF
cat > "$tmp/bin/ps" <<'EOF'
#!/usr/bin/env bash
[ "${FAKE_PS_RC:-0}" = 0 ] || exit "$FAKE_PS_RC"
cat "$FAKE_PS_FILE"
EOF
cat > "$tmp/bin/orca" <<'EOF'
#!/usr/bin/env bash
[ "${FAKE_ORCA_RC:-0}" = 0 ] || exit "$FAKE_ORCA_RC"
cat "$FAKE_ORCA_FILE"
EOF
cat > "$tmp/bin/uname" <<'EOF'
#!/usr/bin/env bash
[ -n "${FAKE_UNAME:-}" ] && { echo "$FAKE_UNAME"; exit 0; }
exec /usr/bin/uname "$@"
EOF
cat > "$tmp/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_XCRUN_LOG"
case "$*" in
  '--find simctl') exit "${FAKE_FIND_RC:-0}" ;;
  'simctl list devices -j') [ "${FAKE_LIST_RC:-0}" = 0 ] || exit "$FAKE_LIST_RC"; cat "$FAKE_SIMS_FILE" ;;
  'simctl list devicetypes -j') cat "$FAKE_TYPES_FILE" ;;
  'simctl delete '*) exit "${FAKE_DELETE_RC:-0}" ;;
esac
EOF
chmod +x "$tmp/bin"/*
export FAKE_XCRUN_LOG="$tmp/xcrun.log" FAKE_SIMS_FILE="$tmp/sims.json" FAKE_TYPES_FILE="$tmp/types.json"
echo '{"devices":{}}' > "$FAKE_SIMS_FILE"
echo '{"devicetypes":[{"name":"iPhone 17e"},{"name":"iPad Pro 13-inch (M5)"},{"name":"Apple Watch Series 11 (46mm)"}]}' > "$FAKE_TYPES_FILE"
export PATH="$tmp/bin:$PATH" FAKE_NPM_LOG="$tmp/npm.log" FAKE_PS_FILE="$tmp/ps" FAKE_ORCA_FILE="$tmp/repos.json"

setup() { # fresh HOME: npm caches, one project using chromium 1255, chromium 1200 and 1255 on disk
  rm -rf "$tmp/home" "$tmp/repo"; : > "$tmp/npm.log"; : > "$tmp/ps"
  export HOME="$tmp/home" WRAP_UP_STATE_DIR="$tmp/home/state"
  case "$(uname -s)" in Darwin) pw="$HOME/Library/Caches/ms-playwright" ;; *) pw="$HOME/.cache/ms-playwright" ;; esac
  stamp="$WRAP_UP_STATE_DIR/weekly-cache-clean.stamp"
  mkdir -p "$WRAP_UP_STATE_DIR" "$HOME/.npm/_npx/abc" "$HOME/.npm/_cacache" "$tmp/repo/web/node_modules/playwright-core"
  local d
  for d in chromium-1200 chromium-1255 chromium_headless_shell-1200 chromium_headless_shell-1255 webkit_mac14_arm64_special-2251 \
    firefox-1000 ffmpeg-1000 mcp-chrome-abc b .links; do mkdir -p "$pw/$d"; done
  echo '{"devDependencies":{"@playwright/test":"1.60.0"}}' > "$tmp/repo/web/package.json"
  cat > "$tmp/repo/web/node_modules/playwright-core/browsers.json" <<'EOF'
{"browsers":[{"name":"chromium","revision":"1255"},{"name":"chromium-headless-shell","revision":"1255"},
{"name":"firefox","revision":"1572"},{"name":"webkit","revision":"2388","revisionOverrides":{"mac14-arm64":"2251"}},
{"name":"ffmpeg","revision":"1013"}]}
EOF
  printf '{"result":{"repos":[{"kind":"git","path":"%s"}]}}\n' "$tmp/repo" > "$tmp/repos.json"
}
age_stamp() { echo $(($(date +%s) - $1 * 86400)) > "$stamp"; }
clean() { rc=0; bash "$script" "${@:---apply}" > "$tmp/output" 2>&1 || rc=$?; }
fresh_stamp() { [ $(($(date +%s) - $(cat "$stamp"))) -lt 600 ]; }
old_stamp() { [ $(($(date +%s) - $(cat "$stamp"))) -gt 600 ]; }

setup; age_stamp 8
dd if=/dev/zero of="$pw/chromium-1200/blob" bs=1048576 count=120 2>/dev/null
clean
check 'the freed size counts what was removed' has 'ran, freed 0.1G'
check 'C1 exit 0' test "$rc" -eq 0
check 'C1 npm cache cleaned' grep -qF "cache clean --force --cache $HOME/.npm" "$tmp/npm.log"
check 'C1 _npx removed' test ! -e "$HOME/.npm/_npx"
check 'C1 stamp updated' fresh_stamp
check 'C1 summary says what it freed' has 'weekly-cache-clean: ran, freed'

check 'C4 unused chromium removed' test ! -e "$pw/chromium-1200"
check 'C4 unused headless shell removed' test ! -e "$pw/chromium_headless_shell-1200"
check 'C4 used chromium stays' test -d "$pw/chromium-1255"
check 'C4 used headless shell stays' test -d "$pw/chromium_headless_shell-1255"
check 'platform override revision stays' test -d "$pw/webkit_mac14_arm64_special-2251"
check 'unused firefox removed' test ! -e "$pw/firefox-1000"
check 'non browser folders stay' test -d "$pw/ffmpeg-1000" -a -d "$pw/mcp-chrome-abc" -a -d "$pw/b" -a -d "$pw/.links"

setup; age_stamp 2; clean
check 'C2 says not due' has 'weekly-cache-clean: not due'
check 'C2 npm not run' test ! -s "$tmp/npm.log"
check 'C2 _npx stays' test -d "$HOME/.npm/_npx/abc"
check 'C2 browsers stay' test -d "$pw/chromium-1200"
check 'C2 stamp untouched' old_stamp

setup; clean
check 'no stamp means due' fresh_stamp

for p in 'npm exec cowsay' "node $tmp/home/.asdf/installs/nodejs/22.1.0/bin/npx cowsay"; do
  setup; age_stamp 8; procs 00:05 "$p"; clean
  check "C3 npm not run ($p)" test ! -s "$tmp/npm.log"
  check "C3 _npx stays ($p)" test -d "$HOME/.npm/_npx/abc"
  check "C3 stamp not updated ($p)" old_stamp
  check "C3 summary says skipped ($p)" has 'npm skipped'
done
for p in 'npm install' 'npm ci --no-audit' "node /opt/bin/npm-cli.js --silent i left-pad"; do
  setup; age_stamp 8; procs 2-03:00:00 "$p"; clean
  check "an install of any age skips npm ($p)" test ! -s "$tmp/npm.log" -a -d "$HOME/.npm/_npx/abc"
done

# A server started long ago through npm exec or npx does not block; only the _npx entries it uses stay.
entry() { mkdir -p "$HOME/.npm/_npx/$1"; printf '{"dependencies":{"%s":"^1.0.0"}}\n' "$2" > "$HOME/.npm/_npx/$1/package.json"; }
servers() { setup; age_stamp 8; entry srv prisma; entry scoped @scope/tool; entry daemon agent-browser; entry idle cowsay; }
servers
procs 03:12:44 'npm exec prisma@7.10.1 mcp' 'npx -y @scope/tool@latest serve' "$HOME/.npm/_npx/daemon/node_modules/x/bin/x --daemon"
clean
check 'old servers do not block npm cache clean' test -s "$tmp/npm.log"
check 'the entry of an npm exec server stays' test -d "$HOME/.npm/_npx/srv"
check 'the entry of a scoped npx server stays' test -d "$HOME/.npm/_npx/scoped"
check 'the entry a process runs from stays' test -d "$HOME/.npm/_npx/daemon"
check 'unused entries go' test ! -e "$HOME/.npm/_npx/idle" -a ! -e "$HOME/.npm/_npx/abc"
check 'the stamp advances' fresh_stamp
servers; procs 00:30 "$HOME/.npm/_npx/daemon/node_modules/x/bin/x --daemon"; clean
check 'a new process from _npx alone keeps just its entry' test -d "$HOME/.npm/_npx/daemon" -a ! -e "$HOME/.npm/_npx/idle"

for p in "node $tmp/repo/web/node_modules/.bin/playwright test --project=chromium" \
  "node $tmp/repo/web/node_modules/playwright/lib/common/process.js" 'npm exec playwright test'; do
  setup; age_stamp 8; procs 00:05 "$p"; clean
  check "C5 browsers stay ($p)" test -d "$pw/chromium-1200"
  check "C5 stamp not updated ($p)" old_stamp
  check "C5 summary says skipped ($p)" has 'Playwright skipped'
done
setup; age_stamp 8; procs 00:05 "$pw/chromium-1200/chrome-mac/Chromium.app/Contents/MacOS/Chromium --headless"; clean
check 'a browser running from the cache keeps it' test -d "$pw/chromium-1200"
setup; age_stamp 8; procs 00:05 'claude -p run playwright test later'; clean
check 'a prompt that mentions the words is not a runner' test ! -e "$pw/chromium-1200"

# A real host lists far more than one pipe buffer after the match; that must not read as idle.
long_list() { echo "00:05 $1"; awk 'BEGIN { for (i = 0; i < 20000; i++) print "01:00 /usr/bin/some-other-process --number " i }'; }
setup; age_stamp 8; long_list 'npm exec cowsay' > "$tmp/ps"; clean
check 'a long process list still finds npm' test -d "$HOME/.npm/_npx/abc" -a ! -s "$tmp/npm.log"
setup; age_stamp 8; long_list 'npm exec playwright test' > "$tmp/ps"; clean
check 'a long process list still finds the test runner' test -d "$pw/chromium-1200"

setup; age_stamp 8; FAKE_PS_RC=1 clean
check 'unreadable process list removes nothing' test -d "$pw/chromium-1200" -a -d "$HOME/.npm/_npx/abc" -a ! -s "$tmp/npm.log"

setup; age_stamp 8; FAKE_ORCA_RC=1 clean
check 'no repo list keeps browsers' test -d "$pw/chromium-1200"
check 'no repo list keeps the stamp' old_stamp

setup; age_stamp 8; rm -rf "$tmp/repo/web/node_modules"; clean
check 'no installed Playwright anywhere keeps browsers' test -d "$pw/chromium-1200" -a -d "$pw/chromium-1255"
check 'and keeps the stamp' old_stamp
setup; age_stamp 8; mkdir -p "$tmp/repo/other"; cp "$tmp/repo/web/package.json" "$tmp/repo/other/"; clean
check 'one checkout without it installed does not stop the others' test ! -e "$pw/chromium-1200" -a -d "$pw/chromium-1255"
check 'and is named' has 'not installed, ignored'
check 'and the stamp advances' fresh_stamp
setup; age_stamp 8; rm -rf "$tmp/repo/web"; clean
check 'no project using Playwright keeps browsers' test -d "$pw/chromium-1200"

setup; age_stamp 8
mkdir -p "$tmp/repo/node_modules/.bun/playwright-core@1.50.0/node_modules/playwright-core"
echo '{"browsers":[{"name":"chromium","revision":"1200"}]}' > "$tmp/repo/node_modules/.bun/playwright-core@1.50.0/node_modules/playwright-core/browsers.json"
clean
check 'a second installed version keeps its revision' test -d "$pw/chromium-1200" -a -d "$pw/chromium-1255"

setup; age_stamp 8; mv "$pw/chromium-1200" "$tmp/outside"; ln -s "$tmp/outside" "$pw/chromium-1200"; clean
check 'a linked revision folder is left alone' test -L "$pw/chromium-1200" -a -d "$tmp/outside"

setup; age_stamp 8; FAKE_NPM_RC=1 clean
check 'a failed npm clean exits 1' test "$rc" -eq 1
check 'a failed npm clean keeps the stamp' old_stamp

# Playwright names an override folder <name>_<platform>_special-<revision>, with only "-" turned into "_", so a platform
# such as ubuntu20.04-x64 keeps its dot (registry source: browserDirectoryPrefix).
setup; age_stamp 8
echo '{"browsers":[{"name":"webkit","revision":"2388","revisionOverrides":{"ubuntu20.04-x64":"2092"}}]}' \
  > "$tmp/repo/web/node_modules/playwright-core/browsers.json"
mkdir -p "$pw/webkit_ubuntu20.04_x64_special-2092" "$pw/webkit_ubuntu20.04_x64_special-2000"; clean
check 'a dotted platform override in use stays' test -d "$pw/webkit_ubuntu20.04_x64_special-2092"
check 'an unused dotted platform override goes' test ! -e "$pw/webkit_ubuntu20.04_x64_special-2000"

setup; age_stamp 8; clean --dry-run
check 'dry run exit 0' test "$rc" -eq 0
check 'dry run lists npx' has "would remove $HOME/.npm/_npx"
check 'dry run lists the unused browser' has "would remove $pw/chromium-1200"
check 'dry run removes nothing' test -d "$pw/chromium-1200" -a -d "$HOME/.npm/_npx/abc" -a ! -s "$tmp/npm.log"
check 'dry run keeps the stamp' old_stamp
setup; age_stamp 2; clean --dry-run
check 'dry run lists even when not due' has "would remove $pw/chromium-1200"

setup; age_stamp 8; rc=0; bash "$script" > "$tmp/output" 2>&1 || rc=$?
check 'no argument previews and removes nothing' test -d "$pw/chromium-1200" -a -d "$HOME/.npm/_npx/abc" -a ! -s "$tmp/npm.log"

# #2406: a host with no Orca (miniu) reads the main checkouts from coordinator.conf, and still writes the stamp.
mkdir -p "$tmp/noorca"
for t in npm ps uname xcrun; do cp "$tmp/bin/$t" "$tmp/noorca/$t"; done
ln -sf "$(command -v jq)" "$tmp/noorca/jq"
noorca() { rc=0; env -u AGENT_STATE_DIR FLEET_ORCA_APP_BIN="${APP_BIN:-$tmp/no-app}" PATH="$tmp/noorca:/usr/bin:/bin" bash "$script" --apply > "$tmp/output" 2>&1 || rc=$?; }
listed() { mkdir -p "$HOME/agent-state"; printf 'coordinator x\nprune-repo %s\n' "$1" > "$HOME/agent-state/coordinator.conf"; }
setup; age_stamp 8; listed "$tmp/repo"; noorca
check 'no orca: the listed checkout decides which browsers stay' test ! -e "$pw/chromium-1200" -a -d "$pw/chromium-1255"
check 'no orca: the stamp advances' fresh_stamp
setup; age_stamp 8; noorca
check 'no orca and no checkout list: browsers stay' test -d "$pw/chromium-1200" -a -d "$pw/chromium-1255"
check 'no orca and no checkout list: the run is not partial' has 'weekly-cache-clean: ran, freed'
check 'no orca and no checkout list: it says why' has 'Playwright browsers left alone'
check 'no orca and no checkout list: the stamp advances' fresh_stamp
# An Orca app that is installed but off PATH (a bare Mac shell) is not "no Orca": its repo list decides, and a failure stays partial.
mkdir -p "$tmp/app"; printf '#!/bin/sh\nexit 1\n' > "$tmp/app/orca"; chmod +x "$tmp/app/orca"
setup; age_stamp 8; listed "$tmp/repo"; APP_BIN="$tmp/app" noorca
check 'orca off PATH: a failing repo list keeps browsers' test -d "$pw/chromium-1200"
check 'orca off PATH: the run stays partial' has 'weekly-cache-clean: partial'
# remove() guard, called alone. A path that climbs out of _npx or the browser cache, a browser the scan did not choose,
# and a link on the way down must all be refused, and the target must survive.
rm_call() { rc=0; ( p=$1; set +e; set --; source "$script" >/dev/null; dry=0; stale_browsers=(${STALE:-}); remove "$p" ) > "$tmp/output" 2>&1 || rc=$?; }
refused() { [ "$rc" -ne 0 ] && test -e "$1"; }
setup; mkdir -p "$HOME/.npm/_npx/e"
rm_call "$HOME/.npm/_npx/../_cacache"
check 'G1 a .. path out of _npx is refused' refused "$HOME/.npm/_cacache"
rm_call "$HOME/.npm/_npx/e/../../_cacache"
check 'G1 a .. path inside _npx is refused' refused "$HOME/.npm/_cacache"
rm_call "$pw/../ms-playwright/b"
check 'G1 a .. path in the browser cache is refused' refused "$pw/b"
mkdir -p "$tmp/outside2/x"; ln -s "$tmp/outside2" "$HOME/.npm/_npx/lnk"
rm_call "$HOME/.npm/_npx/lnk/x"
check 'G1 a link on the way down is refused' refused "$tmp/outside2/x"
rm_call "$HOME/.npm/_npx/e"
check 'G1 a plain _npx entry is still removed' test ! -e "$HOME/.npm/_npx/e"

setup
rm_call "$pw/chromium-1255"
check 'G2 a browser the scan did not choose is refused' refused "$pw/chromium-1255"
rm_call "$pw/ffmpeg-1000"
check 'G2 a non browser folder is refused' refused "$pw/ffmpeg-1000"
STALE="$pw/chromium-1200" rm_call "$pw/chromium-1200"
check 'G2 a chosen stale browser is removed' test ! -e "$pw/chromium-1200"

setup; mv "$pw" "$tmp/realpw0"; ln -s "$tmp/realpw0" "$pw"
STALE="$pw/chromium-1200" rm_call "$pw/chromium-1200"
check 'G3 remove() refuses inside a linked root' refused "$tmp/realpw0/chromium-1200"
setup; age_stamp 8; mv "$HOME/.npm" "$tmp/realnpm"; ln -s "$tmp/realnpm" "$HOME/.npm"; clean
check 'G3 a linked npm cache is not cleaned' test -d "$tmp/realnpm/_npx/abc" -a ! -s "$tmp/npm.log"
check 'G3 a linked npm cache is reported' has "$HOME/.npm is a link"
check 'G3 a linked npm cache keeps the stamp' old_stamp
setup; age_stamp 8; mv "$pw" "$tmp/realpw"; ln -s "$tmp/realpw" "$pw"; clean
check 'G3 a linked browser cache is not cleaned' test -d "$tmp/realpw/chromium-1200"
check 'G3 a linked browser cache is reported' has "$pw is a link"

# #2384: IDE, updater, bun and yay caches, on both platforms.
mac_caches='Library/Caches/cursor-compile-cache Library/Caches/bun Library/Caches/node-gyp Library/Caches/orca-updater
  Library/Caches/antigravity-updater .bun/install/cache'
linux_caches='.cache/yay/foo .cache/yay/bar .cache/cursor-compile-cache .cache/node-gyp .cache/drkonqi .cache/go-build .bun/install/cache'
caches() { # <Darwin|Linux>: fresh HOME holding that platform's caches
  export FAKE_UNAME=$1; setup; age_stamp 8
  [ "$1" = Darwin ] && list=$mac_caches || list=$linux_caches
  local c; for c in $list; do mkdir -p "$HOME/$c"; echo x > "$HOME/$c/blob"; done
}
all_kept() { local c; for c in $list; do [ -f "$HOME/$c/blob" ] || return 1; done; }
all_gone() { local c; for c in $list; do [ ! -e "$HOME/$c" ] || return 1; done; }
all_listed() { local c; for c in $list; do grep -F -- "would remove $HOME/$c (" "$tmp/output" | grep -q 'KB)' || return 1; done; }

for os in Darwin Linux; do
  caches "$os"; clean --dry-run
  check "$os dry run lists every cache with its size" all_listed
  check "$os dry run removes nothing" all_kept
  check "$os dry run keeps the stamp" old_stamp
  caches "$os"; clean
  check "$os apply removes every cache" all_gone
  check "$os apply advances the stamp" fresh_stamp
  caches "$os"; FAKE_PS_RC=1 clean
  check "$os unreadable process list keeps every cache" all_kept
  check "$os unreadable process list keeps the stamp" old_stamp
done
caches Linux; echo state > "$HOME/.cache/yay/vcs.json"; clean
check 'yay files that are not folders stay' test -f "$HOME/.cache/yay/vcs.json" -a -d "$HOME/.cache/yay"

for p in 'bun install' "$tmp/home/.bun/bin/bun add left-pad" 'bun --cwd /srv/app update' 'bun i' \
  'sudo -u alice bun install' 'sudo --user alice -- bun add x' 'sudo -E env CI=1 bun update' 'env CI=1 bun install' \
  '/usr/bin/env -u FOO bun install' 'CI=1 bun install'; do
  caches Darwin; procs 00:05 "$p"; clean
  check "bun busy keeps both bun caches ($p)" test -f "$HOME/.bun/install/cache/blob" -a -f "$HOME/Library/Caches/bun/blob"
  check "bun busy leaves the others to be removed ($p)" test ! -e "$HOME/Library/Caches/node-gyp"
  check "bun busy is reported ($p)" has '.bun/install/cache skipped'
  check "bun busy keeps the stamp ($p)" old_stamp
done
for p in 'bun run dev' 'bun test' 'bun /srv/server.js' 'sudo -u alice bun run start' 'claude -p run bun install later'; do
  caches Darwin; procs 00:05 "$p"; clean
  check "not a bun install ($p)" all_gone
done
for p in 'yay -S foo' 'env CI=1 yay -S foo' 'sudo -u alice yay -Syu' '/usr/bin/sudo /usr/bin/pacman -Syu' 'env -u FOO yay -S foo'; do
  caches Linux; procs 00:05 "$p"; clean
  check "yay busy keeps yay caches ($p)" test -f "$HOME/.cache/yay/foo/blob" -a -f "$HOME/.cache/yay/bar/blob"
  check "yay busy leaves the others to be removed ($p)" test ! -e "$HOME/.cache/go-build"
  check "yay busy is reported ($p)" has '.cache/yay skipped'
  check "yay busy keeps the stamp ($p)" old_stamp
done
caches Linux; procs 00:05 'vim /etc/pacman.conf'; clean
check 'a command that mentions pacman is not pacman' all_gone

# A link anywhere from $HOME down to a cache, or the cache itself: nothing behind it is removed.
linked() { # <Darwin|Linux> <path under HOME, empty for HOME> <file that must survive, under that path> [mode]
  caches "$1"; local at=$HOME${2:+/$2}
  rm -rf "$tmp/external"; mv "$at" "$tmp/external"; ln -s "$tmp/external" "$at"
  clean "${4:---apply}"
  check "a linked ${2:-HOME} keeps what is behind it (${4:-apply})" test -f "$tmp/external/$3"
  check "a linked ${2:-HOME} is reported (${4:-apply})" has "$at is a link"
}
for os in Darwin Linux; do
  linked "$os" .bun install/cache/blob; check "$os a linked .bun keeps the stamp" old_stamp
  linked "$os" .bun/install cache/blob
  linked "$os" .bun/install/cache blob
  linked "$os" '' .bun/install/cache/blob
done
linked Darwin .bun install/cache/blob --dry-run
check 'dry run does not list a cache behind a link' test -z "$(grep -F "would remove $HOME/.bun" "$tmp/output")"
linked Darwin Library Caches/node-gyp/blob
linked Darwin Library/Caches orca-updater/blob
linked Darwin Library/Caches/antigravity-updater blob
linked Linux .cache go-build/blob
linked Linux .cache/yay foo/blob
linked Linux .cache/yay/foo blob

caches Darwin; mv "$HOME/.bun" "$tmp/external2"; ln -s "$tmp/external2" "$HOME/.bun"
rm_call "$HOME/.bun/install/cache"
check 'remove() refuses a cache behind a link' refused "$tmp/external2/install/cache"
caches Darwin; mkdir -p "$HOME/Library/Caches/other"
rm_call "$HOME/Library/Caches/other"
check 'remove() refuses a folder that is not listed' refused "$HOME/Library/Caches/other"
# #2385: Xcode DerivedData, CoreSimulator caches and worker simulators.
# Boot times: old_boot is years before any stale cutoff, new_boot is now. A device with no lastBootedAt has an unknown age.
old_boot=2020-01-01T00:00:00Z; new_boot=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sim() { if [ -n "${4:-}" ]; then printf '{"udid":"%s","name":"%s","state":"%s","lastBootedAt":"%s"}' "$1" "$2" "$3" "$4"
  else printf '{"udid":"%s","name":"%s","state":"%s"}' "$1" "$2" "$3"; fi; }
{ printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":['
  sim U1 'verify-2385-sim' Shutdown $old_boot; printf ,; sim U2 'rework12-iphone-sim' Shutdown $old_boot; printf ,
  sim U3 'w7-sim' Shutdown $old_boot; printf ,; sim U4 'r-3 sim' Shutdown $old_boot; printf ,; sim B1 'w12-sim' Booted $old_boot; printf ,
  sim F1 'impl-fresh-sim' Shutdown $new_boot; printf ,
  sim S1 'iPhone 17e' Shutdown $old_boot; printf ,; sim S2 'iPad Pro 13-inch (M5)' Shutdown $new_boot; printf ,
  sim S3 'iPhone 17e' Booted $old_boot; printf ,; sim S4 'watch-sim' Shutdown; printf ,; sim S5 'my w1-sim' Shutdown $old_boot
  printf ']}}\n'; } > "$tmp/sims.worker.json"
dd_dir() { echo "$HOME/Library/Developer/Xcode/DerivedData"; }
xcode() { # [Darwin|Linux]: fresh HOME with old and new DerivedData entries, a simulator cache and the simulator list
  export FAKE_UNAME=${1:-Darwin}; setup; age_stamp 8; : > "$FAKE_XCRUN_LOG"; cp "$tmp/sims.worker.json" "$FAKE_SIMS_FILE"
  dd=$(dd_dir); sc=$HOME/Library/Developer/CoreSimulator/Caches
  mkdir -p "$dd/Old-abc/Build" "$dd/New-def" "$dd/Active-ghi/Build" "$sc/dyld" "$HOME/Library/Developer/CoreSimulator/Devices"
  echo x > "$dd/Old-abc/Build/blob"; echo x > "$dd/old.plist"; echo x > "$dd/New-def/blob"; echo x > "$sc/dyld/blob"
  find "$dd/Old-abc" "$dd/old.plist" "$dd/Active-ghi" -exec touch -t 202001010000 {} +
  echo x > "$dd/Active-ghi/Build/fresh"; touch -t 202001010000 "$dd/Active-ghi/Build" "$dd/Active-ghi"
}
xcode_kept() { [ -f "$dd/Old-abc/Build/blob" ] && [ -f "$sc/dyld/blob" ] && ! grep -q 'simctl delete' "$FAKE_XCRUN_LOG"; }
deleted() { grep '^simctl \(delete\|erase\)' "$FAKE_XCRUN_LOG" | LC_ALL=C sort | tr '\n' ';'; }
touched() { grep -q '^simctl \(delete\|erase\) [^u]' "$FAKE_XCRUN_LOG"; } # a simulator UDID, not "delete unavailable"
no_calls() { [ ! -s "$FAKE_XCRUN_LOG" ]; }

xcode; clean
check 'old DerivedData entries go' test ! -e "$dd/Old-abc" -a ! -e "$dd/old.plist"
check 'a DerivedData entry newer than 24h stays' test -f "$dd/New-def/blob"
check 'an old folder with a fresh file inside stays' test -f "$dd/Active-ghi/Build/fresh"
check 'CoreSimulator caches go, the folder stays' test ! -e "$sc/dyld" -a -d "$sc"
check 'workers shut down 3+ days are deleted, 14+ day stock is erased, nothing else' test "$(deleted)" = \
  'simctl delete S5;simctl delete U1;simctl delete U2;simctl delete U3;simctl delete U4;simctl delete unavailable;simctl erase S1;'
check 'Xcode apply advances the stamp' fresh_stamp

xcode; clean --dry-run
check 'Xcode dry run lists the old DerivedData entry' has "would remove $dd/Old-abc ("
check 'Xcode dry run does not list the new one' test -z "$(grep -F "$dd/New-def" "$tmp/output")"
check 'Xcode dry run lists the simulator cache' has "would remove $sc/dyld ("
check 'Xcode dry run lists worker simulators' has 'would delete simulator verify-2385-sim (U1)'
check 'Xcode dry run lists the 20-day stock erase' has 'would erase simulator iPhone 17e (S1): stock, not booted for '
check 'Xcode dry run does not list booted, fresh or recent stock ones' test -z "$(grep -E '\((B1|F1|S[2-4])\)' "$tmp/output")"
check 'Xcode dry run removes nothing' xcode_kept

xcode Linux; clean
check 'Linux leaves Xcode folders alone' xcode_kept
check 'Linux never calls xcrun' no_calls
check 'Linux advances the stamp' fresh_stamp

for p in 'xcodebuild -scheme App build' '/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test' \
  '/Applications/Xcode beta.app/Contents/Developer/usr/bin/simctl spawn booted log stream' 'xcrun simctl boot U1' \
  'sudo -u alice xcrun simctl list' 'env DEVELOPER_DIR=/x xcodebuild test' 'xcrun --sdk iphonesimulator xcodebuild' \
  '/Applications/Xcode.app/Contents/Developer/Library/Xcode/Agents/xctest /tmp/AppTests.xctest'; do
  xcode; procs 00:05 "$p"; clean
  check "Xcode busy removes nothing ($p)" xcode_kept
  check "Xcode busy is reported ($p)" has 'Xcode skipped'
  check "Xcode busy keeps the stamp ($p)" old_stamp
done
for p in '/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc/Contents/MacOS/com.apple.CoreSimulator.CoreSimulatorService' \
  '/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/bin/simdiskimaged' 'claude -p run xcodebuild later'; do
  xcode; procs 00:05 "$p"; clean
  check "not an Xcode tool at work ($p)" test ! -e "$dd/Old-abc"
done
xcode; FAKE_PS_RC=1 clean
check 'unreadable process list keeps Xcode files and simulators' xcode_kept
check 'unreadable process list is reported for Xcode' has 'Skip Xcode: cannot list processes'

for at in '' Library Library/Developer Library/Developer/Xcode Library/Developer/Xcode/DerivedData; do
  xcode; at=$HOME${at:+/$at}; rm -rf "$tmp/external"; mv "$at" "$tmp/external"; ln -s "$tmp/external" "$at"; clean
  check "a linked $at keeps DerivedData" test -f "$dd/Old-abc/Build/blob"
  check "a linked $at is reported" has "$at is a link"
done
for at in Library/Developer/CoreSimulator Library/Developer/CoreSimulator/Caches; do
  xcode; at=$HOME/$at; rm -rf "$tmp/external"; mv "$at" "$tmp/external"; ln -s "$tmp/external" "$at"; clean
  check "a linked $at keeps the simulator cache" test -f "$sc/dyld/blob"
  check "a linked $at is reported" has "$at is a link"
done
xcode; mv "$HOME/Library/Developer/CoreSimulator" "$tmp/external3"; ln -s "$tmp/external3" "$HOME/Library/Developer/CoreSimulator"; clean
check 'a linked CoreSimulator never reaches simctl' no_calls
for at in Xcode/DerivedData/Linked CoreSimulator/Caches/Linked; do
  xcode; rm -rf "$tmp/external4"; mkdir "$tmp/external4"; echo x > "$tmp/external4/blob"
  ln -s "$tmp/external4" "$HOME/Library/Developer/$at"; clean
  check "a linked entry stays ($at)" test -L "$HOME/Library/Developer/$at" -a -f "$tmp/external4/blob"
  check "a linked entry is reported ($at)" has "$HOME/Library/Developer/$at is a link"
done

xcode; printf '{"devices": [' > "$FAKE_SIMS_FILE"; clean
failed_and_untouched() { [ "$rc" -ne 0 ] && ! touched && ! grep -q 'simctl delete unavailable' "$FAKE_XCRUN_LOG"; }
check 'an unparseable simulator list fails and touches no simulator' failed_and_untouched
check 'an unparseable simulator list is reported' has 'cannot list simulators'
xcode; printf '{"devicetypes": [' > "$FAKE_TYPES_FILE"; clean
check 'unparseable device types fail and touch no simulator' failed_and_untouched
echo '{"devicetypes":[{"name":"iPhone 17e"},{"name":"iPad Pro 13-inch (M5)"},{"name":"Apple Watch Series 11 (46mm)"}]}' > "$FAKE_TYPES_FILE"
xcode; FAKE_FIND_RC=1 clean
check 'without simctl no simulator is touched' test -z "$(deleted)"
check 'without simctl the files still go and the stamp advances' test ! -e "$dd/Old-abc"
check 'without simctl the stamp advances' fresh_stamp
xcode; FAKE_LIST_RC=1 clean
check 'an unreadable simulator list fails the run' test "$rc" -eq 1
check 'and deletes no device, not even the unavailable ones' test -z "$(deleted)"
xcode; FAKE_DELETE_RC=1 clean
check 'a failed simulator delete fails the run' test "$rc" -eq 1
check 'and keeps the stamp' old_stamp
export FAKE_UNAME=Darwin; setup; age_stamp 8; : > "$FAKE_XCRUN_LOG"; clean
check 'a Mac without Xcode folders never calls xcrun' no_calls
check 'and advances the stamp' fresh_stamp
unset FAKE_UNAME

# #2386: the node-modules-store prune runs with the weekly step.
store_fixture() { # fresh HOME: three keys (the oldest read only) and an old retired entry
  chmod -R u+w "$tmp/home" 2>/dev/null || true; setup; age_stamp 8
  st=$HOME/.node-modules-store; old=$st/proj/333333333333333333333333
  mkdir -p "$st/proj/111111111111111111111111" "$st/proj/222222222222222222222222" "$old/node_modules/pkg" "$st/retired/gone"
  echo x > "$old/node_modules/pkg/index.js"; chmod -R a-w "$old/node_modules"
  touch -t 202001010000 "$old" "$st/retired/gone"
  touch -t 202101010000 "$st/proj/222222222222222222222222"
}
store_fixture; clean --dry-run
check 'dry run lists the old store key' has "would remove $old ("
check 'dry run lists the old retired entry' has "would remove $st/retired/gone ("
check 'dry run keeps the store' test -d "$old" -a -d "$st/retired/gone" -a ! -w "$old/node_modules/pkg"
store_fixture; clean
check 'apply removes the old read only key and retired entry' test ! -e "$old" -a ! -e "$st/retired/gone"
check 'apply keeps the newest two keys' test -d "$st/proj/111111111111111111111111" -a -d "$st/proj/222222222222222222222222"
check 'apply with the store prune advances the stamp' fresh_stamp
store_fixture; rm -rf "$tmp/external5"; mv "$st" "$tmp/external5"; ln -s "$tmp/external5" "$st"; clean
check 'a linked store is left alone' test -d "$tmp/external5/proj/333333333333333333333333" -a -d "$tmp/external5/retired/gone"
check 'a linked store is reported' has 'node-modules-store skipped'
check 'a linked store keeps the stamp' old_stamp
chmod -R u+w "$tmp/external5"

clean --bogus
check 'an unknown argument exits 2' test "$rc" -eq 2

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo 'all passed'
