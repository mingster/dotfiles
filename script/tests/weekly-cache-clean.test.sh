#!/usr/bin/env bash
# #2219: weekly npm, npx and Playwright cache cleanup. Everything runs in a temp HOME with fake npm, ps and orca.
set -euo pipefail
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd)
script="$root/script/weekly-cache-clean.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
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
if [ -n "${FAKE_UNAME:-}" ] && [ "${1:-}" = "-s" ]; then printf '%s\n' "$FAKE_UNAME"; exit 0; fi
exec /usr/bin/uname "$@"
EOF
chmod +x "$tmp/bin"/*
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

# Regenerable IDE, updater, bun and yay caches (#2384). FAKE_UNAME picks the path list. The fake uname passes through
# until a test exports it, so the npm and Playwright cases above keep the host OS.
os_caches() {
  export FAKE_UNAME=$1
  local c p
  if [ "$1" = Darwin ]; then
    c=$HOME/Library/Caches
    for p in "$c/cursor-compile-cache" "$c/bun" "$c/node-gyp" "$c/orca-updater" "$c/antigravity-updater" "$HOME/.bun/install/cache"; do
      mkdir -p "$p"; echo seed > "$p/file"
    done
  else
    c=$HOME/.cache
    mkdir -p "$c/yay/pkg"; echo seed > "$c/yay/pkg/file"; echo dot > "$c/yay/.keep"; echo tar > "$c/yay/pkg.tar"
    for p in "$c/cursor-compile-cache" "$c/node-gyp" "$c/drkonqi" "$c/go-build" "$HOME/.bun/install/cache"; do
      mkdir -p "$p"; echo seed > "$p/file"
    done
  fi
}
end_os() { unset FAKE_UNAME; }
has_size() { local line; line=$(grep -F "would remove $1 (" "$tmp/output") || return 1; grep -q 'KB)' <<< "$line"; }
darwin_gone() {
  local c=$HOME/Library/Caches
  test ! -e "$c/cursor-compile-cache" && test ! -e "$c/bun" && test ! -e "$c/node-gyp" \
    && test ! -e "$c/orca-updater" && test ! -e "$c/antigravity-updater" && test ! -e "$HOME/.bun/install/cache"
}
darwin_sizes() {
  local c=$HOME/Library/Caches p
  for p in "$c/cursor-compile-cache" "$c/bun" "$c/node-gyp" "$c/orca-updater" "$c/antigravity-updater" "$HOME/.bun/install/cache"; do
    has_size "$p" || return 1
  done
}
linux_plain_gone() {
  local c=$HOME/.cache
  test ! -e "$c/cursor-compile-cache" && test ! -e "$c/node-gyp" && test ! -e "$c/drkonqi" \
    && test ! -e "$c/go-build" && test ! -e "$HOME/.bun/install/cache"
}
linux_sizes() {
  local c=$HOME/.cache p
  for p in "$c/cursor-compile-cache" "$c/node-gyp" "$c/drkonqi" "$c/go-build" "$HOME/.bun/install/cache"; do
    has_size "$p" || return 1
  done
}
not_yay_dir() { ! grep -qF "would remove $HOME/.cache/yay (" "$tmp/output"; }

setup; age_stamp 8; os_caches Darwin; clean --dry-run
check 'dry run lists each Darwin cache with a size' darwin_sizes
check 'dry run leaves Darwin caches in place' test -f "$HOME/Library/Caches/bun/file" -a -f "$HOME/.bun/install/cache/file"
check 'dry run of IDE caches keeps the stamp' old_stamp
end_os

setup; age_stamp 8; os_caches Darwin; clean
check 'apply removes each Darwin cache' darwin_gone
check 'apply of IDE caches still cleans npm' test -s "$tmp/npm.log"
check 'apply of IDE caches updates the stamp' fresh_stamp
end_os

setup; age_stamp 2; os_caches Darwin; clean
check 'apply when not due leaves IDE caches' test -f "$HOME/Library/Caches/cursor-compile-cache/file" -a -f "$HOME/.bun/install/cache/file"
end_os

for p in 'bun install' 'bun add left-pad' 'bun update' '/usr/local/bin/bun install' 'sudo bun install' \
  'sudo -u alice bun install' 'env CI=1 bun install' 'sudo env CI=1 bun update'; do
  setup; age_stamp 8; os_caches Darwin; procs 00:05 "$p"; clean
  check "bun stays while it works ($p)" test -f "$HOME/Library/Caches/bun/file" -a -f "$HOME/.bun/install/cache/file"
  check "other IDE caches still go ($p)" test ! -e "$HOME/Library/Caches/cursor-compile-cache" -a ! -e "$HOME/Library/Caches/node-gyp"
  check "bun skip is named ($p)" has 'bun skipped'
  check "bun skip keeps the stamp ($p)" old_stamp
  end_os
done
setup; age_stamp 8; os_caches Darwin; procs 01:00 'bun run dev'; clean
check 'bun run does not block the bun caches' darwin_gone
end_os
setup; age_stamp 8; os_caches Darwin; procs 01:00 'echo bun install'; clean
check 'echo bun install does not block the bun caches' darwin_gone
end_os
setup; age_stamp 8; os_caches Darwin; procs 01:00 'sudo -u alice echo bun install'; clean
check 'sudo echo bun install does not block the bun caches' darwin_gone
end_os
setup; age_stamp 8; os_caches Darwin; procs 01:00 'bun pm cache rm'; clean
check 'bun pm cache rm does not block the bun caches' darwin_gone
end_os
setup; age_stamp 8; os_caches Darwin; long_list 'bun install' > "$tmp/ps"; clean
check 'a long process list still finds bun install' test -f "$HOME/Library/Caches/bun/file" -a ! -e "$HOME/Library/Caches/cursor-compile-cache"
end_os

setup; age_stamp 8; os_caches Darwin; FAKE_PS_RC=1 clean
check 'unreadable process list keeps bun caches' test -f "$HOME/Library/Caches/bun/file" -a -f "$HOME/.bun/install/cache/file"
check 'unreadable process list still removes caches with no owner' test ! -e "$HOME/Library/Caches/cursor-compile-cache" -a ! -e "$HOME/Library/Caches/orca-updater"
check 'unreadable process list keeps the stamp' old_stamp
end_os

setup; age_stamp 8; os_caches Darwin
mkdir -p "$tmp/precious"; echo keep > "$tmp/precious/secret"
ln -s "$tmp/precious" "$HOME/Library/Caches/cursor-compile-cache/link"
clean
check 'a link inside a cache does not delete its target' test -f "$tmp/precious/secret"
check 'the cache directory around that link is removed' test ! -e "$HOME/Library/Caches/cursor-compile-cache"
end_os

setup; age_stamp 8; export FAKE_UNAME=Darwin
mkdir -p "$tmp/real-bun" "$HOME/Library/Caches"; echo keep > "$tmp/real-bun/file"
ln -s "$tmp/real-bun" "$HOME/Library/Caches/bun"
clean
check 'a linked bun cache is left alone' test -L "$HOME/Library/Caches/bun" -a -f "$tmp/real-bun/file"
check 'a linked bun cache is reported' has "$HOME/Library/Caches/bun is a link"
end_os

setup; age_stamp 8; os_caches Linux; clean --dry-run
check 'dry run lists a yay child with a size' has_size "$HOME/.cache/yay/pkg"
check 'dry run lists the yay archive with a size' has_size "$HOME/.cache/yay/pkg.tar"
check 'dry run does not list the yay directory itself' not_yay_dir
check 'dry run leaves the hidden yay file' test -f "$HOME/.cache/yay/.keep"
check 'dry run lists the Linux caches with a size' linux_sizes
check 'dry run leaves Linux caches in place' test -f "$HOME/.cache/go-build/file" -a -d "$HOME/.cache/yay/pkg"
end_os

setup; age_stamp 8; os_caches Linux; clean
check 'apply removes yay children and keeps the directory' test ! -e "$HOME/.cache/yay/pkg" -a ! -e "$HOME/.cache/yay/pkg.tar" -a -f "$HOME/.cache/yay/.keep" -a -d "$HOME/.cache/yay"
check 'apply removes the other Linux caches' linux_plain_gone
check 'apply of Linux caches updates the stamp' fresh_stamp
end_os

for p in 'yay -S foo' '/usr/bin/yay -Syu' 'pacman -S foo' 'sudo pacman -S foo' \
  'sudo -u alice yay -S foo' 'env CI=1 yay -S foo' 'sudo -u alice pacman -S foo'; do
  setup; age_stamp 8; os_caches Linux; procs 00:05 "$p"; clean
  check "yay cache stays while a package tool runs ($p)" test -d "$HOME/.cache/yay/pkg"
  check "other Linux caches still go ($p)" test ! -e "$HOME/.cache/go-build" -a ! -e "$HOME/.cache/drkonqi"
  check "yay skip is named ($p)" has 'yay skipped'
  check "yay skip keeps the stamp ($p)" old_stamp
  end_os
done
setup; age_stamp 8; os_caches Linux; long_list 'pacman -S foo' > "$tmp/ps"; clean
check 'a long process list still finds pacman' test -d "$HOME/.cache/yay/pkg" -a ! -e "$HOME/.cache/go-build"
end_os
setup; age_stamp 8; os_caches Linux; FAKE_PS_RC=1 clean
check 'unreadable process list keeps the yay cache' test -d "$HOME/.cache/yay/pkg"
check 'unreadable process list still removes go-build' test ! -e "$HOME/.cache/go-build"
end_os

setup; age_stamp 8; export FAKE_UNAME=Linux
mkdir -p "$tmp/realpkg" "$HOME/.cache/yay"; echo keep > "$tmp/realpkg/file"
ln -s "$tmp/realpkg" "$HOME/.cache/yay/pkg"
clean
check 'a linked yay child is left alone' test -L "$HOME/.cache/yay/pkg" -a -f "$tmp/realpkg/file"
check 'a linked yay child is reported' has 'kept link'
end_os

setup; age_stamp 8; export FAKE_UNAME=Linux
mkdir -p "$tmp/realyay/pkg" "$HOME/.cache"; echo keep > "$tmp/realyay/pkg/file"
ln -s "$tmp/realyay" "$HOME/.cache/yay"
clean
check 'a linked yay cache is left alone' test -L "$HOME/.cache/yay" -a -f "$tmp/realyay/pkg/file"
check 'a linked yay cache is reported' has "$HOME/.cache/yay is a link"
end_os

export FAKE_UNAME=Darwin
setup; mkdir -p "$HOME/Library/Caches/bun/nested" "$HOME/Library/Caches/other"; echo x > "$HOME/Library/Caches/other/file"
rm_call "$HOME/Library/Caches/other"
check 'a cache outside the list is refused' refused "$HOME/Library/Caches/other/file"
rm_call "$HOME/Library/Caches/bun/nested"
check 'a path inside a listed cache is refused' refused "$HOME/Library/Caches/bun/nested"
rm_call "$HOME/Library/Caches/bun/../other"
check 'a .. path out of a listed cache is refused' refused "$HOME/Library/Caches/other/file"
rm_call "$HOME/Library/Caches/bun"
check 'a listed cache directory is removed' test ! -e "$HOME/Library/Caches/bun"
setup; mkdir -p "$HOME/Library/Caches/bun"; mv "$HOME/Library/Caches" "$tmp/realcaches"; ln -s "$tmp/realcaches" "$HOME/Library/Caches"
rm_call "$HOME/Library/Caches/bun"
check 'remove() refuses a listed cache under a linked parent' refused "$tmp/realcaches/bun"
end_os

export FAKE_UNAME=Linux
setup; mkdir -p "$HOME/.cache/yay/pkg/inner"; echo x > "$HOME/.cache/yay/pkg/inner/file"
rm_call "$HOME/.cache/yay/pkg/inner"
check 'a nested yay path is refused' refused "$HOME/.cache/yay/pkg/inner/file"
rm_call "$HOME/.cache/yay"
check 'the yay directory itself is refused' refused "$HOME/.cache/yay/pkg/inner/file"
rm_call "$HOME/.cache/yay/pkg"
check 'a direct yay child is removed' test ! -e "$HOME/.cache/yay/pkg" -a -d "$HOME/.cache/yay"
end_os

clean --bogus
check 'an unknown argument exits 2' test "$rc" -eq 2

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo 'all passed'
