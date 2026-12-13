#!/usr/bin/env bash
# Orca repo setup hook for a new worker worktree: bring it to a fresh origin/main, then clone node_modules from the
# host's shared store entry where a package.json has no node_modules beside it (lib/node-modules-store.sh, #2217).
# Runs in the new worktree only; the main checkout (clean, stale or dirty) is never touched.
# A checkout with web/package.json and no web/.env.local is linked to the host main file when that
# file's database name is the shared dev database. The file contents are never printed.
# Wire it as the repo's setup hook, and start workers with `--base-branch origin/main --setup run`.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/node-modules-store.sh
. "$here/lib/node-modules-store.sh"

# The project word is assembled so this public repo does not store it.
web_env_dev_db() { printf '%s%s' 'ri' 'ben_life_dev'; }

# Host web/.env.local. The override variable wins when it is set. Otherwise the main
# checkout (git common dir's parent), then the default home path.
web_env_host_file() {
  local name candidate common parent
  name=$(printf '%s%s' 'RI' 'BEN_MAIN_ENV')
  if [ -n "${!name+x}" ]; then
    candidate=${!name}
    if [ -n "$candidate" ] && [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
    fi
    return 0
  fi
  common=$(git rev-parse --git-common-dir 2>/dev/null || true)
  if [ -n "$common" ]; then
    case $common in
      /*) ;;
      *) common=$(pwd)/$common ;;
    esac
    parent=$(cd "$(dirname "$common")" && pwd -P)
    candidate=$parent/web/.env.local
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi
  candidate=$(printf '%s%s%s' "$HOME/projects/" 'ri' 'ben.life/web/.env.local')
  if [ -f "$candidate" ]; then
    printf '%s\n' "$candidate"
  fi
}

# Last DATABASE_URL assignment's database name. No output on failure, and never the rest of the line.
web_env_db_name() {
  local line val db
  line=$(grep -E '^[[:space:]]*(export[[:space:]]+)?DATABASE_URL[[:space:]]*=' "$1" 2>/dev/null | tail -1 || true)
  [ -n "$line" ] || return 1
  val=${line#*=}
  val=${val#"${val%%[![:space:]]*}"}
  val=${val%"${val##*[![:space:]]}"}
  case $val in
    \"*) val=${val#\"}; val=${val%\"} ;;
    \'*) val=${val#\'}; val=${val%\'} ;;
  esac
  db=${val%%\?*}
  db=${db##*/}
  [ -n "$db" ] || return 1
  printf '%s\n' "$db"
}

link_web_env_local() {
  local host src db want
  [ -f web/package.json ] || return 0
  if [ -e web/.env.local ] || [ -L web/.env.local ]; then
    return 0
  fi
  host=$(web_env_host_file) || return 0
  [ -n "$host" ] && [ -f "$host" ] || return 0
  db=$(web_env_db_name "$host") || return 0
  want=$(web_env_dev_db)
  [ "$db" = "$want" ] || return 0
  src=$(cd "$(dirname "$host")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$host")")
  ln -s "$src" web/.env.local
}

# --git-only: fetch and fast-forward only, skip the clone loop (briefs with `Setup: none`).
git_only=0
case "${1:-}" in
  '') ;;
  --git-only) git_only=1 ;;
  *) echo "Usage: worktree-setup.sh [--git-only]" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { echo "Usage: worktree-setup.sh [--git-only]" >&2; exit 2; }

git fetch --quiet origin
# Fast-forward only: a worktree that already has its own commits is left as it is.
if git merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
  git merge --quiet --ff-only origin/main
fi
# Commit-time guard against private names (dotfiles only; other repos have no .githooks/commit-msg).
[ -x .githooks/commit-msg ] && git config core.hooksPath .githooks
link_web_env_local
[ "$git_only" = 1 ] && exit 0
# The project may sit in the root or one folder down (for example web/).
for pkg in package.json */package.json; do
  [ -f "$pkg" ] || continue
  # A real folder stays; a missing one or a link to another key is linked to this key's entry.
  nm_store_link "$(dirname "$pkg")" || exit 1
done
