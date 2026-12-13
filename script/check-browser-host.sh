#!/usr/bin/env bash
# Prove this host can run a headless browser before it is listed under `browser_hosts`
# (docs/agents/fleet-host-setup.md, "Browser host"). Runs locally; run it over ssh for another host.
# Usage: check-browser-host.sh [--browser <path>] <url>
# Without --browser it tries Google Chrome Dev, then Google Chrome, under /Applications.
# Prints PW_CHROME_PATH=<browser> and ok <screenshot> (390x844 window), exit 0. Exit 1 names the reason.
# Env: BROWSER_HOST_APPS_DIR (default /Applications), BROWSER_HOST_TIMEOUT (seconds, default 60).
set -uo pipefail

fail() { echo "FAIL $1" >&2; exit 1; }
usage="usage: check-browser-host.sh [--browser <path>] <url>"

browser='' url=''
while [ $# -gt 0 ]; do
  case "$1" in
    --browser) [ -n "${2:-}" ] || fail "$usage"; browser=$2; shift 2 ;;
    -*) fail "$usage" ;;
    *) [ -z "$url" ] || fail "$usage"; url=$1; shift ;;
  esac
done
[ -n "$url" ] || fail "$usage"

if [ -n "$browser" ]; then
  [ -f "$browser" ] && [ -x "$browser" ] || fail "no browser at $browser"
else
  apps=${BROWSER_HOST_APPS_DIR:-/Applications}
  tried=()
  for name in "Google Chrome Dev" "Google Chrome"; do
    candidate="$apps/$name.app/Contents/MacOS/$name"
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then browser=$candidate; break; fi
    tried+=("$candidate")
  done
  [ -n "$browser" ] || fail "no browser found, tried: $(printf '%s; ' "${tried[@]}")"
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/browser-host.XXXXXX") || fail "cannot create a temp directory"
shot="$work/screenshot.png"
log="$work/browser.log"
limit=${BROWSER_HOST_TIMEOUT:-60}

# A throwaway profile, so the check never touches a signed-in one.
"$browser" --headless=new --no-first-run --no-default-browser-check --user-data-dir="$work/profile" \
  --window-size=390,844 --screenshot="$shot" "$url" >"$log" 2>&1 &
pid=$!
# No `timeout` binary on a stock Mac.
waited=0
while kill -0 "$pid" 2>/dev/null; do
  if [ "$waited" -ge "$((limit * 5))" ]; then
    kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    fail "launch timed out after ${limit}s: $browser (log: $log)"
  fi
  sleep 0.2
  waited=$((waited + 1))
done
wait "$pid"
rc=$?
[ "$rc" -eq 0 ] || fail "launch failed with exit $rc: $browser (log: $log): $(tail -n 3 "$log")"
[ -s "$shot" ] || fail "no screenshot written by $browser (log: $log)"
rm -rf "$work/profile"

echo "PW_CHROME_PATH=$browser"
echo "ok $shot"
