#!/usr/bin/env bash
# Run ShellCheck on main install entrypoints, script/*.sh and script/lib/*.sh (same set as CI).
# Uses --severity=error so info/style (e.g. SC2086 quoting) does not fail the run;
# run `shellcheck -x <file>` without that flag for full diagnostics.
set -euo pipefail

# Takes no arguments: -h/--help print usage, anything else is refused before any change (#1582).
if [ $# -gt 0 ]; then
  echo "Usage: shellcheck-dotfiles.sh (takes no arguments)" >&2
  case "$*" in -h | --help) [ $# -eq 1 ] && exit 0 ;; esac
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "shellcheck not found. Installing..." >&2
  case "${OSTYPE:-}" in
    darwin*)  brew install shellcheck ;;
    linux*)
      if command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --noconfirm shellcheck
      elif command -v apt-get >/dev/null 2>&1; then
        sudo apt-get install -y shellcheck
      else
        echo "shellcheck: cannot install automatically. See https://github.com/koalaman/shellcheck#installing" >&2
        exit 1
      fi
      ;;
    *)
      echo "shellcheck: unsupported OS. See https://github.com/koalaman/shellcheck#installing" >&2
      exit 1
      ;;
  esac
fi

files=(
  install.sh
  mac/stowall
  mac/system_setup.sh
  arch/system_setup.sh
  debian/system_setup.sh
  script/*.sh
  script/lib/*.sh
)

# Run in parallel with xargs -P 4, recording failures so macOS BSD xargs cannot swallow a non-zero child exit.
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT
printf '%s\0' "${files[@]}" | xargs -0 -P 4 -n 1 bash -c '
  err_file=$1; shift
  shellcheck -x --severity=error "$@" || printf "1\n" >>"$err_file"
' _ "$err_file"
if [ -s "$err_file" ]; then
  exit 1
fi
