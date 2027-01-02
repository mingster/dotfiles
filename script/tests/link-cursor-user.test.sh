#!/usr/bin/env bash
# link-cursor-user.sh settings overlay: broken settings.local.json keeps live settings and leaves
# no .tmp; valid overlay replaces a live symlink without mutating the tracked settings.json.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
unset XDG_CONFIG_HOME
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

case "$(uname -s)" in
  Darwin) cursor_user="$tmp/home/Library/Application Support/Cursor/User" ;;
  *) cursor_user="$tmp/home/.config/Cursor/User" ;;
esac
cursor_settings="$cursor_user/settings.json"

df="$tmp/dotfiles"
mkdir -p "$df/script/lib" "$df/ide/cursor" "$tmp/home"
cp "$root/script/link-cursor-user.sh" "$root/script/apply-ide-overlay.py" "$df/script/"
cp "$root/script/lib/dotfiles-source.sh" "$root/script/lib/link-user-file.sh" "$df/script/lib/"
cp "$root/ide/cursor/settings.json" "$root/ide/cursor/keybindings.json" "$root/ide/cursor/environment.json" "$df/ide/cursor/"
cp "$df/ide/cursor/settings.json" "$tmp/tracked-before.json"

run() { HOME="$tmp/home" DOTFILES="$df" bash "$df/script/link-cursor-user.sh" >"$tmp/out" 2>"$tmp/err"; }

# No settings.local.json: links settings.json, keybindings.json and environment.json.
run; rc=$?
check "no overlay exits zero" "$rc"
check "no overlay links settings.json to tracked file" "$([ -L "$cursor_settings" ] && [ "$cursor_settings" -ef "$df/ide/cursor/settings.json" ]; echo $?)"
check "no overlay links keybindings.json" "$([ -L "$cursor_user/keybindings.json" ]; echo $?)"
check "no overlay links environment.json" "$([ -L "$cursor_user/environment.json" ]; echo $?)"
check "no overlay leaves no .tmp" "$([ ! -e "$cursor_settings.tmp" ]; echo $?)"

# Broken settings.local.json when live settings.json is a symlink.
printf '{"cSpell.userWords": [' > "$df/ide/cursor/settings.local.json"
run; rc=$?
check "broken overlay with symlink exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
check "broken overlay keeps existing symlink" "$([ -L "$cursor_settings" ] && [ "$cursor_settings" -ef "$df/ide/cursor/settings.json" ]; echo $?)"
check "broken overlay with symlink leaves tracked file untouched" "$(cmp -s "$tmp/tracked-before.json" "$df/ide/cursor/settings.json"; echo $?)"
check "broken overlay with symlink leaves no .tmp" "$([ ! -e "$cursor_settings.tmp" ]; echo $?)"
check "broken overlay prints no linked success line" "$(! grep -q 'link-cursor-user: linked' "$tmp/out"; echo $?)"
check "broken overlay prints error on stderr" "$(grep -q 'link-cursor-user:' "$tmp/err"; echo $?)"

# Broken settings.local.json when live settings.json is a regular file.
rm -f "$cursor_settings"
printf '{"keep": "cursor-old"}\n' > "$cursor_settings"
run; rc=$?
check "broken overlay with regular file exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
check "broken overlay keeps regular live file" "$([ "$(cat "$cursor_settings")" = '{"keep": "cursor-old"}' ]; echo $?)"
check "broken overlay with regular file leaves no .tmp" "$([ ! -e "$cursor_settings.tmp" ]; echo $?)"

# Valid settings.local.json when live settings.json is a symlink to the tracked file.
ln -sfn "$df/ide/cursor/settings.json" "$cursor_settings"
printf '{"cSpell.userWords": ["cursorlocalword"]}\n' > "$df/ide/cursor/settings.local.json"
python3 "$df/script/apply-ide-overlay.py" "$df/ide/cursor/settings.json" "$df/ide/cursor/settings.local.json" > "$tmp/want-cursor.json"
run; rc=$?
check "valid overlay over symlink exits zero" "$rc"
check "valid overlay replaces symlink with regular file" "$([ -f "$cursor_settings" ] && [ ! -L "$cursor_settings" ]; echo $?)"
check "valid overlay matches expected rendered content" "$(cmp -s "$tmp/want-cursor.json" "$cursor_settings"; echo $?)"
check "valid overlay leaves tracked file unchanged" "$(cmp -s "$tmp/tracked-before.json" "$df/ide/cursor/settings.json"; echo $?)"
check "valid overlay leaves no .tmp" "$([ ! -e "$cursor_settings.tmp" ]; echo $?)"
check "valid overlay prints linked success line" "$(grep -q 'link-cursor-user: linked' "$tmp/out"; echo $?)"

# Valid settings.local.json updating an existing regular file.
printf '{"cSpell.userWords": ["cursorlocalword2"]}\n' > "$df/ide/cursor/settings.local.json"
python3 "$df/script/apply-ide-overlay.py" "$df/ide/cursor/settings.json" "$df/ide/cursor/settings.local.json" > "$tmp/want-cursor-2.json"
run; rc=$?
check "valid overlay update exits zero" "$rc"
check "valid overlay update matches expected rendered content" "$(cmp -s "$tmp/want-cursor-2.json" "$cursor_settings"; echo $?)"
check "valid overlay update leaves tracked file unchanged" "$(cmp -s "$tmp/tracked-before.json" "$df/ide/cursor/settings.json"; echo $?)"
check "valid overlay update leaves no .tmp" "$([ ! -e "$cursor_settings.tmp" ]; echo $?)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
