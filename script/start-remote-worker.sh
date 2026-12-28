#!/usr/bin/env bash
# Same arguments as Orca worker-start, requiring --on, --agent and --task-title (or --title, passed on as --task-title).
# Usage: start-remote-worker.sh --on <environment> --agent <agent> --task-title "#<issue>|<role>[|<suffix>]" [--worktree <selector>] [--model <model>] [--json] [other worker-start flags]
# Refused (exit 2): --terminal, --environment, --pairing-code, a missing or malformed title, an unknown role (#2845). A --retry-of start needs no title. -h and --help print the usage and exit 0.
# Exit 4: --agent antigravity on a host marked signed out of agy (agy-signin.py usable), or a pull lock still held there.
# Probe the execution environment's login-shell PATH before creating a worker.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/lib/pr-review-gates.sh"
orca=${ORCA_CLI_COMMAND:-orca}
usage='Usage: start-remote-worker.sh --on <environment> --agent <agent> --task-title "#<issue>|<role>[|<suffix>]" [--worktree <selector>] [--model <model>] [--json] [other worker-start flags]
Refused with exit 2: --terminal, --environment, --pairing-code, a missing or malformed title, an unknown role. A --retry-of start needs no title.'
case "${1:-}" in -h|--help) printf '%s\n' "$usage"; exit 0 ;; esac
args=("$@")
environment='' agent='' worktree='' model='' title='' retry_of='' repo_arg=''
while [ $# -gt 0 ]; do
  case "$1" in
    --on|--agent|--worktree|--model|--repo)
      [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }
      case "$1" in
        --on) [ -z "$environment" ] || { echo 'start-remote-worker: --on given twice' >&2; exit 2; }; environment=$2 ;;
        --agent) [ -z "$agent" ] || { echo 'start-remote-worker: --agent given twice' >&2; exit 2; }; agent=$2 ;;
        --worktree) [ -z "$worktree" ] || { echo 'start-remote-worker: --worktree given twice' >&2; exit 2; }; worktree=$2 ;;
        --model) model=$2 ;;
        --repo) repo_arg=$2 ;;
      esac; shift 2 ;;
    --terminal|--environment|--pairing-code)
      echo "start-remote-worker: refused alternate placement or existing terminal: $1" >&2; exit 2 ;;
    --json) shift ;;
    --title|--task-title)
      [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }
      [ -z "$title" ] || { echo 'start-remote-worker: title given twice' >&2; exit 2; }
      title=$2
      args[${#args[@]} - $#]=--task-title # Orca knows only this name
      shift 2 ;;
    --retry-of) [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }; retry_of=$2; shift 2 ;;
    *) [ $# -ge 2 ] || { echo "start-remote-worker: $1 needs a value" >&2; exit 2; }; shift 2 ;;
  esac
done
[ -n "$environment" ] && [ -n "$agent" ] || {
  echo 'start-remote-worker: need --on <environment> --agent <agent>' >&2; exit 2;
}
# The title rule of require_title_form in worker-startup.sh, plus a known role, so the pane gets its color (#2845).
refuse_title() { # <reason>
  echo "start-remote-worker: refused: $1; --task-title must look like '#<issue>|<role>' or '#<issue>|<role>|<suffix>', for example '#123|qa-sdet' (a verifier uses its PR number). Prefer script/worker-startup.sh, which checks the title and sets it on the card and pane" >&2
  exit 2
}
known_role() { # <role>: a row in role-colors.tsv, a team role file, or a builder tier usage-gate.py routes
  local root=$here/..
  case "$1" in fullstack-dev-strong|fullstack-dev-sensitive) return 0 ;; esac
  [ -f "$root/templates/agent-team/.claude/agents/$1.md" ] \
    || awk -F'\t' -v r="$1" '$1 == r { f = 1 } END { exit !f }' "$root/.agents/skills/orca-team/role-colors.tsv"
}
# A --retry-of start reuses a task that already has its title, and worker-startup.sh sends none for it.
if [ -n "$title" ] || [ -z "$retry_of" ]; then
  [ -n "$title" ] || refuse_title 'no title given'
  [[ $title =~ ^#[0-9]+\|[a-z][a-z-]*(\|.+)?$ ]] || refuse_title "malformed title '$title'"
  title_role=${title#*|}
  title_role=${title_role%%|*}
  known_role "$title_role" || refuse_title "unknown role '$title_role' in title '$title'"
fi
# A host signed out of agy cannot start antigravity: refuse before any Orca call (#1966).
if [ "$agent" = antigravity ] && ! python3 "$here/agy-signin.py" usable --agent "$agent" --host "$environment"; then
  echo "start-remote-worker: refused: $environment is not signed in to agy" >&2; exit 4
fi
python3 "${USAGE_GATE_CLI:-$(dirname "$0")/usage-gate.py}" check --provider "$agent" ${model:+--model "$model"} --host "$environment" >&2 \
  || { echo "start-remote-worker: refused by the usage gate" >&2; exit 3; }
case "$agent" in
  claude) cli=$agent; probe="command -v $agent >/dev/null 2>&1" ;;
  cursor) cli='agent (or cursor-agent)'; probe='command -v agent >/dev/null 2>&1 || command -v cursor-agent >/dev/null 2>&1' ;;
  grok) cli=grok; probe='command -v grok >/dev/null 2>&1' ;;
  antigravity) cli=agy; probe='command -v agy >/dev/null 2>&1' ;;
  *) echo "start-remote-worker: unsupported agent: $agent" >&2; exit 2 ;;
esac
terminal_args=(--environment "$environment" --json)
case "$worktree" in
  ''|new-top-level) # The remote refuses a terminal without a worktree, so probe in an existing one.
    existing=$("$orca" worktree list --environment "$environment" --json 2>&1 | python3 -c '
import collections, json, sys
rows = json.load(sys.stdin)["result"]["worktrees"]
# Several workspaces can share one path, and Orca refuses that selector as ambiguous (#3145).
count = collections.Counter(r.get("path") for r in rows)
rows = [r for r in rows if not r.get("isArchived") and r.get("path")]
rows.sort(key=lambda r: not r.get("isMainWorktree"))
picks = ["path:" + r["path"] for r in rows if count[r["path"]] == 1] \
    + ["id:" + r["id"] for r in rows if r.get("id")]
print(picks[0] if picks else "")
' 2>/dev/null) || existing=
    [ -n "$existing" ] || { echo "start-remote-worker: no existing worktree on $environment for the preflight terminal" >&2; exit 1; }
    terminal_args+=(--worktree "$existing") ;;
  current|active|new-child) echo 'start-remote-worker: need an exact remote worktree or new-top-level' >&2; exit 2 ;;
  *) terminal_args+=(--worktree "$worktree") ;;
esac
# The target host must have clean, fast-forwarded checkouts of ~/dotfiles and the target project repo
# before starting a worker (#3097).
explicit_repo_arg=''
if [ -n "$repo_arg" ]; then
  case "$repo_arg" in
    id:*) ;;
    path:*) explicit_repo_arg=${repo_arg#path:} ;;
    /*|~*|.*) explicit_repo_arg=$repo_arg ;;
  esac
fi
env_remote_repo=${REMOTE_REPO:-}
worktree_path=""
case "$worktree" in
  path:*) worktree_path=${worktree#path:} ;;
esac
shquote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
explicit_repo_q=$(shquote "$explicit_repo_arg")
env_remote_repo_q=$(shquote "$env_remote_repo")
worktree_path_q=$(shquote "$worktree_path")
# Grok asks to trust a new worktree and nothing answers (#1312). The trust script comes from the remote
# ~/dotfiles, so it runs in the refresh below, after that checkout is pulled.
grok_trust=""
if [ "$agent" = grok ] && [ -n "$worktree_path" ]; then
  grok_trust=$(shquote "$worktree_path")
fi
# One start at a time pulls a checkout (#2702): the kernel lock worker-startup.sh takes too, on fd 9 until the subshell
# ends. All waits share 40 s, inside the 60 s terminal wait. Exit 75 = busy. A host with no python3 pulls unlocked.
# shellcheck disable=SC2016
refresh='
lock_end=$(($(date +%s 2>/dev/null || echo 0) + 40))
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
checked_repos=""
fail_repo() {
  printf "%s\n" "start-remote-worker: repo $1 $2" >&2
  exit 76
}
resolve_lsof_bin() {
  if [ -n "${FLEET_PULL_LSOF:-}" ]; then
    [ -x "$FLEET_PULL_LSOF" ] && { printf "%s\n" "$FLEET_PULL_LSOF"; return 0; }
    command -v "$FLEET_PULL_LSOF" 2>/dev/null && return 0
    return 1
  fi
  command -v lsof 2>/dev/null && return 0
  [ -x /usr/sbin/lsof ] && { printf "%s\n" /usr/sbin/lsof; return 0; }
  [ -x /usr/bin/lsof ] && { printf "%s\n" /usr/bin/lsof; return 0; }
  return 1
}
# Returns 0 when the checkout is held open or cannot be verified (fail closed), 1 when verified free.
checkout_held_open() {
  _co_d=$1
  _co_lpid=${2:-}
  _co_reason=""
  _co_bin=$(resolve_lsof_bin) || { _co_reason="lsof unavailable"; return 0; }
  _co_err=$(mktemp 2>/dev/null 9>&-) || { _co_reason="lsof failed"; return 0; }
  _co_rc=0
  _co_snap=$(exec 9>&-; cd / && "$_co_bin" -w -nP -Fn 2>"$_co_err") || _co_rc=$?
  if [ "$_co_rc" -gt 1 ] || [ -s "$_co_err" ] || [ -z "$_co_snap" ]; then
    rm -f "$_co_err"
    _co_reason="lsof failed"
    return 0
  fi
  rm -f "$_co_err"
  _co_a=${_co_d%/}; [ -n "$_co_a" ] || _co_a=/
  _co_b=$(cd -P "$_co_d" 2>/dev/null && pwd || true)
  _co_b=${_co_b%/}
  _co_la="$_co_a/.git/fleet-pull.lock"
  _co_lb=""
  [ -z "$_co_b" ] || _co_lb="$_co_b/.git/fleet-pull.lock"
  if printf "%s\n" "$_co_snap" | WANT_A="$_co_a" WANT_B="$_co_b" LOCK_PID="$_co_lpid" LOCK_A="$_co_la" LOCK_B="$_co_lb" awk "
    BEGIN { a = ENVIRON[\"WANT_A\"]; b = ENVIRON[\"WANT_B\"]; lp = ENVIRON[\"LOCK_PID\"]; la = ENVIRON[\"LOCK_A\"]; lb = ENVIRON[\"LOCK_B\"]; pid = \"\"; found = 0 }
    substr(\$0, 1, 1) == \"p\" { pid = substr(\$0, 2); next }
    substr(\$0, 1, 1) == \"n\" {
      n = substr(\$0, 2)
      if (lp != \"\" && pid == lp && (n == la || (lb != \"\" && n == lb))) next
      if (n == a || index(n, a \"/\") == 1 || (b != \"\" && (n == b || index(n, b \"/\") == 1))) { found = 1; exit }
    }
    END { exit !found }
  " 9>&-; then
    _co_reason="held open by a running process"
    return 0
  fi
  return 1
}
# Returns 0 when origin/main adds a path that currently exists on disk as a gitignored file (fail closed).
ignored_collides_with_origin() {
  _ic_d=$1
  _ic_added=$(git -C "$_ic_d" -c core.quotePath=false diff --name-only --diff-filter=A HEAD..origin/main 2>/dev/null 9>&- || true)
  [ -n "$_ic_added" ] || return 1
  _ic_hit=$(printf "%s\n" "$_ic_added" | while IFS= read -r _ic_p; do
    [ -n "$_ic_p" ] || continue
    if [ -e "$_ic_d/$_ic_p" ] || [ -L "$_ic_d/$_ic_p" ]; then
      if git -C "$_ic_d" check-ignore -q -- "$_ic_p" 2>/dev/null; then
        printf "1\n"
        exit 0
      fi
    fi
  done 9>&-)
  [ -n "$_ic_hit" ]
}
# Saves tracked diffs (git diff HEAD) and untracked non-ignored files into
# ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/ before any reset (#3153).
rescue_dirty_checkout() {
  _rr_d=$1
  _rr_dir=""
  _rr_err=""
  _rr_clean=${_rr_d%/}
  _rr_name=$(basename "$_rr_clean" 2>/dev/null 9>&- || true)
  case "$_rr_name" in
    ""|"."|".."|*/*) _rr_err="invalid repo name"; return 1 ;;
  esac
  _rr_state=${FLEET_PULL_STATE_DIR:-$HOME/.local/state/agent-team}
  _rr_day="$_rr_state/agent-state-untracked-$(date +%Y-%m-%d 9>&-)"
  _rr_base="$_rr_day/$_rr_name"
  if [ -L "$_rr_state" ] || { [ -e "$_rr_state" ] && [ ! -d "$_rr_state" ]; }; then
    _rr_err="invalid state dir $_rr_state"; return 1
  fi
  if [ -L "$_rr_day" ] || { [ -e "$_rr_day" ] && [ ! -d "$_rr_day" ]; }; then
    _rr_err="invalid rescue day dir $_rr_day"; return 1
  fi
  if [ -L "$_rr_base" ] || { [ -e "$_rr_base" ] && [ ! -d "$_rr_base" ]; }; then
    _rr_err="invalid rescue dir $_rr_base"; return 1
  fi
  if [ ! -e "$_rr_base" ]; then
    _rr_dir="$_rr_base"
  else
    _rr_ts=$(date +%H%M%S 9>&-)
    _rr_dir="$_rr_base/run-$_rr_ts-$$"
    _rr_i=1
    while [ -e "$_rr_dir" ] || [ -L "$_rr_dir" ]; do
      _rr_dir="$_rr_base/run-$_rr_ts-$$-$_rr_i"
      _rr_i=$((_rr_i + 1))
    done
  fi
  mkdir -p -- "$_rr_dir" 2>/dev/null 9>&- || { _rr_err="cannot create $_rr_dir"; return 1; }
  _rr_tracked=$(git -C "$_rr_d" status --porcelain --untracked-files=no 2>/dev/null 9>&-) \
    || { _rr_err="git status failed"; return 1; }
  if [ -n "$_rr_tracked" ]; then
    if ! git -C "$_rr_d" diff --binary HEAD >"$_rr_dir/tracked.patch.tmp" 2>/dev/null 9>&- \
      || ! mv -f -- "$_rr_dir/tracked.patch.tmp" "$_rr_dir/tracked.patch" 2>/dev/null 9>&-; then
      rm -f -- "$_rr_dir/tracked.patch.tmp" 2>/dev/null 9>&- || true
      _rr_err="saving tracked diff failed"
      return 1
    fi
    if ! git -C "$_rr_d" diff --cached --quiet HEAD 2>/dev/null 9>&-; then
      if ! git -C "$_rr_d" diff --binary --cached HEAD >"$_rr_dir/staged.patch.tmp" 2>/dev/null 9>&- \
        || ! mv -f -- "$_rr_dir/staged.patch.tmp" "$_rr_dir/staged.patch" 2>/dev/null 9>&-; then
        rm -f -- "$_rr_dir/staged.patch.tmp" 2>/dev/null 9>&- || true
        _rr_err="saving staged diff failed"
        return 1
      fi
    fi
  fi
  _rr_untracked=$(git -C "$_rr_d" -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null 9>&-) \
    || { _rr_err="listing untracked files failed"; return 1; }
  if [ -n "$_rr_untracked" ]; then
    printf "%s\n" "$_rr_untracked" | while IFS= read -r _rr_rel; do
      _rr_rel=${_rr_rel%/}
      [ -n "$_rr_rel" ] || continue
      case "/$_rr_rel/" in
        /\"*|//*|*/../*) exit 1 ;;
      esac
      _rr_src="$_rr_d/$_rr_rel"
      _rr_dst="$_rr_dir/untracked/$_rr_rel"
      _rr_parent=$(dirname "$_rr_dst")
      mkdir -p -- "$_rr_parent" 2>/dev/null || exit 1
      if [ -d "$_rr_src" ] && [ ! -L "$_rr_src" ]; then
        cp -RpP -- "$_rr_src" "$_rr_dst" 2>/dev/null || exit 1
      else
        cp -pP -- "$_rr_src" "$_rr_dst" 2>/dev/null || exit 1
      fi
    done 9>&- || { _rr_err="copying untracked files failed"; return 1; }
  fi
  return 0
}
clean_pull() {
  _cp_d=$1
  _cp_lpid=${2:-}
  _cp_dirty=$(git -C "$_cp_d" status --porcelain 2>/dev/null 9>&-) || fail_repo "$_cp_d" "git status failed"
  _cp_is_state=0
  if [ "${_cp_d%/}" = "${state_dir%/}" ] || [ "${_cp_d%/}" = "$HOME/agent-state" ]; then
    _cp_is_state=1
  fi
  _cp_need_reset=0
  if [ -n "$_cp_dirty" ]; then
    if [ "$_cp_is_state" = 0 ]; then
      _cp_need_reset=1
    else
      _cp_tracked=$(git -C "$_cp_d" status --porcelain --untracked-files=no 2>/dev/null 9>&-) || fail_repo "$_cp_d" "git status failed"
      [ -z "$_cp_tracked" ] || _cp_need_reset=1
    fi
  fi
  git -C "$_cp_d" fetch -q origin 9>&- || fail_repo "$_cp_d" "fetch failed"
  if [ "$_cp_need_reset" = 0 ]; then
    if ! git -C "$_cp_d" merge --ff-only -q origin/main >/dev/null 2>&1 9>&-; then
      if [ -n "$_cp_dirty" ] && [ "$_cp_is_state" = 1 ]; then
        _cp_need_reset=1
      else
        fail_repo "$_cp_d" "not fast-forward (diverged from origin/main)"
      fi
    fi
  fi
  if [ "$_cp_need_reset" = 1 ]; then
    _cp_ahead=$(git -C "$_cp_d" rev-list --count origin/main..HEAD 2>/dev/null 9>&-) || _cp_ahead=1
    [ "${_cp_ahead:-1}" = 0 ] || fail_repo "$_cp_d" "not fast-forward (diverged while dirty)"
    if checkout_held_open "$_cp_d" "$_cp_lpid"; then
      fail_repo "$_cp_d" "is dirty and held open ($_co_reason)"
    fi
    if ignored_collides_with_origin "$_cp_d"; then
      fail_repo "$_cp_d" "is dirty and ignored file collides with origin/main"
    fi
    if ! rescue_dirty_checkout "$_cp_d"; then
      fail_repo "$_cp_d" "dirty rescue failed ($_rr_err)"
    fi
    if [ "$_cp_is_state" = 1 ]; then
      if ! git -C "$_cp_d" clean -fd -q -e usage-gate-pauses.json -e fleet-pull.json -e fleet-config.json -e .sync-ok >/dev/null 2>&1 9>&- \
        || ! git -C "$_cp_d" checkout -f -q main >/dev/null 2>&1 9>&- \
        || ! git -C "$_cp_d" reset -q --hard origin/main >/dev/null 2>&1 9>&-; then
        fail_repo "$_cp_d" "reset to origin/main failed (rescued to $_rr_dir)"
      fi
    else
      if ! git -C "$_cp_d" clean -fd -q >/dev/null 2>&1 9>&- \
        || ! git -C "$_cp_d" checkout -f -q main >/dev/null 2>&1 9>&- \
        || ! git -C "$_cp_d" reset -q --hard origin/main >/dev/null 2>&1 9>&-; then
        fail_repo "$_cp_d" "reset to origin/main failed (rescued to $_rr_dir)"
      fi
    fi
    _cp_behind=$(git -C "$_cp_d" rev-list --count HEAD..origin/main 2>/dev/null 9>&-) || _cp_behind=1
    [ "${_cp_behind:-1}" = 0 ] || fail_repo "$_cp_d" "not fast-forward (still behind origin/main after reset)"
    return 0
  fi
  _cp_behind=$(git -C "$_cp_d" rev-list --count HEAD..origin/main 2>/dev/null 9>&-) || _cp_behind=1
  [ "${_cp_behind:-1}" = 0 ] || fail_repo "$_cp_d" "not fast-forward (still behind origin/main after pull)"
}
locked_pull() {
  if [ ! -d "$1/.git" ] || ! command -v python3 >/dev/null 2>&1; then
    clean_pull "$1" ""
    return 0
  fi
  (
    python3 -c "
import fcntl, os, sys, time
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.time() >= float(sys.argv[1]):
            sys.exit(1)
        time.sleep(0.2)
os.ftruncate(9, 0)
os.lseek(9, 0, os.SEEK_SET)
os.write(9, (str(os.getppid()) + chr(10)).encode())
" "$lock_end" || exit 75
    IFS= read -r _lp_self <"$1/.git/fleet-pull.lock" || _lp_self=""
    clean_pull "$1" "$_lp_self"
  ) 9>"$1/.git/fleet-pull.lock" || exit $?
}
check_remote_repo() { # <path> [required: 1|0]
  _cr_req=${2:-0}
  case "$1" in
    "~") _cr_d=$HOME ;;
    "~/"*) _cr_d=$HOME/${1#"~/"} ;;
    *) _cr_d=$1 ;;
  esac
  _cr_d=${_cr_d%/}
  case "
$checked_repos
" in
    *"
$_cr_d
"*) return 0 ;;
  esac
  if [ ! -e "$_cr_d/.git" ]; then
    if [ "$_cr_req" = 1 ]; then
      fail_repo "$_cr_d" "missing"
    fi
    return 0
  fi
  _cr_b=$(git -C "$_cr_d" branch --show-current 2>/dev/null || true)
  if [ "$_cr_b" != main ]; then
    fail_repo "$_cr_d" "not on main (on ${_cr_b:-detached})"
  fi
  locked_pull "$_cr_d"
  checked_repos="${checked_repos}
${_cr_d}"
}
check_remote_repo_required() {
  check_remote_repo "$1" 1
}
check_remote_repo_required "$HOME/dotfiles"
if [ -f "$HOME/dotfiles/script/setup-orca.sh" ]; then
  bash "$HOME/dotfiles/script/setup-orca.sh" >/dev/null || exit 1
fi
if [ -n "'"$grok_trust"'" ]; then
  bash "$HOME/dotfiles/script/grok-trust.sh" '"$grok_trust"' >/dev/null || exit 1
fi
if [ -e "$state_dir/.git" ]; then
  check_remote_repo "$state_dir" 0
fi
explicit_repo='"$explicit_repo_q"'
env_repo='"$env_remote_repo_q"'
wt_path_arg='"$worktree_path_q"'
if [ -n "$explicit_repo" ]; then
  check_remote_repo_required "$explicit_repo"
elif [ -n "$wt_path_arg" ] && _wt_common=$(git -C "$wt_path_arg" rev-parse --git-common-dir 2>/dev/null) && [ -n "$_wt_common" ]; then
  case "$_wt_common" in
    /*) ;;
    *) _wt_common="$wt_path_arg/$_wt_common" ;;
  esac
  if [ -d "$_wt_common" ]; then
    _wt_common=$(cd "$_wt_common" && pwd -P)
  fi
  check_remote_repo_required "$(dirname "$_wt_common")"
elif [ -n "$env_repo" ]; then
  check_remote_repo_required "$env_repo"
fi
if [ -f "$state_dir/fleet-pull.json" ] && command -v jq >/dev/null 2>&1; then
  for r in $(jq -r "(.repos // [])[]" "$state_dir/fleet-pull.json" 2>/dev/null); do
    check_remote_repo "$r" 0
  done
fi
'
preflight_failed() {
  echo "start-remote-worker: preflight failed on $environment: $1" >&2
  exit 1
}
errors=$(mktemp)
trap 'rm -f "$errors"' EXIT
# A paired host can lose the exit code (#3145), so the command also prints it as a line. The line is built by
# printf so the echoed command never contains it. Runs in the host's login shell: keep it POSIX.
# shellcheck disable=SC2016
report='_sr_rc=$?
case $_sr_rc in 0) _sr_word=ok ;; 75) _sr_word=busy ;; 76) _sr_word=repo-fail ;; 127) _sr_word=cli-missing ;; *) _sr_word=failed ;; esac
printf "%s: preflight-%s\n" start-remote-worker "$_sr_word"
exit $_sr_rc'
result=$("$orca" terminal create "${terminal_args[@]}" --command "cd / >/dev/null 2>&1 || true; (if $probe; then $refresh exit 0; else exit 127; fi)
$report" 2>"$errors") \
  || preflight_failed "$(cat "$errors"; printf '%s' "$result")"
terminal=$(printf '%s' "$result" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["terminal"]["handle"])') \
  || preflight_failed "$result"
result=$("$orca" terminal wait --environment "$environment" --terminal "$terminal" --for exit --timeout-ms 60000 --json)
preflight=0
printf '%s' "$result" | python3 -c '
import json, sys
w = json.load(sys.stdin)["result"]["wait"]
done = w.get("satisfied") is True and w.get("status") == "exited"
lost = "exitCode" in w and w["exitCode"] is None and (w.get("exitCause") or {}).get("reason") == "host_status_unavailable"
if done and lost:
    sys.exit(3)
sys.exit({0: 0, 75: 75, 76: 76}.get(w.get("exitCode"), 1) if done else 1)
' || preflight=$?
read_terminal() {
  "$orca" terminal read --environment "$environment" --terminal "$terminal" --json 2>/dev/null || true
}
read_json=''
if [ "$preflight" -eq 3 ]; then
  read_json=$(read_terminal)
  preflight=0
  printf '%s' "$read_json" | python3 -c '
import json, sys
tail = json.load(sys.stdin)["result"]["terminal"]["tail"]
prefix = "start-remote-worker: preflight-"
words = {l.strip()[len(prefix):] for l in tail if l.strip().startswith(prefix)}
if "busy" in words:
    sys.exit(75)
if "repo-fail" in words:
    sys.exit(76)
sys.exit(0 if words == {"ok"} else 1)
' 2>/dev/null || preflight=$?
fi
if [ "$preflight" -eq 75 ]; then
  "$orca" terminal close --environment "$environment" --terminal "$terminal" --json >/dev/null 2>&1 || true
  echo "start-remote-worker: refused: pull lock busy, another start is refreshing a checkout on $environment" >&2
  exit 4
fi
if [ "$preflight" -ne 0 ]; then
  [ -n "$read_json" ] || read_json=$(read_terminal)
  detail=$(printf '%s' "$read_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tail = (d.get("result") or {}).get("terminal", {}).get("tail") or []
    # Whole messages only: not the echoed command, not the preflight result line.
    lines = [l.strip() for l in tail if l.strip().startswith("start-remote-worker: ")]
    lines = [l for l in lines if not l.startswith("start-remote-worker: preflight-")]
    print("\n".join(lines[-5:]))
except Exception:
    pass
' 2>/dev/null || true)
  "$orca" terminal close --environment "$environment" --terminal "$terminal" --json >/dev/null 2>&1 || true
  if [ "$preflight" -eq 76 ]; then
    if [ -n "$detail" ]; then
      printf '%s\n' "$detail" >&2
    else
      echo "start-remote-worker: refused: required repo check failed on $environment (terminal $terminal)." >&2
    fi
    exit 1
  fi
  [ -z "$detail" ] || printf '%s\n' "$detail" >&2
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
