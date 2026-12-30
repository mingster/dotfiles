#!/usr/bin/env bash
# Post a Verdict comment in the exact form ship.sh parses, so nobody types the first line by hand.
# Usage: post-verdict.sh --repo owner/name --pr N --result PASS|PASS+NOTES|FAIL --head <40 hex sha>
#        --verifier <dispatch id> --author <dispatch id|unknown|coordinator id> [--command "<cmd>"]
#        [--agent <agent> --model <model>] [--correction|--corrects|--supersedes "<comment url|id>"] [--notes "<text>"] [--print]
# --corrects and --supersedes are aliases of --correction. -h and --help print this Usage block.
# --role secops-finops appends " role=secops-finops" as the last field of the first line (needs --agent and --model).
# ship.sh needs such a Verdict on a PR that touches money paths or whose linked issue says "Secops: required".
# --agent and --model record the verifier's own agent and model on the Verdict line (together, or neither).
# ship.sh needs them and refuses a verifier whose agent and model match the builder's.
# --author other than ctx_* or unknown must be listed in coordinator_ids of script/ship.local.json.
# The PR's current head must equal --head, or it refuses (stale head) and posts nothing.
# --ship (PASS or PASS+NOTES only) runs ship.sh --repo --pr right after the Verdict is posted at the head, with no bypass flag.
# For a repo named dotfiles it then runs git pull in ~/dotfiles and script/fleet-pull.sh. A refusal prints
# "post-verdict: SHIP REFUSED: <ship.sh's reason>" and exits 0 (the Verdict stays posted): put that line in worker_done.
# --print shows the comment body and posts nothing. The comment is always new: an edit never counts.
# A FAIL needs --command and at least one "- [ ]" fix line in --notes.
# PASS+NOTES needs a "## Notes" line followed by at least one top-level "- " bullet in --notes. PASS does not.
set -euo pipefail

die() { echo "post-verdict: $*" >&2; exit 1; }
print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h|--help) print_usage; exit 0 ;; esac

# owner/name of a checkout's GitHub origin, or nothing (same origin parse as ship.sh)
checkout_slug() {
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 0
  if [[ "$url" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then echo "${BASH_REMATCH[1]%.git}"; fi
  return 0
}
# A local checkout whose origin is <owner/name>: POST_VERDICT_REPO_DIR, then the fleet configs, then the usual places.
resolve_checkout() {
  local want=$1 state_dir cfg raw c
  state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
  if [ -n "${POST_VERDICT_REPO_DIR:-}" ] && [ "$(checkout_slug "$POST_VERDICT_REPO_DIR")" = "$want" ]; then
    echo "$POST_VERDICT_REPO_DIR"; return 0
  fi
  for cfg in "$state_dir/fleet-pull.json" "$state_dir/fleet-config.json" "$(cd "$(dirname "$0")" && pwd)/fleet-pull.config.json"; do
    [ -f "$cfg" ] || continue
    while IFS= read -r raw; do
      c=${raw/#\~/$HOME}
      if [ -d "$c" ] && [ "$(checkout_slug "$c")" = "$want" ]; then echo "$c"; return 0; fi
    done < <(jq -r '(.repos // [])[]' "$cfg" 2>/dev/null)
  done
  for c in "$HOME/projects/${want##*/}" "$HOME/${want##*/}" "$HOME/orca/workspaces/${want##*/}"/*; do
    if [ -d "$c" ] && [ "$(checkout_slug "$c")" = "$want" ]; then echo "$c"; return 0; fi
  done
  return 1
}

repo="" pr="" result="" head="" verifier="" author="" command="" notes="" correction="" agent="" model="" role="" print_only=false ship=false
while [ $# -gt 0 ]; do
  case "$1" in
    --repo|--pr|--result|--head|--verifier|--author|--command|--notes|--agent|--model|--role|--correction|--corrects|--supersedes)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --repo) repo=$2 ;; --pr) pr=$2 ;; --result) result=$2 ;; --head) head=$2 ;;
        --verifier) verifier=$2 ;; --author) author=$2 ;; --command) command=$2 ;; --notes) notes=$2 ;; --agent) agent=$2 ;; --model) model=$2 ;; --role) role=$2 ;;
        --correction|--corrects|--supersedes) correction=$2 ;;
      esac
      shift 2 ;;
    --print) print_only=true; shift ;;
    --ship) ship=true; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ "$print_only" = true ] || { [ -n "$repo" ] && [[ "$pr" =~ ^[0-9]+$ ]]; } || die "--repo and a numeric --pr are required"
[[ "$result" =~ ^(PASS\+NOTES|PASS|FAIL)$ ]] || die "--result must be PASS, PASS+NOTES or FAIL"
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "--head must be a full 40 character sha"
[[ "$verifier" =~ ^[a-zA-Z0-9_-]+$ ]] || die "--verifier must be a dispatch or coordinator id"
if [[ "$verifier" != ctx_* ]]; then
  dir=$(cd "$(dirname "$0")" && pwd)
  cfg=$(python3 "$dir/apply-local-overlay.py" "$dir/ship.config.example.json" "$dir/ship.local.json") \
    || die "cannot read local coordinator config"
  jq -e --arg v "$verifier" '(.coordinator_ids // []) | index($v) != null' <<<"$cfg" >/dev/null \
    || die "--verifier $verifier is not a dispatch id or a configured coordinator id"
fi
[[ "$author" =~ ^[a-zA-Z0-9_-]+$ ]] || die "--author must be a dispatch id, unknown, or a configured coordinator id"
if [ "$author" != unknown ] && [[ "$author" != ctx_* ]]; then
  dir=$(cd "$(dirname "$0")" && pwd)
  cfg=$(python3 "$dir/apply-local-overlay.py" "$dir/ship.config.example.json" "$dir/ship.local.json") \
    || die "cannot read local coordinator config"
  jq -e --arg a "$author" '(.coordinator_ids // []) | index($a) != null' <<<"$cfg" >/dev/null \
    || die "--author $author is not a dispatch id, unknown, or a configured coordinator id (set coordinator_ids in script/ship.local.json)"
fi
[ "$ship" = false ] || [[ "$result" =~ ^PASS ]] || die "--ship needs a PASS or PASS+NOTES result"
[ "$verifier" != "$author" ] || die "the author cannot supply the verifier verdict"
[ -z "$agent$model" ] || { [[ "$agent" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$model" =~ ^[A-Za-z0-9._:-]+$ ]]; } \
  || die "--agent and --model go together and may hold only letters, digits and . _ : -"
[ -z "$role" ] || [ "$role" = secops-finops ] || die "--role takes only secops-finops"
[ -z "$role" ] || [ -n "$agent" ] || die "--role needs --agent and --model"
[[ "$command" != *$'\n'* ]] || die "--command must be one line"
[[ "$correction" != *$'\n'* ]] || die "--correction must be one line"
if [ "$result" = FAIL ]; then
  [ -n "${command//[[:space:]]/}" ] || die "FAIL needs --command"
  has_fix=false
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*-[[:space:]]\[[[:space:]]\][[:space:]]+[^[:space:]] ]] && has_fix=true
  done <<<"$notes"
  [ "$has_fix" = true ] || die "FAIL needs a - [ ] fix line"
fi
if [ "$result" = PASS+NOTES ]; then
  has_pass_note=false
  in_notes=false
  in_fence=""
  saw_blank=false
  fence_open_re='^(`{3,}|~{3,})'
  notes_hdr_re='^## Notes[[:space:]]*$'
  any_hdr_re='^#{1,6}[[:space:]]+'
  end_lbl_re='^(unchecked[[:space:]]+paths|checked|evidence|commands?|live[[:space:]]+checks?)([^[:alnum:]_].*)?:[[:space:]]*$'
  top_bullet_re='^- [[:space:]]*[^[:space:]]'
  hr_dash_re='^(-[[:space:]]*){3,}$'
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trimmed=${line#"${line%%[![:space:]]*}"}
    if [ -n "$in_fence" ]; then
      fence_ch=${in_fence:0:1}
      fence_len=${#in_fence}
      trimmed=${trimmed%"${trimmed##*[![:space:]]}"}
      fence_close_re="^(${fence_ch}+)$"
      if [[ "$trimmed" =~ $fence_close_re ]] && [ "${#trimmed}" -ge "$fence_len" ]; then
        in_fence=""
      fi
      saw_blank=false
      continue
    fi
    if [[ "$trimmed" =~ $fence_open_re ]]; then
      in_fence=${BASH_REMATCH[1]}
      saw_blank=false
      continue
    fi
    if [ -z "${line//[[:space:]]/}" ]; then
      saw_blank=true
      continue
    fi
    if [[ "$line" =~ $notes_hdr_re ]]; then
      in_notes=true
      saw_blank=false
      continue
    fi
    if [[ "$line" =~ $any_hdr_re ]]; then
      in_notes=false
      saw_blank=false
      continue
    fi
    if [ "$in_notes" = true ] && [ "$saw_blank" = true ]; then
      lower=$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]')
      if [[ "$lower" =~ $end_lbl_re ]]; then
        in_notes=false
        saw_blank=false
        continue
      fi
    fi
    if [ "$in_notes" = true ] && [[ "$line" =~ $top_bullet_re ]] && ! [[ "$line" =~ $hr_dash_re ]]; then
      has_pass_note=true
      break
    fi
    saw_blank=false
  done <<<"$notes"
  [ "$has_pass_note" = true ] || die $'PASS+NOTES needs a "## Notes" line followed by at least one top-level "- " bullet in --notes:\n## Notes\n- <note>'
fi

body="Verdict: $result head=$head verifier=$verifier author=$author"
[ -z "$agent" ] || body+=" agent=$agent model=$model"
[ -z "$role" ] || body+=" role=$role"
[ -z "$command" ] || body+=$'\n'"Command: $command"
[ -z "$correction" ] || body+=$'\n'"Correction: $correction"
[ -z "$notes" ] || body+=$'\n\n'"$notes"

if [ "$print_only" = true ]; then printf '%s\n' "$body"; exit 0; fi
pr_view=$(gh pr view "$pr" --repo "$repo" --json headRefOid,comments) || die "cannot read the PR head"
current=$(jq -r .headRefOid <<<"$pr_view") || die "cannot read the PR head"
[ "$current" = "$head" ] || die "stale head: PR is at $current, re-verify"
if [ "$result" != FAIL ]; then
  missing_unchecked=$(python3 -c '
import json, re, sys
head, notes = sys.argv[1], sys.argv[2]
comments = (json.load(sys.stdin).get("comments") or [])
latest_checks = None
head_re = re.compile(r"^Checks:\s+[A-Z]+\s+head=" + re.escape(head) + r"(?:\s|$)")
for c in comments:
    if c.get("isMinimized"):
        continue
    body = (c.get("body") or "").replace("\r", "")
    first = body.split("\n", 1)[0]
    if head_re.match(first):
        latest_checks = body
if not latest_checks:
    sys.exit(0)
unchecked = []
for line in latest_checks.splitlines():
    if line.startswith("Unchecked paths:"):
        rest = line[len("Unchecked paths:"):].strip()
        for raw in rest.split(","):
            item = raw.strip()
            if not item:
                continue
            token = item.split()[0]
            if token and token not in unchecked:
                unchecked.append(token)
missing = [p for p in unchecked if p not in notes]
if missing:
    print(", ".join(missing))
' "$head" "$notes" <<<"$pr_view") || die "cannot inspect Checks comments for Unchecked paths"
  [ -z "$missing_unchecked" ] || die "Checks at ${head:0:12} reports Unchecked paths not covered in --notes: $missing_unchecked"
fi
printf '%s\n' "$body" | gh pr comment "$pr" --repo "$repo" --body-file - >/dev/null
status_state=failure; [ "$result" = FAIL ] || status_state=success
gh api -X POST "repos/$repo/statuses/$head" -f state="$status_state" -f context=review -f description="Verdict: $result ($verifier)" >/dev/null
echo "post-verdict: posted $result for PR $pr at ${head:0:12}"
[ "$ship" = true ] || exit 0
# Ship right after a PASS at the head. ship.sh's own gates decide; no bypass flag is ever passed.
now_head=$(gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid) || die "cannot re-read the PR head before shipping"
[ "$now_head" = "$head" ] || { echo "post-verdict: SHIP SKIPPED: PR moved to $now_head after the Verdict"; exit 0; }
ship_sh=${POST_VERDICT_SHIP_SH:-$(cd "$(dirname "$0")" && pwd)/ship.sh}
# ship.sh refuses unless its cwd is a checkout of $repo. Run it from the repo's own checkout when cwd is another repo.
ship_cwd=$PWD
cwd_slug=$(checkout_slug .)
if [ -n "$cwd_slug" ] && [ "$cwd_slug" != "$repo" ]; then
  ship_cwd=$(resolve_checkout "$repo") || ship_cwd=$PWD
fi
if ship_out=$(cd "$ship_cwd" && bash "$ship_sh" --repo "$repo" --pr "$pr" 2>&1); then
  echo "post-verdict: shipped PR $pr"
  if [ "${repo##*/}" = dotfiles ]; then
    df=${POST_VERDICT_DOTFILES:-$HOME/dotfiles}
    git -C "$df" pull --ff-only >/dev/null 2>&1 || echo "post-verdict: git pull in $df failed, run it by hand"
    bash "$df/script/fleet-pull.sh" >/dev/null 2>&1 || echo "post-verdict: fleet-pull.sh failed, run it by hand"
  fi
else
  echo "post-verdict: SHIP REFUSED: $(tail -n 1 <<<"$ship_out")"
fi
