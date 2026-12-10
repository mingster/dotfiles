#!/usr/bin/env bash
# Read-only readiness checks. Never install tools or download browser binaries.
set -uo pipefail

DOTFILES="${DOTFILES:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"
export DOTFILES
case "${1:-}" in
  --agent-settings-only) exec python3 -B "$DOTFILES/script/agent-settings-check.py" ;;
  '') ;;
  *) echo 'Usage: setup-check.sh [--agent-settings-only]' >&2; exit 2 ;;
esac
missing=0
report() {
  local label=$1
  shift
  if "$@" >/dev/null 2>&1; then
    printf 'OK %s\n' "$label"
  else
    printf 'MISSING %s\n' "$label"
    missing=1
  fi
}

agent_hooks() {
  python3 -B -c '
import json, sys
try:
    with open(sys.argv[1]) as source:
        hooks = json.load(source).get("hooks", {})
    sys.exit(0 if isinstance(hooks, dict) and any(hooks.values()) else 1)
except (OSError, ValueError, AttributeError):
    sys.exit(1)
' "$1"
}

skills_links() {
  local root=$1 item found=0
  [ -d "$root" ] || return 1
  for item in "$root"/*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    [ -L "$item" ] && [ -d "$item" ] && found=1
  done
  [ "$found" = 1 ]
}

playwright_browsers() {
  local cache=${PLAYWRIGHT_BROWSERS_PATH:-}
  if [ -z "$cache" ]; then
    case "$(uname -s)" in
      Darwin) cache="$HOME/Library/Caches/ms-playwright" ;;
      MINGW*|MSYS*|CYGWIN*) cache="${LOCALAPPDATA:-$HOME/AppData/Local}/ms-playwright" ;;
      *) cache="${XDG_CACHE_HOME:-$HOME/.cache}/ms-playwright" ;;
    esac
  fi
  # Require installed browser executables, not just an empty cache directory.
  local engine item found
  for engine in chromium firefox webkit; do
    found=0
    for item in "$cache"/"$engine"-*; do
      [ -d "$item" ] || continue
      if find "$item" -type f \( -name chrome -o -name Chromium -o -name chrome.exe \
          -o -name firefox -o -name firefox.exe -o -name pw_run.sh \) -perm -100 -print \
          | grep -q .; then
        found=1
        break
      fi
    done
    [ "$found" = 1 ] || return 1
  done
}

# shellcheck source=lib/orca-bin.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/orca-bin.sh"

report 'presets.json' test -s "$HOME/.orca/presets.json"
report 'shared skills links' skills_links "$HOME/.agents/skills"
report 'Claude skills links' skills_links "$HOME/.claude/skills"
report 'Claude agent hooks' agent_hooks "$HOME/.claude/settings.json"
report 'Cursor agent hooks' agent_hooks "$HOME/.cursor/hooks.json"
report 'gh auth' gh auth status
# orca CLI is macOS-only; skip the check on Linux to avoid a spurious MISSING on clean hosts.
case "$(uname -s)" in
  Darwin) report 'orca CLI' find_orca_bin ;;
  *) printf 'INFO orca CLI: macOS-only, skipped on %s\n' "$(uname -s)" ;;
esac
for cli in claude grok agy; do
  report "$cli CLI" command -v "$cli"
done
# Presence only: do not open credentials or invoke provider login/status calls.
# A missing file does not prove signed out (keyrings/API keys may be used).
report 'claude sign-in file' test -f "$HOME/.claude/.credentials.json"
# Antigravity documents system-keyring authentication, with no sign-in file.
printf 'INFO agy sign-in file: system keyring (file presence unavailable; owner checks sign-in)\n'
report 'bun' command -v bun
report 'playwright browsers' playwright_browsers
python3 -B "$DOTFILES/script/agent-settings-check.py" || missing=1
exit "$missing"
