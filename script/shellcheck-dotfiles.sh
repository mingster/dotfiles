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

# Split the files into 4 batches, one ShellCheck process each. A few big scripts take most of the time, so the
# biggest go first and each file joins the lightest batch. Cost grows faster than size, hence size^1.5 (#2893).
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
wc -c "${files[@]}" | sed '$d' | sort -rn | awk -v out="$work/batch." '{
  size = $1; sub(/^ *[0-9]+ /, "")
  min = 1; for (i = 2; i <= 4; i++) if (load[i] < load[min]) min = i
  load[min] += size ^ 1.5
  print > (out min)
}'
batched=$(cat "$work"/batch.* | wc -l)
if [ "$batched" -ne "${#files[@]}" ]; then
  echo "shellcheck-dotfiles.sh: batched $((batched)) of ${#files[@]} files" >&2
  exit 1
fi

# Dataflow analysis takes over half the time. At error level it only adds SC2218 (function called before it is
# defined), so skip it (#3017). ShellCheck before 0.10.0 has no such flag and would refuse to run.
flow_flag=
case "$(shellcheck --help 2>&1 || true)" in *--extended-analysis*) flow_flag=--extended-analysis=false ;; esac

# Record failures in a file so macOS BSD xargs cannot swallow a non-zero child exit. Each batch writes its own
# output file, because parallel writes to one pipe cut messages in half.
printf '%s\0' "$work"/batch.* | xargs -0 -P 4 -n 1 bash -c '
  batch=()
  while IFS= read -r f; do batch+=("$f"); done <"$3"
  shellcheck -x ${2:+"$2"} --severity=error "${batch[@]}" >"$3.out" 2>&1 || printf "1\n" >>"$1"
' _ "$work/failed" "$flow_flag"
cat "$work"/batch.*.out
if [ -s "$work/failed" ]; then
  exit 1
fi
