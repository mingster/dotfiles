#!/usr/bin/env bash
# A builder may send worker_done only when its PR head carries a "Review: PASS head=<sha>" comment (#1675),
# or a PASS whose patch= matches the head's patch id (a rebase keeps the patch id, #2248),
# or a qa "Verdict: PASS|PASS+NOTES" at the exact head with no Review FAIL there (#2931): ship.sh merges on it, and
# pr-review.sh posts no Review on a head that already has it.
# Usage: check-builder-review.sh [--repo owner/name] <pr> <head sha>
#        check-builder-review.sh [--repo owner/name] --worktree <dir>   (PR and head come from the branch in <dir>)
#        --outcome <value> is the worker_done outcome; blocked ships nothing, so it needs no review (#2248).
# Exit 0: the review exists, the outcome is blocked, the PR is merged or closed on GitHub (nothing left to hold), or --worktree finds no PR for the branch.
# Exit 1: no PASS at that head. The message names the fix: bash ~/dotfiles/script/pr-review.sh <pr> <sha>.
# Exit 2: usage. pr-review.sh starts a fresh cold reviewer, so a builder may and must run it itself.
set -euo pipefail

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

repo="" pr="" sha="" worktree="" outcome=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage ;;
    --repo) [ $# -ge 2 ] || usage; repo=$2; shift 2 ;;
    --worktree) [ $# -ge 2 ] || usage; worktree=$2; shift 2 ;;
    --outcome) [ $# -ge 2 ] || usage; outcome=$2; shift 2 ;;
    *) if [ -z "$pr" ]; then pr=$1; elif [ -z "$sha" ]; then sha=$1; else usage; fi; shift ;;
  esac
done
if [ -n "$worktree" ]; then
  [ -z "$pr" ] || usage
elif [ -z "$pr" ] || [ -z "$sha" ]; then
  usage
fi

# A blocked worker has no finished work to review (#2248).
[ "$outcome" = blocked ] && exit 0

gh_args=(pr view)
[ -z "$pr" ] || gh_args+=("$pr")
[ -z "$repo" ] || gh_args+=(--repo "$repo")
gh_args+=(--json "number,headRefOid,comments,state")
if [ -n "$worktree" ]; then
  json=$(cd "$worktree" && gh "${gh_args[@]}" 2>/dev/null) || exit 0
else
  json=$(gh "${gh_args[@]}" 2>/dev/null) || { echo "check-builder-review: cannot read PR $pr" >&2; exit 1; }
fi

# Comments ready for first line matching: no carriage returns, and no empty bodies ("" has no first line, so jq capture
# would fail). Keep in step with pr-review.sh read_pr_comments.
json=$(jq '.comments = [.comments[]? | .body = ((.body // "") | split("\r") | join("")) | select(.body != "")]' <<<"$json")

head=$(jq -r '.headRefOid // empty' <<<"$json" | tr '[:upper:]' '[:lower:]')
[ -n "$pr" ] || pr=$(jq -r '.number // empty' <<<"$json")
[ -n "$sha" ] || sha=$head
sha=$(tr '[:upper:]' '[:lower:]' <<<"$sha")
fix="bash ~/dotfiles/script/pr-review.sh $pr $sha"
# A PR closed without merging ships nothing, so there is no review to demand (#2248, #11689).
# A merged PR has already shipped, so refusing here only strands the builder's slot (#2918).
case "$(jq -r '.state // empty' <<<"$json")" in CLOSED|MERGED) exit 0 ;; esac

# The sha must be the head or a prefix of it (7 or more characters); a PASS for any other head does not count.
case "$head" in "$sha"*) [ "${#sha}" -ge 7 ] || head="" ;; *) head="" ;; esac
pr_diff() { # the PR diff, as pr-review.sh reads it for patch=
  local args=(pr diff "$pr")
  [ -z "$repo" ] || args+=(--repo "$repo")
  if [ -n "$worktree" ]; then (cd "$worktree" && gh "${args[@]}" 2>/dev/null); else gh "${args[@]}" 2>/dev/null; fi
}
# The head's patch id, computed the same way pr-review.sh writes patch= (#2248). Empty when the head does not match.
pid=""
if [ -n "$head" ]; then pid=$(pr_diff | git patch-id --verbatim | awk 'NF { print $1; exit }') || pid=""; fi
# The newest "Review: PASS|FAIL" line that names this head or this patch id decides: a later FAIL cancels an earlier PASS.
reviews=$(jq -r '.comments[].body' <<<"$json" | grep -E "^Review: (PASS|FAIL) " || true)
verdict="" head_review=""
while IFS= read -r line; do
  [ -n "$line" ] || continue
  lh="" lp=""
  if [[ $line =~ head=([0-9a-f]+) ]]; then lh=${BASH_REMATCH[1]}; fi
  if [[ $line =~ patch=([0-9a-f]+) ]]; then lp=${BASH_REMATCH[1]}; fi
  if { [ -n "$head" ] && [ "$lh" = "$head" ]; } || { [ -n "$pid" ] && [ "$lp" = "$pid" ]; }; then
    verdict=${line#Review: }; verdict=${verdict%% *}
    [ "$lh" != "$head" ] || head_review=$verdict
  fi
done <<<"$reviews"
if [ "$verdict" = PASS ]; then
  exit 0
fi
# The newest qa Verdict decides, in the shape ship.sh parses (verdict_re). Keep in step with pr-review.sh qa_verdict_pass.
# An edited or minimized FAIL counts, an edited or minimized PASS does not. A Review FAIL at the head still needs a fix.
if [ -n "$head" ] && [ "$head_review" != FAIL ] && jq -e --arg h "$head" '
  [.comments[] | ((.includesCreatedEdit // false) or (.isMinimized // false)) as $flagged | (.body // "" | split("\n")[0])
    | capture("^Verdict: (?<r>PASS\\+NOTES|PASS|FAIL) head=(?<h>[0-9a-f]{40}) verifier=(?<v>[a-zA-Z0-9_-]+) author=(?<a>[a-zA-Z0-9_-]+)(?<by> agent=[A-Za-z0-9._-]+ model=[A-Za-z0-9._:-]+)?( same-family-different-model)?$")
    | select(.r == "FAIL" or ($flagged | not))] | last // {}
  | .h == $h and .r != "FAIL" and .by != null and .v != .a' <<<"$json" >/dev/null; then
  exit 0
fi
echo "check-builder-review: no 'Review: PASS head=$sha' comment and no passing qa Verdict at that head on PR #$pr. Run the cold review yourself, then send worker_done:" >&2
echo "  $fix" >&2
echo "A FAIL means fix, push and rerun it until it passes." >&2
exit 1
