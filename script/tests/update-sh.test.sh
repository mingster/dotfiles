#!/usr/bin/env bash
# mac/bin/update.sh and arch/bin/update.sh leave the agent toolchain to fleet-toolchain-check (#2327).
# Every tool is a stub that records its arguments.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

cat > "$TMP/bin/brew" <<'STUB'
#!/bin/sh
{ printf 'brew'; printf ' <%s>' "$@"; printf '\n'; } >> "$CALLS"
[ -n "${FAIL_OUTDATED:-}" ] && [ "$1" = outdated ] && exit 1
[ "$1 $2" = "upgrade --cask" ] && touch "$CALLS.upgraded"
# After a cask upgrade, iterm2 is current unless STILL_OUTDATED says the upgrade failed.
[ "$1 $2" = "outdated --cask" ] && [ -e "$CALLS.upgraded" ] && { [ -n "${STILL_OUTDATED:-}" ] && echo iterm2; exit 0; }
case "$1 $2" in
  "outdated --formula") printf 'git\nbun\n' ;;
  "outdated --cask") printf 'orca\nstablyai/orca/orca\nantigravity\nantigravity-ide\niterm2\n' ;;
  "info --cask") echo '{"casks":[{"artifacts":[{"app":["iTerm.app"]}]}]}' ;;
esac
exit 0
STUB
for cmd in yay mas softwareupdate pgrep pkill osascript open nohup setsid; do
  printf '#!/bin/sh\n{ printf "%s"; printf " <%%s>" "$@"; printf "\\n"; } >> "$CALLS"\nexit 1\n' "$cmd" > "$TMP/bin/$cmd"
done
chmod +x "$TMP/bin/"*

fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fails=1; fi; }
absent() { if grep -qE "$2" "$TMP/calls"; then echo "FAIL $1: found $2"; grep -E "$2" "$TMP/calls"; fails=1; else echo "ok   $1"; fi; }
run() { : > "$TMP/calls"; rm -f "$TMP/calls.upgraded"; PATH="$TMP/bin:$PATH" FAIL_OUTDATED="${FAIL_OUTDATED:-}" STILL_OUTDATED="${STILL_OUTDATED:-}" CALLS="$TMP/calls" APP_PATH_DIRS="$TMP/apps" HOME="$TMP/home" bash "$@" >"$TMP/out" 2>&1; }

mkdir -p "$TMP/home" "$TMP/apps/iTerm.app"
ln -s "$HOME/dotfiles" "$TMP/home/dotfiles" 2>/dev/null || ln -s "$ROOT" "$TMP/home/dotfiles"

run "$ROOT/mac/bin/update.sh"
check "mac: upgrades formulae without bun" "brew <upgrade> <--formula> <git>" "$(grep '<upgrade> <--formula>' "$TMP/calls")"
check "mac: upgrades casks without orca or antigravity" "brew <upgrade> <--cask> <--greedy> <iterm2>" "$(grep '<upgrade> <--cask>' "$TMP/calls")"
absent "mac: no greedy upgrade of everything" '<upgrade> <--greedy>$'
absent "mac: no reinstall of toolchain casks" '<install> <--cask>.*(orca|antigravity)'
absent "mac: a cleanly upgraded cask is not reinstalled" '<install> <--cask>'
absent "mac: no Orca restart" '^(osascript|pkill|open|nohup|pgrep)'
grep -q 'fleet-toolchain-check.sh --apply' "$TMP/out" && grep -q -- '--update-agy' "$TMP/out" && echo "ok   mac: prints the pointer" || { echo "FAIL mac: pointer line"; fails=1; }

STILL_OUTDATED=1 run "$ROOT/mac/bin/update.sh"
check "mac: a cask still outdated after the upgrade is reinstalled" "brew <install> <--cask> <--force> <--appdir=$TMP/apps> <iterm2>" "$(grep '<install> <--cask>' "$TMP/calls")"

FAIL_OUTDATED=1 run "$ROOT/mac/bin/update.sh"
absent "mac: a failed brew outdated upgrades nothing" '^brew <upgrade>'
grep -q 'brew outdated --formula failed' "$TMP/out" && echo "ok   mac: failed listing is reported" || { echo "FAIL mac: failed listing not reported"; fails=1; }
check "mac: still runs softwareupdate after a failed listing" "softwareupdate <--all> <--install> <--force>" "$(grep '^softwareupdate' "$TMP/calls")"

run "$ROOT/arch/bin/update.sh" --noconfirm
check "arch: yay ignores Orca" "yay <-Syu> <--ignore> <stably-orca-bin> <--noconfirm>" "$(grep '^yay' "$TMP/calls")"
absent "arch: no Orca restart" '^(pkill|pgrep|setsid)'
grep -q 'fleet-toolchain-check.sh --apply' "$TMP/out" && echo "ok   arch: prints the pointer" || { echo "FAIL arch: pointer line"; fails=1; }

exit "$fails"
