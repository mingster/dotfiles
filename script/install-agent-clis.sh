#!/usr/bin/env bash
# Install missing provider CLIs. Authentication remains an owner action.
# Official installers: code.claude.com/docs/en/setup,
# antigravity.google/docs/cli/install/, docs.x.ai/build/overview (grok:
# curl -fsSL https://x.ai/cli/install.sh | bash, installs to ~/.grok/bin).
# Each of claude, agy and grok is handled on its own: a CLI whose --version fails is installed, then
# checked again. A failed installer never stops the others. Any CLI still not running is named at
# the end and the script exits 1.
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
# agy runs through the repo wrapper bin/agy, which fails when only wrappers are on PATH. With
# SSH_CONNECTION, SSH_TTY or SSH_CLIENT set, agy loses the keychain sign-in, so they are dropped for
# the version check and for the installer (it starts the new binary).
no_ssh=(env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT)
version_of() { # <tool>: prints its --version output, fails when it does not run
  case $1 in
    agy) "${no_ssh[@]}" "$DOTFILES/bin/agy" --version ;;
    *) "$1" --version ;;
  esac 2>/dev/null
}
install_tool() { # <tool>: runs the vendor installer
  case $1 in
    claude) bash "$DOTFILES/script/install_claude.sh" ;;
    agy) curl -fsSL https://antigravity.google/cli/install.sh | "${no_ssh[@]}" bash ;;
    grok) curl -fsSL https://x.ai/cli/install.sh | bash ;;
  esac
}
failed=
for tool in claude agy grok; do
  if ! version=$(version_of "$tool"); then
    echo "install-agent-clis: installing $tool"
    install_tool "$tool" || echo "install-agent-clis: $tool installer failed" >&2
    if ! version=$(version_of "$tool"); then
      failed="$failed $tool"
      continue
    fi
  fi
  echo "install-agent-clis: $tool ok (${version%%$'\n'*})"
done
if [ -n "$failed" ]; then
  echo "install-agent-clis: not runnable after install:$failed" >&2
  exit 1
fi
