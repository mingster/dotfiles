#!/usr/bin/env bash
# Git only sync at the start of the daily round (#2592), sourced by wrap-up.sh, which provides run_limited,
# coordinator_conf and coordinator_runs_board_done. Needs no Orca. It never resets, cleans or pushes.

# The main checkout counts as clean when its only changes are untracked symlinks (links a machine install wrote there).
main_checkout_clean() {
  local line
  while IFS= read -r line; do
    case "$line" in '?? '*) [ -L "$main_checkout/${line#\?\? }" ] || return 1 ;; *) return 1 ;; esac
  done < <(git -C "$main_checkout" status --porcelain --untracked-files=all)
}
# The "prune-repo <path>" lines of the private coordinator.conf, as absolute paths.
prune_repo_paths() {
  local conf entry
  conf=$(coordinator_conf)
  [ -f "$conf" ] || return 0
  while IFS= read -r entry; do
    case "$entry" in /*) ;; *) entry=$HOME/$entry ;; esac
    printf '%s\n' "$entry"
  done < <(awk '$1 == "prune-repo" { sub(/^[ \t]*prune-repo[ \t]+/, ""); print }' "$conf")
}
# git inside what is left of the step's budget; 124 when the budget is spent or the call runs out of it.
sync_git() {
  local left=$((sync_deadline - SECONDS))
  [ "$left" -gt 0 ] || return 124
  GIT_TERMINAL_PROMPT=0 run_limited "$left" git "$@"
}
sync_short() { local t='~'; printf '%s' "${1/#$HOME/$t}"; }
sync_defer() { # <reason>
  sync_deferred="deferred agent-state $1"
  echo "$sync_deferred"
}
guarded_sync_rm() { # <path>: only this step's own files in the state directory
  case "$1" in "$sync_state"/agent-state-*) rm -f -- "$1" ;; *) return 1 ;; esac
}
# <final file> <git args...>: the output is written beside the final file first, so a failed write keeps the older copy.
sync_save() {
  local out=$1; shift
  if sync_git "$@" > "$out.tmp" 2>/dev/null && mv -f -- "$out.tmp" "$out"; then return 0; fi
  guarded_sync_rm "$out.tmp"
  return 1
}
# <counter file>: one more round in a row that left agent-state behind; the second marks it stuck.
sync_count() {
  local n
  n=$(cat "$1" 2>/dev/null); case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1)); echo "$n" > "$1"
  [ "$n" -lt 2 ] || sync_stuck=1
}
# Untracked files that origin/main tracks stop the fast forward (#2992). They are moved, never deleted, to a dated folder
# in the state directory. All of them move or none does: a symlink, a name git has to quote, a path that leaves the
# checkout or a copy already saved there refuses the lot.
sync_move_untracked() { # <checkout>
  local d=$1 rel hits dir dest
  dir="$sync_state/agent-state-untracked-$(date +%Y-%m-%d)"
  hits=$(LC_ALL=C comm -12 \
    <(git -C "$d" -c core.quotePath=false ls-files --others --exclude-standard | LC_ALL=C sort) \
    <(git -C "$d" -c core.quotePath=false ls-tree -r --name-only origin/main | LC_ALL=C sort))
  [ -n "$hits" ] && [ ! -L "$dir" ] || return 1
  while IFS= read -r rel; do
    case "/$rel/" in /\"*|//*|*/../*) return 1 ;; esac
    [ -f "$d/$rel" ] && [ ! -L "$d/$rel" ] && [ ! -e "$dir/$rel" ] && [ ! -L "$dir/$rel" ] || return 1
  done <<<"$hits"
  while IFS= read -r rel; do
    dest="$dir/$rel"
    mkdir -p -- "${dest%/*}" && mv -- "$d/$rel" "$dest" || return 1
    echo "agent-state: moved untracked $rel to $(sync_short "$dest")"
  done <<<"$hits"
}
# A peer's agent-state is fast forwarded only when it is on main, has no tracked edits and no commits of its own.
# Otherwise it is left as it is, and copies of those commits and edits go to the state directory.
sync_agent_state() { # <checkout>
  local d=$1 branch dirty ahead kind saved='' failed='' file count="$sync_state/agent-state-sync.rounds"
  [ -e "$d/.git" ] && git -C "$d" remote get-url origin >/dev/null 2>&1 || return 0
  if coordinator_runs_board_done; then echo 'agent-state: coordinator, skipped'; return 0; fi
  if [ "$sync_dry" = 1 ]; then echo "[dry-run] sync $(sync_short "$d")"; return 0; fi
  sync_git -C "$d" fetch -q origin main >/dev/null 2>&1 || { sync_defer 'fetch failed or timed out'; return 0; }
  if ! dirty=$(sync_git -C "$d" status --porcelain --untracked-files=no 2>/dev/null) \
    || ! ahead=$(sync_git -C "$d" rev-list --count origin/main..HEAD 2>/dev/null); then
    sync_defer 'unreadable'; return 0
  fi
  branch=$(git -C "$d" symbolic-ref --quiet --short HEAD || true)
  if [ "$branch" = main ] && [ -z "$dirty" ] && [ "$ahead" = 0 ]; then
    if sync_git -C "$d" merge -q --ff-only origin/main >/dev/null 2>&1 \
      || { sync_move_untracked "$d" && sync_git -C "$d" merge -q --ff-only origin/main >/dev/null 2>&1; }; then
      guarded_sync_rm "$count"
      echo "agent-state: at $(git -C "$d" rev-parse --short HEAD)"
    else sync_count "$count"; sync_defer 'fast forward failed'; fi
    return 0
  fi
  if [ "$ahead" != 0 ]; then
    kind=diverged
    file="$sync_state/agent-state-$(date +%Y-%m-%d).bundle"
    if sync_save "$file" -C "$d" bundle create - origin/main..HEAD; then saved="bundle $(sync_short "$file")"
    else failed=', bundle write failed'; fi
  elif [ -n "$dirty" ]; then kind=dirty
  else kind=off-main
  fi
  if [ -n "$dirty" ]; then
    file="$sync_state/agent-state-$(date +%Y-%m-%d).patch"
    if sync_save "$file" -C "$d" diff --binary HEAD; then saved="${saved:+$saved, }patch $(sync_short "$file")"
    else failed="$failed, patch write failed"; fi
  fi
  sync_count "$count"
  saved="$saved$failed"; saved=${saved#, }
  sync_defer "$kind${saved:+ ($saved)}"
}
# One fast forward per managed main checkout, only on a clean main. Anything else is kept and reported.
sync_main_repo() { # <checkout>
  local main_checkout=$1 name=${1##*/} why=''
  [ -e "$main_checkout/.git" ] || return 0
  if [ "$(git -C "$main_checkout" symbolic-ref --quiet --short HEAD || true)" != main ] || ! main_checkout_clean; then
    why='not on main or dirty'
  elif [ "$sync_dry" = 1 ]; then echo "[dry-run] fast forward $(sync_short "$main_checkout")"
  elif sync_git -C "$main_checkout" fetch -q origin main >/dev/null 2>&1 \
    && sync_git -C "$main_checkout" merge -q --ff-only origin/main >/dev/null 2>&1; then
    echo "main $name: at $(git -C "$main_checkout" rev-parse --short HEAD)"
  else why='fast forward failed or timed out'
  fi
  [ -n "$why" ] || return 0
  echo "kept main $name ($why)"
  sync_kept="${sync_kept:+$sync_kept, }kept main $name ($why)"
}
# <state directory> <dry 0|1>. Sets sync_deferred and sync_kept for the round line, and sync_stuck=1 when agent-state was
# left alone for the second round in a row or longer. The whole step shares one budget (default 60 s).
sync_checkouts() {
  local agent_dir=${AGENT_STATE_DIR:-$HOME/agent-state} repo agent_real
  # shellcheck disable=SC2034 # sync_kept and sync_stuck are read by wrap-up.sh
  sync_state=$1 sync_dry=$2 sync_deferred='' sync_kept='' sync_stuck=0
  sync_deadline=$((SECONDS + ${WRAP_UP_SYNC_BUDGET:-60}))
  sync_agent_state "$agent_dir"
  agent_real=$(cd -P "$agent_dir" 2>/dev/null && pwd || true)
  while IFS= read -r repo; do
    [ "$(cd -P "$repo" 2>/dev/null && pwd || true)" = "$agent_real" ] || sync_main_repo "$repo"
  done < <(prune_repo_paths)
}
