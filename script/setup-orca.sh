#!/usr/bin/env bash
# Orca setup: link presets.json into ~/.orca (backs up a differing file). Installs no agent hooks.
set -euo pipefail

# Takes no arguments: -h/--help print usage, anything else is refused before any change (#1568).
if [ $# -gt 0 ]; then
  echo "Usage: setup-orca.sh (takes no arguments)" >&2
  case "$1" in -h | --help) exit 0 ;; *) exit 2 ;; esac
fi

DOTFILES="${DOTFILES:-$HOME/dotfiles}"
# shellcheck source=lib/dotfiles-source.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/dotfiles-source.sh"
require_main_dotfiles setup-orca "$DOTFILES"

# Install the Orca desktop app + CLI when missing (macOS: Homebrew cask; Linux: not available).
case "${OSTYPE:-}" in
  darwin*)
    # Resolve brew even when it was just installed and not yet on PATH (fresh Mac).
    if brew_bin=$(command -v brew 2>/dev/null); then
      :
    elif [ -x "${HOMEBREW_PREFIX:-/opt/homebrew}/bin/brew" ]; then
      brew_bin="${HOMEBREW_PREFIX:-/opt/homebrew}/bin/brew"
    elif [ -x /usr/local/bin/brew ]; then
      brew_bin=/usr/local/bin/brew
    else
      brew_bin=""
    fi
    if [ -n "$brew_bin" ]; then
      "$brew_bin" list --cask stablyai/orca/orca >/dev/null 2>&1 || "$brew_bin" install --cask stablyai/orca/orca
    else
      echo "setup-orca: Homebrew not found; skipping Orca cask install."
    fi
    ;;
  linux*)
    echo "setup-orca: Orca desktop app is macOS-only; skipping install on Linux."
    ;;
esac

mkdir -p "$HOME/.orca"

src="$DOTFILES/.orca/presets.json"
dest="$HOME/.orca/presets.json"
if [ -f "$src" ]; then
  if [ -L "$dest" ] && [ "$dest" -ef "$src" ]; then
    echo "setup-orca: presets.json already linked"
  else
    if [ -f "$dest" ] && ! cmp -s "$src" "$dest"; then
      backup="$dest.bak-$(date +%Y%m%d%H%M%S)"
      cp -p "$dest" "$backup"
      echo "setup-orca: backed up existing presets.json to $backup"
    fi
    ln -sfn "$src" "$dest"
    echo "setup-orca: linked presets.json to $src"
  fi
fi

echo "setup-orca: done"
