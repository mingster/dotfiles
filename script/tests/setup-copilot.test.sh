#!/usr/bin/env bash
# #2237: setup-copilot.sh applies the team settings, keeps other keys, never touches the login file, and installs once.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/.." && pwd)
# shellcheck source=tests/lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (got '$2', want '$3')"; fail=1; fi; }

mkdir -p "$tmp/home/.copilot" "$tmp/bin"
real_python=$(python3 -c "import sys; print(sys.executable)")
printf '#!/bin/sh\nexec %s "$@"\n' "$real_python" >"$tmp/bin/python3"
printf '#!/bin/sh\necho "brew $*" >>"%s/calls"\n' "$tmp" >"$tmp/bin/brew"
chmod +x "$tmp/bin/python3" "$tmp/bin/brew"
printf '{"loggedInUsers":["x"]}\n' >"$tmp/home/.copilot/config.json"
printf '{"model":"claude-haiku-4.5","theme":"dark","banner":"always"}\n' >"$tmp/home/.copilot/settings.json"
run() { PATH="$tmp/bin:/usr/bin:/bin" HOME="$tmp/home" DOTFILES="$root" DOTFILES_REAL_HOME="$tmp/realhome" bash "$here/setup-copilot.sh" >"$tmp/out" 2>&1; }
mkdir -p "$tmp/realhome"

run || { cat "$tmp/out"; fail=1; }
s="$tmp/home/.copilot/settings.json"
check "team model wins" "$(jq -r .model "$s")" gpt-6-luna
check "banner never" "$(jq -r .banner "$s")" never
check "autoUpdate off" "$(jq -r .autoUpdate "$s")" false
check "autoTier intelligence" "$(jq -r .autoTier "$s")" intelligence
check "notifications and beep off" "$(jq -r '[.beep,.notifications]|@csv' "$s")" "false,false"
check "an unrelated key is kept" "$(jq -r .theme "$s")" dark
check "the login file is untouched" "$(cat "$tmp/home/.copilot/config.json")" '{"loggedInUsers":["x"]}'
check "a missing copilot is installed through brew" "$(grep -c 'brew install --cask copilot-cli' "$tmp/calls")" 1
before=$(cat "$s")
printf '#!/bin/sh\necho "copilot 1.0.117"\n' >"$tmp/bin/copilot"; chmod +x "$tmp/bin/copilot"
run || { cat "$tmp/out"; fail=1; }
check "a second run changes nothing" "$(cat "$s")" "$before"
check "an installed copilot is not installed again" "$(grep -c 'brew install' "$tmp/calls")" 1
printf 'not json' >"$s"
run && rc=0 || rc=$?
check "a broken settings file stops the run" "$rc" 1
check "a broken settings file is left alone" "$(cat "$s")" "not json"
# A failed install stops the run with exit 1 and names it.
rm -f "$tmp/bin/copilot"
printf '{}\n' >"$s"
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/brew"
run && rc=0 || rc=$?
check "a failed install exits 1" "$rc" 1
check "a failed install is named" "$(grep -c 'brew install --cask copilot-cli failed' "$tmp/out")" 1
exit "$fail"
