#!/usr/bin/env bash
# Copilot CLI: install it when missing (Homebrew cask copilot-cli) and apply ide/copilot/settings.json to
# ~/.copilot/settings.json. The team keys win; every other key in the file is kept. Never reads or writes
# ~/.copilot/config.json, which holds the login (the owner runs `copilot login` once per host). Safe to re-run.
# Exit 1: the brew install failed, or the settings file is not a JSON object. Without brew it only says so.
# Usage: setup-copilot.sh (takes no arguments)
set -euo pipefail

if [ $# -gt 0 ]; then
  echo "Usage: setup-copilot.sh (takes no arguments)" >&2
  case "$1" in -h | --help) exit 0 ;; *) exit 2 ;; esac
fi

DOTFILES="${DOTFILES:-$HOME/dotfiles}"
# shellcheck source=lib/dotfiles-source.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/dotfiles-source.sh"
require_main_dotfiles setup-copilot "$DOTFILES"
SRC="$DOTFILES/ide/copilot/settings.json"
DEST="${COPILOT_SETTINGS:-${COPILOT_HOME:-$HOME/.copilot}/settings.json}"

if [ ! -f "$SRC" ]; then
  echo "setup-copilot: missing $SRC" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "setup-copilot: python3 not found; skipping." >&2
  exit 0
fi

if command -v copilot >/dev/null 2>&1; then
  echo "setup-copilot: copilot ok ($(copilot --version 2>/dev/null | head -n 1))"
elif command -v brew >/dev/null 2>&1; then
  echo "setup-copilot: installing copilot-cli"
  brew install --cask copilot-cli || { echo "setup-copilot: brew install --cask copilot-cli failed" >&2; exit 1; }
else
  echo "setup-copilot: copilot is not installed and brew is missing; install it by hand" >&2
fi

mkdir -p "$(dirname "$DEST")"
python3 -I - "$SRC" "$DEST" <<'PY'
import json
import os
import sys

src, dest = sys.argv[1:3]
with open(src, encoding="utf-8") as f:
    team = json.load(f)
current = {}
if os.path.isfile(dest):
    try:
        with open(dest, encoding="utf-8") as f:
            current = json.load(f)
    except ValueError:
        sys.exit(f"setup-copilot: {dest} is not plain JSON; fix or remove it, nothing was changed")
if not isinstance(current, dict):
    sys.exit(f"setup-copilot: {dest} is not a JSON object; nothing was changed")
merged = {**current, **team}
if merged != current:
    tmp = dest + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(merged, f, indent=2)
        f.write("\n")
    os.replace(tmp, dest)
    print(f"setup-copilot: applied {len(team)} team keys to {dest}")
else:
    print("setup-copilot: settings already match")
PY
