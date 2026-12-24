#!/usr/bin/env bash
# Uninstalls asdf node versions outside the keep set (#2218, #2215 decision 2A). Called from the wrap-up daily run.
# Keep set: every pinned version in the .tool-versions files (root and subdirectories) of each given repo, each live
# worktree of it and $HOME; the highest installed version below each pin (the previous pin); and any version a running
# process uses. Only asdf versions are touched, so a system or brew node is never removed.
# Usage: prune-node-versions.sh [--dry-run] [--keep-set] [--repo <path>]...   (no --repo: the repo of the current directory)
set -euo pipefail
# Version order without sort -V, which the stock macOS sort lacks (the daily automation PATH uses it).
vsort() { sort -t. -k1,1n -k2,2n -k3,3n -u; }
dry=0; list_only=0; repos=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --keep-set) list_only=1 ;;
    --repo) [ $# -ge 2 ] || { echo 'prune-node-versions: --repo needs a path' >&2; exit 2; }; repos+=("$2"); shift ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) echo "prune-node-versions: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
if ! command -v asdf >/dev/null 2>&1; then echo 'prune-node-versions: skipped, asdf is not installed'; exit 0; fi
installed=$(asdf list nodejs 2>/dev/null | sed 's/^[ *]*//; s/[ ]*$//' | grep -E '^[0-9]+(\.[0-9]+)*$' | vsort || true)
if [ -z "$installed" ]; then echo 'prune-node-versions: skipped, no asdf node versions installed'; exit 0; fi
[ "${#repos[@]}" -gt 0 ] || repos=("$(git rev-parse --show-toplevel 2>/dev/null || pwd)")

# Every .tool-versions to read: the home file, and the root and tracked subdirectory files of each repo and worktree (#2907).
files=("${HOME}/.tool-versions")
add_dir() {
  local f
  files+=("$1/.tool-versions")
  while IFS= read -r -d '' f; do files+=("$1/$f"); done \
    < <(git -C "$1" ls-files -z -- '**/.tool-versions' ':(exclude,glob)**/node_modules/**' 2>/dev/null)
}
for r in "${repos[@]}"; do
  add_dir "$r"
  while IFS= read -r w; do add_dir "$w"; done < <(git -C "$r" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
done
pins=$(for f in "${files[@]}"; do
  [ -f "$f" ] && awk '$1 == "nodejs" { for (i = 2; i <= NF; i++) print $i }' "$f"
done | grep -E '^[0-9]+(\.[0-9]+)*$' | vsort || true)

# No pin found anywhere means the repo list is wrong or empty: removing everything would be a mistake.
if [ -z "$pins" ]; then echo 'prune-node-versions: skipped, no node pin found in any project'; exit 0; fi
keep=$(mktemp); trap 'rm -f "$keep"' EXIT
mark() { printf '%s\t%s\n' "$1" "$2" >> "$keep"; }
while IFS= read -r p; do
  [ -n "$p" ] || continue
  # A pin may be a prefix such as 22: it means the highest installed 22.x.
  pin=$(printf '%s\n' "$installed" | awk -v p="$p" '$0 == p || index($0, p ".") == 1' | tail -n 1)
  # A pin committed before its install (a pin bump) still keeps the highest installed version below it.
  if [ -n "$pin" ]; then mark "$pin" pinned; else pin=$p; fi
  prev=$({ printf '%s\n' "$installed"; printf '%s\n' "$pin"; } | vsort | awk -v p="$pin" '$0 == p { print last; exit } { last = $0 }')
  [ -z "$prev" ] || mark "$prev" "previous pin of $pin"
done <<< "$pins"
procs=$(ps -axo command= 2>/dev/null || true)
while IFS= read -r v; do
  if grep -qF "/installs/nodejs/$v/" <<< "$procs"; then mark "$v" 'used by a running process'; fi
done <<< "$installed"

if [ "$list_only" = 1 ]; then cut -f1 "$keep" | vsort; exit 0; fi
rc=0
while IFS= read -r v; do
  if why=$(awk -F'\t' -v v="$v" '$1 == v { print $2 }' "$keep" | paste -sd, - | grep .); then
    echo "keep $v ($why)"
  elif [ "$dry" = 1 ]; then
    echo "[dry-run] would uninstall $v"
  elif asdf uninstall nodejs "$v" >/dev/null 2>&1; then
    echo "uninstalled $v"
  else
    echo "failed to uninstall $v"; rc=1
  fi
done <<< "$installed"
exit "$rc"
