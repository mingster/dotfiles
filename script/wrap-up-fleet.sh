#!/usr/bin/env bash
# Free idle build and test output on this host. Three steps, each on its own:
# 1. Dead review locks: <root>/<repo>/_review-pr*.lock older than 2 hours whose holder is gone. A live holder's lock stays.
# 2. Build and test output (#2972) at the top level or one folder down of each check worktree (<root>/<repo>/_checks,
#    _checks-N) and, only when WRAP_UP_PROJECTS_ROOT is set, of each managed main checkout directly under it (one with
#    .agents/head-checks.conf). A check worktree is cleaned only while this script holds its lock, the one head-checks.sh takes.
#    A checkout with uncommitted edits is skipped, and so is anything git does not ignore or a process is using.
# 3. web/.next and marketing/.next in every other worktree under the root. A running next process, or a process list that
#    cannot be read, skips this step.
# A missing lsof skips steps 2 and 3, and a directory lsof cannot check is kept.
# Usage: wrap-up-fleet.sh [--dry-run|--apply] [root]
#   --dry-run  list the directories (default)
#   --apply    delete them
#   root       workspaces root (default: $WRAP_UP_NEXT_ROOT, then $WRAP_UP_WORKSPACES_ROOT, then ~/orca/workspaces)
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

# Prints running (a Next server or build), idle, or unknown (the processes could not be listed).
# A standalone server started as "node server.js" shows nothing here; dir_use catches it by its open directory.
# ps joins the arguments with spaces, so a path that holds a space cannot be split back into words. The two package
# paths are therefore matched on the whole line, when it runs node, bun or the next script itself. A node or bun command
# that only quotes such a path also counts, which keeps the cache. The plain word next in an argument does not count.
next_state() {
  local list
  if ! list=$("${WRAP_UP_NEXT_PS:-ps}" -axww -o command= 2>/dev/null) || [ -z "$list" ]; then
    echo unknown
    return 0
  fi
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
      if (js && $0 ~ /node_modules\/(\.bin\/next( |$)|next\/dist\/)|( |\/)\.next\/standalone\//) found = 1
      if ($0 ~ /^\/.*\/node_modules\/\.bin\/next( |$)/) found = 1
      # A bare next, or next with only options, is next dev.
      if (base($i) == "next" && (i == NF || $(i + 1) ~ /^(-.*|dev|start|build)$/)) found = 1
    }
    END { print(found ? "running" : "idle") }
  ' <<< "$list"
}

# macOS keeps lsof in /usr/sbin, which a scheduled run's PATH can lack.
PATH=$PATH:/usr/sbin
lsof_bin=${WRAP_UP_NEXT_LSOF:-lsof}

# Sets use to why the directory must stay, or to nothing when no process uses it.
# One lsof -nP -Fn snapshot answers every directory of a step 2 checkout, and one all of step 3, instead of a +D walk each.
lsof_snapshot=''
lsof_snapshot_state=unread
read_lsof_snapshot() {
  local rc=0
  [ "$lsof_snapshot_state" = unread ] || return 0
  lsof_snapshot=$("$lsof_bin" -nP -Fn 2>"$lsof_err") || rc=$?
  if [ "$rc" -gt 1 ] || [ -s "$lsof_err" ] || [ -z "$lsof_snapshot" ]; then
    lsof_snapshot_state=failed
  else
    lsof_snapshot_state=ok
  fi
}
dir_use() { # <dir> [alt_dir]
  read_lsof_snapshot
  if [ "$lsof_snapshot_state" != ok ]; then
    use='lsof failed'
    return 0
  fi
  if WANT_A="$1" WANT_B="${2:-}" awk '
    BEGIN { a = ENVIRON["WANT_A"]; b = ENVIRON["WANT_B"] }
    substr($0, 1, 1) == "n" {
      n = substr($0, 2)
      if (n == a || index(n, a "/") == 1 || (b != "" && (n == b || index(n, b "/") == 1))) { found = 1; exit }
    }
    END { exit !found }
  ' <<< "$lsof_snapshot"; then
    use='a process is using it'
  else
    use=
  fi
}

pid_live() { kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1; }
# <lock dir> <minutes a lock with no readable pid counts as live>: 0 when a holder may be alive.
lock_live() {
  local pid
  pid=$(cat "$1/pid" 2>/dev/null) || pid=
  case "$pid" in
    ''|*[!0-9]*) [ -z "$(find "$1" -maxdepth 0 -mmin +"$2" 2>/dev/null)" ] ;;
    *) pid_live "$pid" ;;
  esac
}
# Removes a dead lock. It is renamed first, so of two takers only one goes on; a lock replaced meanwhile is put back.
drop_dead_lock() { # <lock dir> <minutes>
  local aside="$1.stale.$$"
  mv "$1" "$aside" 2>/dev/null || return 1
  if lock_live "$aside" "$2"; then
    [ -e "$1" ] || mv "$aside" "$1"
    return 1
  fi
  rm -rf -- "$aside"
}

review_locks() {
  local lock
  for lock in "$root_real"/*/_review-pr*.lock; do
    [ -d "$lock" ] && [ ! -L "$lock" ] || continue
    [ -n "$(find "$lock" -maxdepth 0 -mmin +120 2>/dev/null)" ] || continue
    if lock_live "$lock" 120; then echo "keep review lock $lock: its holder is running"; continue; fi
    if [ "$dry" -eq 0 ] && ! drop_dead_lock "$lock" 120; then echo "Could not remove review lock $lock"; continue; fi
    echo "Remove review lock $lock"
  done
}

held_lock=''
release_slot() {
  [ -n "$held_lock" ] || return 0
  [ "$(cat "$held_lock/pid" 2>/dev/null)" != "$$" ] || rm -rf -- "$held_lock"
  held_lock=''
}
# Takes the lock head-checks.sh takes for this check worktree. A dry run only looks.
take_slot() { # <worktree>
  local lock=$1.lock
  if [ -e "$lock" ] || [ -L "$lock" ]; then
    [ -d "$lock" ] && [ ! -L "$lock" ] && ! lock_live "$lock" 1 || return 1
    [ "$dry" -eq 0 ] || return 0
    drop_dead_lock "$lock" 1 || return 1
  fi
  [ "$dry" -eq 0 ] || return 0
  mkdir "$lock" 2>/dev/null || return 1
  held_lock=$lock
  echo "$$" > "$lock/pid"
}

# Uncommitted edits of tracked files, the same test head-checks.sh makes. Untracked files do not count: only output git
# ignores is ever removed, so they cannot be touched, and a main checkout nearly always has some.
has_work() { # <checkout>
  local list
  list=$(GIT_OPTIONAL_LOCKS=0 git -C "$1" status --porcelain --untracked-files=no 2>/dev/null) || return 0
  [ -n "$list" ]
}

clean_checkout() { # <real path> <relative output directory...>
  local dir=$1 name path rel scope found=() next
  shift
  for name in "$@"; do
    for path in "$dir/$name" "$dir"/*/"$name"; do
      # The path must be its own real path, so no link on the way down can lead out of the checkout.
      [ -d "$path" ] && [ "$(cd "$path" 2>/dev/null && pwd -P)" = "$path" ] || continue
      found+=("$path")
    done
  done
  [ ${#found[@]} -gt 0 ] || return 0
  if has_work "$dir"; then echo "skip $dir: uncommitted edits, or git status failed"; return 0; fi
  lsof_snapshot_state=unread
  next=$(next_state)
  for path in "${found[@]}"; do
    rel=${path#"$dir"/}
    # Only output git ignores and tracks nothing of.
    if ! git -C "$dir" check-ignore -q -- "$rel" || [ -n "$(git -C "$dir" ls-files -- "$rel" | head -1)" ]; then
      echo "skip $path: git does not ignore it"; continue
    fi
    # A server or test run may hold no file in its output at this moment, but it works from the package folder. A next
    # process can also run from the top folder (next dev web), so while one runs anywhere the whole checkout must be free.
    scope=$dir
    if [ "$next" = idle ]; then
      for name in "$@"; do case "$path" in */"$name") scope=${path%/"$name"}; break ;; esac; done
    fi
    dir_use "$scope"
    if [ -n "$use" ]; then echo "skip $path: $use"; continue; fi
    if [ "$dry" -eq 0 ]; then
      chmod -R u+rwX "$path" 2>/dev/null || true
      rm -rf -- "$path" || { echo "Could not remove $path"; continue; }
    fi
    echo "Remove idle output $path"
  done
}

idle_output() {
  local dir projects_real common=(.next test-results playwright-report node_modules/.cache)
  command -v "$lsof_bin" >/dev/null 2>&1 || { echo "skip idle output: lsof is not available"; return 0; }
  for dir in "$root_real"/*/_checks "$root_real"/*/_checks-[0-9]*; do
    [ -n "$root_real" ] || break
    case "$dir" in *.lock|*.stale.*) continue ;; esac
    [ -d "$dir" ] && [ "$(cd "$dir" 2>/dev/null && pwd -P)" = "$dir" ] || continue
    if ! take_slot "$dir"; then echo "skip $dir: its lock is held"; continue; fi
    clean_checkout "$dir" "${common[@]}"
    release_slot
  done
  [ -n "${WRAP_UP_PROJECTS_ROOT:-}" ] && projects_real=$(cd "$WRAP_UP_PROJECTS_ROOT" 2>/dev/null && pwd -P) || return 0
  for dir in "$projects_real"/*; do
    # A main checkout has a .git folder; a worktree has a .git file.
    [ ! -L "$dir" ] && [ -d "$dir/.git" ] && [ -f "$dir/.agents/head-checks.conf" ] || continue
    clean_checkout "$dir" "${common[@]}" android/.gradle android/app/build
  done
}

lsof_err=$(mktemp)
trap 'rm -f "$lsof_err"; release_slot' EXIT
root_real=''
[ ! -d "$root" ] || root_real=$(cd "$root" && pwd -P) || root_real=''
case "$root_real" in
  /|/Users|/home) echo "wrap-up-fleet: refusing to search $root_real" >&2; exit 1 ;;
esac
[ -z "$root_real" ] || review_locks
idle_output

case "$(next_state)" in
  idle) ;;
  running) echo "skip .next prune: a next process is running"; exit 0 ;;
  *) echo "skip .next prune: could not list processes"; exit 0 ;;
esac
command -v "$lsof_bin" >/dev/null 2>&1 || { echo "skip .next prune: lsof is not available"; exit 0; }
[ -n "$root_real" ] || exit 0
lsof_snapshot_state=unread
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
  case "${cache_real#"$root_real"/}" in
    */_checks/*|*/_checks-[0-9]*/*) continue ;; # step 2 owns these, under their lock
    */web/.next|*/marketing/.next) ;;
    *) continue ;;
  esac
  dir_use "$cache_real" "$cache"
  if [ -n "$use" ]; then
    echo "skip next cache $cache_real: $use"
    continue
  fi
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
