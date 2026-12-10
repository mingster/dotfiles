#!/usr/bin/env bash
# Delete idle web/.next and marketing/.next under the Orca workspaces root.
# A running next process skips every directory. Nothing else named .next is touched.
# Usage: wrap-up-fleet.sh [--dry-run|--apply] [root]
#   --dry-run  list the directories (default)
#   --apply    delete them
#   root       directory to search (default: ~/orca/workspaces)
set -euo pipefail

dry=1
root=${WRAP_UP_NEXT_ROOT:-$HOME/orca/workspaces}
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

next_running() {
  if [ -n "${WRAP_UP_NEXT_PS:-}" ]; then
    "$WRAP_UP_NEXT_PS"
    return
  fi
  # The names are split so this probe's own command line does not look like a next process.
  ps -axww -o command= 2>/dev/null | awk '
    BEGIN { found = 0; bin = "ne" "xt"; srv = "ne" "xt-server"; nest = "node" "_modules/" "next/" }
    {
      for (i = 1; i <= NF; i++) {
        base = $i
        sub(/.*\//, "", base)
        if (base == bin || base == srv || index($i, nest) > 0) found = 1
      }
    }
    END { exit(found ? 0 : 1) }
  '
}

if next_running; then
  echo "skip .next prune: a next process is running"
  exit 0
fi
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
  chmod -R u+w "$cache_real" 2>/dev/null || true
  rm -rf -- "$cache_real"
  echo "Remove next cache $cache_real"
  removed=$((removed + 1))
done < <(find "$root_real" \( -name node_modules -o -name .git \) -prune -o -type d \( -name web -o -name marketing \) -print)
[ "$dry" -eq 1 ] || echo "next caches removed=$removed"
