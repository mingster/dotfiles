#!/usr/bin/env bash
# Same arguments as Orca worker-start, requiring --on and --agent.
# Usage: start-remote-worker.sh --on <environment> --agent <agent> [--worktree <selector>] [--model <model>] [--json] [other worker-start flags]
# Refused (exit 2): --terminal, --environment, --pairing-code. -h and --help print the usage and exit 0.
# Exit 4: --agent antigravity on a host marked signed out of agy (agy-signin.py usable).
# Probe the execution environment's login-shell PATH before creating a worker.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/lib/pr-review-gates.sh"
# shellcheck source=lib/worker-role.sh
. "$here/lib/worker-role.sh"
orca=${ORCA_CLI_COMMAND:-orca}
usage='Usage: start-remote-worker.sh --on <environment> --agent <agent> [--worktree <selector>] [--model <model>] [--json] [other worker-start flags]
Refused with exit 2: --terminal, --environment, --pairing-code.'
case "${1:-}" in -h|--help) printf '%s\n' "$usage"; exit 0 ;; esac
args=("$@")
environment='' agent='' worktree='' model='' titles=()
while [ $# -gt 0 ]; do
  case "$1" in
    --on|--agent|--worktree|--model)
      [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }
      case "$1" in
        --on) [ -z "$environment" ] || { echo 'start-remote-worker: --on given twice' >&2; exit 2; }; environment=$2 ;;
        --agent) [ -z "$agent" ] || { echo 'start-remote-worker: --agent given twice' >&2; exit 2; }; agent=$2 ;;
        --worktree) [ -z "$worktree" ] || { echo 'start-remote-worker: --worktree given twice' >&2; exit 2; }; worktree=$2 ;;
        --model) model=$2 ;;
      esac; shift 2 ;;
    --terminal|--environment|--pairing-code)
      echo "start-remote-worker: refused alternate placement or existing terminal: $1" >&2; exit 2 ;;
    --json) shift ;;
    --task-title|--title) [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }; titles+=("$2"); shift 2 ;;
    *) [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }; shift 2 ;;
  esac
done
[ -n "$environment" ] && [ -n "$agent" ] || {
  echo 'start-remote-worker: need --on <environment> --agent <agent>' >&2; exit 2;
}
# Copilot is a reviewer and verifier only (#2237), and fails closed: it needs a title (--task-title or --title), and
# every title given must name qa-sdet or reviewer. No title, or any title naming another role, is refused.
if [ "$agent" = copilot ]; then
  [ "${#titles[@]}" -gt 0 ] || { echo 'start-remote-worker: refused: copilot needs a qa-sdet or reviewer --task-title' >&2; exit 2; }
  for title in "${titles[@]}"; do
    case "$(role_from_title "$title")" in # the role parse worker-startup.sh uses
      qa-sdet | reviewer) ;;
      *) echo 'start-remote-worker: refused: copilot is a reviewer and verifier, never a builder' >&2; exit 2 ;;
    esac
  done
fi
# A host signed out of agy cannot start antigravity: refuse before any Orca call (#1966).
if [ "$agent" = antigravity ] && ! python3 "$here/agy-signin.py" usable --agent "$agent" --host "$environment"; then
  echo "start-remote-worker: refused: $environment is not signed in to agy" >&2; exit 4
fi
python3 "${USAGE_GATE_CLI:-$(dirname "$0")/usage-gate.py}" check --provider "$agent" ${model:+--model "$model"} >&2 \
  || { echo "start-remote-worker: refused by the usage gate" >&2; exit 3; }
case "$agent" in
  claude) cli=$agent; probe="command -v $agent >/dev/null 2>&1" ;;
  cursor) cli='agent (or cursor-agent)'; probe='command -v agent >/dev/null 2>&1 || command -v cursor-agent >/dev/null 2>&1' ;;
  grok) cli=grok; probe='command -v grok >/dev/null 2>&1' ;;
  antigravity) cli=agy; probe='command -v agy >/dev/null 2>&1' ;;
  copilot) cli=copilot; probe='command -v copilot >/dev/null 2>&1' ;;
  *) echo "start-remote-worker: unsupported agent: $agent" >&2; exit 2 ;;
esac
terminal_args=(--environment "$environment" --json)
case "$worktree" in
  ''|new-top-level) # The remote refuses a terminal without a worktree, so probe in an existing one.
    existing=$("$orca" worktree list --environment "$environment" --json 2>&1 | python3 -c '
import json, sys
rows = json.load(sys.stdin)["result"]["worktrees"]
rows = [r for r in rows if not r.get("isArchived") and r.get("path")]
rows.sort(key=lambda r: not r.get("isMainWorktree"))
print("path:" + rows[0]["path"] if rows else "")
' 2>/dev/null) || existing=
    [ -n "$existing" ] || { echo "start-remote-worker: no existing worktree on $environment for the preflight terminal" >&2; exit 1; }
    terminal_args+=(--worktree "$existing") ;;
  current|active|new-child) echo 'start-remote-worker: need an exact remote worktree or new-top-level' >&2; exit 2 ;;
  *) terminal_args+=(--worktree "$worktree") ;;
esac
# The target host must have clean, fast-forwarded checkouts of dotfiles, state dir, and the app repo,
# and pass host_check on the target host before starting a worker.
remote_repo=${REMOTE_REPO:-}
# Grok asks to trust a new worktree and nothing answers (#1312). The trust script comes from the remote
# ~/dotfiles, so it runs in the refresh below, after that checkout is pulled.
grok_trust=""
if [ "$agent" = grok ]; then
  case "$worktree" in path:*) grok_trust=$(printf '%q' "${worktree#path:}") ;; esac
fi
# shellcheck disable=SC2016
refresh='
check_remote_repo() {
  local d
  case "$1" in
    "~") d=$HOME ;;
    "~/"*) d=$HOME/${1#"~/"} ;;
    *) d=$1 ;;
  esac
  if [ -e "$d/.git" ]; then
    [ "$(git -C "$d" branch --show-current 2>/dev/null)" = main ] || exit 1
    [ -z "$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null)" ] || exit 1
    git -C "$d" pull -q --ff-only origin main || exit 1
  elif [ -d "$d" ]; then
    git -C "$d" pull -q --ff-only origin main || exit 1
  fi
}
if [ -d "$HOME/dotfiles" ]; then
  check_remote_repo "$HOME/dotfiles"
fi
if [ -f "$HOME/dotfiles/script/setup-orca.sh" ]; then
  bash "$HOME/dotfiles/script/setup-orca.sh" >/dev/null || exit 1
fi
if [ -n "'"$grok_trust"'" ]; then
  bash "$HOME/dotfiles/script/grok-trust.sh" '"$grok_trust"' >/dev/null || exit 1
fi
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
if [ -e "$state_dir/.git" ]; then
  check_remote_repo "$state_dir"
fi
if [ -n "'"$remote_repo"'" ] && [ -e "'"$remote_repo"'/.git" ]; then
  check_remote_repo "'"$remote_repo"'"
fi
if [ -f "$state_dir/fleet-pull.json" ] && command -v jq >/dev/null 2>&1; then
  for r in $(jq -r "(.repos // [])[]" "$state_dir/fleet-pull.json" 2>/dev/null); do
    check_remote_repo "$r"
  done
fi
'
preflight_failed() {
  echo "start-remote-worker: preflight failed on $environment: $1" >&2
  exit 1
}
errors=$(mktemp)
trap 'rm -f "$errors"' EXIT
result=$("$orca" terminal create "${terminal_args[@]}" --command "if $probe; then $refresh exit 0; else exit 127; fi" 2>"$errors") \
  || preflight_failed "$(cat "$errors"; printf '%s' "$result")"
terminal=$(printf '%s' "$result" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["terminal"]["handle"])') \
  || preflight_failed "$result"
result=$("$orca" terminal wait --environment "$environment" --terminal "$terminal" --for exit --timeout-ms 60000 --json)
if ! printf '%s' "$result" | python3 -c '
import json, sys
w = json.load(sys.stdin)["result"]["wait"]
sys.exit(0 if w.get("satisfied") is True and w.get("status") == "exited" and w.get("exitCode") == 0 else 1)
'; then
  echo "start-remote-worker: refused: required CLI $cli missing or preflight unconfirmed on $environment; run script/install-agent-clis.sh there and retry (terminal $terminal)." >&2
  exit 1
fi
"$orca" terminal close --environment "$environment" --terminal "$terminal" --json >/dev/null
wt_path=""
for i in "${!args[@]}"; do
  if [ "${args[$i]}" = --worktree ] && [ $((i + 1)) -lt ${#args[@]} ]; then
    case "${args[$((i + 1))]}" in
      path:*) wt_path="${args[$((i + 1))]#path:}" ;;
    esac
    break
  fi
done
pr_review_gates_orchestration_worker_start "$agent" "${model:-}" "$wt_path" -- "${args[@]}"
