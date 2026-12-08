#!/usr/bin/env bash
# Git only branch prune for a host with no Orca (#2406), run daily by the systemd user timer that
# install-fleet-automations.sh installs. In each "prune-repo <path>" checkout of coordinator.conf it drops records of
# worktrees whose folder is gone, then deletes local branches that no worktree has checked out and whose tip is in
# origin/main or is the head of a merged PR. It removes no worktree folder (without Orca nothing proves one is idle) and
# no origin branch. Each delete is first written to the restore log: git branch <name> <sha> brings it back.
# Usage: prune-merged-branches.sh [--dry-run|--apply]   (default: dry run)
set -uo pipefail

apply=0
case "${1:-}" in
  ''|--dry-run) ;;
  --apply) apply=1 ;;
  *) echo 'Usage: prune-merged-branches.sh [--dry-run|--apply]' >&2; exit 2 ;;
esac

state=${AGENT_STATE_DIR:-$HOME/agent-state}
log=$state/branch-prune/$(date +%F).log
host=$(hostname -s 2>/dev/null || uname -n | cut -d. -f1)
bounded() { if command -v timeout >/dev/null 2>&1; then timeout 120 "$@"; else "$@"; fi; }

repos=$(awk '$1 == "prune-repo" { sub(/^[ \t]*prune-repo[ \t]+/, ""); print }' "$state/coordinator.conf" 2>/dev/null)
if [ -z "$repos" ]; then
  echo "prune-merged-branches: no prune-repo in $state/coordinator.conf; nothing to do"
  exit 0
fi

deleted=0; failed=0
while IFS= read -r repo; do
  case "$repo" in /*) ;; *) repo=$HOME/$repo ;; esac
  [ -d "$repo/.git" ] || { echo "skip $repo: not a main checkout"; continue; }
  if ! bounded git -C "$repo" fetch -q origin; then echo "skip $repo: git fetch failed"; failed=1; continue; fi
  git -C "$repo" rev-parse -q --verify refs/remotes/origin/main >/dev/null || { echo "skip $repo: no origin/main"; continue; }
  [ "$apply" = 0 ] || git -C "$repo" worktree prune
  # A worktree list that cannot be read keeps every branch of the repo.
  checked_out=$(git -C "$repo" worktree list --porcelain) || { echo "skip $repo: cannot list worktrees"; failed=1; continue; }
  while read -r name sha; do
    case "${name##*/}" in main|master|staging|production|HEAD) continue ;; esac
    case "$name" in archive/*) continue ;; esac
    grep -qxF "branch refs/heads/$name" <<< "$checked_out" && continue
    if ! git -C "$repo" merge-base --is-ancestor "$sha" refs/remotes/origin/main; then
      heads=$(cd "$repo" && bounded gh pr list --head "$name" --state merged --json headRefOid --jq '.[].headRefOid' </dev/null 2>/dev/null) || continue
      grep -qxF "$sha" <<< "$heads" || continue
    fi
    if [ "$apply" = 0 ]; then echo "would delete $name ($sha) in $repo"; continue; fi
    if ! { mkdir -p "${log%/*}" && printf '%s\t%s\t%s\tlocal\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$host" "$repo" "$name" "$sha" >> "$log"; }; then
      echo "prune-merged-branches: cannot write $log; nothing more deleted" >&2
      exit 1
    fi
    # The old value makes the delete fail when the branch moved since it was read.
    if git -C "$repo" update-ref -d "refs/heads/$name" "$sha"; then echo "deleted $name ($sha) in $repo"; deleted=$((deleted+1))
    else echo "could not delete $name in $repo"; failed=1
    fi
  done < <(git -C "$repo" for-each-ref --format='%(refname:lstrip=2) %(objectname)' refs/heads)
done <<< "$repos"

if [ "$apply" = 0 ]; then echo 'prune-merged-branches: dry run, nothing deleted'; else echo "prune-merged-branches: deleted=$deleted"; fi
exit "$failed"
