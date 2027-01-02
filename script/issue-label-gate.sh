#!/usr/bin/env bash
# Give every open issue of a repo one state label and a priority, routing every state change through issue_state.py.
# Usage: issue-label-gate.sh [--apply] [--repo OWNER/REPO] [--issue N --add-label L[,L...] [--remove-label L[,L...]] [--repo-dir DIR] [--actor A] [--reason TEXT]]
#   (default: dry run repo sweep, repo from DOTFILES_REPO or the origin remote)
# Rules (docs/agents/labels.md, "Gate at filing", and dotfiles#3334):
#   no state label (needs-triage, ready-for-agent, status:進行中, blocked, owner, tracking) and no old hold -> add needs-triage
#   no P0..P3 label                                                                                          -> add P2
#   multiple state labels -> heal to highest-precedence state via issue_state.py
#   retired board labels (status:接下來, status:等你決定) are never added and are removed when present
#   --issue N --add-label ready-for-agent checks overlap against open status:進行中, ready-for-agent issues, and open PRs
#   (plus brief-lint.sh) and fails closed (exit 1) naming the overlapping #<N> so the caller narrows Allowed files, folds
#   the work, or leaves needs-triage until #<N> lands (never adding blocked / Blocked by for file overlap alone, #3273).
# One line per changed issue on stdout. In repo sweep mode a failed gh call warns and exits 0; in --issue mode failures exit 1.
set -uo pipefail
apply=0 repo=${DOTFILES_REPO:-} issue="" repo_dir="" actor="" reason=""
add_raw=() rm_raw=()
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1; shift ;;
    --repo) repo=${2:?--repo needs OWNER/REPO}; shift 2 ;;
    --issue) issue=${2:?--issue needs N}; issue=${issue#\#}; shift 2 ;;
    --add-label) add_raw+=("${2:?--add-label needs LABEL}"); shift 2 ;;
    --remove-label) rm_raw+=("${2:?--remove-label needs LABEL}"); shift 2 ;;
    --repo-dir) repo_dir=${2:?--repo-dir needs DIR}; shift 2 ;;
    --actor) actor=${2:?--actor needs ACTOR}; shift 2 ;;
    --reason) reason=${2:?--reason needs TEXT}; shift 2 ;;
    *) echo "Usage: $0 [--apply] [--repo OWNER/REPO] [--issue N --add-label L [--remove-label L] [--repo-dir DIR]]" >&2; exit 2 ;;
  esac
done
here=$(cd "$(dirname "$0")" && pwd)
if [ -z "$repo" ]; then
  url=$(git -C "$here/.." remote get-url origin 2>/dev/null || true)
  repo=$(printf '%s' "$url" | sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##')
fi
[ -n "$repo" ] || { echo "issue-label-gate: no repo (pass --repo)" >&2; exit 2; }
python3_bin=${PYTHON:-python3}

is_state_label() {
  case "$1" in
    needs-triage|ready-for-agent|status:進行中|blocked|owner|tracking) return 0 ;;
    *) return 1 ;;
  esac
}

is_retired_board_label() {
  case "$1" in
    status:接下來|status:等你決定) return 0 ;;
    *) return 1 ;;
  esac
}

list_contains() {
  local needle=$1 item
  shift
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

join_csv() {
  local IFS=,
  printf '%s' "$*"
}

if [ -n "$issue" ]; then
  case "$issue" in ''|*[!0-9]*) echo "issue-label-gate: invalid --issue $issue" >&2; exit 2 ;; esac
  command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { echo "issue-label-gate: gh and jq are required" >&2; exit 1; }
  add_list=() rm_list=()
  for chunk in ${add_raw[@]+"${add_raw[@]}"}; do
    IFS=',' read -r -a parts <<<"$chunk"
    for item in "${parts[@]}"; do
      item=${item#"${item%%[![:space:]]*}"}
      item=${item%"${item##*[![:space:]]}"}
      [ -n "$item" ] || continue
      list_contains "$item" ${add_list[@]+"${add_list[@]}"} || add_list+=("$item")
    done
  done
  for chunk in ${rm_raw[@]+"${rm_raw[@]}"}; do
    IFS=',' read -r -a parts <<<"$chunk"
    for item in "${parts[@]}"; do
      item=${item#"${item%%[![:space:]]*}"}
      item=${item%"${item##*[![:space:]]}"}
      [ -n "$item" ] || continue
      list_contains "$item" ${rm_list[@]+"${rm_list[@]}"} || rm_list+=("$item")
    done
  done

  add_states=() extra_add=() rm_states=() extra_rm=()
  for item in ${add_list[@]+"${add_list[@]}"}; do
    if is_retired_board_label "$item"; then
      echo "issue-label-gate: refusing retired board label $item on $repo#$issue" >&2
      exit 1
    elif is_state_label "$item"; then
      add_states+=("$item")
    else
      extra_add+=("$item")
    fi
  done
  for item in ${rm_list[@]+"${rm_list[@]}"}; do
    if is_state_label "$item"; then
      rm_states+=("$item")
    elif is_retired_board_label "$item"; then
      continue
    else
      extra_rm+=("$item")
    fi
  done

  if [ "${#add_states[@]}" -gt 1 ]; then
    echo "issue-label-gate: refusing multiple state labels on $repo#$issue: $(join_csv "${add_states[@]}")" >&2
    exit 1
  fi

  target_state=""
  [ "${#add_states[@]}" -eq 0 ] || target_state=${add_states[0]}
  effective_actor=${actor:-pm}
  verified_actor=$effective_actor
  effective_reason=${reason:-"issue-label-gate --issue $issue"}
  is_restricted_ready=0

  actor_lower=$(printf '%s' "$actor" | tr '[:upper:]' '[:lower:]')
  if [ "$target_state" = "ready-for-agent" ] || [ "$actor_lower" = "owner" ] || [ "$actor_lower" = "coordinator" ]; then
    verify_actor_py="$here/lib/verify-gate-actor.py"
    if [ ! -f "$verify_actor_py" ]; then
      echo "issue-label-gate: refusing transition on $repo#$issue: missing $verify_actor_py" >&2
      exit 1
    fi
    actor_err_file=$(mktemp)
    if ! verified_actor=$("$python3_bin" "$verify_actor_py" --actor "$actor" 2>"$actor_err_file"); then
      actor_err_msg=$(cat "$actor_err_file")
      rm -f "$actor_err_file"
      echo "issue-label-gate: ${actor_err_msg:-refusing --actor $actor}" >&2
      exit 1
    fi
    rm -f "$actor_err_file"
    if [ "$verified_actor" = "coordinator" ]; then
      effective_actor=owner
    else
      effective_actor=$verified_actor
    fi
  fi

  if [ "$target_state" = "ready-for-agent" ]; then
    issue_json=$(gh issue view "$issue" --repo "$repo" --json body,labels,comments,title 2>/dev/null) || {
      echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: could not read issue body" >&2
      exit 1
    }
    if ! printf '%s' "$issue_json" | jq -e 'type == "object" and (.body | type == "string")' >/dev/null 2>&1; then
      echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: malformed issue view JSON" >&2
      exit 1
    fi
    existing_labels=()
    while IFS= read -r lbl; do
      [ -n "$lbl" ] && existing_labels+=("$lbl")
    done < <(printf '%s' "$issue_json" | jq -r '.labels[]?.name // empty')
    final_labels=()
    for lbl in ${existing_labels[@]+"${existing_labels[@]}"}; do
      is_state_label "$lbl" && continue
      is_retired_board_label "$lbl" && continue
      list_contains "$lbl" ${rm_list[@]+"${rm_list[@]}"} && continue
      list_contains "$lbl" ${final_labels[@]+"${final_labels[@]}"} || final_labels+=("$lbl")
    done
    for lbl in ${add_list[@]+"${add_list[@]}"}; do
      list_contains "$lbl" ${final_labels[@]+"${final_labels[@]}"} || final_labels+=("$lbl")
    done
    final_labels_csv=$(join_csv ${final_labels[@]+"${final_labels[@]}"})

    tmp_dir=$(mktemp -d)
    body_file="$tmp_dir/body.txt"
    issue_json_file="$tmp_dir/issue.json"
    overlap_err="$tmp_dir/overlap.err"
    mine_file="$tmp_dir/mine.txt"
    ready_file="$tmp_dir/ready.json"
    trap 'rm -rf "$tmp_dir"' EXIT
    printf '%s' "$issue_json" >"$issue_json_file"
    printf '%s' "$issue_json" | jq -r '.body' >"$body_file"

    intake_py="$here/lib/issue_intake_gate.py"
    if [ ! -f "$intake_py" ]; then
      echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: missing $intake_py" >&2
      exit 1
    fi
    if ! "$python3_bin" "$intake_py" \
      --repo "$repo" \
      --issue "$issue" \
      --actor "$verified_actor" \
      --labels "$final_labels_csv" \
      --issue-json "$issue_json_file" \
      --owner-decisions "$here/owner-decisions.sh"; then
      exit 1
    fi
    if [ "$verified_actor" = "coordinator" ] && [ "$apply" -eq 1 ]; then
      if "$python3_bin" "$intake_py" --check-restricted --labels "$final_labels_csv" --issue-json "$issue_json_file"; then
        is_restricted_ready=1
      fi
    fi

    overlap_rc=0
    bash "$here/check-issue-overlap.sh" --repo "$repo" "$issue" 2>"$overlap_err" || overlap_rc=$?
    if [ "$overlap_rc" -ne 0 ]; then
      cat "$overlap_err" >&2
      if [ "$overlap_rc" -ne 1 ] || grep -q 'check could not run' "$overlap_err"; then
        echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: check-issue-overlap.sh could not run (exit $overlap_rc)" >&2
      else
        blocker=$(grep -oE '#[0-9]+' "$overlap_err" | head -n1 || true)
        if [ -n "$blocker" ]; then
          echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: check-issue-overlap.sh failed (overlaps $blocker. Narrow Allowed files to disjoint paths, fold into $blocker, or leave needs-triage until $blocker lands; do not use 'blocked' for file overlap alone.)" >&2
        else
          echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: check-issue-overlap.sh failed" >&2
        fi
      fi
      exit 1
    fi

    # Also check open ready-for-agent issues in the same repo so two overlapping queued issues never both become ready.
    overlap_py="$here/lib/overlap_paths.py"
    fw_cfg=${FLEET_WATCH_CONFIG:-$HOME/.config/fleet-watch/config.json}
    if [ ! -f "$overlap_py" ]; then
      echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: check could not run (missing $overlap_py)" >&2
      exit 1
    fi
    if ! "$python3_bin" "$overlap_py" extract --file "$body_file" >"$mine_file"; then
      echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: check could not run (extract failed)" >&2
      exit 1
    fi
    if [ -s "$mine_file" ]; then
      if ! gh issue list --repo "$repo" --state open --label ready-for-agent --limit 100 --json number,body,labels >"$ready_file" 2>/dev/null; then
        echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: could not list ready-for-agent issues" >&2
        exit 1
      fi
      if ! jq -e 'type == "array"' "$ready_file" >/dev/null 2>&1; then
        echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: malformed ready-for-agent list JSON" >&2
        exit 1
      fi
      ready_rc=0
      "$python3_bin" - "$overlap_py" "$issue" "$repo" "$fw_cfg" "$mine_file" "$ready_file" <<'PY' || ready_rc=$?
import importlib.util
import json
import sys

overlap_py, issue_s, repo, cfg_path, mine_path, ready_path = sys.argv[1:7]
spec = importlib.util.spec_from_file_location('_overlap_paths', overlap_py)
op = importlib.util.module_from_spec(spec)
spec.loader.exec_module(op)

issue = int(issue_s)
with open(mine_path, encoding='utf-8') as fh:
    mine = [line for line in fh.read().splitlines() if line.strip()]
globs = op.load_shared_paths(config_path=cfg_path or None)
with open(ready_path, encoding='utf-8') as fh:
    ready_list = json.loads(fh.read() or '[]')

for row in ready_list if isinstance(ready_list, list) else []:
    if not isinstance(row, dict):
        continue
    other_num = row.get('number')
    if other_num is None or int(other_num) == issue:
        continue
    other_num = int(other_num)
    labels = {
        lbl.get('name') for lbl in (row.get('labels') or [])
        if isinstance(lbl, dict) and lbl.get('name')
    }
    if 'tracking' in labels:
        continue
    theirs = op.extract_allowed_paths(row.get('body') or '')
    if not theirs:
        continue
    overlaps, _shared = op.find_overlaps(mine, theirs, shared_globs=globs)
    if overlaps:
        a = overlaps[0][0]
        print(f'overlap: {a} is also in the Allowed files of ready-for-agent issue #{other_num}', file=sys.stderr)
        print(
            f"issue-label-gate: refusing ready-for-agent on {repo}#{issue}: overlaps #{other_num}. "
            f"Narrow Allowed files to disjoint paths, fold into #{other_num}, or leave needs-triage until #{other_num} lands; "
            f"do not use 'blocked' for file overlap alone.",
            file=sys.stderr,
        )
        sys.exit(1)
PY
      if [ "$ready_rc" -ne 0 ]; then
        if [ "$ready_rc" -ne 1 ]; then
          echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: ready-overlap check could not run (exit $ready_rc)" >&2
        fi
        exit 1
      fi
    fi
    lint_args=(--issue-body --labels "$final_labels_csv" "$body_file")
    [ -z "$repo_dir" ] || lint_args+=("$repo_dir")
    if ! BRIEF_LINT_REPO="$repo" BRIEF_LINT_ISSUE="$issue" BRIEF_LINT_ISSUE_JSON="$issue_json_file" BRIEF_LINT_ACTOR="$actor" \
      bash "$here/brief-lint.sh" "${lint_args[@]}"; then
      echo "issue-label-gate: refusing ready-for-agent on $repo#$issue: brief-lint.sh failed" >&2
      exit 1
    fi
  fi

  if [ -n "$target_state" ]; then
    move_args=(
      move
      --repo "$repo"
      --issue "$issue"
      --to "$target_state"
      --actor "$effective_actor"
      --reason "$effective_reason"
    )
    extra_add_csv=$(join_csv ${extra_add[@]+"${extra_add[@]}"})
    extra_rm_csv=$(join_csv ${extra_rm[@]+"${extra_rm[@]}"})
    [ -z "$extra_add_csv" ] || move_args+=(--add-label "$extra_add_csv")
    [ -z "$extra_rm_csv" ] || move_args+=(--remove-label "$extra_rm_csv")
    [ "$apply" -ne 1 ] || move_args+=(--apply)
    if [ "$apply" -eq 1 ] && [ "$verified_actor" = "coordinator" ] && [ "$is_restricted_ready" -eq 1 ] && [ -f "$here/elon-approve-issue.sh" ]; then
      bash "$here/elon-approve-issue.sh" "$repo" "$issue" "$effective_reason" >/dev/null || exit 1
    fi
    move_out=$(ISSUE_STATE_READER=gh "$python3_bin" "$here/issue_state.py" "${move_args[@]}") || exit 1
    printf '%s\n' "$move_out"
    if [ "$apply" -ne 1 ] && [[ "$move_out" != *" ok ("* ]]; then
      echo "issue-label-gate: dry run, pass --apply to write"
    fi
    exit 0
  fi

  if [ "${#rm_states[@]}" -gt 0 ]; then
    echo "issue-label-gate: refusing to remove state label(s) without a target state on $repo#$issue (pass --add-label <state>)" >&2
    exit 1
  fi

  add_csv=$(join_csv ${extra_add[@]+"${extra_add[@]}"})
  rm_csv=$(join_csv ${extra_rm[@]+"${extra_rm[@]}"})
  if [ -z "$add_csv" ] && [ -z "$rm_csv" ]; then
    echo "issue-label-gate: $repo#$issue ok"
    exit 0
  fi
  echo "#$issue${add_csv:+ +${add_csv//,/ +}}${rm_csv:+ -${rm_csv//,/ -}}"
  if [ "$apply" -eq 1 ]; then
    args=(issue edit "$issue" --repo "$repo")
    [ -z "$add_csv" ] || args+=(--add-label "$add_csv")
    [ -z "$rm_csv" ] || args+=(--remove-label "$rm_csv")
    if ! gh "${args[@]}" >/dev/null 2>&1; then
      echo "issue-label-gate: could not edit $repo#$issue" >&2
      exit 1
    fi
  else
    echo "issue-label-gate: dry run, pass --apply to write"
  fi
  exit 0
fi

command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { echo "issue-label-gate: gh and jq are required" >&2; exit 0; }
issues=$(gh issue list --repo "$repo" --state open --limit 500 --json number,labels 2>/dev/null) \
  || { echo "issue-label-gate: could not list issues for $repo; skipped" >&2; exit 0; }
plan=$(printf '%s' "$issues" | jq -r '
  ["status:進行中","owner","tracking","blocked","needs-triage","ready-for-agent"] as $prec
  | ["deferred","ready-for-human","needs-elon","needs-redesign"] as $old_holds
  | ["status:接下來","status:等你決定"] as $retired
  | .[] | (.labels | map(.name)) as $l
  | ([ $prec[] | select(. as $s | ($l | index($s)) != null) ]) as $states
  | ($l | any(IN($old_holds[]))) as $has_old_hold
  | ($l | any(test("^P[0-3]$"))) as $has_p
  | ($l | any(IN($retired[]))) as $has_retired
  | if $has_old_hold then
      if $has_p then empty
      else "\(.number)|p_only||\($l | join(","))"
      end
    elif ($states | length) == 0 then
      "\(.number)|state|needs-triage|\(if $has_p then "" else "P2" end)|\($l | join(","))"
    elif ($states | length) > 1 or $has_retired or ($has_p | not) then
      "\(.number)|state|\($states[0])|\(if $has_p then "" else "P2" end)|\($l | join(","))"
    else
      empty
    end')
[ -n "$plan" ] || { echo "issue-label-gate: $repo ok"; exit 0; }
changed=0
while IFS='|' read -r num kind target extra_p cur_csv; do
  [ -n "$num" ] || continue
  if [ "$kind" = "p_only" ]; then
    echo "#$num +P2"
    changed=1
    [ "$apply" -eq 1 ] || continue
    gh issue edit "$num" --repo "$repo" --add-label P2 >/dev/null 2>&1 \
      || echo "issue-label-gate: could not edit $repo#$num" >&2
    continue
  fi
  move_args=(
    move
    --repo "$repo"
    --issue "$num"
    --to "$target"
    --actor cron
    --reason "issue-label-gate repo sweep"
    --current-labels "$cur_csv"
  )
  [ -z "$extra_p" ] || move_args+=(--add-label "$extra_p")
  [ "$apply" -ne 1 ] || move_args+=(--apply)
  if move_out=$(ISSUE_STATE_READER=gh "$python3_bin" "$here/issue_state.py" "${move_args[@]}"); then
    if [[ "$move_out" != *" ok ("* ]]; then
      printf '%s\n' "$move_out"
      changed=1
    fi
  else
    echo "issue-label-gate: could not edit $repo#$num" >&2
  fi
done <<<"$plan"
if [ "$changed" -eq 0 ]; then
  echo "issue-label-gate: $repo ok"
elif [ "$apply" -ne 1 ]; then
  echo "issue-label-gate: dry run, pass --apply to write"
fi
exit 0
