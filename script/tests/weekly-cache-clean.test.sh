#!/usr/bin/env bash
# #2219: weekly npm, npx and Playwright cache cleanup. Everything runs in a temp HOME with fake npm, ps and orca.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
script="$root/script/weekly-cache-clean.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0
check() { local name=$1; shift; if "$@"; then echo "ok: $name"; else echo "FAIL: $name"; fails=$((fails+1)); sed 's/^/  | /' "$tmp/output"; fi; }
has() { grep -qF -- "$1" "$tmp/output"; }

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

setup; age_stamp 8; clean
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

for p in 'npm exec cowsay' "node $tmp/home/.asdf/installs/nodejs/22.1.0/bin/npx cowsay" "$tmp/home/.npm/_npx/abc/node_modules/x/bin/x --daemon"; do
  setup; age_stamp 8; echo "$p" > "$tmp/ps"; clean
  check "C3 npm not run ($p)" test ! -s "$tmp/npm.log"
  check "C3 _npx stays ($p)" test -d "$HOME/.npm/_npx/abc"
  check "C3 stamp not updated ($p)" old_stamp
  check "C3 summary says skipped ($p)" has 'npm skipped'
done

for p in "node $tmp/repo/web/node_modules/.bin/playwright test --project=chromium" \
  "node $tmp/repo/web/node_modules/playwright/lib/common/process.js" 'npm exec playwright test'; do
  setup; age_stamp 8; echo "$p" > "$tmp/ps"; clean
  check "C5 browsers stay ($p)" test -d "$pw/chromium-1200"
  check "C5 stamp not updated ($p)" old_stamp
  check "C5 summary says skipped ($p)" has 'Playwright skipped'
done
setup; age_stamp 8; echo "$pw/chromium-1200/chrome-mac/Chromium.app/Contents/MacOS/Chromium --headless" > "$tmp/ps"; clean
check 'a browser running from the cache keeps it' test -d "$pw/chromium-1200"
setup; age_stamp 8; echo 'claude -p run playwright test later' > "$tmp/ps"; clean
check 'a prompt that mentions the words is not a runner' test ! -e "$pw/chromium-1200"

# A real host lists far more than one pipe buffer after the match; that must not read as idle.
long_list() { echo "$1"; awk 'BEGIN { for (i = 0; i < 20000; i++) print "/usr/bin/some-other-process --number " i }'; }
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
check 'a project with Playwright not installed keeps browsers' test -d "$pw/chromium-1200" -a -d "$pw/chromium-1255"
check 'and says why' has 'not installed'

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

clean --bogus
check 'an unknown argument exits 2' test "$rc" -eq 2

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo 'all passed'
