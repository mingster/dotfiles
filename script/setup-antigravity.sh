#!/usr/bin/env bash
# Antigravity IDE: symlink User settings and keybindings from ~/dotfiles/ide/antigravity/.
set -euo pipefail

# Takes no arguments: -h/--help print usage, anything else is refused before any change (#1568).
if [ $# -gt 0 ]; then
  echo "Usage: setup-antigravity.sh (takes no arguments)" >&2
  case "$1" in -h | --help) exit 0 ;; *) exit 2 ;; esac
fi

DOTFILES="${DOTFILES:-$HOME/dotfiles}"
# shellcheck source=lib/dotfiles-source.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/dotfiles-source.sh"
require_main_dotfiles setup-antigravity "$DOTFILES"
# shellcheck source=lib/link-user-file.sh
. "$DOTFILES/script/lib/link-user-file.sh"
# shellcheck source=check-agent-startup.sh
. "$DOTFILES/script/check-agent-startup.sh"

case "${OSTYPE:-}" in
  darwin*)
    AG_USER="$HOME/Library/Application Support/Antigravity IDE/User"
    ;;
  linux*)
    AG_USER="${XDG_CONFIG_HOME:-$HOME/.config}/Antigravity IDE/User"
    ;;
  msys* | cygwin*)
    echo "setup-antigravity: Windows not automated; copy ${DOTFILES}/ide/antigravity/settings.json manually." >&2
    exit 0
    ;;
  *)
    echo "setup-antigravity: unknown OSTYPE=${OSTYPE:-}, skipping." >&2
    exit 0
    ;;
esac

if antigravity_should_skip; then
  echo "setup-antigravity: Antigravity IDE not installed; skipping." >&2
  exit 0
fi

AG_SRC="$DOTFILES/ide/antigravity"
if [ ! -f "$AG_SRC/settings.json" ] || [ ! -f "$AG_SRC/keybindings.json" ]; then
  echo "setup-antigravity: missing $AG_SRC/{settings.json,keybindings.json}" >&2
  exit 1
fi

mkdir -p "$AG_USER"
if [ -f "$AG_SRC/settings.local.json" ]; then
  # An untracked settings.local.json adds list items (spell words), so the result is a rendered copy, not a link.
  AG_SETTINGS="$AG_USER/settings.json"
  if ! python3 "$DOTFILES/script/apply-ide-overlay.py" "$AG_SRC/settings.json" "$AG_SRC/settings.local.json" > "$AG_SETTINGS.tmp"; then
    rm -f "$AG_SETTINGS.tmp"
    echo "setup-antigravity: could not merge $AG_SRC/settings.local.json into $AG_SETTINGS; fix or remove it and rerun." >&2
    exit 1
  fi
  mv -f "$AG_SETTINGS.tmp" "$AG_SETTINGS"
else
  link_user_file "$AG_SRC/settings.json" "$AG_USER/settings.json"
fi
link_user_file "$AG_SRC/keybindings.json" "$AG_USER/keybindings.json"
echo "setup-antigravity: linked $AG_USER/{settings,keybindings}.json -> $AG_SRC/"

# Set up Antigravity agent settings and skills
AG_AGENT_CONFIG="$HOME/.gemini/config"
AGENTS_ROOT="$DOTFILES/.agents"

mkdir -p "$AG_AGENT_CONFIG"
ln -sfn "$AGENTS_ROOT/claude/CLAUDE.md" "$AG_AGENT_CONFIG/AGENTS.md"
mkdir -p "$AG_AGENT_CONFIG/rules"
ln -sfn "$AGENTS_ROOT/gemini/rules/orca-agy.md" "$AG_AGENT_CONFIG/rules/orca-agy.md"

cat > "$AG_AGENT_CONFIG/skills.json" <<EOF
{
  "entries": [
    { "path": "$AGENTS_ROOT/skills" }
  ]
}
EOF

# Global skills: Antigravity reads ~/.gemini/antigravity/skills, the agy CLI reads
# ~/.gemini/antigravity-cli/skills. Never touch ~/.gemini/config/skills (Google's data skills).
for d in "$HOME/.gemini/antigravity" "$HOME/.gemini/antigravity-cli"; do
  mkdir -p "$d"
  if [ -e "$d/skills" ] && [ ! -L "$d/skills" ]; then
    echo "setup-antigravity: $d/skills is a real directory; leaving it alone." >&2
  else
    ln -sfn "$AGENTS_ROOT/skills" "$d/skills"
  fi
done

# Full permissions configuration for Antigravity runtime and CLI
mkdir -p "$HOME/.gemini/antigravity-cli"
if [ -f "$DOTFILES/.gemini/settings.json" ]; then
  cp -f "$DOTFILES/.gemini/settings.json" "$HOME/.gemini/settings.json"
fi
if [ -f "$DOTFILES/.gemini/antigravity-cli/settings.json" ]; then
  # Untracked settings.local.json (trusted folders) merges over the tracked file.
  AGY_CLI_SETTINGS="$HOME/.gemini/antigravity-cli/settings.json"
  if ! python3 "$DOTFILES/script/apply-local-overlay.py" "$DOTFILES/.gemini/antigravity-cli/settings.json" "$DOTFILES/.gemini/antigravity-cli/settings.local.json" > "$AGY_CLI_SETTINGS.tmp"; then
    rm -f "$AGY_CLI_SETTINGS.tmp"
    echo "setup-antigravity: could not merge $DOTFILES/.gemini/antigravity-cli/settings.local.json into $AGY_CLI_SETTINGS; check the settings JSON and rerun." >&2
    exit 1
  fi
  mv -f "$AGY_CLI_SETTINGS.tmp" "$AGY_CLI_SETTINGS"
fi

echo "setup-antigravity: configured agent skills and full permissions in $HOME/.gemini"


# Merge the usage gate hook into the global Antigravity hooks (Orca owns other entries in the same file).
AGY_HOOKS="$HOME/.gemini/config/hooks.json"
if command -v jq >/dev/null 2>&1; then
  mkdir -p "$(dirname "$AGY_HOOKS")"
  [ -f "$AGY_HOOKS" ] || echo '{}' > "$AGY_HOOKS"
  if ! jq -s '.[0] * .[1]' "$AGY_HOOKS" "$AG_SRC/hooks.json" > "$AGY_HOOKS.tmp"; then
    rm -f "$AGY_HOOKS.tmp"
    echo "setup-antigravity: could not merge the usage-gate hook, $AGY_HOOKS is not valid JSON; fix or remove it and rerun." >&2
    exit 1
  fi
  mv "$AGY_HOOKS.tmp" "$AGY_HOOKS"
  echo "setup-antigravity: merged usage-gate hook into $AGY_HOOKS"
fi

bash "$DOTFILES/script/check-agent-startup.sh"
