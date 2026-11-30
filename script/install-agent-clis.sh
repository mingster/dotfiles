#!/usr/bin/env bash
# Install missing provider CLIs. Authentication remains an owner action.
# Official installers: code.claude.com/docs/en/setup,
# antigravity.google/docs/cli/install/, docs.x.ai/build/overview (grok:
# curl -fsSL https://x.ai/cli/install.sh | bash, installs to ~/.grok/bin).
# Afterwards each of claude, agy and grok must run --version, or the script exits 1 naming it.
# Usage: install-agent-clis.sh [-h|--help]   (--vendor-install is the internal re-entry flag)
set -euo pipefail
usage() { echo "Usage: install-agent-clis.sh [-h|--help]"; }
if [ "$#" -eq 1 ] && { [ "$1" = -h ] || [ "$1" = --help ]; }; then
  usage
  exit 0
fi
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != --vendor-install ]; }; then
  usage >&2
  exit 2
fi
DOTFILES="${DOTFILES:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"
export PATH="$HOME/.local/bin:$HOME/.grok/bin:$HOME/.antigravity/antigravity/bin:$PATH:${ASDF_DATA_DIR:-$HOME/.asdf}/shims"
# Keep vendor shell-profile edits out of tracked dotfiles, including symlinked
# rc files. Snapshot the working copy, preserving any existing local changes.
if [ "${1:-}" != --vendor-install ]; then
  exec python3 - "$DOTFILES" "$0" <<'PY'
import os
from pathlib import Path
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
home = Path.home()
names = ('.zshrc', '.zprofile', '.zshenv', '.bashrc', '.bash_profile', '.bash_login', '.profile')
paths = {home / name for name in names}
if os.environ.get('ZDOTDIR'):
    paths.update(Path(os.environ['ZDOTDIR']) / name for name in ('.zshrc', '.zprofile', '.zshenv'))
before = {}
for path in paths:
    target = path.resolve()
    tracked = False
    if target.is_relative_to(root):
        check = subprocess.run(['git', '-C', str(root), 'ls-files', '--error-unmatch',
                                '--', str(target.relative_to(root))], capture_output=True)
        if check.returncode not in (0, 1):
            sys.exit('install-agent-clis: cannot inspect tracked rc files; refusing vendor installers')
        tracked = check.returncode == 0
    before[path] = (target, target.read_bytes() if target.is_file() else None, tracked)
status = 1
try:
    status = subprocess.run(['bash', sys.argv[2], '--vendor-install']).returncode
finally:
    for path, (target, original, tracked) in before.items():
        current = path.read_bytes() if path.is_file() else None
        if current == original:
            continue
        if tracked:
            # Vendors append PATH setup. Never overwrite an unrelated edit or a
            # replaced symlink; report it and fail instead.
            if path.resolve() != target or current is None or original is None or not current.startswith(original):
                print(f'install-agent-clis: unexpected rc edit; inspect {path}', file=sys.stderr)
                status = status or 1
                continue
            target.write_bytes(original)
            print(f'install-agent-clis: removed vendor additions from tracked rc {path}')
        elif not path.resolve().is_relative_to(root):
            print(f'install-agent-clis: vendor touched untracked rc outside dotfiles: {path}')
sys.exit(status)
PY
fi
bash "$DOTFILES/script/install_claude.sh"
# bin/agy in this repo is a wrapper around the real agy, so it never counts as installed.
real_agy() { # prints the first agy on PATH that is not the repo wrapper dir
  local dir old_ifs=$IFS self
  self=$(cd "$DOTFILES/bin" 2>/dev/null && pwd -P) || self=
  IFS=:
  for dir in $PATH; do
    [ -n "$dir" ] || continue
    [ -n "$self" ] && [ "$(cd "$dir" 2>/dev/null && pwd -P)" = "$self" ] && continue
    if [ -x "$dir/agy" ] && [ ! -d "$dir/agy" ]; then
      IFS=$old_ifs
      printf '%s\n' "$dir/agy"
      return 0
    fi
  done
  IFS=$old_ifs
  return 1
}
if [ -z "$(real_agy || true)" ]; then
  curl -fsSL https://antigravity.google/cli/install.sh | bash || echo "install-agent-clis: agy installer failed" >&2
fi
if ! command -v grok >/dev/null 2>&1; then
  curl -fsSL https://x.ai/cli/install.sh | bash || echo "install-agent-clis: grok installer failed" >&2
fi
# Each CLI must run. Sign-in stays an owner action.
failed=
agy_bin=$(real_agy || true)
for tool in claude agy grok; do
  bin=$tool
  [ "$tool" = agy ] && bin=${agy_bin:-agy-not-found}
  if version=$("$bin" --version 2>/dev/null); then
    echo "install-agent-clis: $tool ok (${version%%$'\n'*})"
  else
    failed="$failed $tool"
  fi
done
if [ -n "$failed" ]; then
  echo "install-agent-clis: not runnable after install:$failed" >&2
  exit 1
fi
