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
# a settings.local.json without the key does not drop it, and a broken overlay keeps live settings.
unset XDG_CONFIG_HOME
case "$(uname -s)" in
  Darwin) ag_user="$tmp/home/Library/Application Support/Antigravity IDE/User" ;;
  *) ag_user="$tmp/home/.config/Antigravity IDE/User" ;;
esac
ag_settings="$ag_user/settings.json"
cli_settings="$tmp/home/.gemini/antigravity-cli/settings.json"
tracked="$root/.gemini/antigravity-cli/settings.json"
overlay_root="$tmp/dotfiles"
mkdir -p "$overlay_root/.gemini/antigravity-cli" "$overlay_root/ide/antigravity"
ln -s "$root/script" "$overlay_root/script"
ln -s "$root/.agents" "$overlay_root/.agents"
cp "$root/.gemini/settings.json" "$overlay_root/.gemini/settings.json"
cp "$tracked" "$overlay_root/.gemini/antigravity-cli/settings.json"
cp "$root/ide/antigravity/settings.json" "$root/ide/antigravity/keybindings.json" "$root/ide/antigravity/hooks.json" "$overlay_root/ide/antigravity/"
cp "$overlay_root/ide/antigravity/settings.json" "$tmp/ide-tracked-before.json"

run_with() { HOME="$tmp/home" DOTFILES="$1" PATH="$tmp/bin:$PATH" bash "$root/script/setup-antigravity.sh" >"$tmp/out" 2>"$tmp/err"; }

rm -f "$cli_settings" "$ag_settings"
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
check "cli merge without overlay leaves no .tmp" "$([ ! -e "$cli_settings.tmp" ]; echo $?)"
check "ide settings without overlay links to tracked file" "$([ -L "$ag_settings" ] && [ "$ag_settings" -ef "$overlay_root/ide/antigravity/settings.json" ]; echo $?)"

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
check "cli merge with valid overlay leaves no .tmp" "$([ ! -e "$cli_settings.tmp" ]; echo $?)"

# Broken CLI settings.local.json: fails, keeps old live file, leaves no .tmp, prints no success line.
printf '{"keep": "cli-old"}\n' > "$cli_settings"
printf '{"trustedWorkspaces": [' > "$overlay_root/.gemini/antigravity-cli/settings.local.json"
run_with "$overlay_root"; rc=$?
check "broken cli settings.local.json exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
check "broken cli settings.local.json keeps live settings" "$([ "$(cat "$cli_settings")" = '{"keep": "cli-old"}' ]; echo $?)"
check "broken cli settings.local.json leaves no .tmp" "$([ ! -e "$cli_settings.tmp" ]; echo $?)"
check "broken cli settings.local.json prints no cli success line" "$(! grep -q 'configured agent skills' "$tmp/out"; echo $?)"
check "broken cli settings.local.json prints error on stderr" "$(grep -q 'setup-antigravity:' "$tmp/err"; echo $?)"
rm -f "$overlay_root/.gemini/antigravity-cli/settings.local.json"

# Broken IDE settings.local.json when live settings.json is a regular file.
rm -f "$ag_settings"
printf '{"keep": "ide-old"}\n' > "$ag_settings"
printf '{"cSpell.userWords": [' > "$overlay_root/ide/antigravity/settings.local.json"
run_with "$overlay_root"; rc=$?
check "broken ide settings.local.json exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
check "broken ide settings.local.json keeps live file" "$([ "$(cat "$ag_settings")" = '{"keep": "ide-old"}' ]; echo $?)"
check "broken ide settings.local.json leaves no .tmp" "$([ ! -e "$ag_settings.tmp" ]; echo $?)"
check "broken ide settings.local.json prints no linked success line" "$(! grep -q 'linked .*settings,keybindings' "$tmp/out"; echo $?)"
check "broken ide settings.local.json prints error on stderr" "$(grep -q 'setup-antigravity:' "$tmp/err"; echo $?)"

# Broken IDE settings.local.json when live settings.json is a symlink to the tracked file.
ln -sfn "$overlay_root/ide/antigravity/settings.json" "$ag_settings"
run_with "$overlay_root"; rc=$?
check "broken ide overlay with symlink exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
check "broken ide overlay keeps existing symlink" "$([ -L "$ag_settings" ] && [ "$ag_settings" -ef "$overlay_root/ide/antigravity/settings.json" ]; echo $?)"
check "broken ide overlay with symlink leaves tracked file untouched" "$(cmp -s "$tmp/ide-tracked-before.json" "$overlay_root/ide/antigravity/settings.json"; echo $?)"
check "broken ide overlay with symlink leaves no .tmp" "$([ ! -e "$ag_settings.tmp" ]; echo $?)"

# Valid IDE settings.local.json when live settings.json is a symlink: replaces the link, tracked file unchanged.
printf '{"cSpell.userWords": ["aglocaltestword"]}\n' > "$overlay_root/ide/antigravity/settings.local.json"
python3 "$root/script/apply-ide-overlay.py" "$overlay_root/ide/antigravity/settings.json" "$overlay_root/ide/antigravity/settings.local.json" > "$tmp/want-ide.json"
run_with "$overlay_root"; rc=$?
check "valid ide overlay exits zero" "$rc"
check "valid ide overlay replaces symlink with regular file" "$([ -f "$ag_settings" ] && [ ! -L "$ag_settings" ]; echo $?)"
check "valid ide overlay matches expected rendered content" "$(cmp -s "$tmp/want-ide.json" "$ag_settings"; echo $?)"
check "valid ide overlay leaves tracked file unchanged" "$(cmp -s "$tmp/ide-tracked-before.json" "$overlay_root/ide/antigravity/settings.json"; echo $?)"
check "valid ide overlay leaves no .tmp" "$([ ! -e "$ag_settings.tmp" ]; echo $?)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
