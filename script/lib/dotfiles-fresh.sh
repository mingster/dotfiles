# shellcheck shell=bash
# Preflight for the entry scripts (#1211): bring the dotfiles checkout up to date before the script runs.
# Behind and clean: fast-forward and say so. Default mode warns on dirty, diverged or offline and returns 0.
# Strict mode (DOTFILES_FRESH_STRICT=1) checks missing, branch main, clean tracked files, fetch, merge --ff-only,
# and behind == 0, failing non-zero with the repo path and reason on stderr.
# Runs once per process tree. DOTFILES_DIR (default ~/dotfiles) names the checkout.

dotfiles_fresh_strict() {
  local d=${DOTFILES_DIR:-$HOME/dotfiles} b behind
  if [ ! -e "$d/.git" ]; then
    echo "dotfiles-fresh: missing repo $d" >&2
    return 1
  fi
  b=$(git -C "$d" branch --show-current 2>/dev/null || true)
  if [ "$b" != main ]; then
    echo "dotfiles-fresh: repo $d not on main (on ${b:-detached})" >&2
    return 1
  fi
  if [ -n "$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    echo "dotfiles-fresh: repo $d is dirty" >&2
    return 1
  fi
  if ! git -C "$d" fetch -q origin >/dev/null 2>&1; then
    echo "dotfiles-fresh: fetch failed for $d" >&2
    return 1
  fi
  if ! git -C "$d" merge --ff-only -q origin/main >/dev/null 2>&1; then
    echo "dotfiles-fresh: not fast-forward $d" >&2
    return 1
  fi
  behind=$(git -C "$d" rev-list --count HEAD..origin/main 2>/dev/null) || behind=1
  if [ "${behind:-1}" != 0 ]; then
    echo "dotfiles-fresh: repo $d still behind origin/main after pull (not fast-forward)" >&2
    return 1
  fi
  return 0
}

dotfiles_fresh() {
  [ -z "${DOTFILES_FRESH_DONE:-}" ] || return 0
  export DOTFILES_FRESH_DONE=1
  if [ "${DOTFILES_FRESH_STRICT:-0}" = 1 ]; then
    dotfiles_fresh_strict
    return $?
  fi
  local sync
  sync="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/session-sync.sh"
  if [ -f "$sync" ] && ! bash "$sync" --dotfiles-only >&2; then
    echo "dotfiles-fresh: warning: session-sync failed for ${DOTFILES_DIR:-$HOME/dotfiles}" >&2
  fi
  return 0
}

dotfiles_fresh
