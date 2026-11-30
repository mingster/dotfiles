#!/usr/bin/env bash
# icon_map_fn.sh once held only the text "Not Found", so every app icon came back empty (#2197).
# It must run, exit 0 and print one non empty fallback character for any app name.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
F="$ROOT/.config/sketchybar/plugins/icon_map_fn.sh"
fail=0

[ -x "$F" ] || { echo "FAIL: $F is not executable"; fail=1; }
[ "$(head -c 2 "$F")" = '#!' ] || { echo "FAIL: no shebang"; fail=1; }

for app in "Safari" "Visual Studio Code" "" "Ünïcode App"; do
  out=$("$F" "$app") || { echo "FAIL: exit non zero for '$app'"; fail=1; continue; }
  [ "$out" = "•" ] || { echo "FAIL: '$app' printed '$out', want the fallback character"; fail=1; }
  [ "$(printf '%s' "$out" | wc -m | tr -d ' ')" = 1 ] || { echo "FAIL: '$app' output is not one character"; fail=1; }
done

grep -q 'Not Found' "$F" && { echo "FAIL: still holds Not Found"; fail=1; }
if command -v shellcheck >/dev/null; then shellcheck --severity=warning "$F" || fail=1; fi

[ "$fail" = 0 ] && echo "PASS: sketchybar-icon-map-fn"
exit "$fail"
