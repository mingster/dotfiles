#!/usr/bin/env bash
# setup-antigravity.sh hooks merge: a broken hooks.json fails the run, leaves no .tmp, and prints no success line.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

command -v jq >/dev/null 2>&1 || { echo "skip: jq not installed"; exit 0; }

mkdir -p "$tmp/home/.gemini/config" "$tmp/bin"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/agy"; chmod +x "$tmp/bin/agy"
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$tmp/bin/python3"
hooks="$tmp/home/.gemini/config/hooks.json"
run() { HOME="$tmp/home" DOTFILES="$root" PATH="$tmp/bin:$PATH" bash "$root/script/setup-antigravity.sh" >"$tmp/out" 2>"$tmp/err"; }

printf '{"broken": ' > "$hooks"
run; rc=$?
check "broken hooks.json exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
check "no .tmp left behind" "$([ ! -e "$hooks.tmp" ]; echo $?)"
check "original hooks.json untouched" "$([ "$(cat "$hooks")" = '{"broken": ' ]; echo $?)"
check "no success line" "$(! grep -q 'merged usage-gate hook' "$tmp/out"; echo $?)"
check "error on stderr" "$(grep -q 'setup-antigravity:.*hooks' "$tmp/err"; echo $?)"

echo '{}' > "$hooks"
run
check "valid hooks.json prints the success line" "$(grep -q 'merged usage-gate hook' "$tmp/out"; echo $?)"
check "valid merge leaves no .tmp" "$([ ! -e "$hooks.tmp" ]; echo $?)"

# Antigravity CLI settings: showFeedbackSurvey is off, every other tracked key stays,
# and a settings.local.json without the key does not drop it.
cli_settings="$tmp/home/.gemini/antigravity-cli/settings.json"
tracked="$root/.gemini/antigravity-cli/settings.json"
overlay_root="$tmp/dotfiles"
mkdir -p "$overlay_root/.gemini/antigravity-cli"
ln -s "$root/script" "$overlay_root/script"
ln -s "$root/ide" "$overlay_root/ide"
ln -s "$root/.agents" "$overlay_root/.agents"
cp "$root/.gemini/settings.json" "$overlay_root/.gemini/settings.json"
cp "$tracked" "$overlay_root/.gemini/antigravity-cli/settings.json"

run_with() { HOME="$tmp/home" DOTFILES="$1" PATH="$tmp/bin:$PATH" bash "$root/script/setup-antigravity.sh" >"$tmp/out" 2>"$tmp/err"; }

rm -f "$cli_settings"
run_with "$overlay_root"; rc=$?
check "setup-antigravity exits zero without settings.local.json" "$rc"
check "written settings disable showFeedbackSurvey and keep every tracked key" "$(python3 - "$tracked" "$cli_settings" <<'PY'
import json, sys
tracked = json.load(open(sys.argv[1]))
written = json.load(open(sys.argv[2]))
ok = written.get("showFeedbackSurvey") is False and written == tracked
sys.exit(0 if ok else 1)
PY
echo $?)"

rm -f "$cli_settings"
printf '{"trustedWorkspaces": ["/tmp/local-workspace"]}\n' > "$overlay_root/.gemini/antigravity-cli/settings.local.json"
run_with "$overlay_root"; rc=$?
check "setup-antigravity exits zero with settings.local.json overlay" "$rc"
check "settings.local.json without showFeedbackSurvey keeps survey off and other keys" "$(python3 - "$tracked" "$cli_settings" <<'PY'
import json, sys
tracked = json.load(open(sys.argv[1]))
written = json.load(open(sys.argv[2]))
same_other = {k: v for k, v in written.items() if k != "trustedWorkspaces"} == {
    k: v for k, v in tracked.items() if k != "trustedWorkspaces"
}
ok = (
    written.get("showFeedbackSurvey") is False
    and "/tmp/local-workspace" in written.get("trustedWorkspaces", [])
    and same_other
)
sys.exit(0 if ok else 1)
PY
echo $?)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
