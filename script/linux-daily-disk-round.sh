#!/usr/bin/env bash
# Daily git only disk round for Linux hosts (#2591): first sync agent-state and the managed main checkouts (#2592), then
# rotate and prune ~/.orca/logs, prune the node-modules-store, remove stale ~/.bun-* backups, vacuum the user journal
# and print a LOW_DISK line. Needs no Orca.
# Run by dotfiles-linux-daily-disk-round.timer. Details: docs/agents/fleet-install.md
# Usage: linux-daily-disk-round.sh [--dry-run|--apply]   (default: dry run)
set -uo pipefail

dry=1
case "${1:-}" in
  ''|--dry-run) ;;
  --apply) dry=0 ;;
  *) echo 'Usage: linux-daily-disk-round.sh [--dry-run|--apply]' >&2; exit 2 ;;
esac

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/node-modules-store.sh
. "$here/lib/node-modules-store.sh"

failed=0
fail() { echo "linux-daily-disk-round: $*"; failed=1; }

# Logs over LINUX_ROUND_BIG_LOG_KB (default 10 MB) move to <log>.1. Rotated copies older than 7 days are removed.
rotate_logs() {
  local dir=$HOME/.orca/logs big=${LINUX_ROUND_BIG_LOG_KB:-10240} f
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  while IFS= read -r f; do
    if [ "$dry" = 1 ]; then echo "would rotate $f"; continue; fi
    echo "rotate $f"
    mv -f -- "$f" "$f.1" || fail "could not rotate $f"
  done < <(find "$dir" -type f -name '*.log' -size +"$big"k 2>/dev/null)
  while IFS= read -r f; do
    if [ "$dry" = 1 ]; then echo "would remove $f"; continue; fi
    echo "remove $f"
    rm -f -- "$f" || fail "could not remove $f"
  done < <(find "$dir" -type f -name '*.log.[0-9]*' -mtime +7 2>/dev/null)
}

prune_store() {
  local mode=--apply rc=0
  [ "$dry" = 0 ] || mode=--dry-run
  nm_store_prune "$mode" || rc=$?
  case "$rc" in 0|2) ;; *) fail 'node-modules-store prune failed' ;; esac # 2: a link was refused and named
}

# <path>: where a chain of links ends, folders resolved.
real_path() {
  local p=$1 t n=0
  while [ -L "$p" ] && [ "$n" -lt 20 ]; do
    t=$(readlink "$p") || break
    case "$t" in /*) p=$t ;; *) p=${p%/*}/$t ;; esac
    n=$((n + 1))
  done
  if [ -d "$p" ]; then (cd -P "$p" && pwd -P)
  else printf '%s/%s\n' "$(cd -P "${p%/*}" 2>/dev/null && pwd -P)" "${p##*/}"
  fi
}

# Old ~/.bun-* copies go only while the managed bun answers, nothing in them changed for 7 days and the managed
# install does not resolve into them.
clean_bun_backups() {
  local bun=$HOME/.bun/bin/bun dir real fresh used_dir used_bin found=()
  for dir in "$HOME"/.bun-*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] && found+=("$dir")
  done
  [ "${#found[@]}" -gt 0 ] || return 0
  if ! "$bun" --version >/dev/null 2>&1; then
    echo "Skip ~/.bun-*: $bun --version failed, backups kept"
    return 0
  fi
  used_dir=$(real_path "$HOME/.bun")
  used_bin=$(real_path "$bun")
  for dir in "${found[@]}"; do
    real=$(real_path "$dir")
    case "$used_dir/" in "$real"/*) echo "kept $dir (~/.bun points into it)"; continue ;; esac
    case "$used_bin" in "$real"/*) echo "kept $dir (the managed bun lives in it)"; continue ;; esac
    if ! fresh=$(find "$dir" -mmin -10080 -print 2>/dev/null) || [ -n "$fresh" ]; then
      echo "kept $dir (changed in the last 7 days, or unreadable)"; continue
    fi
    if [ "$dry" = 1 ]; then echo "would remove $dir"; continue; fi
    echo "remove $dir"
    rm -rf -- "$dir" || fail "could not remove $dir"
  done
}

vacuum_journal() {
  command -v journalctl >/dev/null 2>&1 || { echo 'Skip journal: journalctl is not installed'; return 0; }
  if [ "$dry" = 1 ]; then echo 'would run: journalctl --user --vacuum-size=500M'; return 0; fi
  journalctl --user --vacuum-size=500M || fail 'journal vacuum failed'
}

# Same line and threshold as wrap-up.sh (WRAP_UP_LOW_DISK_GB, default 100), printed after the cleanup.
low_disk_line() {
  local t=${WRAP_UP_LOW_DISK_GB:-100} kb
  case "$t" in ''|*[!0-9]*) t=100 ;; esac
  kb=$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }')
  case "$kb" in ''|*[!0-9]*) fail 'cannot read free disk space'; return ;; esac
  [ "$kb" -lt "$((10#$t * 1048576))" ] || return 0
  echo "LOW_DISK host=$(hostname -s 2>/dev/null || uname -n) free_gb=$((kb / 1048576)) threshold_gb=$t"
}

# Round start: the same git only sync wrap-up.sh --daily runs (#2592). Exit 1 means agent-state was left behind twice in a row.
sync_round() {
  local mode=--apply
  [ "$dry" = 0 ] || mode=--dry-run
  bash "$here/wrap-up.sh" --sync-checkouts "$mode" || fail 'checkout sync failed, or agent-state left behind for two rounds'
}

[ "$dry" = 0 ] || echo 'dry run, nothing is removed'
sync_round
rotate_logs
prune_store
clean_bun_backups
vacuum_journal
low_disk_line
if [ "$failed" = 1 ]; then echo 'linux-daily-disk-round: failed'; exit 1; fi
echo 'linux-daily-disk-round: done'
