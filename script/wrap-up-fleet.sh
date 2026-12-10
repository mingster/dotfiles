#!/usr/bin/env bash
# Delete idle web/.next and marketing/.next under the Orca workspaces root.
# A running next process, or a process list that cannot be read, skips every directory. Nothing else named .next is touched.
# Usage: wrap-up-fleet.sh [--dry-run|--apply] [root]
#   --dry-run  list the directories (default)
#   --apply    delete them
#   root       directory to search (default: $WRAP_UP_NEXT_ROOT, then $WRAP_UP_WORKSPACES_ROOT, then ~/orca/workspaces)
set -euo pipefail

dry=1
root=${WRAP_UP_NEXT_ROOT:-${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces}}
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; exit 0 ;;
    --dry-run) dry=1; shift ;;
    --apply) dry=0; shift ;;
    --) shift; break ;;
    -*) echo "wrap-up-fleet: unknown argument $1" >&2; exit 2 ;;
    *) root=$1; shift ;;
  esac
done

# 0: a Next server or build is running. 1: none is. 2: the processes could not be listed.
# ps joins the arguments with spaces, so a path that holds a space cannot be split back into words. The two package
# paths are therefore matched on the whole line, when it runs node, bun or the next script itself. A node or bun command
# that only quotes such a path also counts, which keeps the cache. The plain word next in an argument does not count.
next_running() {
  local list
  list=$("${WRAP_UP_NEXT_PS:-ps}" -axww -o command= 2>/dev/null) || return 2
  [ -n "$list" ] || return 2
  awk '
    function base(path) { sub(/.*\//, "", path); return path }
    {
      i = 1
      if (base($1) ~ /^(node|nodejs|bun)$/) {
        for (i = 2; i <= NF && ($i ~ /^-/ || $i == "run"); i++)
          if ($i == "-r" || $i == "--require" || $i == "--import") i++
      }
      if (base($1) ~ /^next-(server|router-worker|render-worker)/) found = 1
      js = base($1) ~ /^(node|nodejs|bun)$/ || $0 ~ /^\/.*\/(node|nodejs|bun) /
      if (js && $0 ~ /node_modules\/(\.bin\/next( |$)|next\/dist\/)|\/\.next\/standalone\//) found = 1
      if ($0 ~ /^\/.*\/node_modules\/\.bin\/next( |$)/) found = 1
      # A bare next, or next with only options, is next dev.
      if (base($i) == "next" && (i == NF || $(i + 1) ~ /^(-.*|dev|start|build)$/)) found = 1
    }
    END { exit(found ? 0 : 1) }
  ' <<< "$list"
}

running=0
next_running || running=$?
case "$running" in
  0) echo "skip .next prune: a next process is running"; exit 0 ;;
  1) ;;
  *) echo "skip .next prune: could not list processes"; exit 0 ;;
esac
[ -d "$root" ] || exit 0
root_real=$(cd "$root" && pwd -P) || exit 0
case "$root_real" in
  /|/Users|/home) echo "wrap-up-fleet: refusing to search $root_real" >&2; exit 1 ;;
esac

removed=0
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  [ -d "$dir" ] && [ ! -L "$dir" ] || continue
  cache=$dir/.next
  [ -d "$cache" ] && [ ! -L "$cache" ] || continue
  cache_real=$(cd "$cache" && pwd -P) || continue
  case "$cache_real" in
    "$root_real"/*) ;;
    *) continue ;;
  esac
  case "$cache_real" in
    */web/.next|*/marketing/.next) ;;
    *) continue ;;
  esac
  if [ "$dry" -eq 1 ]; then
    echo "Remove next cache $cache_real"
    continue
  fi
  chmod -R u+rwX "$cache_real" 2>/dev/null || true
  if rm -rf -- "$cache_real"; then
    echo "Remove next cache $cache_real"
    removed=$((removed + 1))
  else
    echo "Could not remove next cache $cache_real"
  fi
done < <(find "$root_real" \( -name node_modules -o -name .git \) -prune -o -type d \( -name web -o -name marketing \) -print)
[ "$dry" -eq 1 ] || echo "next caches removed=$removed"
