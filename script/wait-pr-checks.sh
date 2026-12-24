#!/usr/bin/env bash
# Wait for a PR's checks, but fail fast when the PR has merge conflicts (#2938).
# Usage: script/wait-pr-checks.sh <pr> [--repo <owner/name>]
# GitHub runs no workflow on a CONFLICTING PR, so `gh pr checks --watch` would wait for nothing.
# This reads `mergeable` first: CONFLICTING exits 3 at once with "CONFLICTING: merge origin/main first".
# UNKNOWN (GitHub still computing) is read again up to WAIT_PR_MERGEABLE_TRIES times (default 5),
# WAIT_PR_MERGEABLE_SLEEP seconds apart (default 2), then the watch starts.
# Exit: 0 checks passed, 3 conflicting, 2 usage or gh could not read the PR, else the exit of gh pr checks.
set -uo pipefail

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ $# -ge 1 ] || usage
case "$1" in -h|--help|"") usage ;; esac
pr=$1; shift
repo_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) [ -n "${2:-}" ] || usage; repo_args=(--repo "$2"); shift 2 ;;
    *) usage ;;
  esac
done

tries=${WAIT_PR_MERGEABLE_TRIES:-5}
pause=${WAIT_PR_MERGEABLE_SLEEP:-2}
state=UNKNOWN
for ((i = 1; i <= tries; i++)); do
  if ! read -r state branch < <(gh pr view "$pr" ${repo_args[@]+"${repo_args[@]}"} \
      --json mergeable,headRefName --jq '.mergeable + " " + .headRefName' 2>/dev/null); then
    echo "wait-pr-checks: cannot read PR $pr with gh" >&2
    exit 2
  fi
  [ "$state" = UNKNOWN ] || break
  [ "$i" -lt "$tries" ] && sleep "$pause"
done

if [ "$state" = CONFLICTING ]; then
  echo "CONFLICTING: merge origin/main first (PR $pr, branch ${branch:-?}). CI does not run on a conflicting PR."
  exit 3
fi
[ "$state" = MERGEABLE ] || echo "wait-pr-checks: mergeable is still $state, watching checks anyway" >&2

gh pr checks "$pr" ${repo_args[@]+"${repo_args[@]}"} --watch --fail-fast
