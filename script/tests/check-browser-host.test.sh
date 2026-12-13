#!/usr/bin/env bash
# script/check-browser-host.sh with fake browser binaries (#2507).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="$ROOT/script/check-browser-host.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
pass=0 failed=0

fake() { # <path> <body>
  mkdir -p "$(dirname "$1")"
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$1"
  chmod +x "$1"
}
writes='for a in "$@"; do case "$a" in --screenshot=*) echo png >"${a#--screenshot=}" ;; esac; done'
expect() { # <name> <want rc> <want substring> <cmd...>
  local name=$1 want=$2 sub=$3 out rc
  shift 3
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq "$want" ] && grep -qF -- "$sub" <<<"$out"; then
    echo "ok   $name"; pass=$((pass + 1))
  else
    echo "FAIL $name (rc=$rc, out: $out)"; failed=$((failed + 1))
  fi
}

fake "$TMP/good" "$writes"
fake "$TMP/silent" 'exit 0'
fake "$TMP/crash" "$writes; exit 3"
fake "$TMP/hang" 'exec sleep 30'
apps="$TMP/apps"
dev="$apps/Google Chrome Dev.app/Contents/MacOS/Google Chrome Dev"
chrome="$apps/Google Chrome.app/Contents/MacOS/Google Chrome"
export BROWSER_HOST_APPS_DIR="$apps"

expect "writing browser passes" 0 "PW_CHROME_PATH=$TMP/good" bash "$CHECK" --browser "$TMP/good" http://x.invalid
expect "prints the screenshot path" 0 "ok $TMP/browser-host." bash "$CHECK" --browser "$TMP/good" http://x.invalid
expect "no screenshot fails" 1 "no screenshot written" bash "$CHECK" --browser "$TMP/silent" http://x.invalid
expect "non-zero launch fails" 1 "launch failed with exit 3" bash "$CHECK" --browser "$TMP/crash" http://x.invalid
expect "hung launch fails" 1 "timed out" env BROWSER_HOST_TIMEOUT=1 bash "$CHECK" --browser "$TMP/hang" http://x.invalid
expect "missing browser names Chrome Dev path" 1 "$dev" bash "$CHECK" http://x.invalid
expect "missing browser names Chrome path" 1 "$chrome" bash "$CHECK" http://x.invalid
expect "missing url fails" 1 "usage:" bash "$CHECK"

fake "$chrome" "$writes"
expect "falls back to Google Chrome" 0 "PW_CHROME_PATH=$chrome" bash "$CHECK" http://x.invalid
fake "$dev" "$writes"
expect "prefers Chrome Dev" 0 "PW_CHROME_PATH=$dev" bash "$CHECK" http://x.invalid
expect "--browser overrides the search" 0 "PW_CHROME_PATH=$TMP/good" bash "$CHECK" --browser "$TMP/good" http://x.invalid
expect "--browser missing does not fall back" 1 "no browser at $TMP/nope" bash "$CHECK" --browser "$TMP/nope" http://x.invalid

echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ]
