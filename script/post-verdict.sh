#!/usr/bin/env bash
# Post a Verdict comment in the exact form ship.sh parses, so nobody types the first line by hand.
# Usage: post-verdict.sh --repo owner/name --pr N --result PASS|PASS+NOTES|FAIL --head <40 hex sha>
#        --verifier <dispatch id> --author <dispatch id|unknown|coordinator id> [--command "<cmd>"]
#        [--agent <agent> --model <model>] [--correction|--corrects|--supersedes "<comment url|id>"]
#        [--claim "<falsifiable claim>"] [--baseline "<before>"] [--treatment "<after>"]
#        [--verify-result "VERIFIED|NOT VERIFIED|INCONCLUSIVE"] [--notes "<text>"] [--print]
# --corrects and --supersedes are aliases of --correction. -h and --help print this Usage block.
# --role secops-finops appends " role=secops-finops" as the last field of the first line (needs --agent and --model).
# ship.sh needs such a Verdict on a PR that touches money paths or whose linked issue says "Secops: required".
# --agent and --model record the verifier's own agent and model on the Verdict line (together, or neither).
# ship.sh needs them and refuses a verifier whose agent and model match the builder's.
# --author other than ctx_* or unknown must be listed in coordinator_ids of script/ship.local.json.
# The PR's current head must equal --head, or it refuses (stale head) and posts nothing.
# --ship (PASS or PASS+NOTES only) runs ship.sh --repo --pr right after the Verdict is posted at the head, with no bypass flag.
# For a repo named dotfiles it prints the log path of the background fleet-pull.sh sync that ship.sh starts
# (~/.claude/state/fleet-pull-after-ship.log, or SHIP_FLEET_PULL_LOG when set). A refusal prints
# "post-verdict: SHIP REFUSED: <ship.sh's reason>" and exits 0 (the Verdict stays posted): put that line in worker_done.
# --print shows the comment body and posts nothing. The comment is always new: an edit never counts.
# A FAIL needs --command and at least one "- [ ]" fix line in --notes.
# PASS+NOTES needs a "## Notes" line followed by at least one top-level "- " bullet in --notes. PASS does not.
# Bug-fix PRs (title starting with fix: or fix(...):, or carrying the bug label) require structured verify-this proof
# on PASS or PASS+NOTES: a non-placeholder Claim plus Baseline and Treatment evidence (via --claim/--baseline/--treatment
# or Claim: and Baseline vs Treatment: in --notes), and never NOT VERIFIED or INCONCLUSIVE on PASS. Non-bugfix PRs do not.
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

repo="" pr="" result="" head="" verifier="" author="" command="" notes="" correction="" agent="" model="" role=""
claim="" baseline="" treatment="" verify_result=""
has_claim=false has_baseline=false has_treatment=false has_verify_result=false
print_only=false ship=false
while [ $# -gt 0 ]; do
  case "$1" in
    --repo|--pr|--result|--head|--verifier|--author|--command|--notes|--agent|--model|--role|--correction|--corrects|--supersedes|--claim|--baseline|--treatment|--verify-result)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --repo) repo=$2 ;; --pr) pr=$2 ;; --result) result=$2 ;; --head) head=$2 ;;
        --verifier) verifier=$2 ;; --author) author=$2 ;; --command) command=$2 ;; --notes) notes=$2 ;; --agent) agent=$2 ;; --model) model=$2 ;; --role) role=$2 ;;
        --correction|--corrects|--supersedes) correction=$2 ;;
        --claim) claim=$2; has_claim=true ;;
        --baseline) baseline=$2; has_baseline=true ;;
        --treatment) treatment=$2; has_treatment=true ;;
        --verify-result) verify_result=$2; has_verify_result=true ;;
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
[[ "$claim" != *$'\n'* ]] || die "--claim must be one line"
[[ "$verify_result" != *$'\n'* ]] || die "--verify-result must be one line"

validate_verify_this() {
  local mode=$1 pr_json=$2 tmp_json rc=0
  tmp_json=$(mktemp) || return 1
  printf '%s' "$pr_json" >"$tmp_json" || { rm -f "$tmp_json"; return 1; }
  python3 - "$mode" "$tmp_json" "$result" "$role" "$has_claim" "$claim" "$has_baseline" "$baseline" \
    "$has_treatment" "$treatment" "$has_verify_result" "$verify_result" "$notes" <<'PY' || rc=$?
import json, re, sys

(
    mode,
    pr_json_path,
    result,
    role,
    has_claim_s,
    claim_arg,
    has_baseline_s,
    baseline_arg,
    has_treatment_s,
    treatment_arg,
    has_vr_s,
    vr_arg,
    notes,
) = sys.argv[1:14]

has_claim = has_claim_s == "true"
has_baseline = has_baseline_s == "true"
has_treatment = has_treatment_s == "true"
has_vr = has_vr_s == "true"

VALID_OUTCOMES = ("VERIFIED", "NOT VERIFIED", "INCONCLUSIVE")
PLACEHOLDERS = {
    "tbd", "todo", "n/a", "na", "none", "null", "nil", "pending", "unknown",
    "placeholder", "fill me", "fixme", "xxx", "wip", "same", "see above",
    "see pr", "see diff", "tests pass", "test pass", "all tests pass",
    "tests passed", "test passed", "all tests passed", "looks good",
    "lgtm", "ok", "okay", "done", "fixed", "works", "worked", "pass",
    "passed", "verified", "green", "yes", "no", "true", "false",
    "before", "after", "broken", "working",
}
BUGFIX_TITLE_RE = re.compile(r"^fix(?:\([^)\n]+\))?!?:", re.I)
ANGLE_PLACEHOLDER_RE = re.compile(r"^<[^<>\n]+>$")
ELLIPSIS_RE = re.compile(r"^[\.\-_\?\s]+$")
FENCE_OPEN_RE = re.compile(r"^(`{3,}|~{3,})")
CLAIM_LINE_RE = re.compile(r"^(?:[-*+]\s+)?(?:\*\*|__)?Claim(?:\*\*|__)?\s*:\s*(.*)$", re.I)
BVT_HDR_RE = re.compile(
    r"^(?:#{1,6}\s+)?(?:\*\*|__)?Baseline\s+vs\.?\s+Treatment(?:\*\*|__)?\s*:?\s*(.*)$",
    re.I,
)
BASELINE_LINE_RE = re.compile(r"^(?:[-*+]\s+)?(?:\*\*|__)?Baseline(?:\*\*|__)?\s*[:=]\s*(.*)$", re.I)
TREATMENT_LINE_RE = re.compile(r"^(?:[-*+]\s+)?(?:\*\*|__)?Treatment(?:\*\*|__)?\s*[:=]\s*(.*)$", re.I)
INLINE_BT_RE = re.compile(
    r"baseline\s*=\s*(.+?)(?:,\s*|\s*;\s*|\s+)treatment\s*=\s*(.+?)(?:,\s*(?:delta|threshold)\s*=|$)",
    re.I,
)
VERIFY_RESULT_LINE_RE = re.compile(
    r"^(?:[-*+]\s+)?(?:\*\*|__|\*|_)?(?:Verify-This|Verify\s+Result|Verdict)(?:\*\*|__|\*|_)?\s*:(?:\*\*|__|\*|_)?\s*[*_` ]*(VERIFIED|NOT VERIFIED|INCONCLUSIVE)[*_` ]*$",
    re.I,
)
STANDALONE_OUTCOME_RE = re.compile(
    r"^[*_` ]*(VERIFIED|NOT VERIFIED|INCONCLUSIVE)[*_` ]*$"
)
CJK_RE = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af\uf900-\ufaff]")


def fail(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(1)


def is_placeholder(val):
    if val is None:
        return True
    s = val.strip()
    if not s:
        return True
    if ANGLE_PLACEHOLDER_RE.match(s) or ELLIPSIS_RE.match(s):
        return True
    norm = re.sub(r"^[\s`*_\[\](){}<>:\-\.!?]+|[\s`*_\[\](){}<>:\-\.!?]+$", "", s)
    norm = re.sub(r"\s+", " ", norm).lower()
    if not norm or norm in PLACEHOLDERS:
        return True
    alnum_only = "".join(ch for ch in norm if ch.isalnum())
    if not alnum_only:
        return True
    if any(ch.isdigit() for ch in norm) or CJK_RE.search(norm):
        return False
    if len(alnum_only) < 3:
        return True
    return False


def iter_unquoted_lines(text):
    in_fence = ""
    for raw in (text or "").replace("\r", "").splitlines():
        trimmed = raw.strip()
        if in_fence:
            ch = in_fence[0]
            if re.fullmatch(re.escape(ch) + "{" + str(len(in_fence)) + ",}", trimmed):
                in_fence = ""
            continue
        m = FENCE_OPEN_RE.match(trimmed)
        if m:
            in_fence = m.group(1)
            continue
        yield raw


def parse_notes_verify_this(text):
    found_claim = None
    found_baseline = None
    found_treatment = None
    found_outcome = None
    saw_bvt = False
    for raw in iter_unquoted_lines(text):
        line = raw.strip()
        if not line:
            continue
        mc = CLAIM_LINE_RE.match(line)
        if mc and found_claim is None:
            found_claim = mc.group(1).strip()
            continue
        mbvt = BVT_HDR_RE.match(line)
        if mbvt:
            saw_bvt = True
            rest = mbvt.group(1).strip()
            if rest:
                mi = INLINE_BT_RE.search(rest)
                if mi:
                    if found_baseline is None:
                        found_baseline = mi.group(1).strip()
                    if found_treatment is None:
                        found_treatment = mi.group(2).strip()
            continue
        mb = BASELINE_LINE_RE.match(line)
        if mb and found_baseline is None:
            found_baseline = mb.group(1).strip()
            continue
        mt = TREATMENT_LINE_RE.match(line)
        if mt and found_treatment is None:
            found_treatment = mt.group(1).strip()
            continue
        mi = INLINE_BT_RE.search(line)
        if mi:
            if found_baseline is None:
                found_baseline = mi.group(1).strip()
            if found_treatment is None:
                found_treatment = mi.group(2).strip()
            continue
        mvr = VERIFY_RESULT_LINE_RE.match(line)
        if mvr:
            outcome = mvr.group(1).upper()
            if found_outcome in (None, "VERIFIED"):
                found_outcome = outcome
            continue
        mso = STANDALONE_OUTCOME_RE.match(line)
        if mso:
            outcome = mso.group(1).upper()
            if found_outcome in (None, "VERIFIED"):
                found_outcome = outcome
            continue
    return found_claim, found_baseline, found_treatment, found_outcome, saw_bvt


if mode == "flags":
    if has_claim and is_placeholder(claim_arg):
        fail("--claim cannot be empty or placeholder text")
    if has_baseline and is_placeholder(baseline_arg):
        fail("--baseline cannot be empty or placeholder text")
    if has_treatment and is_placeholder(treatment_arg):
        fail("--treatment cannot be empty or placeholder text")
    if has_vr:
        if vr_arg not in VALID_OUTCOMES:
            fail("--verify-result must be VERIFIED, NOT VERIFIED, or INCONCLUSIVE")
        if result != "FAIL" and vr_arg != "VERIFIED":
            fail("PASS verdict cannot have --verify-result %s (expected VERIFIED)" % vr_arg)
    sys.exit(0)

if result == "FAIL" or role == "secops-finops":
    sys.exit(0)

with open(pr_json_path, encoding="utf-8") as fh:
    data = json.loads(fh.read() or "{}")
title = (data.get("title") or "").strip()
labels = data.get("labels") or []
has_bug_label = any(
    ((lb.get("name") if isinstance(lb, dict) else str(lb)) or "").strip().lower() == "bug"
    for lb in labels
)
is_bugfix = bool(BUGFIX_TITLE_RE.match(title) or has_bug_label)
if not is_bugfix:
    sys.exit(0)

note_claim, note_baseline, note_treatment, note_outcome, _saw_bvt = parse_notes_verify_this(notes)
eff_claim = claim_arg if has_claim else note_claim
eff_baseline = baseline_arg if has_baseline else note_baseline
eff_treatment = treatment_arg if has_treatment else note_treatment
eff_outcome = vr_arg.strip() if has_vr else note_outcome

missing = []
invalid = []
for name, val in (("Claim", eff_claim), ("Baseline", eff_baseline), ("Treatment", eff_treatment)):
    if val is None:
        missing.append(name)
    elif is_placeholder(val):
        invalid.append(name)

if eff_outcome and eff_outcome != "VERIFIED":
    fail("bug-fix PR PASS verdict cannot have verify-this outcome %s (expected VERIFIED)" % eff_outcome)

if missing or invalid:
    parts = []
    if missing:
        parts.append("missing: %s" % ", ".join(missing))
    if invalid:
        parts.append("empty or placeholder: %s" % ", ".join(invalid))
    fail(
        "bug-fix PR requires structured verify-this proof (%s); pass --claim, --baseline, --treatment "
        "or include Claim: and Baseline vs Treatment: (Baseline: and Treatment:) in --notes"
        % "; ".join(parts)
    )
PY
  rm -f "$tmp_json"
  return "$rc"
}

if ! err=$(validate_verify_this flags "{}" 2>&1); then
  die "$err"
fi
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
[ "$has_claim" = false ] || body+=$'\n'"Claim: $claim"
if [ "$has_verify_result" = true ]; then
  body+=$'\n'"Verify-This: $verify_result"
elif [ "$result" != FAIL ] && [ "$has_claim" = true ] && [ "$has_baseline" = true ] && [ "$has_treatment" = true ]; then
  body+=$'\n'"Verify-This: VERIFIED"
fi
if [ "$has_baseline" = true ] || [ "$has_treatment" = true ]; then
  body+=$'\n\n'"Baseline vs Treatment:"
  [ "$has_baseline" = false ] || body+=$'\n'"- Baseline: ${baseline//$'\n'/$'\n'  }"
  [ "$has_treatment" = false ] || body+=$'\n'"- Treatment: ${treatment//$'\n'/$'\n'  }"
fi
[ -z "$notes" ] || body+=$'\n\n'"$notes"

if [ "$print_only" = true ]; then printf '%s\n' "$body"; exit 0; fi
pr_view=$(gh pr view "$pr" --repo "$repo" --json headRefOid,comments,title,labels) || die "cannot read the PR head"
current=$(jq -r .headRefOid <<<"$pr_view") || die "cannot read the PR head"
[ "$current" = "$head" ] || die "stale head: PR is at $current, re-verify"
if ! err=$(validate_verify_this pr "$pr_view" 2>&1); then
  die "$err"
fi
if [ "$result" != FAIL ]; then
  unchecked_haystack=$notes
  [ "$has_claim" = false ] || unchecked_haystack+=$'\n'"$claim"
  [ "$has_baseline" = false ] || unchecked_haystack+=$'\n'"$baseline"
  [ "$has_treatment" = false ] || unchecked_haystack+=$'\n'"$treatment"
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
' "$head" "$unchecked_haystack" <<<"$pr_view") || die "cannot inspect Checks comments for Unchecked paths"
  [ -z "$missing_unchecked" ] || die "Checks at ${head:0:12} reports Unchecked paths not covered in --notes, --claim, --baseline, or --treatment: $missing_unchecked"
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
    sync_log=${SHIP_FLEET_PULL_LOG:-$HOME/.claude/state/fleet-pull-after-ship.log}
    echo "post-verdict: dotfiles sync runs in the background (log: $sync_log)"
  fi
else
  echo "post-verdict: SHIP REFUSED: $(tail -n 1 <<<"$ship_out")"
fi
