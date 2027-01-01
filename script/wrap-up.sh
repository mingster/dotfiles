#!/usr/bin/env bash
# Preview finished work cleanup; --apply performs the proposed changes.
# Other modes: --sync-checkouts (the git only sync that opens a daily round),
# --scheduled (one round on this host; the coordinator also moves fleet board cards to Done),
# --daily (once a day: the prune of everything but main, production, staging and active work (#1853), build caches, old logs,
# brew and bun caches, a git gc of every repo Orca lists (#2625), free space before and after),
# --branch (after a merge), --finish-worker (a settled worker).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/app-path.sh disable=SC1091
. "$here/lib/app-path.sh"
# shellcheck source=lib/sync-checkouts.sh disable=SC1091
. "$here/lib/sync-checkouts.sh"
# Runs a command for at most $1 seconds in its own process group, stdin closed; exit 124 on timeout. Stock macOS has no
# timeout command. Perl needs no version manager, and killing the group means a hung child cannot hold a pipe open.
# RUN_LIMITED_MARK names a file the watchdog creates when the limit fires, so a command's own exit 124 can be told apart.
# TERM goes first and is passed down, so a nested call stops its own group; KILL follows after 3 seconds.
run_limited() {
  local t=$1; shift
  perl -e 'use POSIX ":sys_wait_h"; my $t = shift; my $mark = delete $ENV{RUN_LIMITED_MARK}; my $pid = fork(); die "fork: $!" unless defined $pid;
    if (!$pid) { setpgrp(0, 0); open(STDIN, "<", "/dev/null"); exec(@ARGV) or exit 127; }
    sub stop { kill("TERM", -$pid);
      for (1 .. 30) { waitpid($pid, WNOHANG); last unless kill(0, -$pid); select(undef, undef, undef, 0.1); }
      kill("KILL", -$pid); waitpid($pid, 0); exit $_[0]; }
    $SIG{ALRM} = sub { if ($mark) { open(my $m, ">", $mark) or warn "mark: $!"; } stop(124) }; $SIG{TERM} = sub { stop(143) };
    alarm($t); waitpid($pid, 0); my $s = $?;
    exit($s & 127 ? 128 + ($s & 127) : $s >> 8);' "$t" "$@"
}
# run_limited for a caller that acts on "timed out": a command that exits 124 on its own returns 1, so it counts as a failure.
timed() { # <seconds> <command...>
  local rc=0 mark=$tmp/timeout-fired
  guarded_scratch_rm f "$mark"
  RUN_LIMITED_MARK=$mark run_limited "$@" || rc=$?
  if [ "$rc" -eq 124 ] && [ ! -e "$mark" ]; then rc=1; fi
  return "$rc"
}
run() { if [ "$dry" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi; }
real() { if [ -d "$1" ]; then (cd -P "$1" && pwd); else printf '%s\n' "$1"; fi; }
wrap_up_failed=0
daily_repos=()
# Deferred: a time budget ran out or one lookup timed out. The next run retries it, and it does not fail this one (#2586).
defer_item() {
  # A round collects its children's deferrals from this file, for its own line.
  [ -z "${WRAP_UP_ROUND_LEDGER:-}" ] || printf '%s\t%s\n' "$1" "$2" >> "$WRAP_UP_ROUND_LEDGER"
  if [ -n "${deferred_file:-}" ] && [ -f "$deferred_file" ]; then printf '%s\t%s\n' "$1" "$2" >> "$deferred_file"
  else printf '  deferred %s: %s\n' "$1" "$2" >&2; fi
}
# After a failed lookup: deferred when the last bounded call timed out or had no budget left, else a failure.
bounded_rc=0 bounded_skipped=0 bounded_noted=0 inventory_late=0 active_fail=0
lookup_failed() {
  if [ "$bounded_rc" -ne 124 ]; then fail_item "$1" "$2"; return; fi
  case "$1" in worktrees|dispatch\ *) inventory_late=1 ;; esac
  [ "$bounded_noted" -eq 1 ] || defer_item "$1" "$2" # bounded already listed this timeout
}
# After a failed delete: deferred only when the budget was spent and the call never started. A delete that ran stays a failure.
delete_failed() { if [ "$bounded_skipped" -eq 1 ]; then defer_item "$1" "$2"; else fail_item "$1" "$2"; fi; }
fail_item() {
  # sweep-finished-worktrees.sh reports through here: its follow-on of a deferred lookup or a timed out rm is deferred too.
  # The '*' inside the rm message keeps the destructive command lint from reading this pattern as a command.
  case "$1: $2" in
    'finished worktrees: Orca inventory incomplete'*) if [ "$inventory_late" -eq 1 ] && [ "$active_fail" -eq 0 ]; then defer_item "$1" "$2"; return; fi ;;
    'finished worktrees: worktree list unreadable'*|'finished worktree '*': orca worktree '*' failed') if [ "$bounded_rc" -eq 124 ]; then defer_item "$1" "$2"; return; fi ;;
  esac
  if [ -n "${failures_file:-}" ] && [ -f "$failures_file" ]; then
    printf '%s\t%s\n' "$1" "$2" >> "$failures_file"
  else
    printf '  %s: %s\n' "$1" "$2" >&2
    wrap_up_failed=1
  fi
}
# #2898: a read only folder (a node-modules-store clone is 0555) blocks every unlink inside it, so a delete printed tens of
# thousands of "Permission denied" lines and spent the round. Real folders only: a link into the shared store is never
# followed, and a file needs no write bit to be unlinked. Call it only on a worktree that passed every keep check.
dirs_writable() { find "$1" -type d ! -perm -u=rwx -exec chmod u+rwx {} + 2>/dev/null || true; } # <path>
worktree_present_after_remove() { # <path>
  local wt=$1 rwt p
  [ ! -d "$wt" ] || return 0
  rwt=$(real "$wt")
  while IFS= read -r p; do
    if [ "$p" = "$wt" ] || [ "$p" = "$rwt" ] || [ "$(real "$p")" = "$rwt" ]; then
      return 0
    fi
  done < <(git worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  return 1
}

# Orca worker-list rows may name the worktree in .workspace or only in .projection.workspace.id (both "id::path").
jq_worker_row_path_expr() { printf '%s' '((.workspace // .projection.workspace.id // "") | split("::")[1] // "")'; }
# One "dispatch ended" test for every wrap-up and sweep step. Prints jq defs: live_of (the three liveness shapes) and ended.
# A sleeping worker is not ended (it may wait for an ask reply); settled and exited are.
jq_dispatch_ended_def() {
  printf '%s' 'def live_of:
    if (.liveness | type) == "string" then .liveness
    elif (.projection.liveness | type) == "string" then .projection.liveness
    elif (.projection.liveness | type) == "object" then (.projection.liveness.verdict // .projection.liveness.state // "")
    else "" end;
  def ended:
    ((.dispatchStatus // .state // .dispatch.status // "") as $s | ["succeeded","completed","failed","cancelled","released","stopped"] | index($s) != null)
    or .stage == "released" or .terminalState == "released"
    or (live_of == "exited" or live_of == "settled");
  '
}
jq_worker_row_path_finish_expr() { printf '%s' '((.workspace // .worktreeId // .projection.workspace.id // "") | split("::")[1] // "")'; }

# --scheduled: one round on this host. Lock, orca lookup, Orca check, load check, then --apply on every git repo Orca lists.
# A manual run does not take this lock; the guards below recheck before every delete. Always exits 0: a skip is normal, and a
# failure goes to the log and, on two failed rounds in a row, to one GitHub issue. A schedule gives a bare environment, so
# nothing here depends on the login shell. ORCA_CLI_COMMAND stays unset: --apply refuses it as test mode.
round_name=wrap-up-scheduled; round_kind=scheduled
round_log() { printf '%s %s [%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$round_name" "$$" "$*$round_note" >> "$log_file"; }
rotate_log() { if [ -f "$1" ] && [ "$(wc -c < "$1" | tr -d ' ')" -gt 5242880 ]; then mv -f "$1" "$1.1"; fi; } # one copy past 5 MB
guarded_round_rm() { # <rf|f> <path>: only this round's own files, inside the state directory
  case "$2" in "$round_state"/*) ;; *) return 1 ;; esac
  if [ "$1" = rf ]; then rm -rf "$2"; else rm -f "$2"; fi
}
guarded_scratch_rm() { # <rf|f> <path>: only this run's $tmp scratch files
  case "$2" in "$tmp"/*) ;; *) return 1 ;; esac
  if [ "$1" = rf ]; then rm -rf "$2"; else rm -f "$2"; fi
}
# Lock, one per host: a file holding the owner's pid, linked into place so it never exists without it. A holder counts
# only when its pid is alive and still runs a scheduled round. A lock with no readable pid counts as live until it is old
# enough to be stale (an older version made a directory). A takeover goes through a guard file, so two runs that both
# judge a lock stale leave one owner.
lock_pid() { cat "$lock" 2>/dev/null || cat "$lock/pid" 2>/dev/null; }
lock_is_stale() {
  local pid; pid=$(lock_pid)
  case "$pid" in
    ''|*[!0-9]*) [ -n "$(find "$lock" -maxdepth 0 -mmin +"$stale_minutes" 2>/dev/null)" ]; return ;;
  esac
  kill -0 "$pid" 2>/dev/null || return 0
  ! ps -p "$pid" -o command= 2>/dev/null | grep -F wrap-up.sh | grep -Fq -- "--$round_kind"
}
# Link a private file holding this pid to $1; fails when $1 exists (ln would drop the file inside a directory, so check first).
link_pid() {
  local mine="$1.$$"
  [ ! -e "$1" ] && echo "$$" > "$mine" && ln "$mine" "$1" 2>/dev/null; local rc=$?
  guarded_round_rm f "$mine"; return "$rc"
}
take_round_lock() {
  link_pid "$lock" && return 0
  if ! lock_is_stale; then round_log "skip: already running (pid $(lock_pid))"; return 1; fi
  local guard="$lock.takeover" got
  if ! link_pid "$guard"; then
    # A guard whose taker died is cleared once it is old; this round still skips.
    [ -z "$(find "$guard" -maxdepth 0 -mmin +"$stale_minutes" 2>/dev/null)" ] || guarded_round_rm f "$guard"
    round_log 'skip: another run is taking over the lock'; return 1
  fi
  if lock_is_stale; then
    round_note=' (stale lock taken over)'
    guarded_round_rm rf "$lock"
  fi
  link_pid "$lock"; got=$?
  guarded_round_rm f "$guard"
  [ "$got" -eq 0 ] || { round_log 'skip: lost the lock race'; return 1; }
}
release_round_lock() { if [ "$(cat "$lock" 2>/dev/null)" = "$$" ]; then guarded_round_rm f "$lock"; fi; }
# The directory of the orca to use. On one host ~/.orca/cli/bin holds a stale remote CLI that cannot reach the app, so it comes last.
find_orca_dir() {
  local stale="$HOME/.orca/cli/bin" dir list
  list="${WRAP_UP_ORCA_APP_BIN:-$(app_path Orca.app)/Contents/Resources/bin}:$PATH:$HOME/.local/bin:${extra_bin:-}"
  local IFS=:
  for dir in $list; do
    if [ "$dir" != "$stale" ] && [ -x "$dir/orca" ]; then printf '%s\n' "$dir"; return 0; fi
  done
  [ -x "$stale/orca" ] && printf '%s\n' "$stale"
}
read_load() {
  if [ -n "${WRAP_UP_SCHEDULED_LOAD_CMD:-}" ]; then eval "$WRAP_UP_SCHEDULED_LOAD_CMD" 2>/dev/null
  elif [ -r /proc/loadavg ]; then cut -d' ' -f1 /proc/loadavg
  else sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}'; fi
}
read_cores() {
  if [ -n "${WRAP_UP_SCHEDULED_CORES_CMD:-}" ]; then eval "$WRAP_UP_SCHEDULED_CORES_CMD" 2>/dev/null
  else getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null; fi
}
# Failure line, then the streak. The second failed round in a row opens one issue; an open issue with the same title stops a duplicate.
round_failed() {
  local n title repo open tilde='~'
  round_log "round failed: $1"
  n=$(cat "$streak" 2>/dev/null); case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n+1)); echo "$n" > "$streak"
  [ "$n" -ge 2 ] || return 0
  repo=${WRAP_UP_ISSUE_REPO:-} # set by the schedule, never defaulted: this repo is public and the title names the host
  if [ -z "$repo" ]; then round_log 'issue: WRAP_UP_ISSUE_REPO is not set; no issue opened'; return 0; fi
  title="wrap-up: $round_kind rounds failing on $(host_short)"
  if ! open=$(run_limited "$call_timeout" gh issue list --repo "$repo" --state open --search "$title in:title" --limit 100 --json title 2>/dev/null) \
    || ! open=$(printf '%s' "$open" | jq -r --arg t "$title" '[.[] | select(.title == $t)] | length' 2>/dev/null); then
    round_log 'issue: cannot read open issues; retried next failed round'; return 0
  fi
  [ "$open" -eq 0 ] || return 0
  if [ "$(run_limited "$call_timeout" gh repo view "$repo" --json isPrivate --jq .isPrivate 2>/dev/null)" != true ]; then
    round_log "issue: $repo is not private or unreadable; no issue opened"; return 0
  fi
  run_limited "$call_timeout" gh issue create --repo "$repo" --title "$title" \
    --body "Scheduled wrap-up failed $n rounds in a row. Latest: ${1//"$HOME"/$tilde}" >/dev/null 2>&1 \
    || round_log 'issue: could not open the issue; retried next failed round'
}
# "deferred=<n> (<first three>; +<k> more)" for the round line, empty when nothing was deferred.
deferred_note() {
  [ -s "$1" ] || return 0
  awk -F'\t' '{ n++ } n <= 3 { s = s (n > 1 ? "; " : "") $1 ": " $2 } END { printf "deferred=%d (%s%s)", n, s, (n > 3 ? "; +" (n - 3) " more" : "") }' "$1"
}
round_defer() { printf '%s\t%s\n' "$1" "$2" >> "$round_deferred"; }
# A round that ends early still counts an agent-state left behind for two rounds (#2592).
sync_stuck_fail() { [ "$sync_stuck" = 0 ] || round_failed "$sync_deferred"; }
# --daily helpers. One host, once a day: the strict cleanup child per repo, then old logs, package caches and free space.
free_kb() { df -Pk "${WRAP_UP_DAILY_FREE_PATH:-$HOME}" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
kb_gb() { awk -v k="${1:-0}" 'BEGIN { printf "%.1fG", k / 1048576 }'; }
disk_note() { # <free KB before> <free KB after>: a disk that got fuller freed nothing
  local freed=$((${2:-0} - ${1:-0})); [ "$freed" -gt 0 ] || freed=0
  printf 'freed %s (disk free %s -> %s)' "$(kb_gb "$freed")" "$(kb_gb "$1")" "$(kb_gb "$2")"
}
# Free KB on the data volume. macOS / is the sealed system volume, so the probe reads /System/Volumes/Data there (#2585).
probe_free_kb() {
  local p=/
  case "$OSTYPE" in darwin*) [ ! -d /System/Volumes/Data ] || p=/System/Volumes/Data ;; esac
  df -Pk "$p" 2>/dev/null | awk 'NR == 2 { print $4 }'
}
# This round and every child it starts run at low CPU and I/O priority (#2585). The round lowers its own process once, so children inherit it.
lower_priority() {
  case "$OSTYPE" in
    darwin*) renice -n 19 -p $$ >/dev/null 2>&1 && command -v taskpolicy >/dev/null && taskpolicy -b -p $$ ;;
    *) renice -n 19 -p $$ >/dev/null 2>&1 && command -v ionice >/dev/null && ionice -c 3 -p $$ ;;
  esac
}
# #2383: free space on the data volume after the round. Prints the warning only below WRAP_UP_LOW_DISK_GB (default 100); quiet when df is unreadable.
low_disk_note() {
  local t=${WRAP_UP_LOW_DISK_GB:-100} kb
  case "$t" in ''|*[!0-9]*) t=100 ;; esac
  kb=$(probe_free_kb)
  case "$kb" in ''|*[!0-9]*) return 0 ;; esac
  [ "$kb" -lt "$((10#$t * 1048576))" ] || return 0
  printf 'LOW_DISK host=%s free_gb=%s threshold_gb=%s' "$(host_short)" "$((kb / 1048576))" "$t"
}
# One repo child. With tee 1 (a dry run) the listing also reaches the terminal. Prefix assignments reach the child through env.
daily_child() { # <kill limit> <wrap-up> <mode> <repo> <detail> <tee 0|1> [NAME=value...]
  local limit=$1 wu=$2 mode=$3 repo_path=$4 detail=$5 tee_out=$6
  shift 6
  if [ "$tee_out" = 1 ]; then
    run_limited "$limit" env "$@" bash "$wu" "$mode" --repo "$repo_path" 2>&1 | tee -a "$detail"
    return "${PIPESTATUS[0]}"
  fi
  run_limited "$limit" env "$@" bash "$wu" "$mode" --repo "$repo_path" >> "$detail" 2>&1
}
daily_say() { printf '%s\n' "$*" >> "$daily_detail"; if [ "${scheduled_dry:-0}" = 1 ]; then printf '%s\n' "$*"; fi; return 0; }
# Old logs only: macOS app logs and crash reports, rotated Orca logs, untracked agent-state logs (all older than
# WRAP_UP_DAILY_LOG_DAYS, default 7; branch-prune restore logs after 14 days, since they are the only record of a pruned sha), and any *.log over WRAP_UP_DAILY_BIG_LOG_KB (default 100 MB) under the Orca workspaces
# that nothing wrote in the last WRAP_UP_DAILY_RECENT_MIN minutes. Never a symlink, never a live (unrotated) Orca log.
daily_log_candidates() {
  local days=${WRAP_UP_DAILY_LOG_DAYS:-7} big=${WRAP_UP_DAILY_BIG_LOG_KB:-102400} recent=${WRAP_UP_DAILY_RECENT_MIN:-180}
  local state=${AGENT_STATE_DIR:-$HOME/agent-state} ws=${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces} f
  [ ! -d "$HOME/Library/Logs" ] || find "$HOME/Library/Logs" -type f \( -name '*.log' -o -name '*.log.*' -o -name '*.ips' \) -mtime +"$days" -print 2>/dev/null
  [ ! -d "$HOME/.orca/logs" ] || find "$HOME/.orca/logs" -type f -name '*.log.[0-9]*' -mtime +"$days" -print 2>/dev/null
  if [ -d "$state" ]; then
    while IFS= read -r f; do
      git -C "$state" ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || printf '%s\n' "$f"
    done < <(find "$state" -name .git -prune -o -path "$state/branch-prune" -prune -o -type f -name '*.log' -mtime +"$days" -print 2>/dev/null
      [ ! -d "$state/branch-prune" ] || find "$state/branch-prune" -type f -name '*.log' -mtime +14 -print 2>/dev/null)
  fi
  [ ! -d "$ws" ] || find "$ws" \( -name node_modules -o -name .git \) -prune -o -type f -name '*.log' -size +"${big}"k -mmin +"$recent" -print 2>/dev/null
}
guarded_daily_log_rm() { # <path>: a regular file under one of the four log roots, never a symlink or a directory
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  case "$1" in
    "$HOME/Library/Logs/"*|"$HOME/.orca/logs/"*|"${AGENT_STATE_DIR:-$HOME/agent-state}/"*|"${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces}/"*) ;;
    *) return 1 ;;
  esac
  rm -f -- "$1"
}
# #3109: validate WRAP_UP_STATE_TTL_DAYS at the CLI boundary before any directory is created or read.
validate_state_ttl() {
  local ttl=${WRAP_UP_STATE_TTL_DAYS-14} norm
  case "$ttl" in
    ''|*[!0-9]*)
      echo "wrap-up: WRAP_UP_STATE_TTL_DAYS must be an integer between 1 and 3650 (got: $ttl)" >&2
      return 2 ;;
  esac
  norm=$ttl
  while [ "${#norm}" -gt 1 ] && [ "${norm#0}" != "$norm" ]; do norm=${norm#0}; done
  if [ "${#norm}" -gt 4 ] || [ "$((10#$norm))" -lt 1 ] || [ "$((10#$norm))" -gt 3650 ]; then
    echo "wrap-up: WRAP_UP_STATE_TTL_DAYS must be an integer between 1 and 3650 (got: $ttl)" >&2
    return 2
  fi
  return 0
}
# Explicit dump/log allowlist for ~/.local/state/agent-team/ (#3109).
# Unknown files, rescued backups, scripts, and state JSON files are never matched.
is_agent_team_dump_file() { # <file_path>
  local base=${1##*/}
  case "$base" in
    worktree-removals.log|worktree-removals.log.*) return 1 ;;
    *.log|*.log.*|*.dump|*.dump.*|*.out|*.err|fleet-watch*.bak-*|fleet-health*.bak-*|debug-dump-*)
      return 0 ;;
  esac
  return 1
}
# Protected config, telemetry, rescued agent-state backups, recovery logs, and wrap-up state files
# that daily TTL pruning never touches, regardless of age (#3109).
is_protected_state_path() { # <root_dir> <file_path>
  local root=${1%/} path=$2 rel base
  rel=${path#"$root"/}
  base=${path##*/}
  case "$rel" in
    usage-gate|usage-gate/*|agent-state-*|startup-locks|startup-locks/*|self-regression-briefs|self-regression-briefs/*)
      return 0 ;;
  esac
  case "$base" in
    fleet-watch*.json|fleet-health*.json|fleet-load.sh|elon-wait.sh|elon-waiter.json|elon-open-work.md|elon-owner-asks.md|answered-asks.txt|worktree-removals.log|worktree-removals.log.*|host-telemetry.json|support-bot-health-state.json|usage-gate-runtime-pauses.json|self-regression-daily.md|wrap-up-*|weekly-cache-clean.*|weekly-cache-clean-*.stamp|*.lock)
      return 0 ;;
  esac
  return 1
}
# True only for a regular, non-symlink file canonically inside a non-symlink allowlisted root, and not protected (#3109).
# When require_dump_allowlist is 1 (used for ~/.local/state/agent-team/), the file must also match is_agent_team_dump_file.
state_file_allowed() { # <root_dir> <file_path> [real_root] [require_dump_allowlist]
  local root=${1%/} file=$2 real_root=${3:-} require_dump=${4:-0} parent real_parent
  [ -n "$root" ] && [ "$root" != / ] && [ -d "$root" ] && [ ! -L "$root" ] || return 1
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  case "$file" in "$root"/*) ;; *) return 1 ;; esac
  ! is_protected_state_path "$root" "$file" || return 1
  if [ "$require_dump" = 1 ]; then
    is_agent_team_dump_file "$file" || return 1
  fi
  parent=${file%/*}
  if [ "$parent" != "$root" ]; then
    [ -n "$real_root" ] || real_root=$(real "$root")
    real_parent=$(real "$parent")
    case "$real_parent/" in "$real_root"/*) ;; *) return 1 ;; esac
  fi
  return 0
}
guarded_state_file_rm() { # <root_dir> <file_path> [real_root] [require_dump_allowlist]
  state_file_allowed "$1" "$2" "${3:-}" "${4:-0}" || return 1
  rm -f -- "$2"
}
# Prune expired regular files in the 5 allowlisted agent-team state directories (#3109).
# Sets state_ttl_n, state_ttl_kb, and state_ttl_fail.
daily_state_ttl_prune() { # <limit_seconds>
  local limit=$1 ttl ttl_min claude_state ws_root agent_team_state dir real_root files f kb rc step_limit deadline
  local require_dump find_err find_msg rm_err rm_rc
  state_ttl_n=0; state_ttl_kb=0; state_ttl_fail=''
  if [ "$limit" -lt 10 ]; then
    daily_say 'Skip state TTL prune: round budget spent'
    round_defer 'state TTL prune' 'round budget spent'
    return 0
  fi
  ttl=$((10#${WRAP_UP_STATE_TTL_DAYS-14}))
  ttl_min=$((ttl * 1440))
  claude_state=${WRAP_UP_CLAUDE_STATE_DIR:-$HOME/.claude/state}
  ws_root=${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces}
  agent_team_state=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
  agent_team_state=${agent_team_state%/}
  if [ -n "${round_state:-}" ] && [ -d "$round_state" ]; then
    find_err="$round_state/$round_name.state-ttl-find.err"
  else
    find_err=/dev/null
  fi
  deadline=$((SECONDS + limit))
  for dir in \
    "$claude_state/worker-budget" \
    "$claude_state/strikes" \
    "$claude_state/briefs" \
    "$ws_root/_ref/elon-briefs" \
    "$agent_team_state"; do
    dir=${dir%/}
    { [ -n "$dir" ] && [ "$dir" != / ] && [ -d "$dir" ] && [ ! -L "$dir" ]; } || continue
    step_limit=$((deadline - SECONDS))
    if [ "$step_limit" -lt 1 ]; then
      daily_say "Skip state TTL prune ($dir): round budget spent"
      round_defer 'state TTL prune' 'round budget spent'
      break
    fi
    require_dump=0
    [ "$dir" != "$agent_team_state" ] || require_dump=1
    real_root=$(real "$dir")
    rc=0
    if [ "$require_dump" = 1 ]; then
      files=$(run_limited "$step_limit" find "$dir" \
        \( -path "$dir/usage-gate" -o -path "$dir/agent-state-*" -o -path "$dir/startup-locks" -o -path "$dir/self-regression-briefs" \) -prune \
        -o -type f -mmin +"$ttl_min" -print 2>"$find_err") || rc=$?
    else
      files=$(run_limited "$step_limit" find "$dir" \
        -path "$dir/usage-gate" -prune \
        -o -type f -mmin +"$ttl_min" -print 2>"$find_err") || rc=$?
    fi
    if [ "$rc" -eq 124 ]; then
      daily_say "state TTL prune ($dir): search timed out after ${step_limit}s"
      round_defer 'state TTL prune' 'timed out'
    elif [ "$rc" -ne 0 ]; then
      find_msg=''
      [ "$find_err" = /dev/null ] || [ ! -s "$find_err" ] || find_msg=$(tr '\n' ' ' < "$find_err")
      daily_say "state TTL prune ($dir): find exit $rc${find_msg:+: $find_msg}"
      state_ttl_fail="${state_ttl_fail:+$state_ttl_fail, }state TTL find $dir exit $rc"
    fi
    [ "$find_err" = /dev/null ] || guarded_round_rm f "$find_err"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      state_file_allowed "$dir" "$f" "$real_root" "$require_dump" || continue
      kb=$(du -k -- "$f" 2>/dev/null | cut -f1); kb=${kb:-0}
      if [ "${scheduled_dry:-0}" = 1 ]; then
        daily_say "[dry-run] Remove stale state file $f ($kb KB)"
        state_ttl_n=$((state_ttl_n+1)); state_ttl_kb=$((state_ttl_kb+kb))
      else
        rm_err=''; rm_rc=0
        rm_err=$(guarded_state_file_rm "$dir" "$f" "$real_root" "$require_dump" 2>&1) || rm_rc=$?
        if [ "$rm_rc" -eq 0 ]; then
          daily_say "Remove stale state file $f ($kb KB)"
          state_ttl_n=$((state_ttl_n+1)); state_ttl_kb=$((state_ttl_kb+kb))
        else
          rm_err=${rm_err//$'\n'/ }
          daily_say "Failed to remove stale state file $f (exit $rm_rc${rm_err:+: $rm_err})"
          state_ttl_fail="${state_ttl_fail:+$state_ttl_fail, }state TTL remove $f exit $rm_rc"
        fi
      fi
    done <<< "$files"
  done
}
# Known muggle scratch folder path patterns eligible for idle sidebar hiding (#3109, #3154).
is_muggle_scratch_path() { # <path>
  case "${1%/}" in
    .cache/agent-team/walks/slot-*|*/.cache/agent-team/walks/slot-*|\
    .cache/agent-team/walks/walk-*|*/.cache/agent-team/walks/walk-*|\
    agent-team/walks/slot-*|*/agent-team/walks/slot-*|\
    muggle/walk-*|*/muggle/walk-*|\
    muggle-scratch*|*/muggle-scratch*|\
    muggle-web-*|*/muggle-web-*|\
    muggle-delta-*|*/muggle-delta-*|\
    muggle-ios-*|*/muggle-ios-*)
      return 0 ;;
  esac
  return 1
}
# Hide idle Orca folder repos matching known muggle scratch paths when they have zero active terminals (#3109).
# Sets muggle_hidden and muggle_fail.
daily_muggle_folder_hide() { # <limit_seconds> <repo_list_json>
  local limit=$1 repos_json=$2 deadline t rc terms_json rid rpath rpath_norm rreal active_terms selector hide_out entry
  local candidates=()
  muggle_hidden=0; muggle_fail=''
  [ -n "$repos_json" ] || return 0
  while IFS=$'\t' read -r rid rpath; do
    [ -n "$rpath" ] || continue
    is_muggle_scratch_path "$rpath" || continue
    candidates+=("${rid}"$'\t'"${rpath}")
  done < <(printf '%s' "$repos_json" | jq -r '
    .result.repos[]?
    | select(.kind == "folder")
    | select((.hiddenAt // null) == null)
    | [(.id // ""), (.path // "")] | @tsv' 2>/dev/null)
  [ "${#candidates[@]}" -gt 0 ] || return 0
  if [ "$limit" -lt 10 ]; then
    daily_say 'Skip muggle folder hide: round budget spent'
    round_defer 'muggle folder hide' 'round budget spent'
    return 0
  fi
  deadline=$((SECONDS + limit))
  t=$((deadline - SECONDS)); [ "$t" -le "$call_timeout" ] || t=$call_timeout
  rc=0
  terms_json=$(run_limited "$t" orca terminal list --json 2>> "$daily_detail") || rc=$?
  if [ "$rc" -eq 124 ]; then
    daily_say 'Skip muggle folder hide: terminal list timed out'
    round_defer 'muggle folder hide' 'terminal list timed out'
    return 0
  fi
  if [ "$rc" -ne 0 ] || ! printf '%s' "$terms_json" | jq -e '.ok != false and (.result.terminals | type == "array") and (.result.truncated != true)' >/dev/null 2>&1; then
    daily_say 'Skip muggle folder hide: terminal inventory incomplete'
    return 0
  fi
  for entry in "${candidates[@]}"; do
    rid=${entry%%$'\t'*}
    rpath=${entry#*$'\t'}
    rpath_norm=${rpath%/}
    rreal=$(real "$rpath_norm")
    active_terms=$(printf '%s' "$terms_json" | jq -r --arg id "$rid" --arg p "$rpath_norm" --arg rp "$rreal" '
      [ .result.terminals[]?
        | select((.verdict // "") != "exited" and (.state // "") != "exited")
        | select(
            ($id != "" and (
              (.repoId // "") == $id
              or (.worktreeId // "") == ("folder:" + $id)
              or ((.worktreeId // "") | startswith($id + "::"))
              or ((.ptyId // "") | startswith("folder:" + $id + "@@"))
              or ((.ptyId // "") | startswith($id + "::"))
            ))
            or ($p != "" and (
              (.worktreePath // "") == $p or ((.worktreePath // "") | startswith($p + "/"))
              or (.cwd // "") == $p or ((.cwd // "") | startswith($p + "/"))
              or (.path // "") == $p or ((.path // "") | startswith($p + "/"))
            ))
            or ($rp != "" and $rp != $p and (
              (.worktreePath // "") == $rp or ((.worktreePath // "") | startswith($rp + "/"))
              or (.cwd // "") == $rp or ((.cwd // "") | startswith($rp + "/"))
              or (.path // "") == $rp or ((.path // "") | startswith($rp + "/"))
            ))
          )
      ] | length' 2>/dev/null) || active_terms=''
    if [ "$active_terms" != 0 ]; then
      daily_say "Keep muggle folder $rpath (active terminals: ${active_terms:-unknown})"
      continue
    fi
    if [ -n "$rid" ]; then selector="id:$rid"; else selector="path:$rpath"; fi
    if [ "${scheduled_dry:-0}" = 1 ]; then
      daily_say "[dry-run] Hide muggle folder $rpath (orca repo hide --repo $selector --json)"
      muggle_hidden=$((muggle_hidden+1))
      continue
    fi
    t=$((deadline - SECONDS)); [ "$t" -le "$call_timeout" ] || t=$call_timeout
    if [ "$t" -lt 1 ]; then
      daily_say "Skip muggle folder hide $rpath: round budget spent"
      round_defer 'muggle folder hide' 'round budget spent'
      break
    fi
    daily_say "Hide muggle folder $rpath ($selector)"
    rc=0
    hide_out=$(run_limited "$t" orca repo hide --repo "$selector" --json 2>&1) || rc=$?
    [ -z "$hide_out" ] || printf '%s\n' "$hide_out" >> "$daily_detail"
    if [ "$rc" -eq 0 ] && [ "$(printf '%s' "$hide_out" | jq -r 'if type == "object" and has("ok") then .ok else true end' 2>/dev/null || echo true)" = false ]; then
      rc=1
    fi
    if [ "$rc" -eq 0 ]; then
      muggle_hidden=$((muggle_hidden+1))
    elif [ "$rc" -eq 124 ]; then
      round_defer "hide muggle folder $rpath" 'timed out'
    else
      muggle_fail="${muggle_fail:+$muggle_fail, }orca repo hide $selector exit $rc"
    fi
  done
}
# Sets limit for one daily_extras step, at most WRAP_UP_DAILY_TOOL_TIMEOUT. Each later step keeps WRAP_UP_DAILY_STEP_RESERVE
# seconds, so one slow cleaner cannot spend the host budget; a tight budget still offers 10 s. <later steps>
extras_limit() {
  local now=$((left - (SECONDS - t0) - 10))
  limit=$((now - $1 * ${WRAP_UP_DAILY_STEP_RESERVE:-15}))
  [ "$limit" -ge 10 ] || limit=$((now < 10 ? now : 10))
  [ "$limit" -le "${WRAP_UP_DAILY_TOOL_TIMEOUT:-120}" ] || limit=${WRAP_UP_DAILY_TOOL_TIMEOUT:-120}
}
# The node-modules-store prune at the start of a daily round. What its limit cuts off waits for the weekly cleanup at the end
# of the round, which runs the same prune. A link or an unreadable list it refuses (2) is named in the detail log.
daily_store_prune() {
  local mode=--apply out rc=0 line
  [ -d "${NODE_MODULES_STORE:-$HOME/.node-modules-store}" ] || return 0
  [ "${scheduled_dry:-0}" != 1 ] || mode=--dry-run
  daily_detail=$detail_file
  # shellcheck disable=SC2016 # $1 and $2 belong to the child
  out=$(run_limited "${WRAP_UP_STORE_PRUNE_LIMIT:-60}" bash -c '. "$1"; nm_store_prune "$2"' _ \
    "$here/lib/node-modules-store.sh" "$mode" 2>&1) || rc=$?
  while IFS= read -r line; do [ -z "$line" ] || daily_say "store: $line"; done <<< "$out"
  case "$rc" in
    0|2) ;;
    124) round_defer 'store prune' 'timed out' ;;
    *) round_log "node-modules-store prune exit $rc" ;; # logged only, like the same prune in the weekly cleanup
  esac
}
# #3133, #3288: prune ephemeral scratch entries under ~/.cache/agent-team/ (older than WRAP_UP_DAILY_SCRATCH_DAYS, default 7),
# ~/.node-modules-store/retired/ (older than WRAP_UP_DAILY_RETIRED_DAYS, default 7), and allowlisted agent/browser/gradle
# cache dirs. Skips symlinks, recent files, active locks/PIDs, protected paths, and entries held open by running processes.
scratch_ttl_days() { # <value> <default>
  case "$1" in ''|0*|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}
scratch_lsof_init() {
  if [ -z "${lsof_bin+x}" ]; then
    lsof_bin=${WRAP_UP_LSOF:-${NM_STORE_LSOF:-lsof}}
    if [ -z "${WRAP_UP_LSOF:-}${NM_STORE_LSOF:-}" ] && ! command -v "$lsof_bin" >/dev/null 2>&1 && [ -x /usr/sbin/lsof ]; then
      lsof_bin=/usr/sbin/lsof
    fi
  fi
  : "${open:=}" "${listed:=}"
}
scratch_validate_root() { # <root>: 0 when real dir under $HOME, 3 when absent/non-dir, 2 when refused
  local root=${1%/} link
  [ -e "$root" ] || [ -L "$root" ] || return 3
  case "$root/" in
    */../*|*/./*|*//*) echo "Skip $root: not a plain path"; return 2 ;;
    "${HOME%/}"/?*) ;;
    *) echo "Skip $root: not under $HOME"; return 2 ;;
  esac
  if link=$(scratch_path_link "$root"); then echo "Skip $root: $link is a link"; return 2; fi
  [ -d "$root" ] || return 3
  return 0
}
scratch_open_under() { # <real_root> <lsof -Fn output>
  [ -n "$2" ] || return 0
  awk -v r="$1" 'substr($0, 1, 1) == "n" { p = substr($0, 2); if (p == r || index(p, r "/") == 1) print }' <<< "$2"
}
scratch_load_open_arr() { # <real_root> <lsof -Fn output>: populates caller's dir_open_arr (paths without leading 'n')
  local line
  dir_open_arr=()
  [ -n "$2" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] && dir_open_arr+=("$line")
  done < <(awk -v r="$1" 'substr($0, 1, 1) == "n" { p = substr($0, 2); if (p == r || index(p, r "/") == 1) print p }' <<< "$2")
}
scratch_in_open_arr() { # <real_path> (reads caller's dir_open_arr): 0 when in use
  local target=$1 p
  for p in ${dir_open_arr[@]+"${dir_open_arr[@]}"}; do
    case "$p" in "$target"|"$target"/*) return 0 ;; esac
  done
  return 1
}
scratch_db_companion_active() { # <item> <real_dir> <days> (reads caller's dir_open_arr): 0 when a SQLite .db/-wal/-shm companion is recent or open
  local item=$1 rdir=$2 days=$3 wal main_db
  case "$item" in
    *.db)
      for wal in "${item}-wal" "${item}-shm"; do
        if [ -e "$wal" ] && { ! scratch_entry_older "$wal" "$days" || scratch_in_open_arr "$rdir/${wal##*/}"; }; then
          return 0
        fi
      done ;;
    *.db-wal|*.db-shm)
      main_db=${item%-wal}; main_db=${main_db%-shm}
      if [ -e "$main_db" ] && { ! scratch_entry_older "$main_db" "$days" || scratch_in_open_arr "$rdir/${main_db##*/}"; }; then
        return 0
      fi ;;
  esac
  return 1
}
scratch_scan_aged_dirs() { # <root> <mins> <check_locks:0|1> <dir...>: sets skip_dirs_set and skip_dirs_ok (0|1)
  local root=${1%/} mins=$2 check_locks=$3
  shift 3
  local i=0 n=$# chunk=() path rel child base rc=0 chunk_rc
  skip_dirs_set=$'\n'
  skip_dirs_ok=1
  [ "$n" -gt 0 ] || return 0
  while [ "$i" -lt "$n" ]; do
    chunk=("${@:$((i + 1)):200}")
    i=$((i + 200))
    chunk_rc=1
    if [ "$check_locks" = 1 ]; then
      while IFS= read -r -d '' path; do
        case "$path" in
          __FIND_RC__=*) chunk_rc=${path#__FIND_RC__=}; continue ;;
        esac
        rel=${path#"$root"/}
        child=${rel%%/*}
        case "$skip_dirs_set" in *$'\n'"$child"$'\n'*) continue ;; esac
        base=${path##*/}
        case "$base" in
          *.lock|.lock|*.pid|.lock-*|SingletonLock)
            if [ -n "$(find "$path" -maxdepth 0 ! -mmin "+$mins" 2>/dev/null)" ] \
              || { ! scratch_is_pkg_lockfile "$base" && scratch_lock_file_active "$path"; }; then
              skip_dirs_set+="$child"$'\n'
            fi ;;
          *)
            skip_dirs_set+="$child"$'\n' ;;
        esac
      done < <({ find "${chunk[@]}" -mindepth 1 \( ! -mmin "+$mins" -o -type f \( -name '*.lock' -o -name '.lock' -o -name '*.pid' \) -o -type d -name '.lock-*' -o -type l -name 'SingletonLock' \) -print0 2>/dev/null; printf '__FIND_RC__=%d\0' "$?"; })
    else
      while IFS= read -r -d '' path; do
        case "$path" in
          __FIND_RC__=*) chunk_rc=${path#__FIND_RC__=}; continue ;;
        esac
        rel=${path#"$root"/}
        child=${rel%%/*}
        case "$skip_dirs_set" in *$'\n'"$child"$'\n'*) continue ;; esac
        skip_dirs_set+="$child"$'\n'
      done < <({ find "${chunk[@]}" -mindepth 1 ! -mmin "+$mins" -print0 2>/dev/null; printf '__FIND_RC__=%d\0' "$?"; })
    fi
    [ "$chunk_rc" -eq 0 ] || rc=1
  done
  [ "$rc" -eq 0 ] || skip_dirs_ok=0
  return 0
}
scratch_path_link() { # <path under $HOME>: prints the first symlink among $HOME, each folder down, and the path
  local cur=${HOME%/} rel=${1#"${HOME%/}"/}
  while :; do
    [ ! -L "$cur" ] || { printf '%s\n' "$cur"; return 0; }
    [ -n "$rel" ] || return 1
    cur=$cur/${rel%%/*}
    case "$rel" in */*) rel=${rel#*/} ;; *) rel= ;; esac
  done
}
scratch_pid_live() { # <pid>
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null
}
scratch_is_pkg_lockfile() { # <basename>: package manager lockfiles are not active runtime locks
  case "$1" in
    bun.lock|yarn.lock|composer.lock|Cargo.lock|Gemfile.lock|uv.lock|poetry.lock|flake.lock|Podfile.lock|mix.lock|pubspec.lock) return 0 ;;
  esac
  return 1
}
scratch_lock_file_active() { # <file, dir, or symlink>: 0 when active lock, 1 when dead/stale
  local base=${1##*/} target pid
  if [ "$base" = SingletonLock ] && [ -L "$1" ]; then
    target=$(readlink "$1" 2>/dev/null) || return 0
    pid=${target##*-}
    scratch_pid_live "$pid" && return 0
    return 1
  fi
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    case "$base" in
      .lock-*)
        [ -f "$1/pid" ] || return 1
        pid=$(head -n 1 "$1/pid" 2>/dev/null | tr -d '[:space:]') || pid=
        scratch_pid_live "$pid" && return 0
        return 1
        ;;
    esac
    return 1 # unrelated directory (e.g. a package folder) is not a runtime lock
  fi
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    scratch_is_pkg_lockfile "$base" && return 1
    pid=$(head -n 1 "$1" 2>/dev/null | tr -d '[:space:]') || pid=
    case "$pid" in
      ''|*[!0-9]*) return 0 ;; # non-numeric or empty lock file: treat as active
      *) scratch_pid_live "$pid" && return 0; return 1 ;;
    esac
  fi
  return 0
}
scratch_lock_active() { # <entry>: 0 when entry is an active lock or contains one
  local base=${1##*/} f
  case "$base" in
    *.lock|.lock|.lock-*|*.pid|SingletonLock)
      scratch_is_pkg_lockfile "$base" && return 1
      scratch_lock_file_active "$1" && return 0
      return 1
      ;;
  esac
  if [ -d "$1" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if scratch_lock_file_active "$f"; then return 0; fi
    done < <(find "$1" -name node_modules -prune -o \( -type f \( -name '*.lock' -o -name '.lock' -o -name '*.pid' \) -o -type d -name '.lock-*' -o -type l -name 'SingletonLock' \) -print 2>/dev/null)
  fi
  return 1
}
scratch_entry_older() { # <path> <days>: true when entry and everything inside are strictly older than <days> days
  local mins=$(( $2 * 1440 )) recent rc=0
  [ -n "$(find "$1" -maxdepth 0 -mmin "+$mins" 2>/dev/null)" ] || return 1
  if [ -d "$1" ]; then
    recent=$(find "$1" ! -mmin "+$mins" -print -quit 2>/dev/null) || rc=$?
    [ "$rc" -eq 0 ] && [ -z "$recent" ] || return 1
  fi
  return 0
}
scratch_in_use() { # <entry> <lsof -Fn output>
  local real d
  if [ -d "$1" ]; then
    real=$(cd -P "$1" 2>/dev/null && pwd -P) || real=$1
  else
    d=$(cd -P "$(dirname "$1")" 2>/dev/null && pwd -P) || d=$(dirname "$1")
    real="$d/${1##*/}"
  fi
  awk -v d="$real" 'substr($0, 1, 1) == "n" { p = substr($0, 2); if (p == d || index(p, d "/") == 1) { f = 1; exit } } END { exit !f }' <<< "$2"
}
guarded_scratch_entry_rm() { # <path> <root>: strictly inside <root>, never a symlink or traversal path
  local target=$1 root=${2%/}
  [ ! -L "$target" ] || return 1
  case "$target/" in
    */../*|*/./*|*//*) return 1 ;;
    "$root"/?*) ;;
    *) return 1 ;;
  esac
  [ ! -d "$target" ] || chmod -R u+w -- "$target" 2>/dev/null || true
  rm -rf -- "$target"
}
daily_scratch_prune_item() { # <item> <root> <days> <dry> <check_locks> (uses caller's lsof_bin, open, listed, refused, failed)
  local item=$1 root=$2 days=$3 dry=$4 check_locks=$5 rc=0
  [ -e "$item" ] || [ -L "$item" ] || return 0
  if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; return 0; fi
  scratch_entry_older "$item" "$days" || return 0
  if [ "$check_locks" = 1 ] && scratch_lock_active "$item"; then echo "skip $item (active lock)"; return 0; fi
  if [ -n "$lsof_bin" ] && command -v "$lsof_bin" >/dev/null 2>&1; then
    if [ -z "$listed" ]; then
      if open=$("$lsof_bin" -nP -Fn 2>/dev/null) && [ -n "$open" ]; then listed=1; else listed=0; fi
    fi
    if [ "$listed" = 0 ]; then echo "skip $item (cannot list open files)"; refused=1; return 0; fi
    if scratch_in_use "$item" "$open"; then echo "skip $item (in use)"; return 0; fi
  fi
  if [ "$dry" = 1 ]; then echo "would remove $item"; return 0; fi
  guarded_scratch_entry_rm "$item" "$root" || rc=$?
  if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
}
# #3154: treat ~/.cache/agent-team/walks/ as a container: keep walks/, archive/, slot-*/, and slot-*/.claude/,
# while pruning expired items (>7d default) inside walks/archive/, expired non-.claude entries inside walks/slot-*/, and loose files.
daily_scratch_prune_walks() { # <walks_dir> <root> <days> <dry> <check_locks> (uses caller's lsof_bin, open, listed, refused, failed)
  local walks=$1 root=$2 days=$3 dry=$4 check_locks=$5 entry base child cbase
  for entry in "$walks"/* "$walks"/.[!.]*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    if [ -L "$entry" ]; then echo "skip $entry (symlink)"; refused=1; continue; fi
    base=${entry##*/}
    if [ -d "$entry" ]; then
      case "$base" in
        archive)
          for child in "$entry"/* "$entry"/.[!.]*; do
            daily_scratch_prune_item "$child" "$root" "$days" "$dry" "$check_locks"
          done
          continue
          ;;
        slot-*)
          for child in "$entry"/* "$entry"/.[!.]*; do
            [ -e "$child" ] || [ -L "$child" ] || continue
            cbase=${child##*/}
            [ "$cbase" != .claude ] || continue
            daily_scratch_prune_item "$child" "$root" "$days" "$dry" "$check_locks"
          done
          continue
          ;;
      esac
    fi
    daily_scratch_prune_item "$entry" "$root" "$days" "$dry" "$check_locks"
  done
}
daily_scratch_prune_dir() { # <dry:0|1> <root> <days> <skip_containers:0|1>
  local dry=$1 root=${2%/} days=$3 skip_containers=$4 path item base failed=0 refused=0 vrc=0
  local check_locks=$skip_containers
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  for path in "$root"/* "$root"/.[!.]*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    base=${path##*/}
    if [ "$skip_containers" = 1 ]; then
      case "$base" in approval-keychain|approval-keychain.sha256) continue ;; esac
      if [ -d "$path" ] && [ ! -L "$path" ]; then
        case "$base" in
          briefs|profiles|screenshots|qa|tmp)
            for item in "$path"/* "$path"/.[!.]*; do
              daily_scratch_prune_item "$item" "$root" "$days" "$dry" "$check_locks"
            done
            continue
            ;;
          walks)
            daily_scratch_prune_walks "$path" "$root" "$days" "$dry" "$check_locks"
            continue
            ;;
        esac
      fi
    fi
    daily_scratch_prune_item "$path" "$root" "$days" "$dry" "$check_locks"
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3152: shared lsof loader and legacy ~/.claude/state/screenshots/ + Claude transcript pruning.
scratch_require_lsof() { # (uses caller's lsof_bin, open, listed): 0 when open list loaded, 1 when unavailable
  if [ -z "$listed" ]; then
    if [ -n "$lsof_bin" ] && command -v "$lsof_bin" >/dev/null 2>&1 \
      && open=$("$lsof_bin" -nP -Fn 2>/dev/null) && [ -n "$open" ]; then
      listed=1
    else
      listed=0
    fi
  fi
  [ "$listed" = 1 ]
}
scratch_refresh_lsof() { # refresh lsof snapshot for steps sensitive to mid-run launches (browser profiles, Gradle)
  listed=''
  scratch_require_lsof
}
scratch_dir_has_direct_lock() { # <dir>: 0 when <dir> directly holds an active runtime lock
  local dir=$1 f base
  for f in "$dir"/*.lock "$dir"/.lock "$dir"/.lock-* "$dir"/*.pid "$dir"/SingletonLock; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    base=${f##*/}
    scratch_is_pkg_lockfile "$base" && continue
    scratch_lock_file_active "$f" && return 0
  done
  return 1
}
guarded_scratch_rmdir() { # <dir> <root>: remove empty dir strictly inside <root>, never a symlink or traversal path
  local target=$1 root=${2%/}
  [ -d "$target" ] && [ ! -L "$target" ] || return 1
  case "$target/" in
    */../*|*/./*|*//*) return 1 ;;
    "$root"/?*) ;;
    *) return 1 ;;
  esac
  rmdir -- "$target"
}
daily_scratch_prune_legacy_node() { # <item> <root> <days> <dry> (uses caller's lsof_bin, open, listed, refused, failed, removed)
  local item=$1 root=$2 days=$3 dry=$4 child before_removed rc=0
  [ -e "$item" ] || [ -L "$item" ] || return 0
  if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; return 0; fi
  if [ ! -d "$item" ]; then
    scratch_entry_older "$item" "$days" || return 0
    if scratch_lock_active "$item"; then echo "skip $item (active lock)"; return 0; fi
    if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; return 0; fi
    if scratch_in_use "$item" "$open"; then echo "skip $item (in use)"; return 0; fi
    if [ "$dry" = 1 ]; then echo "would remove $item"; return 0; fi
    guarded_scratch_entry_rm "$item" "$root" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $item"; removed=$((removed + 1)); else echo "could not remove $item"; failed=1; fi
    return 0
  fi
  if [ ! -r "$item" ] || [ ! -x "$item" ]; then echo "skip $item (unreadable)"; refused=1; return 0; fi
  if scratch_dir_has_direct_lock "$item"; then echo "skip $item (active lock)"; return 0; fi
  if scratch_entry_older "$item" "$days" && ! scratch_lock_active "$item" && [ -z "$(find "$item" -type l -print -quit 2>/dev/null)" ]; then
    if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; return 0; fi
    if ! scratch_in_use "$item" "$open"; then
      if [ "$dry" = 1 ]; then echo "would remove $item"; return 0; fi
      guarded_scratch_entry_rm "$item" "$root" || rc=$?
      if [ "$rc" = 0 ]; then echo "remove $item"; removed=$((removed + 1)); else echo "could not remove $item"; failed=1; fi
      return 0
    fi
  fi
  before_removed=$removed
  for child in "$item"/* "$item"/.[!.]*; do
    daily_scratch_prune_legacy_node "$child" "$root" "$days" "$dry"
  done
  if [ "$dry" = 0 ] && [ "$removed" -gt "$before_removed" ] && scratch_require_lsof && ! scratch_in_use "$item" "$open"; then
    guarded_scratch_rmdir "$item" "$root" 2>/dev/null || true
  fi
}
daily_scratch_prune_legacy_dir() { # <dry:0|1> <root> <days>
  local dry=$1 root=${2%/} days=$3 path failed=0 refused=0 removed=0 vrc=0
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  for path in "$root"/* "$root"/.[!.]*; do
    daily_scratch_prune_legacy_node "$path" "$root" "$days" "$dry"
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
claude_project_slug() { # <path>: Claude Code project dir slug (every non-alphanumeric becomes '-')
  printf '%s' "${1%/}" | sed -E 's/[^A-Za-z0-9-]/-/g'
}
is_muggle_project_slug() { # <dir_basename> <home_slug> [real_home_slug]
  local slug=$1 hs=$2 rhs=${3:-} p
  for p in "$hs" ${rhs:+"$rhs"}; do
    [ -n "$p" ] || continue
    case "$slug" in
      "$p-muggle-walk-"*|\
      "$p--cache-agent-team-walks-slot-"*|\
      "$p--cache-agent-team-walks-walk-"*|\
      "$p--claude-state-muggle-scratch"|"$p--claude-state-muggle-scratch-"*|\
      "$p-muggle-scratch"|"$p-muggle-scratch-"*|\
      "$p-muggle-web-"*|\
      "$p-muggle-delta-"*|\
      "$p-muggle-ios-"*)
        return 0 ;;
    esac
  done
  case "$slug" in
    -tmp-muggle-walk-*|-tmp-muggle-scratch|-tmp-muggle-scratch-*|-tmp-muggle-web-*|-tmp-muggle-delta-*|-tmp-muggle-ios-*|\
    -private-tmp-muggle-walk-*|-private-tmp-muggle-scratch|-private-tmp-muggle-scratch-*|-private-tmp-muggle-web-*|-private-tmp-muggle-delta-*|-private-tmp-muggle-ios-*)
      return 0 ;;
  esac
  return 1
}
daily_claude_transcript_prune_dir() { # <dry:0|1> <projects_root> <muggle_days> <claude_days>
  local dry=$1 root=${2%/} muggle_days=$3 claude_days=$4
  local home_slug real_home real_home_slug real_root root_open_loaded=0
  local dir_open_arr=() muggle_dirs=() items=()
  local proj_dir slug days mins muggle_mins claude_mins item item_real comp comp_base comp_real comp_has_link rc vrc=0
  local failed=0 refused=0
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  home_slug=$(claude_project_slug "$HOME")
  real_home=$(real "$HOME")
  real_home_slug=''
  [ "$real_home" = "${HOME%/}" ] || real_home_slug=$(claude_project_slug "$real_home")
  real_root=$(real "$root")
  muggle_mins=$((muggle_days * 1440))
  claude_mins=$((claude_days * 1440))
  for proj_dir in "$root"/*; do
    [ -e "$proj_dir" ] || [ -L "$proj_dir" ] || continue
    if [ -L "$proj_dir" ]; then echo "skip $proj_dir (symlink)"; refused=1; continue; fi
    [ -d "$proj_dir" ] || continue
    if [ ! -r "$proj_dir" ] || [ ! -x "$proj_dir" ]; then echo "skip $proj_dir (unreadable)"; refused=1; continue; fi
    slug=${proj_dir##*/}
    if is_muggle_project_slug "$slug" "$home_slug" "$real_home_slug"; then
      muggle_dirs+=("$proj_dir")
    fi
  done
  # Pass 1: muggle walk slots (usually 0 to 6 dirs) at muggle_days TTL.
  if [ "${#muggle_dirs[@]}" -gt 0 ]; then
    while IFS= read -r -d '' item; do
      items+=("$item")
    done < <(find "${muggle_dirs[@]}" -mindepth 1 -maxdepth 1 -name '*.jsonl' -mmin "+$muggle_mins" -print0 2>/dev/null)
  fi
  # Pass 2: one bulk find for all non-muggle project dirs at claude_days TTL.
  while IFS= read -r -d '' item; do
    proj_dir=${item%/*}
    [ ! -L "$proj_dir" ] || continue
    slug=${proj_dir##*/}
    is_muggle_project_slug "$slug" "$home_slug" "$real_home_slug" && continue
    items+=("$item")
  done < <(find "$root" -mindepth 2 -maxdepth 2 -name '*.jsonl' -mmin "+$claude_mins" -print0 2>/dev/null)
  for item in ${items[@]+"${items[@]}"}; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
    [ -f "$item" ] || continue
    proj_dir=${item%/*}
    slug=${proj_dir##*/}
    if is_muggle_project_slug "$slug" "$home_slug" "$real_home_slug"; then
      days=$muggle_days
    else
      days=$claude_days
    fi
    comp=${item%.jsonl}
    comp_base=${comp##*/}
    if [ "$comp_base" != memory ] && [ -d "$comp" ] && [ ! -L "$comp" ]; then
      scratch_entry_older "$comp" "$days" || continue
    fi
    if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
    if [ "$root_open_loaded" = 0 ]; then
      scratch_load_open_arr "$real_root" "$open"
      root_open_loaded=1
    fi
    item_real="$real_root/$slug/${item##*/}"
    if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
    if [ "$comp_base" != memory ] && [ -d "$comp" ] && [ ! -L "$comp" ]; then
      comp_real="$real_root/$slug/$comp_base"
      if scratch_in_open_arr "$comp_real"; then
        echo "skip $item (in use)"
        continue
      fi
    fi
    comp_has_link=0
    if [ "$comp_base" != memory ] && [ -d "$comp" ] && [ ! -L "$comp" ] && [ -n "$(find "$comp" -type l -print -quit 2>/dev/null)" ]; then
      comp_has_link=1
    fi
    if [ "$dry" = 1 ]; then
      echo "would remove $item"
      if [ "$comp_base" != memory ] && [ -d "$comp" ] && [ ! -L "$comp" ]; then
        if [ "$comp_has_link" = 1 ]; then echo "skip $comp (contains symlink)"; refused=1
        else echo "would remove $comp"; fi
      fi
      continue
    fi
    rc=0
    guarded_scratch_entry_rm "$item" "$proj_dir" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; continue; fi
    if [ "$comp_base" != memory ] && [ -d "$comp" ] && [ ! -L "$comp" ]; then
      if [ "$comp_has_link" = 1 ]; then
        echo "skip $comp (contains symlink)"
        refused=1
      else
        rc=0
        guarded_scratch_entry_rm "$comp" "$proj_dir" || rc=$?
        if [ "$rc" = 0 ]; then echo "remove $comp"; else echo "could not remove $comp"; failed=1; fi
      fi
    fi
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3288: generic aged-entry pruner for allowlisted cache/artifact subdirs (fail-closed on lsof and symlinks).
daily_aged_entries_prune_dir() { # <dry:0|1> <root> <days> [check_locks:0|1] [descend_one:0|1] [reuse_open:0|1]
  local dry=$1 root=${2%/} days=$3 check_locks=${4:-1} descend_one=${5:-0} reuse_open=${6:-0}
  local vrc=0 rc=0 failed=0 refused=0 mins real_root dir_open_loaded=$reuse_open
  local aged_items=() aged_dirs=()
  local skip_dirs_set=$'\n' skip_dirs_ok=1
  local item base item_real had_children sub_rc rel parent
  if [ "$reuse_open" = 0 ]; then local dir_open_arr=(); fi
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  if [ ! -r "$root" ] || [ ! -x "$root" ]; then echo "skip $root (unreadable)"; return 2; fi
  mins=$((days * 1440))
  real_root=$(real "$root")
  if [ "$descend_one" = 1 ]; then
    local aged_top_set=$'\n' aged_parent_set=$'\n'
    while IFS= read -r -d '' item; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      if [ ! -L "$item" ] && [ -d "$item" ]; then aged_dirs+=("$item"); fi
      aged_top_set+="${item##*/}"$'\n'
    done < <(find "$root" -mindepth 1 -maxdepth 1 -mmin "+$mins" -print0 2>/dev/null)
    while IFS= read -r -d '' item; do
      rel=${item#"$root"/}
      parent=${rel%%/*}
      case "$aged_parent_set" in *$'\n'"$parent"$'\n'*) ;; *) aged_parent_set+="$parent"$'\n' ;; esac
    done < <(find "$root" -mindepth 2 -maxdepth 2 -mmin "+$mins" -print0 2>/dev/null)
    if [ "${#aged_dirs[@]}" -gt 0 ]; then
      scratch_scan_aged_dirs "$root" "$mins" "$check_locks" "${aged_dirs[@]}"
    fi
    for item in "$root"/* "$root"/.[!.]*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
      base=${item##*/}
      if [ -d "$item" ]; then
        if [ ! -r "$item" ] || [ ! -x "$item" ]; then echo "skip $item (unreadable)"; refused=1; continue; fi
        local whole_ok=0
        case "$aged_top_set" in
          *$'\n'"$base"$'\n'*)
            if [ "$skip_dirs_ok" = 1 ]; then
              case "$skip_dirs_set" in *$'\n'"$base"$'\n'*) ;; *) whole_ok=1 ;; esac
            elif scratch_entry_older "$item" "$days" && { [ "$check_locks" = 0 ] || ! scratch_lock_active "$item"; }; then
              whole_ok=1
            fi ;;
        esac
        if [ "$whole_ok" = 1 ]; then
          if [ "$check_locks" = 1 ] && scratch_dir_has_direct_lock "$item"; then echo "skip $item (active lock)"; continue; fi
          if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
          if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
          item_real="$real_root/$base"
          if ! scratch_in_open_arr "$item_real"; then
            if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
            rc=0; guarded_scratch_entry_rm "$item" "$root" || rc=$?
            if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
            continue
          fi
        fi
        case "$aged_parent_set" in *$'\n'"$base"$'\n'*) ;; *) continue ;; esac
        if [ "$check_locks" = 1 ] && scratch_dir_has_direct_lock "$item"; then echo "skip $item (active lock)"; continue; fi
        if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
        if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
        had_children=1
        sub_rc=0
        daily_aged_entries_prune_dir "$dry" "$item" "$days" "$check_locks" 0 1 || sub_rc=$?
        if [ "$sub_rc" = 1 ]; then failed=1; elif [ "$sub_rc" = 2 ]; then refused=1; fi
        if [ "$dry" = 0 ] && [ "$had_children" = 1 ]; then
          item_real="$real_root/$base"
          if ! scratch_in_open_arr "$item_real"; then
            guarded_scratch_rmdir "$item" "$root" 2>/dev/null || true
          fi
        fi
        continue
      fi
      case "$aged_top_set" in *$'\n'"$base"$'\n'*) ;; *) continue ;; esac
      if [ "$check_locks" = 1 ] && scratch_lock_active "$item"; then echo "skip $item (active lock)"; continue; fi
      if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
      if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
      item_real="$real_root/$base"
      if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
      if scratch_db_companion_active "$item" "$real_root" "$days"; then echo "skip $item (companion recent or in use)"; continue; fi
      if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
      rc=0; guarded_scratch_entry_rm "$item" "$root" || rc=$?
      if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
    done
  else
    while IFS= read -r -d '' item; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      aged_items+=("$item")
      if [ ! -L "$item" ] && [ -d "$item" ]; then aged_dirs+=("$item"); fi
    done < <(find "$root" -mindepth 1 -maxdepth 1 -mmin "+$mins" -print0 2>/dev/null)
    if [ "${#aged_dirs[@]}" -gt 0 ]; then
      scratch_scan_aged_dirs "$root" "$mins" "$check_locks" "${aged_dirs[@]}"
    fi
    for item in ${aged_items[@]+"${aged_items[@]}"}; do
      if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
      base=${item##*/}
      if [ -d "$item" ]; then
        if [ "$skip_dirs_ok" = 1 ]; then
          case "$skip_dirs_set" in *$'\n'"$base"$'\n'*) continue ;; esac
        else
          scratch_entry_older "$item" "$days" || continue
          if [ "$check_locks" = 1 ] && scratch_lock_active "$item"; then echo "skip $item (active lock)"; continue; fi
        fi
      elif [ "$check_locks" = 1 ] && scratch_lock_active "$item"; then
        echo "skip $item (active lock)"; continue
      fi
      if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
      if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
      item_real="$real_root/$base"
      if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
      if scratch_db_companion_active "$item" "$real_root" "$days"; then echo "skip $item (companion recent or in use)"; continue; fi
      if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
      rc=0; guarded_scratch_entry_rm "$item" "$root" || rc=$?
      if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
    done
  fi
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3288: prune ONLY allowlisted Chromium cache subdirs inside a browser profile when the profile is idle.
# Preserves Cookies, Preferences, Local Storage, auth, Extensions, and Local State.
daily_browser_profile_cache_prune_dir() { # <dry:0|1> <profile_root>
  local dry=$1 root=${2%/} vrc=0 rc=0 failed=0 refused=0 real_root prof_open
  local base_dir name target
  local candidates=()
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  if [ ! -r "$root" ] || [ ! -x "$root" ]; then echo "skip $root (unreadable)"; return 2; fi
  if [ -L "$root/SingletonLock" ] && scratch_lock_file_active "$root/SingletonLock"; then
    echo "skip $root (active browser profile)"
    return 0
  fi
  for base_dir in "$root" "$root"/*; do
    if [ "$base_dir" != "$root" ]; then
      [ -e "$base_dir" ] || [ -L "$base_dir" ] || continue
      if [ -L "$base_dir" ]; then continue; fi
      [ -d "$base_dir" ] || continue
    fi
    for name in 'Cache' 'Code Cache' 'GPUCache' 'GrShaderCache' 'ShaderCache' 'Service Worker/CacheStorage'; do
      if [ "$name" = 'Service Worker/CacheStorage' ] && [ -L "$base_dir/Service Worker" ]; then
        echo "skip $base_dir/Service Worker (symlink)"
        refused=1
        continue
      fi
      target="$base_dir/$name"
      [ -e "$target" ] || [ -L "$target" ] || continue
      candidates+=("$target")
    done
  done
  if [ "${#candidates[@]}" -eq 0 ]; then
    [ "$refused" = 0 ] || return 2
    return 0
  fi
  if ! scratch_refresh_lsof; then echo "skip $root (cannot list open files)"; return 2; fi
  real_root=$(real "$root")
  prof_open=$(scratch_open_under "$real_root" "$open")
  if [ -n "$prof_open" ]; then
    echo "skip $root (in use)"
    return 0
  fi
  for target in "${candidates[@]}"; do
    if [ -L "$target" ]; then echo "skip $target (symlink)"; refused=1; continue; fi
    [ -d "$target" ] || continue
    if [ "$dry" = 1 ]; then echo "would remove $target"; continue; fi
    rc=0; guarded_scratch_entry_rm "$target" "$root" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $target"; else echo "could not remove $target"; failed=1; fi
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3288: prune aged entries in ~/.gemini/antigravity-cli/{conversations,brain,log} only.
daily_gemini_prune_dir() { # <dry:0|1> <cli_root> <days>
  local dry=$1 root=${2%/} days=$3 vrc=0 sub rc failed=0 refused=0
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  for sub in conversations brain log; do
    [ -e "$root/$sub" ] || [ -L "$root/$sub" ] || continue
    rc=0; daily_aged_entries_prune_dir "$dry" "$root/$sub" "$days" 1 0 || rc=$?
    if [ "$rc" = 1 ]; then failed=1; elif [ "$rc" = 2 ]; then refused=1; fi
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
is_grok_daemon_protected_name() { # <basename>
  case "$1" in
    *auth*|*config*|*.toml|*.lock|*.pid|*.sock|*.db|*.db-*|*.sqlite*|*.key|*.pem|*.token) return 0 ;;
  esac
  return 1
}
is_grok_daemon_log_or_temp() { # <basename>
  is_grok_daemon_protected_name "$1" && return 1
  case "$1" in
    *.log|*.log.*|*.out|*.err|*.tmp|*.temp|*.bak|*.dmp|*.core|*.trace|*.gz|tmp-*|temp-*) return 0 ;;
  esac
  return 1
}
daily_grok_daemon_prune_dir() { # <dry:0|1> <daemon_dir> <days>
  local dry=$1 root=${2%/} days=$3 vrc=0 rc=0 failed=0 refused=0 mins real_root dir_open_loaded=0
  local dir_open_arr=() aged_items=() aged_dirs=() skip_dirs_set=$'\n' skip_dirs_ok=1
  local item base item_real sub sub_dir sub_real
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  if [ ! -r "$root" ] || [ ! -x "$root" ]; then echo "skip $root (unreadable)"; return 2; fi
  mins=$((days * 1440))
  real_root=$(real "$root")
  while IFS= read -r -d '' item; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    base=${item##*/}
    is_grok_daemon_log_or_temp "$base" || continue
    if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
    [ -f "$item" ] || continue
    if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
    if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
    item_real="$real_root/$base"
    if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
    if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
    rc=0; guarded_scratch_entry_rm "$item" "$root" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
  done < <(find "$root" -mindepth 1 -maxdepth 1 -mmin "+$mins" -print0 2>/dev/null)
  for sub in logs log tmp temp crashes; do
    sub_dir="$root/$sub"
    [ -e "$sub_dir" ] || [ -L "$sub_dir" ] || continue
    if [ -L "$sub_dir" ]; then echo "skip $sub_dir (symlink)"; refused=1; continue; fi
    [ -d "$sub_dir" ] && [ -r "$sub_dir" ] && [ -x "$sub_dir" ] || continue
    sub_real=$(real "$sub_dir")
    aged_items=(); aged_dirs=(); skip_dirs_set=$'\n'; skip_dirs_ok=1
    while IFS= read -r -d '' item; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      aged_items+=("$item")
      if [ ! -L "$item" ] && [ -d "$item" ]; then aged_dirs+=("$item"); fi
    done < <(find "$sub_dir" -mindepth 1 -maxdepth 1 -mmin "+$mins" -print0 2>/dev/null)
    if [ "${#aged_dirs[@]}" -gt 0 ]; then
      scratch_scan_aged_dirs "$sub_dir" "$mins" 1 "${aged_dirs[@]}"
    fi
    for item in ${aged_items[@]+"${aged_items[@]}"}; do
      base=${item##*/}
      is_grok_daemon_protected_name "$base" && continue
      if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
      if [ -d "$item" ]; then
        if [ "$skip_dirs_ok" = 1 ]; then
          case "$skip_dirs_set" in *$'\n'"$base"$'\n'*) continue ;; esac
        else
          scratch_entry_older "$item" "$days" || continue
          if scratch_lock_active "$item"; then echo "skip $item (active lock)"; continue; fi
        fi
      elif scratch_lock_active "$item"; then
        echo "skip $item (active lock)"; continue
      fi
      if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
      if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
      item_real="$sub_real/$base"
      if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
      if scratch_db_companion_active "$item" "$real_root" "$days"; then echo "skip $item (companion recent or in use)"; continue; fi
      if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
      rc=0; guarded_scratch_entry_rm "$item" "$sub_dir" || rc=$?
      if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
    done
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3288: prune aged unlinked entries in ~/.grok/downloads/, never removing any binary targeted by ~/.grok/bin/* links.
# Fails closed if ~/.grok/bin is unreadable or any symlink target cannot be read or resolved.
daily_grok_downloads_prune_dir() { # <dry:0|1> <grok_dir> <days>
  local dry=$1 grok_dir=${2%/} days=$3 dl_dir bin_dir vrc=0 rc=0 failed=0 refused=0 mins real_dl dir_open_loaded=0
  local dir_open_arr=() aged_items=() aged_dirs=() skip_dirs_set=$'\n' skip_dirs_ok=1
  local protected_targets=$'\n' b link_target full tdir resolved item base item_real
  scratch_lsof_init
  dl_dir="$grok_dir/downloads"
  bin_dir="$grok_dir/bin"
  scratch_validate_root "$dl_dir" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  if [ ! -r "$dl_dir" ] || [ ! -x "$dl_dir" ]; then echo "skip $dl_dir (unreadable)"; return 2; fi
  if [ -e "$bin_dir" ] || [ -L "$bin_dir" ]; then
    if [ -L "$bin_dir" ] || [ ! -d "$bin_dir" ] || [ ! -r "$bin_dir" ] || [ ! -x "$bin_dir" ]; then
      echo "skip $dl_dir (cannot read $bin_dir)"
      return 2
    fi
    for b in "$bin_dir"/* "$bin_dir"/.[!.]*; do
      [ -e "$b" ] || [ -L "$b" ] || continue
      [ -L "$b" ] || continue
      link_target=$(readlink "$b" 2>/dev/null) || { echo "skip $dl_dir (cannot read link $b)"; return 2; }
      case "$link_target" in /*) full=$link_target ;; *) full="$bin_dir/$link_target" ;; esac
      if [ -e "$b" ]; then
        resolved=$(perl -MCwd=abs_path -e 'my $r = abs_path($ARGV[0]); exit 1 unless defined $r; print "$r\n"' "$b" 2>/dev/null) \
          || { echo "skip $dl_dir (cannot resolve link $b)"; return 2; }
        protected_targets+="$resolved"$'\n'
      fi
      if tdir=$(cd -P "$(dirname "$full")" 2>/dev/null && pwd -P); then
        protected_targets+="$tdir/${full##*/}"$'\n'
      fi
    done
  fi
  mins=$((days * 1440))
  real_dl=$(real "$dl_dir")
  while IFS= read -r -d '' item; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    aged_items+=("$item")
    if [ ! -L "$item" ] && [ -d "$item" ]; then aged_dirs+=("$item"); fi
  done < <(find "$dl_dir" -mindepth 1 -maxdepth 1 -mmin "+$mins" -print0 2>/dev/null)
  if [ "${#aged_dirs[@]}" -gt 0 ]; then
    scratch_scan_aged_dirs "$dl_dir" "$mins" 1 "${aged_dirs[@]}"
  fi
  for item in ${aged_items[@]+"${aged_items[@]}"}; do
    if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
    base=${item##*/}
    item_real="$real_dl/$base"
    case "$protected_targets" in
      *$'\n'"$item_real"$'\n'*) echo "skip $item (linked from $bin_dir)"; continue ;;
    esac
    if [ -d "$item" ]; then
      if [ "$skip_dirs_ok" = 1 ]; then
        case "$skip_dirs_set" in *$'\n'"$base"$'\n'*) continue ;; esac
      else
        scratch_entry_older "$item" "$days" || continue
        if scratch_lock_active "$item"; then echo "skip $item (active lock)"; continue; fi
      fi
    elif scratch_lock_active "$item"; then
      echo "skip $item (active lock)"; continue
    fi
    if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
    if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_dl" "$open"; dir_open_loaded=1; fi
    if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
    if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
    rc=0; guarded_scratch_entry_rm "$item" "$dl_dir" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3288: prune aged entries in ~/.grok/{sessions,downloads} and log/temp files in agent-host-daemon/.
daily_grok_prune_dir() { # <dry:0|1> <grok_dir> <days>
  local dry=$1 root=${2%/} days=$3 vrc=0 rc failed=0 refused=0
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  if [ -e "$root/sessions" ] || [ -L "$root/sessions" ]; then
    rc=0; daily_aged_entries_prune_dir "$dry" "$root/sessions" "$days" 1 1 || rc=$?
    if [ "$rc" = 1 ]; then failed=1; elif [ "$rc" = 2 ]; then refused=1; fi
  fi
  if [ -e "$root/downloads" ] || [ -L "$root/downloads" ]; then
    rc=0; daily_grok_downloads_prune_dir "$dry" "$root" "$days" || rc=$?
    if [ "$rc" = 1 ]; then failed=1; elif [ "$rc" = 2 ]; then refused=1; fi
  fi
  if [ -e "$root/agent-host-daemon" ] || [ -L "$root/agent-host-daemon" ]; then
    rc=0; daily_grok_daemon_prune_dir "$dry" "$root/agent-host-daemon" "$days" || rc=$?
    if [ "$rc" = 1 ]; then failed=1; elif [ "$rc" = 2 ]; then refused=1; fi
  fi
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3288: prune aged run artifacts/reports/logs/traces under ~/.local/share/*-regression/ while preserving checkout/ and configs.
daily_regression_prune_dir() { # <dry:0|1> <local_share_dir> <days>
  local dry=$1 share=${2%/} days=$3 vrc=0 reg_dir sub rc failed=0 refused=0
  scratch_lsof_init
  scratch_validate_root "$share" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  for reg_dir in "$share"/*-regression; do
    [ -e "$reg_dir" ] || [ -L "$reg_dir" ] || continue
    if [ -L "$reg_dir" ]; then echo "skip $reg_dir (symlink)"; refused=1; continue; fi
    [ -d "$reg_dir" ] || continue
    for sub in reports logs artifacts traces screenshots test-results playwright-report runs; do
      [ -e "$reg_dir/$sub" ] || [ -L "$reg_dir/$sub" ] || continue
      rc=0; daily_aged_entries_prune_dir "$dry" "$reg_dir/$sub" "$days" 1 0 || rc=$?
      if [ "$rc" = 1 ]; then failed=1; elif [ "$rc" = 2 ]; then refused=1; fi
    done
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
daily_gradle_prune_cache_children() { # <dry:0|1> <dir> <days> (caller verified idle lsof; updates caller's failed, refused)
  local dry=$1 dir=${2%/} days=$3 mins item base rc aged_items=() aged_dirs=() skip_dirs_set=$'\n' skip_dirs_ok=1
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  if [ -L "$dir" ]; then echo "skip $dir (symlink)"; refused=1; return 0; fi
  [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || return 0
  mins=$((days * 1440))
  while IFS= read -r -d '' item; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    aged_items+=("$item")
    if [ ! -L "$item" ] && [ -d "$item" ]; then aged_dirs+=("$item"); fi
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -mmin "+$mins" -print0 2>/dev/null)
  if [ "${#aged_dirs[@]}" -gt 0 ]; then
    scratch_scan_aged_dirs "$dir" "$mins" 0 "${aged_dirs[@]}"
  fi
  for item in ${aged_items[@]+"${aged_items[@]}"}; do
    if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
    base=${item##*/}
    case "$base" in *.lock|gc.properties|CACHEDIR.TAG) continue ;; esac
    if [ -d "$item" ]; then
      if [ "$skip_dirs_ok" = 1 ]; then
        case "$skip_dirs_set" in *$'\n'"$base"$'\n'*) continue ;; esac
      else
        scratch_entry_older "$item" "$days" || continue
      fi
    fi
    if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
    rc=0; guarded_scratch_entry_rm "$item" "$dir" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
  done
}
# #3288: prune aged Gradle daemon/*/*.out.log (>7d) and stale caches/ build-cache and transforms (>14d) when idle in lsof.
# Never touches ~/.gradle/jdks/, wrapper/, or modules-2/.
daily_gradle_prune_dir() { # <dry:0|1> <gradle_dir> <daemon_days> <cache_days>
  local dry=$1 root=${2%/} daemon_days=$3 cache_days=$4 vrc=0 rc=0 failed=0 refused=0
  local real_root gradle_open daemon_mins ver_dir item bc_dir t_dir
  scratch_lsof_init
  scratch_validate_root "$root" || vrc=$?
  if [ "$vrc" -eq 3 ]; then return 0; elif [ "$vrc" -ne 0 ]; then return "$vrc"; fi
  if [ ! -r "$root" ] || [ ! -x "$root" ]; then echo "skip $root (unreadable)"; return 2; fi
  if [ ! -e "$root/daemon" ] && [ ! -L "$root/daemon" ] && [ ! -e "$root/caches" ] && [ ! -L "$root/caches" ]; then
    return 0
  fi
  if ! scratch_refresh_lsof; then echo "skip $root (cannot list open files)"; return 2; fi
  real_root=$(real "$root")
  gradle_open=$(scratch_open_under "$real_root" "$open")
  if [ -n "$gradle_open" ]; then
    echo "skip $root (in use)"
    return 0
  fi
  if [ -e "$root/daemon" ] || [ -L "$root/daemon" ]; then
    if [ -L "$root/daemon" ]; then
      echo "skip $root/daemon (symlink)"; refused=1
    elif [ -d "$root/daemon" ] && [ -r "$root/daemon" ] && [ -x "$root/daemon" ]; then
      daemon_mins=$((daemon_days * 1440))
      for ver_dir in "$root/daemon"/*; do
        [ -e "$ver_dir" ] || [ -L "$ver_dir" ] || continue
        if [ -L "$ver_dir" ]; then echo "skip $ver_dir (symlink)"; refused=1; continue; fi
        [ -d "$ver_dir" ] && [ -r "$ver_dir" ] && [ -x "$ver_dir" ] || continue
        while IFS= read -r -d '' item; do
          [ -e "$item" ] || [ -L "$item" ] || continue
          if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
          [ -f "$item" ] || continue
          if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
          rc=0; guarded_scratch_entry_rm "$item" "$ver_dir" || rc=$?
          if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
        done < <(find "$ver_dir" -mindepth 1 -maxdepth 1 -name '*.out.log' -mmin "+$daemon_mins" -print0 2>/dev/null)
      done
    fi
  fi
  if [ -e "$root/caches" ] || [ -L "$root/caches" ]; then
    if [ -L "$root/caches" ]; then
      echo "skip $root/caches (symlink)"; refused=1
    elif [ -d "$root/caches" ] && [ -r "$root/caches" ] && [ -x "$root/caches" ]; then
      for bc_dir in "$root/caches"/build-cache-*; do
        daily_gradle_prune_cache_children "$dry" "$bc_dir" "$cache_days"
      done
      for t_dir in "$root/caches"/transforms-*; do
        daily_gradle_prune_cache_children "$dry" "$t_dir" "$cache_days"
      done
      for ver_dir in "$root/caches"/[0-9]*; do
        [ -e "$ver_dir" ] || [ -L "$ver_dir" ] || continue
        if [ -L "$ver_dir" ]; then echo "skip $ver_dir (symlink)"; refused=1; continue; fi
        [ -d "$ver_dir" ] && [ -r "$ver_dir" ] && [ -x "$ver_dir" ] || continue
        if scratch_entry_older "$ver_dir" "$cache_days"; then
          if [ "$dry" = 1 ]; then echo "would remove $ver_dir"; continue; fi
          rc=0; guarded_scratch_entry_rm "$ver_dir" "$root/caches" || rc=$?
          if [ "$rc" = 0 ]; then echo "remove $ver_dir"; else echo "could not remove $ver_dir"; failed=1; fi
          continue
        fi
        if [ -e "$ver_dir/transforms" ] || [ -L "$ver_dir/transforms" ]; then
          daily_gradle_prune_cache_children "$dry" "$ver_dir/transforms" "$cache_days"
        fi
      done
    fi
  fi
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
# #3300: sweep stale pr-review temp directories under ${TMPDIR:-/tmp} older than 120 minutes:
# any pr-review.* directory, and legacy tmp.* directories containing both pr.json and diff.patch.
# Never removes unrelated tmp.* dirs, active (<120m) dirs, symlinks, or dirs held open in lsof.
daily_pr_review_tmp_prune_dir() { # <dry:0|1> <tmp_root> <min_age_minutes>
  local dry=$1 root=$2 mins=$3 real_root dir_open_loaded=0
  local dir_open_arr=() item base item_real recent rc=0 failed=0 refused=0
  scratch_lsof_init
  while [ "${root%/}" != "$root" ]; do root=${root%/}; done
  [ -n "$root" ] && [ "$root" != / ] || { echo "Skip ${2:-/}: invalid tmp root"; return 2; }
  case "$root/" in
    /*) ;;
    *) echo "Skip $root: not an absolute path"; return 2 ;;
  esac
  case "$root/" in
    */../*|*/./*|*//*) echo "Skip $root: not a plain path"; return 2 ;;
  esac
  [ -d "$root" ] || return 0
  real_root=$(real "$root")
  [ -n "$real_root" ] && [ "$real_root" != / ] || { echo "Skip $root: invalid resolved tmp root"; return 2; }
  if [ ! -r "$real_root" ] || [ ! -x "$real_root" ]; then echo "skip $real_root (unreadable)"; return 2; fi
  while IFS= read -r -d '' item; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    if [ -L "$item" ]; then echo "skip $item (symlink)"; refused=1; continue; fi
    [ -d "$item" ] || continue
    [ -O "$item" ] || continue
    base=${item##*/}
    case "$base" in
      pr-review.*) ;;
      tmp.*)
        if [ ! -f "$item/pr.json" ] || [ -L "$item/pr.json" ] || [ ! -f "$item/diff.patch" ] || [ -L "$item/diff.patch" ]; then
          continue
        fi
        ;;
      *) continue ;;
    esac
    if [ ! -r "$item" ] || [ ! -x "$item" ]; then echo "skip $item (unreadable)"; refused=1; continue; fi
    recent=$(find "$item" -maxdepth 1 ! -mmin "+$mins" -print -quit 2>/dev/null) || { echo "skip $item (cannot inspect mtime)"; refused=1; continue; }
    [ -z "$recent" ] || continue
    if ! scratch_require_lsof; then echo "skip $item (cannot list open files)"; refused=1; continue; fi
    if [ "$dir_open_loaded" = 0 ]; then scratch_load_open_arr "$real_root" "$open"; dir_open_loaded=1; fi
    item_real="$real_root/$base"
    if scratch_in_open_arr "$item_real"; then echo "skip $item (in use)"; continue; fi
    if [ "$dry" = 1 ]; then echo "would remove $item"; continue; fi
    rc=0; guarded_scratch_entry_rm "$item" "$real_root" || rc=$?
    if [ "$rc" = 0 ]; then echo "remove $item"; else echo "could not remove $item"; failed=1; fi
  done < <(find "$real_root" -mindepth 1 -maxdepth 1 -type d \( -name 'pr-review.*' -o -name 'tmp.*' \) -mmin "+$mins" -print0 2>/dev/null)
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
daily_scratch_prune() {
  local dry=0 scratch_root scratch_days retired_root retired_days legacy_screenshots_root
  local claude_dir claude_projects_root muggle_transcript_days claude_transcript_days
  local gemini_cli_dir gemini_browser_dir gemini_days
  local grok_dir grok_days cursor_browser_dir
  local local_share_dir regression_days
  local gradle_dir gradle_daemon_days gradle_cache_days
  local pr_review_tmp_root
  local out rc=0
  [ "${scheduled_dry:-0}" != 1 ] || dry=1
  scratch_root=${AGENT_SCRATCH_ROOT:-$HOME/.cache/agent-team}
  scratch_days=$(scratch_ttl_days "${WRAP_UP_DAILY_SCRATCH_DAYS:-7}" 7)
  retired_root="${NODE_MODULES_STORE:-$HOME/.node-modules-store}/retired"
  retired_days=$(scratch_ttl_days "${WRAP_UP_DAILY_RETIRED_DAYS:-7}" 7)
  claude_dir=${WRAP_UP_CLAUDE_DIR:-$HOME/.claude}
  legacy_screenshots_root="${WRAP_UP_CLAUDE_STATE_DIR:-$claude_dir/state}/screenshots"
  claude_projects_root=${WRAP_UP_CLAUDE_PROJECTS_DIR:-$claude_dir/projects}
  muggle_transcript_days=$(scratch_ttl_days "${WRAP_UP_MUGGLE_TRANSCRIPT_TTL_DAYS:-3}" 3)
  claude_transcript_days=$(scratch_ttl_days "${WRAP_UP_CLAUDE_TRANSCRIPT_TTL_DAYS:-14}" 14)
  gemini_cli_dir=${WRAP_UP_GEMINI_CLI_DIR:-$HOME/.gemini/antigravity-cli}
  gemini_browser_dir=${WRAP_UP_GEMINI_BROWSER_PROFILE_DIR:-$HOME/.gemini/antigravity-browser-profile}
  gemini_days=$(scratch_ttl_days "${WRAP_UP_GEMINI_TTL_DAYS:-7}" 7)
  grok_dir=${WRAP_UP_GROK_DIR:-$HOME/.grok}
  grok_days=$(scratch_ttl_days "${WRAP_UP_GROK_TTL_DAYS:-7}" 7)
  cursor_browser_dir=${WRAP_UP_CURSOR_BROWSER_PROFILE_DIR:-$HOME/.cursor/chrome-dev-agent-profile}
  local_share_dir=${WRAP_UP_LOCAL_SHARE_DIR:-$HOME/.local/share}
  regression_days=$(scratch_ttl_days "${WRAP_UP_REGRESSION_TTL_DAYS:-7}" 7)
  gradle_dir=${WRAP_UP_GRADLE_DIR:-$HOME/.gradle}
  gradle_daemon_days=$(scratch_ttl_days "${WRAP_UP_GRADLE_DAEMON_LOG_TTL_DAYS:-7}" 7)
  gradle_cache_days=$(scratch_ttl_days "${WRAP_UP_GRADLE_CACHE_TTL_DAYS:-14}" 14)
  pr_review_tmp_root=${TMPDIR:-/tmp}
  daily_detail=$detail_file
  # shellcheck disable=SC2016 # env vars and merge_rc belong to the child
  out=$(
    export -f real scratch_ttl_days scratch_lsof_init scratch_validate_root scratch_open_under \
      scratch_load_open_arr scratch_in_open_arr scratch_db_companion_active scratch_scan_aged_dirs \
      scratch_path_link scratch_pid_live scratch_is_pkg_lockfile scratch_lock_file_active scratch_lock_active \
      scratch_dir_has_direct_lock scratch_entry_older scratch_in_use scratch_require_lsof scratch_refresh_lsof \
      guarded_scratch_entry_rm guarded_scratch_rmdir \
      daily_scratch_prune_item daily_scratch_prune_walks daily_scratch_prune_dir \
      daily_scratch_prune_legacy_node daily_scratch_prune_legacy_dir \
      claude_project_slug is_muggle_project_slug daily_claude_transcript_prune_dir \
      daily_aged_entries_prune_dir daily_browser_profile_cache_prune_dir \
      daily_gemini_prune_dir is_grok_daemon_protected_name is_grok_daemon_log_or_temp \
      daily_grok_daemon_prune_dir daily_grok_downloads_prune_dir daily_grok_prune_dir daily_regression_prune_dir \
      daily_gradle_prune_cache_children daily_gradle_prune_dir daily_pr_review_tmp_prune_dir
    run_limited "${WRAP_UP_SCRATCH_PRUNE_LIMIT:-120}" env \
      SP_DRY="$dry" \
      SP_SCRATCH_ROOT="$scratch_root" SP_SCRATCH_DAYS="$scratch_days" \
      SP_RETIRED_ROOT="$retired_root" SP_RETIRED_DAYS="$retired_days" \
      SP_LEGACY_SHOTS="$legacy_screenshots_root" \
      SP_CLAUDE_DIR="$claude_dir" SP_CLAUDE_PROJECTS="$claude_projects_root" \
      SP_MUGGLE_DAYS="$muggle_transcript_days" SP_CLAUDE_DAYS="$claude_transcript_days" \
      SP_GEMINI_CLI="$gemini_cli_dir" SP_GEMINI_BROWSER="$gemini_browser_dir" SP_GEMINI_DAYS="$gemini_days" \
      SP_GROK_DIR="$grok_dir" SP_GROK_DAYS="$grok_days" \
      SP_CURSOR_BROWSER="$cursor_browser_dir" \
      SP_LOCAL_SHARE="$local_share_dir" SP_REGRESSION_DAYS="$regression_days" \
      SP_GRADLE_DIR="$gradle_dir" SP_GRADLE_DAEMON_DAYS="$gradle_daemon_days" SP_GRADLE_CACHE_DAYS="$gradle_cache_days" \
      SP_PR_REVIEW_TMPDIR="$pr_review_tmp_root" \
      bash -c '
        scratch_lsof_init
        worst=0
        run_step() {
          local r=0
          "$@" || r=$?
          if [ "$r" -eq 1 ]; then worst=1
          elif [ "$r" -eq 2 ] && [ "$worst" -ne 1 ]; then worst=2
          elif [ "$r" -ne 0 ] && [ "$worst" -eq 0 ]; then worst=$r; fi
        }
        run_step daily_scratch_prune_dir "$SP_DRY" "$SP_SCRATCH_ROOT" "$SP_SCRATCH_DAYS" 1
        run_step daily_scratch_prune_dir "$SP_DRY" "$SP_RETIRED_ROOT" "$SP_RETIRED_DAYS" 0
        run_step daily_scratch_prune_legacy_dir "$SP_DRY" "$SP_LEGACY_SHOTS" "$SP_SCRATCH_DAYS"
        run_step daily_claude_transcript_prune_dir "$SP_DRY" "$SP_CLAUDE_PROJECTS" "$SP_MUGGLE_DAYS" "$SP_CLAUDE_DAYS"
        run_step daily_aged_entries_prune_dir "$SP_DRY" "$SP_CLAUDE_DIR/file-history" "$SP_CLAUDE_DAYS" 1 0
        run_step daily_aged_entries_prune_dir "$SP_DRY" "$SP_CLAUDE_DIR/debug" "$SP_CLAUDE_DAYS" 1 0
        run_step daily_gemini_prune_dir "$SP_DRY" "$SP_GEMINI_CLI" "$SP_GEMINI_DAYS"
        run_step daily_browser_profile_cache_prune_dir "$SP_DRY" "$SP_GEMINI_BROWSER"
        run_step daily_grok_prune_dir "$SP_DRY" "$SP_GROK_DIR" "$SP_GROK_DAYS"
        run_step daily_browser_profile_cache_prune_dir "$SP_DRY" "$SP_CURSOR_BROWSER"
        run_step daily_regression_prune_dir "$SP_DRY" "$SP_LOCAL_SHARE" "$SP_REGRESSION_DAYS"
        run_step daily_gradle_prune_dir "$SP_DRY" "$SP_GRADLE_DIR" "$SP_GRADLE_DAEMON_DAYS" "$SP_GRADLE_CACHE_DAYS"
        run_step daily_pr_review_tmp_prune_dir "$SP_DRY" "$SP_PR_REVIEW_TMPDIR" 120
        exit "$worst"
      ' 2>&1
  ) || rc=$?
  if [ -n "$out" ]; then
    if [ "${scheduled_dry:-0}" = 1 ]; then
      awk 'NF { print "scratch: " $0 }' <<< "$out" | tee -a "$daily_detail"
    else
      awk 'NF { print "scratch: " $0 }' <<< "$out" >> "$daily_detail"
    fi
  fi
  case "$rc" in
    0|2) ;;
    124) round_defer 'scratch prune' 'timed out' ;;
    *) round_log "scratch prune exit $rc" ;;
  esac
}
# Sets extras_note and extras_fail; returns 1 when a package cache cleaner failed. <budget seconds left> <detail file>
# The caches go first: they free the most, and the log search can take minutes on a full disk (#2864).
daily_extras() {
  local left=$1 f kb n=0 total=0 limit rc fail='' tool t0=$SECONDS late='' later=8 logs
  local state_ttl_n=0 state_ttl_kb=0 state_ttl_fail='' muggle_hidden=0 muggle_fail=''
  daily_detail=$2; extras_note=''; extras_fail=''
  for tool in 'brew cleanup -s' 'bun pm cache rm'; do
    later=$((later-1))
    # shellcheck disable=SC2086
    set -- $tool
    command -v "$1" >/dev/null 2>&1 || { daily_say "Skip $tool: $1 is not installed"; continue; }
    if [ "${scheduled_dry:-0}" = 1 ]; then daily_say "[dry-run] $tool"; continue; fi
    extras_limit "$later"
    if [ "$limit" -lt 10 ]; then daily_say "Skip $tool: round budget spent"; round_defer "$tool" 'round budget spent'; continue; fi
    run_limited "$limit" "$@" >> "$daily_detail" 2>&1; rc=$?
    daily_say "$tool: exit $rc"
    # Out of time is not a failure: the cache stays and tomorrow's run retries it (#1533).
    if [ "$rc" -eq 124 ]; then late="$late, $tool timed out"; round_defer "$tool" 'timed out'
    elif [ "$rc" -ne 0 ]; then fail="${fail:+$fail, }$tool exit $rc"; fi
  done
  # Node versions outside the keep set (#2218, #3298): one line per version kept or uninstalled; skipped when asdf is missing.
  local node_args=() node_out node_rc=0 r r_real orca_rh_dir rh_entry rh_real node_seen=$'\n'
  extras_limit 5
  for r in ${daily_repos[@]+"${daily_repos[@]}"}; do
    r_real=$(real "$r" 2>/dev/null) || r_real=$r
    case "$node_seen" in *$'\n'"$r_real"$'\n'*) continue ;; esac
    node_seen+="$r_real"$'\n'
    node_args+=(--repo "$r")
  done
  orca_rh_dir=${ORCA_RH_DIR:-${WRAP_UP_ORCA_RH_ROOT:-$HOME/orca-rh}}
  orca_rh_dir=${orca_rh_dir%/}
  if [ -n "$orca_rh_dir" ] && [ -d "$orca_rh_dir" ]; then
    for rh_entry in "$orca_rh_dir"/*; do
      [ -d "$rh_entry" ] && [ -e "$rh_entry/.git" ] || continue
      rh_real=$(real "$rh_entry" 2>/dev/null) || rh_real=$rh_entry
      case "$node_seen" in *$'\n'"$rh_real"$'\n'*) continue ;; esac
      node_seen+="$rh_real"$'\n'
      node_args+=(--repo "$rh_entry")
    done
  fi
  [ "${scheduled_dry:-0}" != 1 ] || node_args+=(--dry-run)
  if [ ! -x "$here/prune-node-versions.sh" ]; then :
  elif [ "$limit" -lt 10 ]; then daily_say 'Skip node prune: round budget spent'; round_defer 'node prune' 'round budget spent'
  else
    node_out=$(run_limited "$limit" "$here/prune-node-versions.sh" ${node_args[@]+"${node_args[@]}"} 2>&1) || node_rc=$?
    while IFS= read -r f; do [ -z "$f" ] || daily_say "node: $f"; done <<< "$node_out"
    if [ "$node_rc" -eq 124 ]; then round_defer 'node prune' 'timed out'
    elif [ "$node_rc" -ne 0 ]; then fail="${fail:+$fail, }prune-node-versions exit $node_rc"; fi
  fi
  # Daily Xcode DerivedData, bloated Shutdown simulators, and superseded runtimes (#3302).
  local xcode_script xcode_args=() xcode_out xcode_rc=0
  extras_limit 4
  xcode_script=${WRAP_UP_XCODE_PRUNE:-$here/prune-xcode-daily.sh}
  [ "${scheduled_dry:-0}" != 1 ] || xcode_args+=(--dry-run)
  if [ ! -x "$xcode_script" ]; then :
  elif [ "$limit" -lt 10 ]; then daily_say 'Skip xcode prune: round budget spent'; round_defer 'xcode prune' 'round budget spent'
  else
    xcode_out=$(run_limited "$limit" "$xcode_script" ${xcode_args[@]+"${xcode_args[@]}"} 2>&1) || xcode_rc=$?
    while IFS= read -r f; do [ -z "$f" ] || daily_say "xcode: $f"; done <<< "$xcode_out"
    if [ "$xcode_rc" -eq 124 ]; then round_defer 'xcode prune' 'timed out'
    elif [ "$xcode_rc" -ne 0 ]; then fail="${fail:+$fail, }prune-xcode-daily exit $xcode_rc"; fi
  fi
  # Idle build and test output under the workspaces root (#2435), its check worktrees and the main checkouts under
  # ~/projects, and dead review locks (#2972). The script alone never touches ~/projects: the root is handed over here.
  local next_script next_out next_rc=0 next_mode=--apply next_root=${WRAP_UP_NEXT_ROOT:-${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces}}
  extras_limit 3
  next_script=${WRAP_UP_NEXT_PRUNE:-$here/wrap-up-fleet.sh}
  [ "${scheduled_dry:-0}" != 1 ] || next_mode=--dry-run
  if [ ! -x "$next_script" ]; then :
  elif [ "$limit" -lt 10 ]; then daily_say 'Skip next cache prune: round budget spent'; round_defer 'next cache prune' 'round budget spent'
  else
    next_out=$(WRAP_UP_PROJECTS_ROOT=${WRAP_UP_PROJECTS_ROOT:-$HOME/projects} \
      run_limited "$limit" "$next_script" "$next_mode" "$next_root" 2>&1) || next_rc=$?
    while IFS= read -r f; do [ -z "$f" ] || daily_say "next: $f"; done <<< "$next_out"
    if [ "$next_rc" -eq 124 ]; then round_defer 'next cache prune' 'timed out'
    elif [ "$next_rc" -ne 0 ]; then fail="${fail:+$fail, }wrap-up-fleet exit $next_rc"; fi
  fi
  # Expired agent-team state artifacts (#3109) and idle muggle folder workspaces.
  extras_limit 2
  daily_state_ttl_prune "$limit"
  [ -z "$state_ttl_fail" ] || fail="${fail:+$fail, }$state_ttl_fail"
  extras_limit 1
  daily_muggle_folder_hide "$limit" "${list_json:-}"
  [ -z "$muggle_fail" ] || fail="${fail:+$fail, }$muggle_fail"
  # The log search walks every worktree, at low I/O priority when the disk is low. It gets what is left, and the logs it
  # found before its limit still go.
  extras_limit 0
  if [ "$limit" -lt 10 ]; then daily_say 'Skip old logs: round budget spent'; round_defer 'old logs' 'round budget spent'
  else
    export -f daily_log_candidates
    rc=0; logs=$(run_limited "$limit" bash -c daily_log_candidates 2>/dev/null) || rc=$?
    [ "$rc" -ne 124 ] || { daily_say "old logs: search timed out after ${limit}s"; round_defer 'old logs' 'timed out'; }
    while IFS= read -r f; do
      { [ -f "$f" ] && [ ! -L "$f" ]; } || continue
      kb=$(du -k -- "$f" 2>/dev/null | cut -f1); kb=${kb:-0}
      daily_say "Remove log $f ($kb KB)"
      if [ "${scheduled_dry:-0}" = 1 ] || guarded_daily_log_rm "$f"; then n=$((n+1)); total=$((total+kb)); fi
    done <<< "$logs"
  fi
  extras_note="logs=$n ($(kb_gb "$total")) state_ttl=$state_ttl_n ($(kb_gb "$state_ttl_kb")) muggle_hidden=$muggle_hidden$late"
  [ -z "$fail" ] || { extras_fail=$fail; return 1; }
}
# Why a worker-list answer (stdin) cannot be used, on one line (#2864). <text for an answer that is not JSON>
page_fail_reason() {
  local why
  why=$(jq -r 'if (.error | type) == "object" then "\(.error.code // "error"): \(.error.message // "")"
    else "not a whole list: ok=\(.ok) truncated=\(.result.truncated) scope=\(.result.scope.source) workers=\(.result.workers | type)" end' 2>/dev/null) || why=''
  why=${why:-${1:-no answer}}
  printf '%.300s' "${why//$'\n'/ }"
}
# Asking again cannot change this answer (stdin): a rejected argument, or a whole page of another scope.
page_answer_final() {
  jq -e '.error.code == "invalid_argument" or (.ok != false and (.result.workers | type) == "array" and .result.truncated != true)' >/dev/null 2>&1
}
# Git clear (#2625): after the worktree cleanup, a daily round compacts every git repo Orca lists, with or without
# .agents/head-checks.conf. bin/git_clear.sh runs only with no live worker and no second worktree. With a second
# worktree a gentler gc runs, and with a live worker or an unreadable list nothing runs. A worker or a session opened by hand
# can still start during the gc, so GIT_CLEAR_PRUNE keeps every object of the last hour.
git_clear_live() { # <deadline>: prints the path of each live worker, '*' for one with no path; fails when a list is unreadable or late
  # A worker that has not ended can be in any terminal state but released. One whose terminal is still starting may have no
  # state yet, so the newest rows are read unfiltered too. Reading every row would page through thousands of released ones.
  local state cursor page args pages t try rc why
  for state in '' active retained reclaimable release_pending release_unknown; do
    cursor='' pages=0
    while :; do
      args=(--limit 100); [ -z "$state" ] || args+=(--terminal-state "$state"); [ -z "$cursor" ] || args+=(--cursor "$cursor")
      try=1
      while :; do # a failed read is tried 3 times, a timed out one is not (#2864)
        t=$(($1 - SECONDS)); [ "$t" -le "$call_timeout" ] || t=$call_timeout
        [ "$t" -gt 0 ] || return 1
        # Without a terminal handle the list covers every Run.
        rc=0; page=$(ORCA_TERMINAL_HANDLE='' run_limited "$t" orca orchestration worker-list "${args[@]}" --json 2>> "$daily_detail") || rc=$?
        if [ "$rc" -eq 0 ] && printf '%s' "$page" | jq -e '.ok != false and (.result.workers | type == "array") and .result.truncated != true
          and .result.scope.source == "all"' >/dev/null 2>&1; then break; fi
        if [ "$rc" -eq 124 ]; then why="timed out after ${t}s"; else why=$(printf '%s' "$page" | page_fail_reason "exit $rc"); fi
        printf 'worker-list read failed on local (state=%s page=%s, try %s of 3): %s\n' "${state:-newest}" "$((pages+1))" "$try" "$why" >> "$daily_detail"
        { [ "$rc" -ne 124 ] && [ "$try" -lt 3 ]; } || return 1
        ! page_answer_final <<< "$page" || return 1
        sleep "$((try * ${WRAP_UP_PAGE_RETRY_WAIT:-1}))"; try=$((try+1))
      done
      printf '%s' "$page" | jq -r "$(jq_dispatch_ended_def)"'.result.workers[] | select(ended | not) | . as $row | '"$(jq_worker_row_path_expr)"' as $p
        | if $p != "" then $p elif ($row | live_of) == "live" then "*" else empty end' || return 1
      cursor=$(printf '%s' "$page" | jq -r '.result.page.nextCursor // .result.nextCursor // empty')
      pages=$((pages+1))
      { [ -n "$state" ] && [ -n "$cursor" ]; } || break
      [ "$pages" -lt 50 ] || return 1
    done
  done
}
# The prune's restore log names commits that no branch holds any more, so a gc would end the promised restore. Each commit a
# kept log names gets a ref under refs/wrap-up-restore/, and the ref goes when its log does.
guarded_restore_refs() { # <repo>
  local repo=$1 logs="${AGENT_STATE_DIR:-$HOME/agent-state}/branch-prune" shas='' want have
  if [ -d "$logs" ]; then
    shas=$(set -o pipefail; find "$logs" -type f -name '*.log' -exec cat {} + | awk -F'\t' '$NF ~ /^[0-9a-f]+$/ && length($NF) >= 40 { print $NF }' | sort -u) || return 1
  fi
  want=$(set -o pipefail; printf '%s\n' "$shas" | sed '/^$/d' | git -C "$repo" cat-file --batch-check | awk '$2 == "commit" { print $1 }') || return 1
  have=$(git -C "$repo" for-each-ref --format='%(refname:lstrip=2)' refs/wrap-up-restore) || return 1
  { comm -23 <(printf '%s\n' "$want" | sort) <(printf '%s\n' "$have" | sort) | sed -n 's|^..*$|create refs/wrap-up-restore/& &|p'
    comm -13 <(printf '%s\n' "$want" | sort) <(printf '%s\n' "$have" | sort) | sed -n 's|^..*$|delete refs/wrap-up-restore/&|p'
  } | git -C "$repo" update-ref --stdin
}
daily_git_clear() { # <repo> <seconds left>; returns 0 when a gc ran to the end, and adds a failed one to git_clear_fail
  local repo=$1 deadline=$((SECONDS + $2 - 10)) limit trees live w t rc=0 script=${WRAP_UP_GIT_CLEAR:-$here/../bin/git_clear.sh} cmd what
  if [ "$((deadline - SECONDS))" -lt 10 ]; then daily_say "Skip git clear $repo: round budget spent"; return 1; fi
  if ! trees=$(git -C "$repo" worktree list --porcelain 2>/dev/null); then daily_say "Skip git clear $repo: not a readable git repo"; return 1; fi
  trees=$(printf '%s\n' "$trees" | sed -n 's/^worktree //p')
  # Read again for each repo: a worker may have started since the cleanup.
  if ! live=$(git_clear_live "$deadline"); then daily_say "Skip git clear $repo: live worker list unreadable"; return 1; fi
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    if [ "$w" = '*' ]; then daily_say "Skip git clear $repo: a live worker has no known path"; return 1; fi
    w=$(real "$w")
    while IFS= read -r t; do
      case "$w/" in "$(real "$t")"/*) daily_say "Skip git clear $repo: live worker in $w"; return 1 ;; esac
    done <<< "$trees"
  done <<< "$live"
  if [ "$(printf '%s\n' "$trees" | wc -l)" -eq 1 ]; then
    what='git_clear.sh' cmd=(env GIT_CLEAR_PRUNE=1.hour.ago bash -e "$script") # -e: a failed gc must not hide behind the remote prune after it
    # The script ends with a prune of origin, which fails in a repo that has none. Only its gc runs there, so any failure is real.
    git -C "$repo" remote get-url origin >/dev/null 2>&1 || { what='no origin, git gc --prune=1.hour.ago --aggressive'; cmd=(git gc --prune=1.hour.ago --aggressive); }
  else
    what='second worktree, git remote prune origin and git gc --prune=1.day.ago'
    cmd=(bash -ec 'if git remote get-url origin >/dev/null 2>&1; then git remote prune origin; fi; git gc --prune=1.day.ago')
  fi
  if [ "${scheduled_dry:-0}" = 1 ]; then daily_say "[dry-run] git clear $repo: $what"; return 1; fi
  if ! guarded_restore_refs "$repo" >> "$daily_detail" 2>&1; then
    daily_say "Skip git clear $repo: could not keep the commits of the restore log"
    git_clear_fail="${git_clear_fail:+$git_clear_fail; }git clear $repo: restore refs failed"; return 1
  fi
  limit=$((deadline - SECONDS)); [ "$limit" -le "${WRAP_UP_GIT_CLEAR_LIMIT:-300}" ] || limit=${WRAP_UP_GIT_CLEAR_LIMIT:-300}
  if [ "$limit" -lt 10 ]; then daily_say "Skip git clear $repo: round budget spent"; return 1; fi
  (cd "$repo" && GIT_TERMINAL_PROMPT=0 run_limited "$limit" "${cmd[@]}") >> "$daily_detail" 2>&1; rc=$?
  daily_say "git clear $repo ($what): exit $rc"
  if [ "$rc" -eq 124 ]; then round_defer "git clear $repo" 'timed out'
  elif [ "$rc" -ne 0 ]; then git_clear_fail="${git_clear_fail:+$git_clear_fail; }git clear $repo exit $rc"
  fi
  [ "$rc" -eq 0 ]
}
# The weekly cache cleanup's last outcome (#2589). $round_state/weekly-cache-clean.launch holds the id of the last launch,
# weekly-cache-clean.last holds "<id> <status> <freed> <epoch>". An outcome counts only when it carries the last launch id, so
# a cleanup that could not save (an unwritable state directory) never leaves an older outcome to be reported as new.
# <state file> <launch file>: prints <status>:<freed>, or unknown for a missing, corrupt or older file.
weekly_last() {
  local line='' id='' re='^([0-9]+-[0-9]+) (ran|partial|failed) ([0-9]+[.][0-9]G|-) ([0-9]{10})$'
  if [ -f "$1" ]; then IFS= read -r line 2>/dev/null < "$1"; fi
  if [ -f "$2" ]; then IFS= read -r id 2>/dev/null < "$2"; fi
  if [[ $line =~ $re ]] && [ "${BASH_REMATCH[1]}" = "$id" ] && [ "${BASH_REMATCH[4]}" -le "$(date +%s)" ]; then
    printf '%s:%s' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
  else printf 'unknown'; fi
}
# <launch file> <new id>: records this launch. Fails only when the older id is still there, since its outcome would then
# pass for this launch's. A write that leaves the file empty or missing (a full disk) is fine: nothing matches it.
weekly_mark_launch() {
  local old='' now=''
  if [ -f "$1" ]; then IFS= read -r old 2>/dev/null < "$1"; fi
  { printf '%s\n' "$2" > "$1"; } 2>/dev/null && return 0
  if [ -f "$1" ]; then IFS= read -r now 2>/dev/null < "$1"; fi
  [ -z "$old" ] || [ "$now" != "$old" ]
}
# Stale Orca daemon hygiene/prune (#3511). Runs on every host in --daily using lib/orca-daemon.sh.
# Dry-run calls orca_report (no deletes); apply calls orca_prune. Failures and timeouts log/defer without failing the round.
daily_orca_daemon_prune() { # [limit_seconds]
  local lib=${WRAP_UP_ORCA_DAEMON_LIB:-$here/lib/orca-daemon.sh}
  local limit=${1:-${WRAP_UP_ORCA_DAEMON_LIMIT:-30}}
  local mode=orca_prune out='' rc=0 line total=0
  local p_launchd=0 p_file=0 p_folder=0 mismatches=0 failed=0 skipped=0
  daily_detail=$detail_file
  orca_daemon_note=''
  if [ ! -f "$lib" ]; then
    daily_say "orca-daemon: skipped, missing $lib"
    round_defer 'orca daemon prune' 'missing orca-daemon.sh'
    orca_daemon_note='orca_daemon=skipped'
    return 0
  fi
  if [ "$limit" -lt 1 ]; then
    daily_say 'orca-daemon: skipped, round budget spent'
    round_defer 'orca daemon prune' 'round budget spent'
    orca_daemon_note='orca_daemon=deferred'
    return 0
  fi
  [ "${scheduled_dry:-0}" != 1 ] || mode=orca_report
  # shellcheck disable=SC2016 # $1 and $2 belong to the child
  out=$(run_limited "$limit" bash -c '. "$1" && "$2"' _ "$lib" "$mode" 2>&1) || rc=$?
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    daily_say "orca-daemon: $line"
    case "$line" in
      '__orca_prune__ pruned launchd job '*) p_launchd=$((p_launchd + 1)) ;;
      '__orca_prune__ pruned daemon file '*) p_file=$((p_file + 1)) ;;
      '__orca_prune__ pruned folder '*) p_folder=$((p_folder + 1)) ;;
      '__orca_prune__ prune skipped'*) skipped=$((skipped + 1)) ;;
      'orca_stale_launchd '*) p_launchd=$((p_launchd + 1)) ;;
      'orca_stale_daemon_file '*) p_file=$((p_file + 1)) ;;
      'orca_unused_terminal_host '*|'orca_unused_orcad '*) p_folder=$((p_folder + 1)) ;;
      'orca_daemon_mismatch '*) mismatches=$((mismatches + 1)) ;;
      '__apply_failed__ '*|'orca_probe_error '*) failed=$((failed + 1)) ;;
    esac
  done <<< "$out"
  total=$((p_launchd + p_file + p_folder))
  if [ "$rc" -eq 124 ]; then
    daily_say "orca-daemon: timed out after ${limit}s"
    round_log "orca-daemon: timed out after ${limit}s"
    round_defer 'orca daemon prune' 'timed out'
    orca_daemon_note='orca_daemon=timeout'
  elif [ "${scheduled_dry:-0}" = 1 ]; then
    if [ "$rc" -ne 0 ] || [ "$failed" -gt 0 ]; then
      round_log "orca-daemon dry-run probe exit $rc (errors=$failed)"
      round_defer 'orca daemon prune' "probe exit $rc"
      orca_daemon_note="orca_daemon=error($rc)"
    else
      daily_say "orca-daemon: dry-run would_prune=$total (launchd=$p_launchd files=$p_file folders=$p_folder${mismatches:+ mismatches=$mismatches})"
      [ "$total" -eq 0 ] || round_log "orca-daemon: dry-run would_prune=$total (launchd=$p_launchd files=$p_file folders=$p_folder)"
      orca_daemon_note="orca_daemon=would_prune($total)"
    fi
  elif [ "$rc" -ne 0 ] || [ "$failed" -gt 0 ]; then
    daily_say "orca-daemon: prune exit $rc (pruned=$total launchd=$p_launchd files=$p_file folders=$p_folder errors=$failed)"
    round_log "orca-daemon: prune exit $rc (pruned=$total launchd=$p_launchd files=$p_file folders=$p_folder errors=$failed)"
    round_defer 'orca daemon prune' "exit $rc"
    orca_daemon_note="orca_daemon=error($rc)"
  elif [ "$skipped" -gt 0 ]; then
    orca_daemon_note='orca_daemon=skipped'
  else
    daily_say "orca-daemon: pruned=$total (launchd=$p_launchd files=$p_file folders=$p_folder)"
    [ "$total" -eq 0 ] || round_log "orca-daemon: pruned=$total (launchd=$p_launchd files=$p_file folders=$p_folder)"
    orca_daemon_note="orca_daemon=pruned($total)"
  fi
  return 0
}
# Coordinator-only settled worker pane and orchestration task sweep (#3511).
# Reads active run ids from fleet-watch-elon.json; bounds each call to the remaining precheck budget.
# Under --dry-run, worker-pane-close.sh --sweep-settled is skipped and task-sweep.sh runs without --apply.
daily_coordinator_sweep() {
  local cfg=${WRAP_UP_FLEET_WATCH_CONFIG:-${FLEET_WATCH_CONFIG:-$HOME/.claude/state/fleet-watch-elon.json}}
  local pane_close=${WORKER_PANE_CLOSE:-$HOME/.claude/skills/orca-team/worker-pane-close.sh}
  local task_sweep=${WRAP_UP_TASK_SWEEP:-$here/task-sweep.sh}
  local raw_ids run_id seen=$'\n' ran_count=0 step_limit step_code step_label
  local -a run_ids=() sweep_args=()
  daily_detail=$detail_file
  if [ ! -e "$cfg" ]; then
    round_log "skip: coordinator sweep (missing $cfg)"
    round_defer 'coordinator sweep' 'missing fleet-watch-elon.json'
    return 0
  fi
  if [ ! -r "$cfg" ]; then
    round_log "skip: coordinator sweep (unreadable $cfg)"
    round_defer 'coordinator sweep' 'unreadable fleet-watch-elon.json'
    return 0
  fi
  if ! jq -e 'type == "object" and (.runs | type == "array")' "$cfg" >/dev/null 2>&1; then
    round_log "skip: coordinator sweep (invalid JSON or missing runs array in $cfg)"
    round_defer 'coordinator sweep' 'invalid fleet-watch-elon.json'
    return 0
  fi
  raw_ids=$(jq -r '.runs[] | select(type == "object") | .id | strings | select(length > 0)' "$cfg" 2>/dev/null) || {
    round_log "skip: coordinator sweep (failed reading run ids from $cfg)"
    round_defer 'coordinator sweep' 'invalid fleet-watch-elon.json'
    return 0
  }
  while IFS= read -r run_id; do
    [ -n "$run_id" ] || continue
    case "$run_id" in
      -*|*[[:space:]]*)
        round_log "skip: coordinator sweep run id rejected ($run_id)"
        continue
        ;;
    esac
    case "$seen" in *$'\n'"$run_id"$'\n'*) continue ;; esac
    seen+="$run_id"$'\n'
    run_ids+=("$run_id")
  done <<< "$raw_ids"
  if [ "${#run_ids[@]}" -eq 0 ]; then
    round_log "skip: coordinator sweep (no active run ids in $cfg)"
    return 0
  fi
  for run_id in "${run_ids[@]}"; do
    step_label="worker-pane-close($run_id)"
    if [ "${scheduled_dry:-0}" = 1 ]; then
      daily_say "[dry-run] worker-pane-close --sweep-settled $run_id"
    elif [ ! -f "$pane_close" ]; then
      round_log "skip: $step_label (missing $pane_close)"
      round_defer "$step_label" 'missing script'
    else
      step_limit=$((precheck_timeout - kill_grace - (SECONDS - started)))
      [ "$step_limit" -le "${WRAP_UP_SCHEDULED_BOARD_TIMEOUT:-120}" ] || step_limit=${WRAP_UP_SCHEDULED_BOARD_TIMEOUT:-120}
      if [ "$step_limit" -lt 10 ]; then
        round_log "skip: $step_label (round budget spent)"
        round_defer "$step_label" 'round budget spent'
      else
        step_code=0
        run_limited "$step_limit" bash "$pane_close" --sweep-settled "$run_id" >> "$detail_file" 2>&1 || step_code=$?
        [ "$step_code" -eq 0 ] || round_log "$step_label exit $step_code"
        [ "$step_code" -ne 124 ] || { board_note="$board_note, $step_label timed out"; round_defer "$step_label" 'timed out'; }
        ran_count=$((ran_count + 1))
      fi
    fi
    step_label="task-sweep($run_id)"
    if [ ! -f "$task_sweep" ]; then
      round_log "skip: $step_label (missing $task_sweep)"
      round_defer "$step_label" 'missing script'
    else
      step_limit=$((precheck_timeout - kill_grace - (SECONDS - started)))
      [ "$step_limit" -le "${WRAP_UP_SCHEDULED_BOARD_TIMEOUT:-120}" ] || step_limit=${WRAP_UP_SCHEDULED_BOARD_TIMEOUT:-120}
      if [ "$step_limit" -lt 10 ]; then
        round_log "skip: $step_label (round budget spent)"
        round_defer "$step_label" 'round budget spent'
      else
        sweep_args=(--run "$run_id")
        [ "${scheduled_dry:-0}" = 1 ] || sweep_args+=(--apply)
        step_code=0
        run_limited "$step_limit" bash "$task_sweep" "${sweep_args[@]}" >> "$detail_file" 2>&1 || step_code=$?
        [ "$step_code" -eq 0 ] || round_log "$step_label exit $step_code"
        [ "$step_code" -ne 124 ] || { board_note="$board_note, $step_label timed out"; round_defer "$step_label" 'timed out'; }
        ran_count=$((ran_count + 1))
      fi
    fi
  done
  [ "$ran_count" -eq 0 ] || board_note="$board_note, coordinator_sweep=${#run_ids[@]}run(s)"
}
scheduled_round() {
  set +e
  unset ORCA_CLI_COMMAND WRAP_UP_FLEET_CONFIG WRAP_UP_MAIN_SYNCED
  local started=$SECONDS repo_limit=${WRAP_UP_SCHEDULED_REPO_LIMIT:-${WRAP_UP_TOTAL_TIMEOUT:-900}} wrap_up=${WRAP_UP_SCHEDULED_WRAP_UP:-$here/wrap-up.sh}
  local kill_grace=${WRAP_UP_SCHEDULED_KILL_GRACE:-30} precheck_timeout round_limit
  if [ "$round_kind" = daily ]; then
    precheck_timeout=${WRAP_UP_DAILY_PRECHECK_TIMEOUT:-${WRAP_UP_PRECHECK_TIMEOUT:-600}}
  else
    precheck_timeout=${WRAP_UP_PRECHECK_TIMEOUT:-600}
  fi
  local detail_file orca_dir status_json load cores list_json repo_path code count=0 fails="" skipped="" left child_limit kill_limit
  if [ -n "${WRAP_UP_SCHEDULED_ROUND_LIMIT:-}" ]; then
    round_limit=$WRAP_UP_SCHEDULED_ROUND_LIMIT
  elif [ "$precheck_timeout" -gt "$((kill_grace * 2))" ]; then
    round_limit=$((precheck_timeout - kill_grace * 2))
  elif [ "$precheck_timeout" -gt "$kill_grace" ]; then
    round_limit=$((precheck_timeout - kill_grace))
  else
    round_limit=$precheck_timeout
  fi
  # The coordinator's board steps run last. Hold their time back from the repos and cleaners, so a slow repo cannot leave
  # board-clean the last few seconds of the precheck limit (#1726).
  local board_reserve=0 board_note='' orca_daemon_note='' fail_exit=0
  # The daily round ends non-zero on a failed round, so the automation's end phase shows it; the legacy scheduled round keeps exit 0.
  [ "$round_kind" != daily ] || fail_exit=1
  if coordinator_runs_board_done; then
    board_reserve=${WRAP_UP_SCHEDULED_BOARD_RESERVE:-90}
    [ "$((round_limit - board_reserve))" -ge 60 ] && round_limit=$((round_limit - board_reserve))
  fi
  call_timeout=${WRAP_UP_CALL_TIMEOUT:-60}
  round_state=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
  if [ "$round_kind" = daily ]; then log_file=${WRAP_UP_DAILY_LOG:-$HOME/.orca/logs/wrap-up-daily.log}
  else log_file=${WRAP_UP_SCHEDULED_LOG:-$HOME/.orca/logs/wrap-up-scheduled.log}; fi
  detail_file="${log_file%.log}-detail.log"
  extra_bin=${WRAP_UP_EXTRA_BIN-/opt/homebrew/bin:/usr/local/bin}
  lock="$round_state/$round_name.lock"
  streak="$round_state/$round_name.failures"
  stale_minutes=${WRAP_UP_SCHEDULED_LOCK_STALE_MINUTES:-10}
  round_note=""
  mkdir -p "$(dirname "$log_file")" "$round_state"
  rotate_log "$log_file"; rotate_log "$detail_file"
  take_round_lock || exit 0
  trap release_round_lock EXIT
  local free_before='' daily_env=() repo_env=() prune_mode='' repo_pipe=0
  if [ "$round_kind" = daily ]; then
    free_before=$(free_kb)
    printf '%s free space before: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$(kb_gb "$free_before")" >> "$detail_file"
    # The strict child: no worktree with uncommitted work or an open PR goes, and nothing changed in the last 3 hours.
    daily_env=("WRAP_UP_STRICT_KEEP=1" "WRAP_UP_LSOF_SNAPSHOT=1" "WRAP_UP_RECENT_MIN=${WRAP_UP_DAILY_RECENT_MIN:-180}" "WRAP_UP_BUILD_CACHE_DIRS=${WRAP_UP_DAILY_BUILD_CACHE_DIRS:-.next node_modules/.cache}")
    # The prune (#1853): only the coordinator host deletes origin branches; every other host prunes its worktrees and local branches.
    if coordinator_runs_board_done; then prune_mode=remote; else prune_mode=local; fi
    [ "${scheduled_dry:-0}" = 1 ] && repo_pipe=1
  fi
  guarded_round_rm f "$round_state/$round_name.terminals"
  local part
  round_deferred="$round_state/$round_name.deferred"
  local child_ledger="$round_state/$round_name.ledger"
  guarded_round_rm f "$round_deferred"
  for part in pages active run; do guarded_round_rm f "$round_state/$round_name.dispatches.$part"; done

  # Git only, so it runs before Orca and load can end the round (#2592).
  sync_deferred='' sync_kept='' sync_stuck=0
  if [ "$round_kind" = daily ]; then
    if [ "${scheduled_dry:-0}" = 1 ]; then sync_checkouts "$round_state" 1
    else sync_checkouts "$round_state" 0 >> "$detail_file" 2>&1; fi
    [ -z "$sync_deferred$sync_kept" ] || round_log "sync: $sync_deferred${sync_deferred:+${sync_kept:+; }}$sync_kept"
    # Here, not only in the weekly cleanup at the end, so a round that stops at Orca or load still frees the store (#2972).
    daily_store_prune
    daily_scratch_prune
    local daemon_limit=$((precheck_timeout - kill_grace - (SECONDS - started)))
    [ "$daemon_limit" -le "${WRAP_UP_ORCA_DAEMON_LIMIT:-30}" ] || daemon_limit=${WRAP_UP_ORCA_DAEMON_LIMIT:-30}
    daily_orca_daemon_prune "$daemon_limit"
  fi

  orca_dir=$(find_orca_dir)
  export PATH="${orca_dir:+$orca_dir:}$PATH:$HOME/.local/bin:$extra_bin:/usr/sbin:/sbin"
  if [ -z "$orca_dir" ]; then round_failed 'no orca CLI on this host'; exit "$fail_exit"; fi

  # Orca must answer and report ready.
  if ! status_json=$(run_limited "$call_timeout" orca status --json 2>/dev/null) \
    || [ "$(printf '%s' "$status_json" | jq -r '.result.runtime.state // ""' 2>/dev/null)" != ready ]; then
    sync_stuck_fail; round_log 'skip: Orca not ready'; exit 0
  fi

  # Disk before load (#2585): a low or unreadable disk never waits for load and never skips. It runs at low priority.
  local disk_low='' disk_note free_kb t=${WRAP_UP_LOW_DISK_GB:-100} load_skips=0 skip_file="$round_state/$round_name.load-skips" low_why=''
  case "$t" in ''|*[!0-9]*) t=100 ;; esac
  free_kb=$(probe_free_kb)
  case "$free_kb" in
    ''|*[!0-9]*) disk_low=unreadable; disk_note='disk unreadable (df)' ;;
    *) disk_note="disk free_gb=$((free_kb / 1048576)) threshold_gb=$t"
       if [ "$free_kb" -lt "$((10#$t * 1048576))" ]; then disk_low=low; disk_note="LOW_DISK host=$(host_short) free_gb=$((free_kb / 1048576)) threshold_gb=$t"; fi ;;
  esac
  [ -z "$disk_low" ] || low_why=$disk_note
  # The skip streak (#2585): at most one LOAD_SKIP in a row. No file is 0; a garbled file counts as skipped, so the round runs.
  if [ -e "$skip_file" ]; then load_skips=$(cat "$skip_file" 2>/dev/null); case "$load_skips" in ''|*[!0-9]*) load_skips=1 ;; esac; fi
  # 1 minute load against the cores: skip at 0.7 per core or more.
  load=$(read_load); cores=$(read_cores)
  if ! awk -v l="${load:-}" 'BEGIN { exit (l ~ /^[0-9]+([.][0-9]+)?$/) ? 0 : 1 }'; then round_failed 'load unreadable'; exit "$fail_exit"; fi
  case "$cores" in ''|0*|*[!0-9]*) round_failed 'cores unreadable'; exit "$fail_exit" ;; esac
  # A busy host gets a few rechecks before the round is given up (#2406). The wait is round time, so keep it short.
  local retries=${WRAP_UP_SCHEDULED_LOAD_RETRIES:-3} load_wait=${WRAP_UP_SCHEDULED_LOAD_WAIT:-30} tried=0 waited=$SECONDS
  while [ -z "$disk_low" ] && awk -v l="$load" -v c="$cores" 'BEGIN { exit (l / c >= 0.7) ? 0 : 1 }'; do
    if [ "$tried" -ge "$retries" ]; then
      if [ "$load_skips" -eq 0 ]; then
        echo "$((load_skips+1))" > "$skip_file"
        sync_stuck_fail
        round_log "skip: LOAD_SKIP host=$(host_short) load=$load cores=$cores retries=$tried waited_s=$((SECONDS-waited)); load $load at or above 0.7 per core; $disk_note; skip streak=$((load_skips+1))"; exit 0
      fi
      low_why="load $load after $tried rechecks; the last round was skipped"; break
    fi
    tried=$((tried+1)); sleep "$load_wait"
    load=$(read_load)
    if ! awk -v l="${load:-}" 'BEGIN { exit (l ~ /^[0-9]+([.][0-9]+)?$/) ? 0 : 1 }'; then round_failed 'load unreadable'; exit "$fail_exit"; fi
  done
  if [ -n "$low_why" ]; then
    round_log "priority: low, $low_why"
    lower_priority || round_log 'priority: could not lower, running at normal priority'
  fi

  if ! list_json=$(run_limited "$call_timeout" orca repo list --json 2>/dev/null) \
    || ! printf '%s' "$list_json" | jq -e '.result.repos | type == "array"' >/dev/null 2>&1; then
    round_failed 'cannot read orca repo list'; exit "$fail_exit"
  fi

  # Per repo, each with its own budget, while keeping the multi-repo round inside WRAP_UP_PRECHECK_TIMEOUT.
  child_mode=--apply
  [ "${scheduled_dry:-0}" = 1 ] && child_mode=--dry-run
  # Host-wide disk steps run before the repo children (#2589), so a slow repo never leaves them without round budget.
  # The node prune needs every repo first. Their own cap leaves the rest of the round to the repos.
  local free_note='' weekly_note='' weekly_state="$round_state/weekly-cache-clean.last" host_left
  local weekly_launch="$round_state/weekly-cache-clean.launch" weekly_id repo_weight weight_left=0 daily_weights=()
  while IFS= read -r repo_path; do
    { [ -n "$repo_path" ] && [ -f "$repo_path/.agents/head-checks.conf" ]; } || continue
    daily_repos+=("$repo_path")
    repo_weight=$(git -C "$repo_path" worktree list --porcelain 2>/dev/null | grep -c '^worktree ')
    [ "${repo_weight:-0}" -ge 1 ] || repo_weight=1
    daily_weights+=("$repo_weight"); weight_left=$((weight_left + repo_weight))
  done < <(printf '%s' "$list_json" | jq -r '.result.repos[] | select(.kind == "git") | .path')
  if [ "$round_kind" = daily ]; then
    host_left=$((round_limit-(SECONDS-started)))
    [ "$host_left" -le "${WRAP_UP_DAILY_HOST_BUDGET:-180}" ] || host_left=${WRAP_UP_DAILY_HOST_BUDGET:-180}
    daily_extras "$host_left" "$detail_file" || fails="${fails:+$fails; }$extras_fail"
    # Read before this round's cleanup starts: it is the outcome of the last one.
    weekly_note="weekly=$(weekly_last "$weekly_state" "$weekly_launch")"
  fi
  [ "$sync_stuck" = 0 ] || fails="${fails:+$fails; }$sync_deferred"
  host_wide_done=
  local repo_seen=0 repo_reserve=0
  while IFS= read -r repo_path; do
    [ -n "$repo_path" ] || continue
    [ -f "$repo_path/.agents/head-checks.conf" ] || continue
    left=$((round_limit-(SECONDS-started)))
    if [ "$left" -le 0 ]; then
      printf '%s skip repo %s (round budget %ss spent)\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$repo_path" "$round_limit" >> "$detail_file"
      skipped="${skipped:+$skipped, }$repo_path"
      round_defer "repo $repo_path" 'round budget spent'
      continue
    fi
    child_limit=$repo_limit
    if [ "$left" -lt "$child_limit" ] && { [ -n "${WRAP_UP_PRECHECK_TIMEOUT:-}${WRAP_UP_SCHEDULED_ROUND_LIMIT:-}${WRAP_UP_SCHEDULED_REPO_LIMIT:-}" ] || [ "$((SECONDS-started))" -gt 0 ]; }; then
      child_limit=$left
    fi
    # Daily: a share by worktree count across the remaining repos (#2898: equal shares gave the repo with every dead worktree
    # 69 s and left 200 s of the round unused), holding back WRAP_UP_DAILY_GIT_CLEAR_RESERVE for git_clear
    # and kill_grace so even a killed child leaves the reserved floor intact for later repos and git_clear.
    if [ "$round_kind" = daily ]; then
      local repos_left later_repos per_repo_floor git_clear_reserve avail fair_share max_child last_cap
      repo_seen=$((repo_seen+1))
      repos_left=$(( ${#daily_repos[@]} - repo_seen + 1 ))
      later_repos=$(( repos_left - 1 ))
      per_repo_floor=${WRAP_UP_DAILY_REPO_RESERVE:-30}
      git_clear_reserve=${WRAP_UP_DAILY_GIT_CLEAR_RESERVE:-60}
      repo_reserve=$(( later_repos * per_repo_floor ))
      [ "$later_repos" -eq 0 ] || repo_reserve=$(( repo_reserve + kill_grace ))
      avail=$(( left - git_clear_reserve ))
      [ "$avail" -ge "$(( repos_left * per_repo_floor ))" ] || avail=$left
      fair_share=$(( avail * ${daily_weights[repo_seen-1]:-1} / (weight_left > 0 ? weight_left : 1) ))
      weight_left=$(( weight_left - ${daily_weights[repo_seen-1]:-1} ))
      # The first repo also does the host-wide work, the sweep of every repo's finished worktrees included: never under an equal share.
      if [ -z "$host_wide_done" ] && [ "$fair_share" -lt "$(( avail / repos_left ))" ]; then fair_share=$(( avail / repos_left )); fi
      # A large share still leaves each later repo its floor and git_clear its reserve.
      [ "$later_repos" -eq 0 ] || [ "$fair_share" -le "$(( avail - later_repos * per_repo_floor ))" ] || fair_share=$(( avail - later_repos * per_repo_floor ))
      [ "$later_repos" -eq 0 ] || fair_share=$(( fair_share - kill_grace ))
      [ "$fair_share" -ge "$per_repo_floor" ] || fair_share=$per_repo_floor
      max_child=$(( left - repo_reserve ))
      if [ "$max_child" -ge "$per_repo_floor" ] && [ "$child_limit" -gt "$max_child" ]; then
        child_limit=$max_child
      fi
      if [ "$later_repos" -gt 0 ] && [ "$fair_share" -gt 0 ] && [ "$child_limit" -gt "$fair_share" ]; then
        child_limit=$fair_share
      fi
      if [ -n "${WRAP_UP_DAILY_REPO_MAX:-}" ] && [ "$child_limit" -gt "$WRAP_UP_DAILY_REPO_MAX" ]; then
        child_limit=$WRAP_UP_DAILY_REPO_MAX
      fi
      if [ "$repos_left" -eq 1 ] && [ "$git_clear_reserve" -gt 0 ]; then
        last_cap=$(( left - git_clear_reserve - kill_grace ))
        [ "$last_cap" -ge "$per_repo_floor" ] || last_cap=$(( left - git_clear_reserve ))
        if [ "$last_cap" -ge "$per_repo_floor" ] && [ "$child_limit" -gt "$last_cap" ]; then
          child_limit=$last_cap
        fi
      fi
      [ "$child_limit" -ge 1 ] || child_limit=1
    fi
    kill_limit=$((child_limit+kill_grace))
    local child_call_timeout=${WRAP_UP_SCHEDULED_CALL_TIMEOUT:-30}
    local child_terminal_budget=${WRAP_UP_SCHEDULED_TERMINAL_BUDGET:-60}
    local child_worktree_budget=${WRAP_UP_SCHEDULED_WORKTREE_BUDGET:-120}
    if [ "$round_kind" = daily ]; then
      local t_cap=$(( child_limit / 3 )) w_cap=$(( child_limit / 2 )) c_cap=$(( child_limit / 3 ))
      [ "$t_cap" -ge 10 ] || t_cap=$child_limit
      [ "$w_cap" -ge 10 ] || w_cap=$child_limit
      [ "$c_cap" -ge 5 ] || c_cap=$child_limit
      [ "$child_terminal_budget" -le "$t_cap" ] || child_terminal_budget=$t_cap
      # Half the repo's time, also above the 120 s default: a repo with many worktrees got its time for them (#2898).
      if [ -z "${WRAP_UP_SCHEDULED_WORKTREE_BUDGET:-}" ] || [ "$child_worktree_budget" -gt "$w_cap" ]; then child_worktree_budget=$w_cap; fi
      [ "$child_call_timeout" -le "$c_cap" ] || child_call_timeout=$c_cap
    fi
    printf '%s repo %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$repo_path" >> "$detail_file"
    # The child stops itself at its budget; the grace only kills a run hung outside its bounded calls.
    # Each slow step has its own cap so one fetch, release, pane sweep or main update cannot spend the round.
    repo_env=(${daily_env[@]+"${daily_env[@]}"})
    if [ -z "$prune_mode" ]; then :
    elif daily_prune_listed "$repo_path"; then repo_env+=("WRAP_UP_DAILY_PRUNE=$prune_mode" WRAP_UP_MAIN_SYNCED=1)
    else daily_detail=$detail_file daily_say "prune off in $repo_path (not a prune-repo in coordinator.conf)"
    fi
    repo_mark=$SECONDS
    guarded_round_rm f "$child_ledger"
    WRAP_UP_ROUND_LEDGER=$child_ledger WRAP_UP_SCHEDULED_CHILD=1 WRAP_UP_SKIP_HOST_WIDE=$host_wide_done WRAP_UP_TOTAL_TIMEOUT=$child_limit \
      WRAP_UP_TERMINALS_SNAPSHOT=$round_state/$round_name.terminals \
      WRAP_UP_DISPATCH_SNAPSHOT=$round_state/$round_name.dispatches \
      WRAP_UP_CALL_TIMEOUT=$child_call_timeout \
      WRAP_UP_PANE_TIMEOUT=${WRAP_UP_SCHEDULED_PANE_TIMEOUT:-20} \
      WRAP_UP_MAIN_TIMEOUT=${WRAP_UP_SCHEDULED_MAIN_TIMEOUT:-20} \
      WRAP_UP_RELEASE_BUDGET=${WRAP_UP_SCHEDULED_RELEASE_BUDGET:-25} \
      WRAP_UP_WORKTREE_BUDGET=$child_worktree_budget \
      WRAP_UP_TERMINAL_BUDGET=$child_terminal_budget \
      WRAP_UP_OPTIONAL_STEP=${WRAP_UP_SCHEDULED_OPTIONAL_STEP:-20} \
      daily_child "$kill_limit" "$wrap_up" "$child_mode" "$repo_path" "$detail_file" "$repo_pipe" ${repo_env[@]+"${repo_env[@]}"}
    code=$?
    printf '%s repo %s seconds=%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$repo_path" "$((SECONDS-repo_mark))" >> "$detail_file"
    printf 'repo %s seconds=%s\n' "$repo_path" "$((SECONDS-repo_mark))"
    if [ "$code" -eq 75 ]; then
      printf '%s skip repo %s (another wrap-up run holds the lock)\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$repo_path" >> "$detail_file"
      skipped="${skipped:+$skipped, }$repo_path"
      round_defer "repo $repo_path" 'another run holds the lock'
      continue
    fi
    [ ! -s "$child_ledger" ] || cat "$child_ledger" >> "$round_deferred"
    host_wide_done=1
    count=$((count+1))
    [ "$code" -eq 0 ] || fails="${fails:+$fails; }repo $repo_path exit $code"
  done < <(printf '%s' "$list_json" | jq -r '.result.repos[] | select(.kind == "git") | .path')
  # Weekly cache cleanup (#2219). An apply takes minutes, more than the round has left, so it runs in its own session with its
  # own limit and writes its own result line. Its output leaves the round's pipes, or the caller would wait for it.
  # It starts after the repos (#2898), so its deletes never run beside theirs.
  weekly_id="$(date +%s)-$$"
  if [ "$round_kind" = daily ] && [ "$child_mode" = --apply ] && ! weekly_mark_launch "$weekly_launch" "$weekly_id"; then
    round_log "weekly-cache-clean: not started, cannot record the launch in $weekly_launch"
  elif [ "$round_kind" = daily ] && [ "$child_mode" = --apply ]; then
    export -f run_limited
    perl -MPOSIX=setsid -e 'exit 0 if fork; setsid(); exec @ARGV' bash -c '
      out=$(run_limited "$1" bash "$2" --apply 2>&1); rc=$?
      printf "%s\n" "$out" >> "$3"
      [ "$rc" -ne 124 ] || { out="weekly-cache-clean: failed, timed out after $1s"; printf "%s\n" "$out" >> "$3"; }
      last=$(printf "%s\n" "$out" | tail -n 1)
      # The outcome the next round reports (#2589).
      status=failed
      case "$last" in "weekly-cache-clean: ran,"*) status=ran ;; "weekly-cache-clean: partial,"*) status=partial ;; esac
      [ "$rc" -eq 0 ] || status=failed
      freed=$(printf "%s\n" "$last" | sed -n "s/.*freed \([0-9][0-9]*\.[0-9]G\).*/\1/p")
      { printf "%s %s %s %s\n" "$8" "$status" "${freed:--}" "$(date +%s)" > "$7.tmp" && mv -f "$7.tmp" "$7"; } 2>/dev/null \
        || printf "%s %s [%s] weekly-cache-clean: cannot save the outcome to %s\n" "$(date +%Y-%m-%dT%H:%M:%S%z)" "$4" "$5" "$7" >> "$6"
      printf "%s %s [%s] %s\n" "$(date +%Y-%m-%dT%H:%M:%S%z)" "$4" "$5" "$last" >> "$6"
    ' _ "${WRAP_UP_WEEKLY_CLEAN_LIMIT:-1800}" "${WRAP_UP_WEEKLY_CLEAN:-$here/weekly-cache-clean.sh}" "$detail_file" \
      "$round_name" "$$" "$log_file" "$weekly_state" "$weekly_id" </dev/null >/dev/null 2>&1
  elif [ "$round_kind" = daily ]; then # a dry run waits for its listing; out of time is not a failure
    local weekly weekly_rc t=$((round_limit-(SECONDS-started)))
    weekly=$(WEEKLY_CLEAN_SWEPT=1 run_limited "$((t < 10 ? 10 : t > 120 ? 120 : t))" bash "${WRAP_UP_WEEKLY_CLEAN:-$here/weekly-cache-clean.sh}" "$child_mode" 2>&1); weekly_rc=$?
    printf '%s\n' "$weekly" >> "$detail_file"
    [ "$weekly_rc" -ne 124 ] || { weekly='weekly-cache-clean: timed out, retried next run'; weekly_rc=0; round_defer weekly-cache-clean 'timed out'; }
    [ "$weekly_rc" -eq 0 ] || fails="${fails:+$fails; }weekly-cache-clean exit $weekly_rc"
    round_log "${weekly##*$'\n'}"
  fi

  if [ "$round_kind" = daily ]; then
    local git_cleared=0 git_listed=0 git_clear_fail=''
    daily_detail=$detail_file
    while IFS= read -r repo_path; do
      [ -n "$repo_path" ] || continue
      git_listed=$((git_listed+1))
      ! daily_git_clear "$repo_path" "$((round_limit-(SECONDS-started)))" || git_cleared=$((git_cleared+1))
    done < <(printf '%s' "$list_json" | jq -r '.result.repos[] | select(.kind == "git") | .path')
    [ -z "$git_clear_fail" ] || fails="${fails:+$fails; }$git_clear_fail"
    free_note=" $extras_note $(disk_note "$free_before" "$(free_kb)") git_clear=$git_cleared/$git_listed"
  fi
  [ -n "$fails" ] || guarded_round_rm f "$streak"
  # Board cards move to Done here, not in fleet-watch: that pass is frozen and only alerts, and this
  # round is already the one that reads workspaceStatus. Only the coordinator runs it, after cleanup,
  # so this round does not delete a card that just became Done. The clean pass then removes a card
  # that has been Done for 30 minutes, on the host named by its dispatch record. Each paired host is
  # reached with --environment; an unreachable host is skipped and tried again next round.
  if coordinator_runs_board_done; then
    local board_mode step step_bin step_limit step_code
    board_mode=--apply
    [ "${scheduled_dry:-0}" = 1 ] && board_mode=--dry-run
    for step in board-done board-clean; do
      if [ "$step" = board-done ]; then step_bin=${WRAP_UP_BOARD_DONE:-$here/board-done.py}; else step_bin=${WRAP_UP_BOARD_CLEAN:-$here/board-clean.py}; fi
      # Each step gets its own cap, never more than what is left before Orca's precheck limit less the kill grace.
      step_limit=$((precheck_timeout - kill_grace - (SECONDS - started)))
      [ "$step_limit" -le "${WRAP_UP_SCHEDULED_BOARD_TIMEOUT:-120}" ] || step_limit=${WRAP_UP_SCHEDULED_BOARD_TIMEOUT:-120}
      if [ "$step_limit" -lt 10 ]; then
        round_log "skip: $step (round budget spent)"
        round_defer "$step" 'round budget spent'
        continue
      fi
      # board-clean stops itself 5 s before the kill (BOARD_CLEAN_BUDGET_S); unbuffered output survives a kill (#1922).
      if [[ "$step_bin" == *.py ]]; then
        BOARD_CLEAN_BUDGET_S=$((step_limit - 5)) PYTHONUNBUFFERED=1 run_limited "$step_limit" python3 "$step_bin" --fleet "$board_mode" >> "$detail_file" 2>&1
      else
        run_limited "$step_limit" bash "$step_bin" --fleet "$board_mode" >> "$detail_file" 2>&1
      fi
      step_code=$?
      [ "$step_code" -eq 0 ] || round_log "$step exit $step_code"
      [ "$step_code" -ne 124 ] || { board_note="$board_note, $step timed out"; round_defer "$step" 'timed out'; }
    done
    [ "$round_kind" != daily ] || daily_coordinator_sweep
  fi
  # The warning gets its own line and also leads the result line, which is all the automation summary keeps (240 characters).
  local low=''
  [ "$round_kind" != daily ] || low=$(low_disk_note)
  [ -z "$low" ] || round_log "$low"
  guarded_round_rm f "$skip_file" # the round reached its end, so the skip streak ends (#2585)
  local deferred; deferred=$(deferred_note "$round_deferred")
  # The count goes early and the items last: the automation summary keeps only the first 240 characters.
  local d_count=${deferred%% *} d_items=''; [ -z "$deferred" ] || d_items=" ${deferred#* }"
  local sync_lead=''; [ "$sync_stuck" = 1 ] || sync_lead=$sync_deferred # a stuck one is already in fails
  if [ -n "$fails" ]; then round_failed "${low:+$low; }${sync_lead:+$sync_lead; }${weekly_note:+$weekly_note; }${fails}${d_count:+; $d_count}${skipped:+; skipped=$skipped}$d_items${sync_kept:+; $sync_kept}"; exit "$fail_exit"; fi
  round_log "round ok: ${low:+$low }${sync_deferred:+$sync_deferred }repos=$count seconds=$((SECONDS-started))${weekly_note:+ $weekly_note}${d_count:+ $d_count}${skipped:+ skipped=$skipped}$free_note${orca_daemon_note:+ $orca_daemon_note}$board_note$d_items${sync_kept:+ $sync_kept}"
  exit 0
}
# The short host name. hostname is missing on some Linux hosts, so fall back to uname -n (#1923).
host_short() { hostname -s 2>/dev/null || uname -n 2>/dev/null | cut -d. -f1; }
coordinator_conf() { printf '%s' "${BOARD_DONE_COORDINATOR_CONF:-${AGENT_STATE_DIR:-$HOME/agent-state}/coordinator.conf}"; }
coordinator_runs_board_done() {
  local conf name here_name
  conf=$(coordinator_conf)
  [ -f "$conf" ] || return 1
  name=$(awk '$1 == "coordinator" { print $2; exit }' "$conf")
  here_name=$(host_short || true)
  [ -n "$name" ] && [ "$name" = "$here_name" ]
}
# The daily prune (#1853) runs only in a repo the private coordinator.conf lists as "prune-repo <path>" (absolute, or under
# $HOME). No line, no prune: the repo still gets the strict cleanup. The repo names stay out of this public repo.
daily_prune_listed() { # <repo path>
  local want entry
  want=$(cd -P "$1" 2>/dev/null && pwd) || return 1
  while IFS= read -r entry; do
    [ "$(cd -P "$entry" 2>/dev/null && pwd)" != "$want" ] || return 0
  done < <(prune_repo_paths)
  return 1
}

# --branch: cleanup after ship.sh reads MERGED. Run from a checkout of the repo.
# Usage: wrap-up.sh --branch <pr head> [--head-sha <merged sha>] [--branch ...]    DRY_RUN=1 only prints.
# Acts by ownership, never by branch name:
# 1. Each merged PR head branch (remote and local). Kept when it has commits outside origin/main,
#    unless its tip is the merged sha.
# 2. Every worktree whose Orca dispatches are all released, whose terminals have all ended (the
#    released workers' panes are closed first), that is clean, and whose commits are all in origin/main.
#    Its branch goes with it.
# A worktree is also kept when it is the current one, or when removing it fails.
# A branch is kept when any worktree still has it checked out. Never touches main, master, staging,
# production, the current branch or origin/ refs. Never releases a dispatch. Unsaved changes are kept and listed.
# Every external call (git fetch and push, orca, the pane close helper) is bounded by
# WRAP_UP_CALL_TIMEOUT (default 60); a call that times out is reported as kept.
# --issue and --pr are accepted and ignored: the caller no longer needs numbers here.
limited() { run_limited "$call_timeout" "$@"; }
# Branches under archive/ are never deleted by any cleanup route.
archive_branch() { case "$1" in archive/*) return 0 ;; esac; return 1; }
# True for main/master/staging/production/HEAD and the current branch, as a bare name, refs/heads/<name>,
# any origin/ ref, or any name whose last path component is one of those (feature/main).
is_protected() {
  local n=${1#refs/heads/} last
  case "$n" in origin/*|refs/*) return 0 ;; esac
  last=${n##*/}
  for n in "$n" "$last"; do
    case "$n" in main|master|staging|production|HEAD) return 0 ;; esac
    [ -z "$current" ] || [ "$n" != "$current" ] || return 0
  done
  return 1
}
keep_protected() { is_protected "$1" || return 1; echo "protected: kept $1"; }
# Sets owner_state (none, unreleased or released) and released_ids for a worktree path, by worker_state.can_remove.
owner_of() {
  local verdict
  released_ids=()
  verdict=$(ROWS="$rows_json" python3 -c '
import json, os, sys
sys.path.insert(0, sys.argv[1]); import worker_state as ws
ok, reason, ids = ws.can_remove(json.loads(os.environ["ROWS"]), os.path.realpath(sys.argv[2]), os.path.realpath)
print("released" if ok else ("none" if "owns" in reason else "unreleased"), *ids)' "$worker_state_dir" "$1") || { owner_state=unreleased; return; }
  owner_state=${verdict%% *}
  [ "$verdict" = "$owner_state" ] || read -r -a released_ids <<<"${verdict#* }"
}
wt_of() { git worktree list --porcelain | awk -v b="refs/heads/$1" '/^worktree /{p=substr($0,10)} $0=="branch " b {print p; exit}'; }
# True when the commit $1 is in origin/main, or equals the merged sha $2.
settled() {
  git merge-base --is-ancestor "$1" origin/main 2>/dev/null && return 0
  [ -n "${2:-}" ] && [ "$(git rev-parse --verify -q "$1^{commit}")" = "$2" ]
}
guarded_merged_worktree_remove() { # <path> <label>: after free_worktree's checks
  local rc=0
  dirs_writable "$1"
  limited git worktree remove -- "$1" >/dev/null 2>&1 || rc=$?
  if [ $rc != 0 ]; then echo "Kept worktree $1 ($2, removal failed)"; return 1; fi
  git worktree prune
  if worktree_present_after_remove "$1"; then
    fail_item "worktree $1" "worktree still present after remove: $1"
    echo "Kept worktree $1 ($2, worktree still present after remove: $1)"
    return 1
  fi
}
guarded_merged_local_delete() { # <branch>: after drop_branch's checks
  if ! run git branch -D -- "$1" >/dev/null; then
    fail_item "local $1" 'delete failed'
    return 1
  fi
  if [ "$dry" != 1 ] && git show-ref --verify --quiet "refs/heads/$1"; then
    fail_item "local $1" "branch ref still exists after delete: $1"
    echo "Kept $1 (branch ref still exists after delete: $1)"
    return 1
  fi
}
guarded_merged_remote_delete() { # <branch>: after drop_branch's checks
  local rc=0
  if [ "$dry" = 1 ]; then echo "[dry-run] git push -q origin --delete $1"; return 0; fi
  limited git push -q origin --delete "$1" >/dev/null 2>&1 || rc=$?
  if [ $rc = 124 ]; then echo "Kept remote $1 (delete timed out)"; elif [ $rc != 0 ]; then echo "wrap-up: remote delete of $1 failed" >&2; fi
}
# Removes the worktree at $1 when it is owned, released, idle, clean and merged. $2 is its label, $3 the merged sha.
# Returns non-zero, after printing why, when it stays.
free_worktree() {
  local wt=$1 label=$2 sha=${3:-} rc
  wt=$(real "$wt")
  if [ "$wt" = "$top" ]; then echo "Kept worktree $wt (current)"; return 1; fi
  if [ $inventory_ok = 0 ]; then echo "Kept worktree $wt ($label, Orca inventory unavailable)"; return 1; fi
  owner_of "$wt"
  case "$owner_state" in
    none) echo "Kept worktree $wt ($label, no Orca dispatch owns it)"; return 1 ;;
    unreleased) echo "Kept worktree $wt ($label, its dispatch is not released)"; return 1 ;;
  esac
  if ! settled "$(git -C "$wt" rev-parse HEAD)" "$sha"; then
    echo "Kept worktree $wt ($label has commits not in origin/main)"; return 1
  fi
  # Checked before panes close, so a kept worktree keeps the scrollback that explains it.
  if [ -n "$(git -C "$wt" status --porcelain --untracked-files=all)" ]; then
    echo "Kept worktree $wt (dirty, $label has unsaved changes)"; return 1
  fi
  if [ -f "$pane_close" ]; then
    if [ "$dry" = 1 ]; then echo "[dry-run] close panes of ${released_ids[*]}"
    else
      rc=0; limited bash "$pane_close" "${released_ids[@]}" >/dev/null 2>&1 || rc=$?
      if [ $rc = 124 ]; then echo "Kept worktree $wt ($label, closing its panes timed out)"; return 1; fi
    fi
  fi
  rc=0; limited python3 "$here/worktree-idle.py" "$wt" >/dev/null 2>&1 || rc=$?
  if [ $rc != 0 ]; then
    if [ $rc = 124 ]; then echo "Kept worktree $wt ($label, terminal check timed out)"
    else echo "protected: kept worktree $wt (live terminal or unknown inventory)"; fi
    return 1
  fi
  echo "Remove worktree $wt"
  if [ "$dry" != 1 ]; then guarded_merged_worktree_remove "$wt" "$label" || return 1; fi
}

# Removes one branch, its worktree first. $2 is the merged sha when this is a merged PR head.
drop_branch() {
  local b=$1 sha=${2:-} wt tip
  keep_protected "$b" && return 0
  archive_branch "$b" && { echo "Kept $b (archive branch)"; return 0; }
  if git show-ref --verify --quiet "refs/heads/$b"; then tip=refs/heads/$b
  elif git show-ref --verify --quiet "refs/remotes/origin/$b"; then tip=refs/remotes/origin/$b
  else return 0; fi
  wt=$(wt_of "$b")
  if [ -n "$wt" ]; then
    free_worktree "$wt" "branch $b" "$sha" || { echo "Kept $b (checked out)"; return 0; }
    if [ "$dry" != 1 ] && [ -n "$(wt_of "$b")" ]; then echo "Kept $b (still checked out)"; return 0; fi
  fi
  if ! settled "$tip" "$sha"; then echo "Kept $b (commits not in origin/main)"; return 0; fi
  if git show-ref --verify --quiet "refs/heads/$b"; then
    echo "Delete local $b"; guarded_merged_local_delete "$b" || return 0
  fi
  if git show-ref --verify --quiet "refs/remotes/origin/$b" && ! settled "refs/remotes/origin/$b" "$sha"; then
    echo "Kept remote $b (commits not in origin/main)"
  elif git show-ref --verify --quiet "refs/remotes/origin/$b"; then
    echo "Delete remote $b"
    guarded_merged_remote_delete "$b"
  fi
}
after_merge() {
  dry=${DRY_RUN:-0}
  extra_bin=${WRAP_UP_EXTRA_BIN-/opt/homebrew/bin:/usr/local/bin}
  orca_dir=$(find_orca_dir) || true
  export PATH="${orca_dir:+$orca_dir:}$PATH:$HOME/.local/bin:$extra_bin"
  orca=${ORCA_CLI_COMMAND:-orca}
  pane_close=${WORKER_PANE_CLOSE:-$HOME/.claude/skills/orca-team/worker-pane-close.sh}
  call_timeout=${WRAP_UP_CALL_TIMEOUT:-60}
  branches=() shas=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --branch) branches+=("${2:-}"); shas+=(""); shift 2 ;;
      --head-sha)
        [ ${#branches[@]} -gt 0 ] || { echo "wrap-up: --head-sha needs a --branch before it" >&2; exit 2; }
        shas[${#shas[@]}-1]=${2:-}; shift 2 ;;
      --issue|--pr) case "${2:-}" in ''|*[!0-9]*) echo "wrap-up: $1 must be a number" >&2; exit 2 ;; esac; shift 2 ;;
      *) echo "wrap-up: unknown argument $1" >&2; exit 2 ;;
    esac
  done
  [ ${#branches[@]} -gt 0 ] || { echo "usage: wrap-up.sh --branch <name> [--head-sha <sha>] [--branch ...]" >&2; exit 2; }

  top=$(cd -P "$(git rev-parse --show-toplevel)" && pwd)
  current=$(git symbolic-ref --quiet --short HEAD || true)

  if [ "$dry" = 1 ]; then
    echo "[dry-run] no fetch; using already-fetched refs"
  else
    limited git fetch -q origin >/dev/null 2>&1 || echo "wrap-up: fetch failed or timed out; using existing refs" >&2
  fi

  # Orca inventory, read once: every worker row of every Run and page. worker-list without --run sees only the
  # caller's Run, so read run-list first; a Run or page that cannot be read leaves the inventory unavailable.
  # worker_state.can_remove decides per worktree.
  worker_state_dir=${WORKER_STATE_DIR:-$here/../.agents/skills/orca-team}
  page_size=${WRAP_UP_PAGE_SIZE:-100}
  rows_json="" inventory_ok=0
  read_rows='
import json, subprocess, sys
sys.path.insert(0, sys.argv[1]); import worker_state as ws
orca, size = sys.argv[2], sys.argv[3]
def pages(args):
    cursor, seen = "", set()
    while True:
        cmd = [orca, "orchestration", *args, "--limit", size, "--json"] + (["--cursor", cursor] if cursor else [])
        r = json.loads(subprocess.run(cmd, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stdout)["result"]
        yield r
        cursor = ws.next_cursor(r)
        if not cursor: return
        if cursor in seen: raise ValueError("cursor repeated")
        seen.add(cursor)
rows = []
for run in [x["id"] for r in pages(["run-list"]) for x in r["runs"]]:
    for r in pages(["worker-list", "--run", run]): rows += r["workers"]
json.dump(rows, sys.stdout)'
  if command -v "$orca" >/dev/null 2>&1 && [ -f "$worker_state_dir/worker_state.py" ] \
    && rows_json=$(limited python3 -c "$read_rows" "$worker_state_dir" "$orca" "$page_size" 2>/dev/null) && [ -n "$rows_json" ]; then
    inventory_ok=1
  fi

  handled=" "
  for i in "${!branches[@]}"; do
    handled="$handled${branches[$i]} "
    drop_branch "${branches[$i]}" "${shas[$i]}"
  done

  # Worktrees the dispatch inventory proves finished, on whatever branch they are.
  while IFS=$'\t' read -r wt b; do
    [ -n "$wt" ] || continue
    [ "$(real "$wt")" != "$top" ] || continue
    case "$handled" in *" $b "*) [ -z "$b" ] || continue ;; esac
    if [ -n "$b" ]; then drop_branch "$b"; else free_worktree "$wt" "detached head" || true; fi
  done < <(git worktree list --porcelain | awk '/^worktree /{if(p!="")print p "\t" b; p=substr($0,10); b=""} /^branch refs\/heads\//{b=substr($0,19)} END{if(p!="")print p "\t" b}')
  [ "$wrap_up_failed" -eq 0 ] || exit 1
}

# --finish-worker: finish path for a settled worker. Verify head (when required), native worker-release, optional worktree removal.
# Usage: wrap-up.sh --finish-worker --worktree <path> [--dispatch <id>]... [--task-id <id>] [--skip-head-checks "<reason>"]
#   DRY_RUN=1 only prints. Head-checks run first unless skipped or the head is already merged.
# Worktree removal runs only after every dispatch receives released or already_released from worker-release.
merged() {
  git -C "$wt" fetch -q origin main 2>/dev/null || return 1
  if git -C "$wt" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then echo "HEAD is already in origin/main"; return 0; fi
  [ "$(cd "$wt" && gh pr view --json state -q .state 2>/dev/null)" = MERGED ] && echo "its PR is already merged"
}

head_proven_in_merged_main() {
  local head="" unique="" mb_rc=0 pr_state="" pr_head=""
  if ! git -C "$wt" fetch -q origin main 2>&1; then
    echo "wrap-up: cannot verify main ancestry; worktree kept at $wt" >&2
    return 1
  fi
  if ! git -C "$wt" rev-parse --verify origin/main >/dev/null 2>&1; then
    echo "wrap-up: cannot verify origin/main; worktree kept at $wt" >&2
    return 1
  fi
  if ! head=$(git -C "$wt" rev-parse HEAD 2>&1); then
    echo "wrap-up: cannot verify HEAD; worktree kept at $wt" >&2
    return 1
  fi
  git -C "$wt" merge-base --is-ancestor "$head" origin/main 2>/dev/null
  mb_rc=$?
  if [ "$mb_rc" -eq 0 ]; then
    return 0
  fi
  if [ "$mb_rc" -gt 1 ]; then
    echo "wrap-up: cannot verify main ancestry; worktree kept at $wt" >&2
    return 1
  fi
  if ! unique=$(git -C "$wt" rev-list --count origin/main.."$head" 2>&1); then
    echo "wrap-up: cannot verify commit ancestry; worktree kept at $wt" >&2
    return 1
  fi
  if [ "$unique" -eq 0 ]; then
    echo "wrap-up: cannot verify main ancestry; worktree kept at $wt" >&2
    return 1
  fi
  if pr_state=$(cd "$wt" && gh pr view --json state -q .state 2>&1); then
    if ! pr_head=$(cd "$wt" && gh pr view --json headRefOid -q .headRefOid 2>&1); then
      echo "wrap-up: cannot verify PR head; worktree kept at $wt" >&2
      return 1
    fi
    if [ "$pr_state" = MERGED ] && [ -n "$pr_head" ] && [ "$pr_head" = "$head" ]; then
      return 0
    fi
  else
    case "$pr_state" in
      *"no pull requests"*|*"no such PR"*) ;;
      *)
        echo "wrap-up: cannot verify PR merge state; worktree kept at $wt" >&2
        return 1
        ;;
    esac
  fi
  echo "wrap-up: HEAD not proven in merged main; worktree kept at $wt" >&2
  return 1
}

guarded_finish_remove() { # <path>: after every check in finish_worker
  if [ "$dry" = 1 ]; then
    echo "[dry-run] git worktree remove -- $1"
    echo "[dry-run] git worktree prune"
    return 0
  fi
  dirs_writable "$1"
  if ! git worktree remove -- "$1"; then
    echo "wrap-up: worktree remove failed; kept $1" >&2
    exit 1
  fi
  git worktree prune
  if worktree_present_after_remove "$1"; then
    fail_item "worktree $1" "worktree still present after remove: $1"
    exit 1
  fi
}

finish_worker() {
  dry=${DRY_RUN:-0}
  extra_bin=${WRAP_UP_EXTRA_BIN-/opt/homebrew/bin:/usr/local/bin}
  orca_dir=$(find_orca_dir) || true
  export PATH="${orca_dir:+$orca_dir:}$PATH:$HOME/.local/bin:$extra_bin"
  orca=${ORCA_CLI_COMMAND:-orca}
  wt="" dispatches=() skip="" skip_set=0 expect_task=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --worktree) wt=${2:-}; shift 2 ;;
      --dispatch) dispatches+=("${2:-}"); shift 2 ;;
      --task-id) expect_task=${2:-}; shift 2 ;;
      --skip-head-checks) skip_set=1; skip=${2:-}; [ $# -ge 2 ] && shift; shift ;;
      *) echo "wrap-up: unknown argument $1" >&2; exit 2 ;;
    esac
  done
  [ -n "$wt" ] || { echo "usage: wrap-up.sh --finish-worker --worktree <path> [--dispatch <id>]... [--task-id <id>]" >&2; exit 2; }
  wt=$(real "$wt")
  archive_dir=${WRAP_UP_ARCHIVE_DIR:-}
  if [ -n "$archive_dir" ]; then mkdir -p "$archive_dir"; fi

  if [ "$skip_set" = 1 ]; then
    [ -n "$skip" ] || { echo "wrap-up: --skip-head-checks needs a reason" >&2; exit 2; }
    echo "wrap-up: skipping head-checks: $skip"
  else
    checks=${HEAD_CHECKS:-$HOME/dotfiles/script/head-checks.sh}
    if why=$(merged); then
      echo "wrap-up: skipping head-checks, $why"
    elif [ "$dry" = 1 ]; then
      echo "[dry-run] $checks --repo $wt --ref HEAD --base origin/main"
    elif ! "$checks" --repo "$wt" --ref HEAD --base origin/main; then
      echo "wrap-up: head-checks failed, refusing worker_done" >&2
      exit 1
    fi
  fi

  if [ ${#dispatches[@]} -eq 0 ] && command -v "$orca" >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    while IFS=$'\t' read -r id path; do
      [ -n "$id" ] && [ "$(real "$path")" = "$wt" ] && dispatches+=("$id")
    done < <("$orca" orchestration worker-list --json 2>/dev/null \
      | jq -r '.result.workers[]? | select((.dispatchStatus // .state) != "released" and .stage != "released") | [.dispatchId, ('"$(jq_worker_row_path_finish_expr)"')] | @tsv' 2>/dev/null || true)
  fi

  if ! command -v "$orca" >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "wrap-up: orca and jq are required for worker-release" >&2
    exit 1
  fi

  if [ ${#dispatches[@]} -eq 0 ]; then
    echo "wrap-up: no dispatch id for $wt; refusing release and worktree removal" >&2
    exit 1
  fi

  closed=0 already=0 retained=0 pending=0 unknown=0
  fail=0
  release_body="" release_rc=0

  for id in ${dispatches[@]+"${dispatches[@]}"}; do
    if [ "$dry" = 1 ]; then
      echo "[dry-run] $orca orchestration worker-show --dispatch $id --json"
      echo "[dry-run] $orca orchestration worker-release --dispatch $id --json"
      closed=$((closed + 1))
      continue
    fi
    show=$("$orca" orchestration worker-show --dispatch "$id" --json 2>&1) || {
      echo "wrap-up: worker-show failed for $id; refusing cleanup" >&2
      exit 1
    }
    if [ -n "$archive_dir" ]; then printf '%s\n' "$show" > "$archive_dir/show-$id.json"; fi
    # Current Orca prints result.state/stage/liveness; older Orca nested the status under result.dispatch.
    status=$(printf '%s' "$show" | jq -r '.result | if (.state | type) == "string" then .state else (.dispatch.status // empty) end' 2>/dev/null) || status=""
    final=$(printf '%s' "$show" | jq -r '.result | if .stage == "released" or .terminalState == "released" or .liveness == "exited" then "final" else empty end' 2>/dev/null) || final=""
    [ -z "$final" ] || status="${status:-released}:final"
    case "$status" in
      succeeded|completed|failed|cancelled|released|stopped|*:final) status=${status%:final} ;;
      *)
        echo "wrap-up: refusing release for $id (dispatch status=${status:-unknown})" >&2
        exit 1
        ;;
    esac
    if [ -n "$expect_task" ]; then
      got=$(printf '%s' "$show" | jq -r '.result.taskId // .result.dispatch.taskId // .result.task.id // empty' 2>/dev/null) || got=""
      [ "$got" = "$expect_task" ] || {
        echo "wrap-up: task id mismatch for $id (expected $expect_task, got ${got:-<empty>})" >&2
        exit 1
      }
    fi
    release_body=$("$orca" orchestration worker-release --dispatch "$id" --json 2>&1) || release_rc=$?
    if [ -n "$archive_dir" ]; then printf '%s\n' "$release_body" > "$archive_dir/release-$id.json"; fi
    parsed=$(RELEASE_BODY="$release_body" RELEASE_RC="${release_rc:-0}" DISPATCH_ID="$id" python3 <<'PY'
import json, os, sys
body = os.environ.get("RELEASE_BODY", "")
rc = int(os.environ.get("RELEASE_RC", "0"))
dispatch_id = os.environ.get("DISPATCH_ID", "")
try:
    doc = json.loads(body)
except Exception:
    print("malformed", rc)
    sys.exit(0)
if doc.get("ok") is not True:
    code = (doc.get("error") or {}).get("code") or "error"
    print(code, rc)
    sys.exit(0)
result = doc.get("result") or {}
rid = result.get("dispatchId")
if dispatch_id:
    if rid is None or rid == "":
        print("missing", rc)
        sys.exit(0)
    if rid != dispatch_id:
        print("id_mismatch", rc)
        sys.exit(0)
state = result.get("state") or "missing"
if state in ("released", "already_released") and rc != 0:
    print("nonzero_success", rc)
    sys.exit(0)
print(state, rc)
PY
  ) || {
      echo "wrap-up: could not parse worker-release response for $id" >&2
      fail=1
      unknown=$((unknown + 1))
      continue
    }
    state=${parsed%% *}
    prc=${parsed#* }
    case "$state" in
      released) closed=$((closed + 1)) ;;
      already_released) already=$((already + 1)) ;;
      retained)
        retained=$((retained + 1))
        reason=$(printf '%s' "$release_body" | jq -r '.result.reason // empty' 2>/dev/null || true)
        echo "wrap-up: $id retained${reason:+ ($reason)}; worktree kept" >&2
        ;;
      release_pending) pending=$((pending + 1)); echo "wrap-up: $id release_pending; worktree kept" >&2 ;;
      release_unknown|missing|malformed|error|dispatch_not_found|id_mismatch|nonzero_success)
        unknown=$((unknown + 1))
        fail=1
        echo "wrap-up: worker-release for $id failed ($state, exit $prc)" >&2
        printf '%s\n' "$release_body" >&2
        ;;
      *)
        unknown=$((unknown + 1))
        fail=1
        echo "wrap-up: worker-release for $id returned unknown state $state" >&2
        printf '%s\n' "$release_body" >&2
        ;;
    esac
  done

  echo "wrap-up: closed=$closed already_released=$already retained=$retained pending=$pending unknown=$unknown"

  if [ "$fail" -ne 0 ]; then
    echo "wrap-up: refusing worktree removal after failed or unknown release" >&2
    exit 1
  fi

  if [ "$retained" -ne 0 ] || [ "$pending" -ne 0 ]; then
    echo "wrap-up: worktree kept at $wt"
    exit 0
  fi

  if [ "$dry" != 1 ]; then
    wt_porcelain=""
    unmerged_diff="" unmerged_index=""
    if ! wt_porcelain=$(git -C "$wt" status --porcelain 2>&1); then
      echo "wrap-up: cannot inspect worktree status; worktree kept at $wt" >&2
      exit 0
    fi
    if ! unmerged_diff=$(git -C "$wt" diff --name-only --diff-filter=U 2>&1); then
      echo "wrap-up: cannot inspect unmerged diff; worktree kept at $wt" >&2
      exit 0
    fi
    if ! unmerged_index=$(git -C "$wt" ls-files -u 2>&1); then
      echo "wrap-up: cannot inspect unmerged index; worktree kept at $wt" >&2
      exit 0
    fi
    if [ -n "$wt_porcelain" ] \
      || git -C "$wt" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 \
      || [ -n "$unmerged_diff" ] \
      || [ -n "$unmerged_index" ]; then
      echo "wrap-up: dirty or unmerged worktree kept at $wt"
      exit 0
    fi
  fi

  if [ "$dry" = 1 ]; then
    guarded_finish_remove "$wt"
    exit 0
  fi

  if ! head_proven_in_merged_main; then
    exit 0
  fi

  if [ -d "$wt" ]; then
    guarded_finish_remove "$wt"
    echo "wrap-up: removed worktree $wt"
  fi
}

# Each mode ends the script, so what follows is the default: preview or apply a repo's finished work.
case "${1:-}" in
  --scheduled)
    shift
    scheduled_dry=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --dry-run) scheduled_dry=1 ;;
        --apply) scheduled_dry=0 ;;
        -h|--help) echo 'Usage: wrap-up.sh --scheduled [--dry-run|--apply]'; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
      esac
      shift
    done
    scheduled_round
    ;;
  --daily)
    shift
    scheduled_dry=0
    round_name=wrap-up-daily; round_kind=daily
    while [ $# -gt 0 ]; do
      case "$1" in
        --dry-run) scheduled_dry=1 ;;
        --apply) scheduled_dry=0 ;;
        -h|--help) echo 'Usage: wrap-up.sh --daily [--dry-run|--apply]'; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
      esac
      shift
    done
    validate_state_ttl || exit $?
    scheduled_round
    ;;
  --sync-checkouts) # the git only step on its own, for a host with no daily round (#2592)
    shift; set +e; sync_dry_arg=0
    case "${1:-}" in
      --dry-run) sync_dry_arg=1 ;;
      --apply|'') ;;
      *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
    sync_state_arg=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
    mkdir -p "$sync_state_arg"
    sync_checkouts "$sync_state_arg" "$sync_dry_arg"
    exit "$sync_stuck" ;;
  --finish-worker)
    shift; fw_args=("$@"); fw_wt=''
    while [ $# -gt 0 ]; do [ "$1" != --worktree ] || fw_wt=${2:-}; shift; done
    # The repo is read before finish_worker can delete the worktree.
    fw_repo=''
    [ -z "$fw_wt" ] || fw_repo=$(git -C "$fw_wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || fw_repo=''
    ( finish_worker "${fw_args[@]}" ) || exit $?
    # #2296: the same round the scheduled modes run, for this repo: release every failed or settled dispatch, remove every
    # settled worktree. A failure here never fails the finish.
    if [ -n "$fw_repo" ] && [ -z "${WRAP_UP_FINISH_NO_SWEEP:-}" ]; then
      fw_mode=--apply; [ "${DRY_RUN:-}" != 1 ] || fw_mode=--dry-run
      bash "$here/wrap-up.sh" --worktrees-only "$fw_mode" --repo "${fw_repo%/.git}" || echo 'wrap-up: the settled worktree round after finish-worker failed; the next wrap-up retries' >&2
    fi
    exit 0 ;;
  --branch|--head-sha|--issue|--pr) after_merge "$@"; exit 0 ;;
esac
apply=0
fleet=0
worktrees_only=0
sweep_only=0
main_update=0
repo=.
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) apply=0 ;;
    --apply) apply=1 ;;
    --stale) : ;; # Accepted for compatibility; stale cleanup is part of every apply.
    --fleet) fleet=1 ;;
    --worktrees-only) worktrees_only=1 ;;
    --sweep-only) sweep_only=1; worktrees_only=1 ;; # Only the host wide finished worktree sweep (#3053): the same rules for every repo.
    --main-update) main_update=1 ;; # With --worktrees-only: also update main and install the preset (used per fleet host).
    --repo) [ $# -ge 2 ] || { echo 'Missing --repo path' >&2; exit 2; }; repo=$2; shift ;;
    -h|--help)
      echo 'Usage: wrap-up.sh [--dry-run|--apply] [--stale] [--fleet|--sweep-only] [--repo <path>] | --scheduled [--dry-run] | --daily [--dry-run] | --sync-checkouts [--dry-run] | --branch <name> [--head-sha <sha>] ... | --finish-worker --worktree <path>'
      echo 'Worst case runtime: a dry run takes about 5 minutes for one repo. --apply is bounded by WRAP_UP_TOTAL_TIMEOUT (default 900 s), then'
      echo 'the pane close step may add up to WRAP_UP_PANE_TIMEOUT (default 1800 s), each of its calls limited to WRAP_UP_PANE_CALL_TIMEOUT (default 10 s).'
      echo 'The summary counts print before the pane step, so a caller that times out there has them. Only one --apply runs at a time (exit 75 names the holder).'
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[ "$fleet" -eq 0 ] || [ "$worktrees_only" -eq 0 ] || { echo 'wrap-up: --fleet and --worktrees-only exclude each other' >&2; exit 2; }
[ "$main_update" -eq 0 ] || [ "$sweep_only" -eq 0 ] || { echo 'wrap-up: --main-update and --sweep-only exclude each other' >&2; exit 2; }
[ "$main_update" -eq 0 ] || [ "$worktrees_only" -eq 1 ] || { echo 'wrap-up: --main-update needs --worktrees-only' >&2; exit 2; }
# A fake orca CLI means a test: never let --apply reach the real temp roots from there.
if [ "$apply" -eq 1 ] && [ -n "${ORCA_CLI_COMMAND:-}" ] && { [ -z "${WRAP_UP_SCRATCH_ROOT+x}" ] || [ -z "${WRAP_UP_LOOSE_ROOT+x}" ]; }; then
  echo 'wrap-up: ORCA_CLI_COMMAND is set (test mode); set WRAP_UP_SCRATCH_ROOT and WRAP_UP_LOOSE_ROOT before --apply' >&2; exit 2
fi
# The browser sweep stops real processes. In test mode it runs only through both fake seams, never the real ps or stop.
browser_sweep=1
if [ -n "${ORCA_CLI_COMMAND:-}" ] && { [ -z "${WRAP_UP_PS_CMD:-}" ] || [ -z "${WRAP_UP_KILL_CMD:-}" ]; }; then browser_sweep=0; fi
command -v jq >/dev/null || { echo 'wrap-up requires jq' >&2; exit 1; }
# One --apply at a time on a host: a file holding the owner's pid, created exclusively. A holder counts only while its pid is
# alive and still runs wrap-up.sh; a run that finds one prints the holder and exits 75. A dry run changes nothing and takes no lock.
apply_lock='' apply_lock_mine=0
guarded_lock_rm() { case "$1" in */wrap-up-apply.lock) rm -f "$1" ;; *) return 1 ;; esac; } # only this lock file
release_apply_lock() { if [ "$apply_lock_mine" -eq 1 ] && [ "$(cat "$apply_lock" 2>/dev/null)" = "$$" ]; then guarded_lock_rm "$apply_lock"; fi; }
take_apply_lock() {
  local dir=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team} pid i
  mkdir -p "$dir"; apply_lock="$dir/wrap-up-apply.lock"
  for i in 1 2; do
    if ( set -o noclobber; echo "$$" > "$apply_lock" ) 2>/dev/null; then apply_lock_mine=1; return 0; fi
    pid=$(cat "$apply_lock" 2>/dev/null || true)
    if [ -z "$pid" ] && [ -n "$(find "$apply_lock" -maxdepth 0 -mmin -1 2>/dev/null)" ]; then pid=starting; fi
    if [ "$pid" = starting ] || { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o command= 2>/dev/null | grep -Fq wrap-up.sh; }; then
      echo "wrap-up: another run holds the lock $apply_lock (pid $pid: $(ps -p "$pid" -o command= 2>/dev/null | cut -c1-120)); not starting" >&2
      exit 75
    fi
    guarded_lock_rm "$apply_lock"
  done
  echo "wrap-up: could not take the lock $apply_lock; not starting" >&2; exit 75
}
extra_bin=${WRAP_UP_EXTRA_BIN-/opt/homebrew/bin:/usr/local/bin}
orca_dir=$(find_orca_dir) || true
export PATH="${orca_dir:+$orca_dir:}$PATH:$HOME/.local/bin:$extra_bin"
repo=$(git -C "$repo" rev-parse --show-toplevel)
cd "$repo"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"; release_apply_lock' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
[ "$apply" -eq 0 ] || take_apply_lock
finish() { # prints every deferred and failed item with its reason; exit 1 only when something failed
  local n d; n=$(wc -l < "$tmp/failures" | tr -d ' '); d=$(wc -l < "$tmp/deferred" | tr -d ' ')
  if [ "$d" -gt 0 ]; then
    printf 'Deferred (%s), retried next run:\n' "$d"
    awk -F'\t' '{ printf "  %s: %s\n", $1, $2 }' "$tmp/deferred"
    deferred_note "$tmp/deferred"; printf '\n'
  fi
  if [ "$n" -gt 0 ]; then
    printf 'Failures (%s), retried next run:\n' "$n"
    awk -F'\t' '{ printf "  %s: %s\n", $1, $2 }' "$tmp/failures"
    exit 1
  fi
  exit "$inventory_failed"
}
# Failure ledger. An item wrap-up could not clean is named here with its reason and printed at the end; the run exits
# non-zero and the next run tries it again. A file, so a call made in a subshell still records.
failures_file="$tmp/failures"
: > "$failures_file"
deferred_file="$tmp/deferred"
: > "$deferred_file"
# Every call to git on the network, gh and orca goes through bounded: at most WRAP_UP_CALL_TIMEOUT seconds each (default 60),
# and none starts once WRAP_UP_TOTAL_TIMEOUT seconds (default 900) have passed. Runs the call in its own process group and
# kills the group. Exit 124 means timed out or skipped; either is recorded.
call_timeout=${WRAP_UP_CALL_TIMEOUT:-60}
total_timeout=${WRAP_UP_TOTAL_TIMEOUT:-900}
deadline=$((SECONDS+total_timeout))
optional_deadline=$deadline
# A scheduled round gives each slow optional step its own short limit, never past the repo deadline (#2383: fresh limits after
# it ran a child into the round's kill, exit 124). A manual run keeps the overall deadline.
begin_optional() {
  local s=${1:-${WRAP_UP_OPTIONAL_STEP:-20}}
  optional_deadline=$deadline
  if [ -n "${WRAP_UP_SCHEDULED_CHILD:-}" ] && [ "$((SECONDS + s))" -lt "$deadline" ]; then optional_deadline=$((SECONDS + s)); fi
}
optional_ok() { [ "$SECONDS" -lt "$optional_deadline" ]; }
optional_stop() { echo "Warning: $1 stopped at its time limit; the rest waits for the next run." >&2; }
bounded() {
  local left=$((deadline-SECONDS)) t rc=0
  bounded_rc=0 bounded_skipped=0 bounded_noted=0
  if [ "$left" -le 0 ]; then
    bounded_rc=124 bounded_skipped=1
    [ -e "$tmp/limit-noted" ] || { : > "$tmp/limit-noted"; defer_item run "overall time limit of ${total_timeout}s reached; later calls skipped"; }
    return 124
  fi
  t=$call_timeout; [ "$left" -ge "$t" ] || t=$left
  timed "$t" "$@" || rc=$?
  bounded_rc=$rc
  if [ "$rc" -eq 124 ]; then bounded_noted=1; defer_item "${1##*/} ${2:-} ${3:-}" "timed out after ${t}s"; fi
  return "$rc"
}
# Preview also refreshes tracking refs; only apply changes branches or worktrees.
# Called after terminal close so a slow fetch or PR lookup cannot spend the round before any terminal is closed.
refresh_refs() {
  begin_optional "${WRAP_UP_SCHEDULED_CALL_TIMEOUT:-30}"
  fetch_ok=1; fetch_late=0
  bounded git fetch --prune origin || { [ "$bounded_rc" -ne 124 ] || fetch_late=1; lookup_failed 'git fetch' 'failed or timed out; refs may be stale, so fewer items qualify'; fetch_ok=0; }
  git for-each-ref --format='%(refname) %(objectname)' refs/remotes/origin > "$tmp/remote-planned"
  git rev-parse --verify origin/main >/dev/null
  # One PR lookup for all local and remote branches. An open PR wins over an older closed PR.
  local prs_len=0 prs_rc=0 n=0
  pr_ok=1; pr_late=0
  merged_prs_ok=0
  open_prs_ok=1; open_prs_late=0
  if ! bounded gh pr list --state all --limit 1000 --json headRefName,headRefOid,state > "$tmp/prs"; then
    prs_rc=$bounded_rc
    [ "$prs_rc" -ne 124 ] || pr_late=1
    echo 'Warning: PR lookup unavailable; using ancestry only, stale branches not listed.' >&2
    lookup_failed 'PR lookup' 'unavailable; closed-PR branches not cleaned this run'
    echo '[]' > "$tmp/prs"; pr_ok=0
  fi
  jq -e 'type == "array"' "$tmp/prs" >/dev/null
  jq -r '.[] | select(.state == "OPEN") | .headRefName' "$tmp/prs" | sort -u > "$tmp/open"
  jq -r 'group_by(.headRefName)[] | select(any(.[]; .state == "OPEN") | not) | select(any(.[]; .state == "MERGED" or .state == "CLOSED")) | .[0].headRefName' "$tmp/prs" > "$tmp/closed"
  jq -r 'group_by(.headRefName)[] | select(any(.[]; .state == "OPEN") | not) | .[] | select(.state == "MERGED") | .headRefOid // empty' "$tmp/prs" > "$tmp/merged-heads"
  jq -r '.[] | select(.state == "OPEN") | .headRefOid // empty' "$tmp/prs" | sort -u > "$tmp/open-heads"
  prs_len=$(jq 'length' "$tmp/prs")
  # The prune deletes every branch without an open PR, so it asks for open PRs alone: the list above stops at 1000 of any state.
  # A list that reaches its limit may be cut short, so it counts as unreadable. Also needed before trusting a fallback merged list
  # (skipped after a timeout so one slow lookup is not retried and double-deferred).
  if [ "$prune" -eq 1 ] || { [ "$pr_ok" -eq 0 ] && [ "$prs_rc" -ne 124 ]; } || [ "$prs_len" -ge 1000 ]; then
    if bounded gh pr list --state open --limit 1000 --json headRefName,headRefOid > "$tmp/open-prs" \
      && n=$(jq -e 'if type == "array" then length else error end' "$tmp/open-prs" 2>/dev/null) && [ "$n" -lt 1000 ]; then
      { cat "$tmp/open"; jq -r '.[] | .headRefName // empty' "$tmp/open-prs"; } | sort -u > "$tmp/open.all" && mv "$tmp/open.all" "$tmp/open"
      { cat "$tmp/open-heads"; jq -r '.[] | .headRefOid // empty' "$tmp/open-prs"; } | sort -u > "$tmp/open-heads.all" && mv "$tmp/open-heads.all" "$tmp/open-heads"
    else
      open_prs_ok=0
      [ "$bounded_rc" -ne 124 ] || open_prs_late=1
    fi
  fi
  # When the full PR list failed (not timed out) or hit its 1000-row cap, batch-fetch merged PR head SHAs so squash-merged
  # clean worktrees are still recognized as settled once the open PR list is confirmed complete.
  if { { [ "$pr_ok" -eq 0 ] && [ "$prs_rc" -ne 124 ]; } || [ "$prs_len" -ge 1000 ]; } && [ "$open_prs_ok" -eq 1 ]; then
    if bounded gh pr list --state merged --limit 200 --json headRefName,headRefOid > "$tmp/merged-prs" \
      && jq -e 'type == "array"' "$tmp/merged-prs" >/dev/null 2>&1; then
      {
        cat "$tmp/merged-heads"
        jq -r --rawfile open "$tmp/open" --rawfile open_heads "$tmp/open-heads" '
          ($open | split("\n") | map(select(. != ""))) as $ob
          | ($open_heads | split("\n") | map(select(. != ""))) as $oh
          | .[] | select((.headRefName // "") as $b | ($ob | index($b)) == null)
          | (.headRefOid // "") as $h
          | select($h != "" and ($oh | index($h)) == null)
          | $h
        ' "$tmp/merged-prs"
      } | sort -u > "$tmp/merged-heads.all" && mv "$tmp/merged-heads.all" "$tmp/merged-heads"
      merged_prs_ok=1
    fi
  fi
}
fetch_ok=1; fetch_late=0; open_prs_ok=1; open_prs_late=0
pr_ok=1; pr_late=0; merged_prs_ok=0
echo '[]' > "$tmp/prs"
: > "$tmp/open"
: > "$tmp/closed"
: > "$tmp/merged-heads"
: > "$tmp/open-heads"
: > "$tmp/active"
inventory_read=0; inventory_unavailable_late=0; active_late=0; active_fail=0
# Records why $tmp/active got '*': "late" (timed out or budget spent) vs "fail" (any other reason).
mark_active_incomplete() {
  echo '*' >> "$tmp/active"
  if [ "$1" = late ]; then active_late=1; inventory_late=1
  else active_fail=1; fi
}
# A dispatch of an unpaired peer counts as ended once this host has seen it unpaired for 7 days (#2590). Orca cannot show its
# age here, so the first sighting is recorded in the state dir, on --apply only: a dry run never writes state.
unpaired_seen=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}/wrap-up-unpaired-seen
unpaired_expired() { # <dispatch id>
  local first
  first=$(awk -F '\t' -v d="$1" '$1 == d { print $2; exit }' "$unpaired_seen" 2>/dev/null)
  if [ -z "$first" ]; then
    [ "$apply" -ne 1 ] || { mkdir -p "$(dirname "$unpaired_seen")" && printf '%s\t%s\n' "$1" "$(date +%s)" >> "$unpaired_seen"; } 2>/dev/null || true
    return 1
  fi
  [ $(( $(date +%s) - first )) -ge $((7 * 86400)) ]
}
# Asks Orca about each unsettled row of the worker-list page(s) in $1; paths a live one names go to $tmp/active.
resolve_dispatch_rows() {
  local dispatch status owned row_path
  while IFS=$'\t' read -r dispatch status owned row_path; do
    [ -n "$dispatch" ] || continue
    # #2383: a coordinator-only dispatch with no workspace. worker-show adds nothing to the list row (no path), and a host
    # holds hundreds of them, so they are not asked about: unsettled, with no worktree of its own.
    if [ "$status" = unsupervised ] && [ -z "$row_path" ]; then dispatch_run=1; continue; fi
    # A never-settled dispatch Orca already could not show owns nothing, and the Run home does not get it back: do not ask again.
    if [ "$status" = start_unknown ] && [ "$owned" = free ] && grep -Fxq -- "$dispatch" "$gone_dispatches" 2>/dev/null; then
      continue
    fi
    if "$orca" orchestration worker-show --dispatch "$dispatch" --json > "$tmp/show"; then
      # Any dispatch still live on this host may hold a temp browser; its output names no run, so do not guess from words.
      [ -z "$(jq -c "$(jq_dispatch_ended_def)"'select(.result | ended | not)' "$tmp/show")" ] || dispatch_run=1
      jq -r "$(jq_dispatch_ended_def)"'select(.result | ended | not) | .result | (.terminal | objects | (.cwd // .worktreePath // empty)), ((.workspace // .worker.worktreeId // .projection.workspace.id // "") | split("::")[1] // empty)' "$tmp/show" >> "$tmp/active"
    elif [ "$status" = pending ]; then
      # Never started: no worker and no worktree, so worker-show has nothing to return.
      echo "Warning: worker-show failed for pending dispatch $dispatch; skipped." >&2
    elif [ "$status" = start_unknown ] && [ "$owned" = free ] && jq -e '.error.code == "dispatch_not_found"' "$tmp/show" >/dev/null 2>&1; then
      # Never settled: Orca keeps no terminal, workspace or time for it, and cannot show it, so it owns no browser and no worktree.
      echo "Warning: worker-show failed for never-settled dispatch $dispatch; skipped, not asked about again." >&2
      # Only --apply records it: a dry run reads the file and never creates or changes it.
      [ "$apply" -ne 1 ] || { mkdir -p "$(dirname "$gone_dispatches")" && printf '%s\n' "$dispatch" >> "$gone_dispatches"; } 2>/dev/null || true
    elif jq -e '.error.code == "remote_runtime_unavailable" or .error.code == "peer_changed" or (.error.message | startswith("Unknown environment") or startswith("Remote Dispatch"))' "$tmp/show" >/dev/null 2>&1; then
      # Ran on a host this one no longer pairs with (peer_changed), or one that is offline now (issue 855): its worktree and browser live
      # there, that host's wrap-up owns them. A path its row names may still be here, so that one stays.
      if unpaired_expired "$dispatch"; then
        # Unpaired for 7 days or more: counted as ended, so it pins nothing (#2590).
        echo "$dispatch" >> "$tmp/unpaired-expired"
        echo "Warning: dispatch $dispatch has been unpaired for 7 days; counted as ended." >&2
      else
        [ -z "$row_path" ] || echo "$row_path" >> "$tmp/active"
        echo "Warning: worker-show failed for dispatch $dispatch on an unpaired host; skipped." >&2
      fi
    else
      echo "Warning: worker-show failed for $dispatch; retaining all worktrees." >&2; lookup_failed "dispatch $dispatch" 'worker-show failed; all worktrees kept'
      if [ "$bounded_rc" -eq 124 ]; then mark_active_incomplete late; else mark_active_incomplete fail; fi
    fi
  done < <(jq -r "$(jq_dispatch_ended_def)"'.result.workers[]? | select(ended | not) | . as $row | ($row | '"$(jq_worker_row_path_expr)"') as $p | [$row.dispatchId // empty, $row.dispatchStatus // $row.state // "", (if ($row.terminal // "") != "" or ($p | length > 0) then "owned" else "free" end), $p] | @tsv' "$1")
}
# Set when an unsettled dispatch names a head-checks, QA, browser or gated run: its process may be gone while it still needs the browser.
dispatch_run=''
orca_bin=${ORCA_CLI_COMMAND:-orca}
orca_call() { bounded "$orca_bin" "$@"; }
orca=orca_call
# Close finished terminals on the local host and every listed environment, before the worktree check reads the inventory.
# A released dispatch has no agentTerminalHandle and its leftover terminals still look connected, so a terminal is linked to
# dispatches by handle and by worktree path. Closed: a terminal of a settled dispatch, one whose process exited, or one with
# any other on a path where every dispatch is settled (shells, worker-pane.sh panes, an agent idle at its prompt). Kept: our own,
# a Run coordinator's, a live dispatch's, a lead- worktree's, one with output in the last 10 minutes (a correction pass runs on a
# settled dispatch), a running agent, one outside a worktree, and the main checkout's. A local terminal with no dispatch and
# no running agent is closed (issue 551), on the coordinator and on a fleet host (--worktrees-only). A scheduled
# round closes that local shell once it has had no output for 60 minutes; newer output stays. A shell whose worktree
# path, worktree id, or cwd is a live dispatch's worktree, or a directory inside it, stays open on a scheduled round
# and on a manual run. Every run, manual or scheduled, also closes a
# terminal that is asleep: liveness sleep or exited, or a shell at its prompt with no output for that same
# 60 minutes when no unsettled dispatch owns it. A connected agent with no dispatch record is an owner session and stays,
# on this host and on a fleet host, manual or scheduled, unless Orca reports it asleep. A dispatch that is running, ready,
# pending or waiting keeps the terminal unless liveness is sleep or exited. The prompt is the last non-empty line, so a
# progress line, a heading or a wait for a reply does not count. The same screen read keeps a terminal whose preview shows
# an unanswered question, a pending ask, or an escalation, or whose terminal show reports agentWait, even when the dispatch
# looks settled. List preview can be scrollback from before a full-screen agent started, so the round reads the current
# screen of idle terminals before it decides. On another environment a terminal with no dispatch record and no running
# agent stays kept as unknown owner (a dev server, another coordinator), unless it is asleep or its worktree was removed
# by this run: a second pass over the environments, after the worktree step, closes those. Only a shell with no running
# agent, at a path the environment no longer reports; scheduled rounds close those too. A running agent in a removed
# worktree stays open until its dispatch settles (the gap: a manual run closes it).
# worker-list without --run covers every Run only when the caller has no terminal handle, so the reads clear it. They ask for
# the non released states plus the newest page, not one list per past Run (#2836). A Run can live on any Orca, so one inventory
# of this Orca and the paired ones serves all of them. An unread local Orca closes nothing. An unread paired Orca (#2836)
# only loses its own closes and releases: this host's closes and worktree prune go on without its records.
# Each Orca is read directly, so no --include-remote: with it one unreachable host makes a whole Run answer ok:false.
term_closed=0; term_kept=0
main_path=$(git worktree list --porcelain | sed -n '1s/^worktree //p'); main_path=$(cd "$main_path" 2>/dev/null && pwd -P || printf '%s' "$main_path")
: > "$tmp/closing"
: > "$tmp/removed-paths"
: > "$tmp/local-terminals"
terminals_have=0
orca_wt_full=0
terminals_read=0
# A scheduled round sets WRAP_UP_SKIP_HOST_WIDE for every repo after the first: terminals, dispatch release, browsers, idle
# worktrees, Chrome clones, agent temp files and worker panes cover the whole host, so one pass per round is enough.
host_wide=1; [ -z "${WRAP_UP_SKIP_HOST_WIDE:-}" ] || host_wide=0
# The daily prune (#1853): keep main, production, staging and active work, delete every other worktree and branch. "remote"
# (the coordinator host) also deletes origin branches. Every delete is written to the restore log first.
prune=0; prune_remote=0; prune_block=''
case "${WRAP_UP_DAILY_PRUNE:-}" in local) prune=1 ;; remote) prune=1; prune_remote=1 ;; esac
: > "$tmp/kept-terminals"
terminal_kept() { printf 'Kept terminal %s (%s, %s)\n' "$1" "$2" "$3"; printf '%s %s\n' "$2" "$1" >> "$tmp/kept-terminals"; term_kept=$((term_kept+1)); }
close_terminal_err='close failed'
# terminal show keeps a closed session with no state or status field. Live means this handle is still connected.
# A list payload, a missing handle, or connected false is not a live session.
terminal_show_live() {
  jq -e --arg h "$1" '
    def term:
      if (.result.terminal | type) == "object" then .result.terminal
      elif (.result | type) == "object" and ((.result.handle | type) == "string") then .result
      else {} end;
    .ok == true and (term | .handle == $h and .connected == true and .writable != false
      and .state != "closed" and .status != "closed" and .orphaned != true)
  ' >/dev/null 2>&1
}
close_terminal() {
  local h='' a show rc=0
  for a in "$@"; do h=$a; done
  close_terminal_err='close failed'
  "$orca" terminal close "$@" >/dev/null 2>&1 || rc=$?
  show=$("$orca" terminal show "$@" --json 2>/dev/null) || true
  if printf '%s' "$show" | terminal_show_live "$h"; then
    close_terminal_err="terminal still open after close: $h"
    return 1
  fi
  if [ "$rc" -eq 0 ]; then return 0; fi
  # The command failed. Show can still prove the session is gone.
  printf '%s' "$show" | jq -e --arg h "$h" '
    def term:
      if (.result.terminal | type) == "object" then .result.terminal
      elif (.result | type) == "object" and ((.result.handle | type) == "string") then .result
      else {} end;
    .ok == true and (term | .handle == $h and (.connected == false or .writable == false or .orphaned == true or .state == "closed" or .status == "closed"))
  ' >/dev/null 2>&1
}
# Prints the next page cursor, or nothing on the last page. Fails when a page cannot prove it is the last one.
# Current Orca has top level nextCursor, absent on the last page; older Orca has page.hasMore; 1.4.246 has neither.
next_page_cursor() {
  jq -r 'def cursor: if type == "string" and length > 0 then . else error("bad cursor") end;
    .result | if has("page") then
      if .page.hasMore == true then .page.nextCursor | cursor
      elif .page.hasMore == false then ""
      else error("bad page") end
    elif .nextCursor != null then .nextCursor | cursor
    elif (.workers | length) < 100 then ""
    else error("full page without a cursor") end' "$1" 2>/dev/null
}
# One worker-list page into $tmp/h-page. Clearing the terminal handle makes the list cover every Run, never only a bound one.
# Returns 1 when the call failed and 2 when the answer is not a whole list: of every Run, or of the one --run names.
# A failed read is tried 3 times and each failure is logged with $page_label (#2864). A timeout is not retried (bounded has
# spent the time and listed it), nor is an answer that page_answer_final knows. page_scope=any skips the scope check.
page_label='' page_scope=''
page_read_warn() { echo "Warning: worker-list read failed on ${1:-local} ($2): $3" >&2; }
# The last answer says this Orca has no --terminal-state.
no_state_filter() { jq -e '.error | .code == "invalid_argument" and (.message | test("terminal-state"))' "$tmp/h-page" >/dev/null 2>&1; }
worker_page() { # <env> [worker-list args...]
  local env=$1 eargs=() scope=${page_scope:-all} try=1 rc why
  shift
  [ "${1:-}" != --run ] || scope=flag
  [ -z "$env" ] || eargs=(--environment "$env")
  while :; do
    rc=0
    ORCA_TERMINAL_HANDLE='' "$orca" orchestration worker-list ${eargs[@]+"${eargs[@]}"} "$@" --json > "$tmp/h-page" 2> "$tmp/h-page-err" || rc=1
    [ "$rc" -ne 0 ] || jq -e '.ok != false and (.result.workers | type == "array") and (.result.truncated != true)
      and ($scope == "any" or (.result.scope.source // $scope) == $scope)' --arg scope "$scope" "$tmp/h-page" >/dev/null 2>&1 || rc=2
    [ "$rc" -ne 0 ] || return 0
    ! no_state_filter || return "$rc"
    if [ "$bounded_rc" -eq 124 ]; then why='timed out or out of time'; else why=$(page_fail_reason "$(head -n 1 "$tmp/h-page-err")" < "$tmp/h-page"); fi
    page_read_warn "$env" "${page_label:-newest page}, try $try of 3" "$why"
    { [ "$bounded_rc" -ne 124 ] && [ "$try" -lt 3 ]; } || return "$rc"
    ! page_answer_final < "$tmp/h-page" || return "$rc"
    sleep "$((try * ${WRAP_UP_PAGE_RETRY_WAIT:-1}))"; try=$((try+1))
  done
}
# A full page without a cursor is the last page when the rows end exactly there (#2864: 200 and 2100 retained workers kept
# every worktree on two hosts). Proof: this Orca gives a cursor when it leaves rows out, which one row less per page shows.
full_page_is_last() { # <env> <state>
  jq -e '(.result | has("page") | not) and .result.nextCursor == null and (.result.workers | length) == 100' "$tmp/h-page" >/dev/null 2>&1 || return 1
  worker_page "$1" --terminal-state "$2" --limit 99 || return 1
  jq -e '(.result.workers | length) == 99 and (.result.nextCursor | type == "string" and length > 0)' "$tmp/h-page" >/dev/null 2>&1
}
# Appends every page of the states that are not released to $2: a worker that has not ended is in one of them. Returns 9
# when this Orca has no --terminal-state, 1 or 2 as worker_page does, 3 on bad paging, 4 when the terminal budget is spent.
read_open_workers() { # <env> <out> <1 when the terminal budget applies> [base call timeout]
  local state cursor args rc page page_label
  for state in active reclaimable retained release_pending release_unknown; do
    cursor='' page=0
    : > "$tmp/h-cursors"
    while :; do
      page=$((page+1)); page_label="state=$state page=$page"
      if [ "$3" = 1 ]; then
        ! terminal_budget_spent || return 4
        terminal_cap_call_timeout "$4"
      fi
      args=(--terminal-state "$state" --limit 100); [ -z "$cursor" ] || args+=(--cursor "$cursor")
      rc=0; worker_page "$1" "${args[@]}" || rc=$?
      if [ "$rc" -ne 0 ]; then
        ! no_state_filter || return 9
        return "$rc"
      fi
      cat "$tmp/h-page" >> "$2"
      if ! cursor=$(next_page_cursor "$tmp/h-page"); then
        ! full_page_is_last "$1" "$state" || break
        page_read_warn "$1" "$page_label" 'full page without a cursor, or a bad cursor'; return 3
      fi
      [ -n "$cursor" ] || break
      if grep -Fxq -- "$cursor" "$tmp/h-cursors"; then page_read_warn "$1" "$page_label" 'repeated cursor'; return 3; fi
      printf '%s\n' "$cursor" >> "$tmp/h-cursors"
    done
  done
}
# For an Orca without --terminal-state: every page of every Run in $tmp/h-runs, appended to $2.
read_run_workers() { # <env> <out> <base call timeout>
  local run cursor args
  while IFS= read -r run <&3; do
    cursor=''
    : > "$tmp/h-cursors"
    while :; do
      ! terminal_budget_spent || return 4
      terminal_cap_call_timeout "$3"
      args=(--run "$run" --limit 100); [ -z "$cursor" ] || args+=(--cursor "$cursor")
      worker_page "$1" "${args[@]}" || return 1
      cat "$tmp/h-page" >> "$2"
      cursor=$(next_page_cursor "$tmp/h-page") || return 3
      [ -n "$cursor" ] || break
      ! grep -Fxq -- "$cursor" "$tmp/h-cursors" || return 3
      printf '%s\n' "$cursor" >> "$tmp/h-cursors"
    done
  done 3< "$tmp/h-runs"
}
# One Orca's dispatches. Nothing is added to the shared files unless the whole read succeeds, so a paired Orca that fails
# half way leaves no partial record behind. $tmp/h-local-pages keeps this host's rows: the worktree step below reuses them.
read_dispatches() {
  local eargs=() wargs run_cursor='' base_call_timeout=$call_timeout rc=0
  [ -z "$1" ] || eargs=(--environment "$1")
  : > "$tmp/h-runs"
  : > "$tmp/h-cursors"
  : > "$tmp/h-run-coordinators"
  : > "$tmp/h-env-pages"
  # The Run list is for the coordinator terminals, which are never closed.
  while :; do
    if terminal_budget_spent; then
      echo 'Warning: terminal closes used their time limit; the rest wait for the next run.' >&2
      defer_item "terminals${1:+ on $1}" 'time limit used; next run'; return 1
    fi
    terminal_cap_call_timeout "$base_call_timeout"
    wargs=(); [ -z "$run_cursor" ] || wargs=(--cursor "$run_cursor")
    if ! "$orca" orchestration run-list ${eargs[@]+"${eargs[@]}"} ${wargs[@]+"${wargs[@]}"} --full --json > "$tmp/h-page" 2>/dev/null \
      || ! jq -e '.ok != false and (.result.runs | type == "array") and (.result.truncated != true)' "$tmp/h-page" >/dev/null 2>&1 \
      || ! run_cursor=$(next_page_cursor "$tmp/h-page") || grep -Fxq -- "$run_cursor" "$tmp/h-cursors"; then
      echo "Warning: Run list incomplete on ${1:-local}; closing no terminals there." >&2; return 1
    fi
    jq -r '.result.runs[].id' "$tmp/h-page" >> "$tmp/h-runs"
    jq -r '.result.runs[].coordinator_handle // empty' "$tmp/h-page" >> "$tmp/h-run-coordinators"
    [ -n "$run_cursor" ] || break
    printf '%s\n' "$run_cursor" >> "$tmp/h-cursors"
  done
  read_open_workers "$1" "$tmp/h-env-pages" 1 "$base_call_timeout" || rc=$?
  if [ "$rc" -eq 0 ]; then
    # The newest page adds a worker whose terminal is still starting, and the recently released ones whose leftover
    # terminals still look connected.
    if terminal_budget_spent; then rc=4
    else
      terminal_cap_call_timeout "$base_call_timeout"
      worker_page "$1" --limit 100 || rc=$?
      [ "$rc" -ne 0 ] || cat "$tmp/h-page" >> "$tmp/h-env-pages"
    fi
  elif [ "$rc" -eq 9 ]; then
    rc=0; : > "$tmp/h-env-pages"
    read_run_workers "$1" "$tmp/h-env-pages" "$base_call_timeout" || rc=$?
  fi
  case "$rc" in
    0) ;;
    3) echo "Warning: coordinator dispatch pagination incomplete on ${1:-local}; closing no terminals there." >&2; return 1 ;;
    4) echo "Warning: dispatch discovery hit terminal time limit on ${1:-local}; closing no terminals there." >&2
       defer_item "terminals${1:+ on $1}" 'time limit used; next run'; return 1 ;;
    *) echo "Warning: coordinator dispatch discovery failed on ${1:-local}; closing no terminals there." >&2
       lookup_failed "terminals${1:+ on $1}" 'dispatch discovery failed; none closed'; return 1 ;;
  esac
  # One row per dispatch: the state pages and the newest page overlap.
  jq -s -c '{ok: true, result: {workers: ([.[].result.workers[]] | unique_by(.dispatchId // tojson))}}' "$tmp/h-env-pages" > "$tmp/h-env-rows" || return 1
  cat "$tmp/h-run-coordinators" >> "$tmp/h-coordinators"
  cat "$tmp/h-env-rows" >> "$tmp/h-workers"
  [ -n "$1" ] || cat "$tmp/h-env-rows" >> "$tmp/h-local-pages"
  jq -c --arg env "$1" '.result.workers[] | {env: $env, row: .}' "$tmp/h-env-rows" >> "$tmp/h-release-rows"
}
# Paired environments, once each by name, else id, ignoring case. This host's own entry is left out.
remote_env_ids() {
  jq -r --arg host "$(host_short)" '($host | ascii_downcase) as $h
    | [.result.environments[]
       | {id: (.id // .name // ""), key: ((.name // .id // "") | ascii_downcase), own: ((.id // "") | ascii_downcase)}
       | select(.id != "" and .own != "local" and .key != "local" and ($h == "" or .key != $h))]
    | reduce .[] as $e ([]; if any(.[]; .key == $e.key or .id == $e.id) then . else . + [$e] end)
    | .[].id' "$tmp/envs"
}
terminal_cap_call_timeout() { # <base call timeout>: cap call_timeout inside terminal_dispatches to remaining terminal budget
  local base=$1 rem
  call_timeout=$base
  if [ -n "${WRAP_UP_SCHEDULED_CHILD:-}" ] && [ -n "${WRAP_UP_TERMINAL_BUDGET:-}" ]; then
    rem=$((terminal_step_start + WRAP_UP_TERMINAL_BUDGET - SECONDS))
    [ "$rem" -ge 1 ] || rem=1
    [ "$rem" -ge "$call_timeout" ] || call_timeout=$rem
  fi
}
terminal_dispatches() {
  local env_id base_call_timeout=$call_timeout
  local call_timeout=$base_call_timeout
  : > "$tmp/h-workers"
  : > "$tmp/h-local-pages"
  : > "$tmp/h-coordinators"
  : > "$tmp/h-release-rows"
  : > "$tmp/env-ids"
  # This host first: its rows protect the worktrees whatever the paired hosts do.
  read_dispatches '' || return 1
  local_dispatches_ok=1
  terminal_cap_call_timeout "$base_call_timeout"
  if ! "$orca" environment list --json > "$tmp/envs" 2>/dev/null || ! jq -e '.ok != false and (.result.environments | type == "array") and (.result.truncated != true)' "$tmp/envs" >/dev/null 2>&1; then
    echo 'Warning: Orca environment list unavailable; closing no terminals.' >&2; return 1
  fi
  # A paired Orca that cannot be read is left out of env-ids, so nothing is closed or released there.
  while IFS= read -r env_id <&3; do
    [ -n "$env_id" ] || continue
    if terminal_budget_spent; then
      echo "Warning: terminal closes used their time limit; $env_id waits for the next run." >&2
      defer_item "terminals on $env_id" 'time limit used; next run'; continue
    fi
    if read_dispatches "$env_id"; then printf '%s\n' "$env_id" >> "$tmp/env-ids"; fi
  done 3< <(remote_env_ids)
}
# A scheduled child gives the terminal step its own budget, so slow remote listings and closes cannot spend the repo's time
# before the worktree prune, which is the step that frees disk. What is left waits for the next round.
terminal_step_start=$SECONDS
terminal_budget_spent() {
  [ -n "${WRAP_UP_SCHEDULED_CHILD:-}" ] && [ -n "${WRAP_UP_TERMINAL_BUDGET:-}" ] \
    && [ $((SECONDS - terminal_step_start)) -ge "$WRAP_UP_TERMINAL_BUDGET" ]
}
close_finished_terminals() {
  local env=$1 label=${1:-local} late=${2:-0} eargs=() handle reason action
  [ -z "$env" ] || eargs=(--environment "$env")
  # A remote terminal reports its own host's path. A removed worktree is matched to the paths this environment reports
  # for the same repo and branch, never to the coordinator's local path. A path counts as gone only when a fresh
  # listing from the same environment no longer reports it: a checkout that still exists on the branch keeps its shells.
  # An unreadable, empty or truncated listing leaves nothing gone.
  : > "$tmp/h-gone"
  if [ -n "$env" ]; then
    if ! "$orca" worktree list --environment "$env" --json > "$tmp/h-env-worktrees" 2>/dev/null \
      || ! jq -e '.ok != false and (.result.worktrees | type == "array") and (.result.worktrees | length) > 0 and (.result.truncated != true)' "$tmp/h-env-worktrees" >/dev/null 2>&1; then
      echo "Warning: worktree list unavailable on $label; no removed worktree matched there." >&2
    else
      jq -r --rawfile gone "$tmp/removed-paths" --arg env "$env" --slurpfile fresh "$tmp/h-env-worktrees" '
        def br: (.branch // "") | sub("^refs/heads/"; "");
        def path: .path // .workspacePath // "";
        ($gone | split("\n")) as $g
        | [$fresh[0].result.worktrees[] | path] as $live
        | [.result.worktrees[]? | select((.hostId // "local") == "local" and (path as $p | $g | index($p)) != null)] as $loc
        | .result.worktrees[]? | select((.hostId // "local") == $env) | . as $r
        | select(path != "" and ((path as $p | $live | index($p)) == null)
            and any($loc[]; .repoId == $r.repoId and (br | length) > 0 and br == ($r | br))) | path' "$tmp/orca-worktrees" > "$tmp/h-gone" 2>/dev/null || : > "$tmp/h-gone"
    fi
  else
    cp "$tmp/removed-paths" "$tmp/h-gone"
  fi
  if ! "$orca" terminal list ${eargs[@]+"${eargs[@]}"} --json > "$tmp/h-terminals" 2>/dev/null \
    || ! jq -e '.ok != false and (.result.terminals | type == "array") and (.result.truncated != true)' "$tmp/h-terminals" >/dev/null 2>&1; then
    echo "Warning: terminal inventory incomplete on $label; closing nothing there." >&2; lookup_failed "terminals on $label" 'inventory incomplete; none closed'; return 0
  fi
  # Kept for the later steps of this run, so they do not list this host's terminals again (#1314).
  [ -n "$env" ] || cp "$tmp/h-terminals" "$tmp/local-terminals" 2>/dev/null || :
  # List preview can lag a full-screen agent. Only idle terminals are worth a show; a fresh one is still working.
  : > "$tmp/h-idle-handles"
  jq -r --arg idle_ms "${WRAP_UP_IDLE_SHELL_MS:-3600000}" '
    .result.terminals[]?
    | select(.connected != false and .writable != false)
    | select((.lastOutputAt | type) == "number" and .lastOutputAt <= (now * 1000 - ($idle_ms | tonumber)))
    | .handle' "$tmp/h-terminals" > "$tmp/h-idle-handles" 2>/dev/null || :
  : > "$tmp/h-screens"
  while IFS= read -r handle; do
    [ -n "$handle" ] || continue
    show=$("$orca" terminal show ${eargs[@]+"${eargs[@]}"} --terminal "$handle" --json 2>/dev/null) || continue
    printf '%s' "$show" | jq -c --arg h "$handle" '
      def term:
        if (.result.terminal | type) == "object" then .result.terminal
        elif (.result | type) == "object" and ((.result.handle | type) == "string") then .result
        else empty end;
      term | select(.handle == $h) | {handle, preview, liveness, agentIdentity, lastOutputAt}
        + (if has("agentWait") then {agentWait} else {} end)
    ' >> "$tmp/h-screens" 2>/dev/null || true
  done < "$tmp/h-idle-handles"
  if [ -s "$tmp/h-screens" ] && jq -s '.' "$tmp/h-screens" > "$tmp/h-screens.json"; then
    if jq --slurpfile screens "$tmp/h-screens.json" '
      ($screens[0] | map(select((.handle | type) == "string" and .handle != "")) | map({(.handle): .}) | add // {}) as $by
      | .result.terminals |= map(
          if $by[.handle] == null then .
          else . as $t | $by[.handle] as $s
            | .preview = (if ($s.preview | type) == "string" and $s.preview != "" then $s.preview else $t.preview end)
            | .liveness = (if ($s.liveness | type) == "string" then $s.liveness else $t.liveness end)
            | .agentIdentity = (if ($s | has("agentIdentity")) then $s.agentIdentity else $t.agentIdentity end)
            | .lastOutputAt = (if ($s.lastOutputAt | type) == "number" then $s.lastOutputAt else $t.lastOutputAt end)
            | .agentWait = (if ($s | has("agentWait")) then $s.agentWait else $t.agentWait end)
          end)
    ' "$tmp/h-terminals" > "$tmp/h-terminals-rich"; then
      mv "$tmp/h-terminals-rich" "$tmp/h-terminals"
    fi
  fi
  jq -r -s --slurpfile terms "$tmp/h-terminals" --rawfile coordinators "$tmp/h-coordinators" --arg own "${ORCA_TERMINAL_HANDLE:-}" --arg scheduled "${WRAP_UP_SCHEDULED_CHILD:-}" --arg idle_ms "${WRAP_UP_IDLE_SHELL_MS:-3600000}" --arg main "$main_path" --arg local "${env:-}" --rawfile gone "$tmp/h-gone" "$(jq_dispatch_ended_def)"'
    def outcome_of: (.outcome // .projection.outcome // "");
    def settled:
      ((.dispatchStatus // .state // "") == "done")
      or ((outcome_of) as $o | ["worker_done","succeeded","completed","failed","cancelled","stopped","done"] | index($o))
      or (.stage == "released" or .stage == "process_stopped")
      or ((.terminalState // "") as $t | ["released","release_unknown","gone","missing","closed"] | index($t))
      or ended
      or (live_of == "exited" or live_of == "sleep");
    def at_prompt:
      def vis: gsub("^[[:space:]]+|[[:space:]]+$"; "");
      ((.preview // "") | split("\n") | map(vis) | map(select(length > 0)) | last // "") as $last
      | (
          ($last | test("^(❯|⏵|\\$|%)"))
          or ($last | test("bypass permissions|shift\\+tab to cycle"))
        );
    def idle_prompt:
      (.lastOutputAt | type) == "number"
      and .lastOutputAt <= (now * 1000 - ($idle_ms | tonumber))
      and at_prompt;
    def owner_session: .agentIdentity != null and .connected != false and .writable != false;
    def waiting_on_human:
      (.agentWait == true or (.agentWait | type) == "object")
      or (
        [.preview // "" | split("\n")[] | select(length > 0)] as $lines
        | any($lines[]; test("\\((question|escalation)\\)[[:space:]]*─"))
        or any($lines[]; test("^Question .+ sent\\.$"))
        or any($lines[]; test("^Question .+ is still pending"))
        or any($lines[]; test("^ask timeout after .+ is still pending"))
      );
    def worker_handle: .agentTerminalHandle // (.terminal | strings) // "";
    def screen_of($h):
      if $h == "" then null
      else ([$terms[0].result.terminals[] | select(.handle == $h)][0] // null)
      end;
    def blocking:
      (settled | not) and (
        worker_handle as $wh
        | if (screen_of($wh) == null) then true
          else (screen_of($wh) | (live_of == "sleep" or live_of == "exited") | not)
          end
      );
    def clean:
      if type != "string" or . == "" then ""
      elif . == "/" then "/"
      else sub("/+$"; "") end;
    def path: ((.workspace // .projection.workspace.id // .worktreeId // "") | split("::")[1] // "" | clean);
    def under($root): . == $root or startswith($root + "/");
    [.[].result.workers[]] as $w
    | $terms[0].result.terminals[] | .handle as $h | (.worktreePath // "" | clean) as $p
    | ([$w[] | select((.agentTerminalHandle // (.terminal | strings)) == $h)]) as $mine
    | ([$w[] | select($p != "" and path == $p)]) as $onpath
    | ([$w[] | select(blocking) | path | select(. != "")]) as $live_paths
    | ([ (.worktreeId // "" | if type == "string" then (split("::")[1] // "" | clean) else "" end), (.cwd // "" | clean) ]
        | map(select(. != ""))) as $places
    | (any($live_paths[]; . as $root | ($p != "" and ($p | under($root))))
        or any($places[]; . as $place | any($live_paths[]; . as $root | $place | under($root)))) as $in_live
    | (.connected == false or .writable == false) as $exited
    | if $h == $own then [$h, "own terminal", "keep"]
      elif $coordinators | split("\n") | index($h) then [$h, "coordinator", "keep"]
      elif (($p | split("/") | last) // "" | startswith("lead-")) then [$h, "lead worktree", "keep"]
      elif any(($mine + $onpath)[]; blocking) or $in_live then [$h, "live dispatch", "keep"]
      elif (live_of == "sleep") or (live_of == "exited") then [$h, "sleep", "close"]
      elif owner_session and ($mine | length) == 0 and ($onpath | length) == 0 then [$h, "owner session", "keep"]
      elif waiting_on_human then [$h, "waiting on a human", "keep"]
      elif idle_prompt then [$h, "idle at prompt", "close"]
      elif $scheduled != "" and ($in_live | not) and $local == "" and $p != "" and $p != $main and ($mine | length) == 0 and .agentIdentity == null
        and (((.title // "") | test("worker-pane")) | not)
        and (.lastOutputAt | type) == "number" and .lastOutputAt <= (now * 1000 - ($idle_ms | tonumber))
        then [$h, "no dispatch, no agent, idle", "close"]
      elif ($exited | not) and (.lastOutputAt > now * 1000 - 600000 or (.agentIdentity != null and .lastOutputAt == null)) then [$h, "recent output", "keep"]
      elif ($exited | not) and has("lastOutputAt") and .lastOutputAt == null and .agentIdentity == null and ($mine | length) == 0 and ($onpath | length) == 0 then [$h, "starting up", "keep"]
      elif ($mine | length) > 0 then [$h, "settled dispatch", "close"]
      elif $exited then [$h, "exited", "close"]
      elif ($onpath | length) > 0 and ((.title // "") | test("worker-pane")) then [$h, "settled worker pane", "close"]
      elif ($onpath | length) > 0 then [$h, "settled dispatch on this path", "close"]
      elif $local != "" and $p != "" and .agentIdentity == null and (.branch // "") != "refs/heads/main" and (.branch // "") != "refs/heads/master" and ($gone | split("\n") | index($p)) then [$h, "worktree gone in this run", "close"]
      elif $local != "" and ($p == "" or .agentIdentity != null or (.branch // "") == "refs/heads/main" or (.branch // "") == "refs/heads/master") then [$h, "unknown owner, still running", "keep"]
      elif $local != "" then [$h, "unknown owner, still running", "keep"]
      elif $p == "" then [$h, "not in a worktree", "keep"]
      elif $p == $main then [$h, "main checkout", "keep"]
      elif .agentIdentity != null then [$h, "running agent", "keep"]
      elif $scheduled != "" and ((.lastOutputAt | type) != "number") then [$h, "no dispatch, no agent, output age unknown", "keep"]
      elif $scheduled != "" and .lastOutputAt > (now * 1000 - ($idle_ms | tonumber)) then [$h, "no dispatch, no agent, output within 60 minutes", "keep"]
      elif $scheduled != "" then [$h, "no dispatch, no agent, idle", "close"]
      else [$h, "no dispatch, no agent", "close"] end
    | @tsv' "$tmp/h-workers" > "$tmp/h-plan"
  while IFS=$'\t' read -r handle reason action; do
    if [ "$late" = 1 ] && [ "$reason" != 'worktree gone in this run' ]; then continue; fi
    if [ "$action" = keep ]; then terminal_kept "$handle" "$label" "$reason"; continue; fi
    if [ "$apply" -eq 1 ] && terminal_budget_spent; then
      echo 'Warning: terminal closes used their time limit; the rest wait for the next run.' >&2
      defer_item 'terminals' 'time limit used; the rest next run'; break
    fi
    printf 'Close terminal %s (%s, %s)\n' "$handle" "$label" "$reason"
    if [ "$apply" -eq 1 ]; then
      if ! close_terminal ${eargs[@]+"${eargs[@]}"} --terminal "$handle"; then
        echo "Warning: closing $handle on $label failed." >&2; delete_failed "terminal $handle ($label)" "$close_terminal_err"; continue
      fi
    fi
    [ -n "$env" ] || printf '%s\n' "$handle" >> "$tmp/closing"
    # Kept in the first pass, closed in the late one: count it once, as closed.
    if grep -Fxq -- "$label $handle" "$tmp/kept-terminals"; then term_kept=$((term_kept-1)); fi
    term_closed=$((term_closed+1))
  done < "$tmp/h-plan"
}
# Release finished workers on this Orca and every environment: state succeeded, stopped or failed, or liveness exited or sleep,
# and not yet released. A ready or in_progress worker that is live is never touched, nor the caller's or a coordinator's terminal.
# Issue 855: a row with no terminal and no terminal state was already released (the concise list drops both), and a retained
# one is Orca's final answer; asking again every round spent the whole time limit, so every later step was skipped. Releases
# also stop once half the time limit is used, so the terminal and worktree steps always get their turn. An ok:true receipt
# (released, retained, already_released) counts as released whatever the exit code.
# Issue 877: a worker that has ended (worker_done sent, stopped, exited, or a gone terminal) does not keep its
# terminal as a live dispatch when release has not finished. Terminal close runs first, so a failed or capped
# release cannot skip it. terminalState release_unknown is not asked again; the summary counts it as no action.
released_count=0
no_action_count=0
release_finished_workers() {
  local env id why label receipt receipt_rc release_started=$SECONDS
  while IFS=$'\t' read -r env id why; do
    [ -n "$id" ] || continue
    [ "$env" != - ] || env=''
    label=${env:-local}
    if [ "$why" = no-action ]; then no_action_count=$((no_action_count+1)); continue; fi
    if [ "$apply" -eq 1 ] && [ -n "${WRAP_UP_RELEASE_BUDGET:-}" ] && [ $((SECONDS-release_started)) -ge "$WRAP_UP_RELEASE_BUDGET" ]; then
      echo 'Warning: releases used their time limit; the rest wait for the next run.' >&2
      break
    fi
    if [ "$apply" -eq 1 ] && [ $((deadline-SECONDS)) -lt $((total_timeout/2)) ]; then
      echo 'Warning: releases used half the time limit; the rest wait for the next run.' >&2
      defer_item 'releases' 'half the time limit used; the rest next run'; break
    fi
    printf 'Release worker %s (%s, %s)\n' "$id" "$label" "$why"
    if [ "$apply" -eq 1 ]; then
      receipt_rc=0
      receipt=$("$orca" orchestration worker-release --dispatch "$id" ${env:+--environment "$env"} --json 2>/dev/null) || receipt_rc=$?
      if ! jq -e '.ok == true' <<< "$receipt" >/dev/null 2>&1; then
        echo "Warning: releasing $id on $label failed." >&2
        if [ "$receipt_rc" -eq 124 ] || jq -e '.error | "\(.code) \(.message)" | test("timeout|timed[ _]out"; "i")' <<< "$receipt" >/dev/null 2>&1; then
          [ "$receipt_rc" -eq 124 ] || defer_item "release $id ($label)" 'worker-release timed out' # else bounded listed it
        else fail_item "release $id ($label)" 'worker-release failed'; fi
        continue
      fi
    fi
    released_count=$((released_count+1))
  done < <(jq -r -s --rawfile coordinators "$tmp/h-coordinators" --arg own "${ORCA_TERMINAL_HANDLE:-}" "$(jq_dispatch_ended_def)"'
    def state: (.state // .dispatchStatus // "");
    def handle: (.agentTerminalHandle // (.terminal | strings) // "");
    [.[] | .env as $env | .row | state as $st | handle as $h | live_of as $live
      | (.outcome // .projection.outcome // "") as $out
      | select((.dispatchId // "") != "")
      | select(.terminalState != "released" and .terminalState != "retained" and .stage != "released")
      | select($h != "" or .terminalState != null)
      | (if (["succeeded","stopped","failed"] | index($st)) != null then "state " + $st
         elif (["exited","sleep","settled"] | index($live)) != null then "liveness " + $live
         elif (["worker_done","completed","done"] | index($out)) != null then "outcome " + $out
         elif ended then "state " + $st
         else empty end) as $why
      | select(((["ready","in_progress"] | index($st)) != null and $live == "live" and ($out == "" or $out == "in_progress") and (ended | not)) | not)
      | select($h == "" or ($h != $own and (($coordinators | split("\n")) | index($h) | not)))
      | (if .terminalState == "release_unknown" then "no-action" else $why end) as $act
      | [(if $env == "" then "-" else $env end), .dispatchId, $act]]
    | unique_by([.[0], .[1]])[] | @tsv' "$tmp/h-release-rows")
}
terminal_step_start=$SECONDS
local_dispatches_ok=0
# A sweep only run reads the dispatches and coordinators here, and closes or releases nothing.
if [ "$host_wide" -eq 1 ] && command -v "$orca_bin" >/dev/null 2>&1 && terminal_dispatches && [ "$sweep_only" -eq 0 ]; then
  terminals_read=1
  terminal_step_start=$SECONDS
  close_finished_terminals ''
  while IFS= read -r env_id; do
    [ -z "$env_id" ] || ! terminal_budget_spent || { defer_item "terminals on $env_id" 'time limit used; next run'; continue; }
    [ -z "$env_id" ] || close_finished_terminals "$env_id"
  done < "$tmp/env-ids"
  [ -z "${WRAP_UP_SCHEDULED_CHILD:-}" ] || printf 'step terminals seconds=%s\n' "$SECONDS"
fi
gone_dispatches=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}/wrap-up-gone-dispatches
if [ "$host_wide" -eq 1 ] && [ "$local_dispatches_ok" -eq 0 ] && terminal_budget_spent; then
  echo 'Warning: Orca dispatch discovery hit terminal time limit; retaining all worktrees this run.' >&2
  defer_item 'worktrees' 'terminal discovery time limit used; all kept'
  inventory_unavailable_late=1; mark_active_incomplete late
elif command -v "$orca_bin" >/dev/null 2>&1; then
  # One terminal listing per scheduled round: the first repo's child reuses the listing its close step already made (no
  # second call), saves it, and later children read that file. A terminal this run closed or planned to close is dropped,
  # so the shared file never lists one. A terminal closed since then only keeps a worktree one more round (#1314).
  terminals_ok() { jq -e '.ok != false and (.result.terminals | type == "array") and (.result.truncated != true)' "$tmp/terminals" >/dev/null 2>&1; }
  terminals_shared=0; terminals_from_snapshot=0
  bounded_rc=0 # a snapshot read makes no call, so an earlier timeout must not excuse it
  if [ -n "${WRAP_UP_TERMINALS_SNAPSHOT:-}" ] && [ -s "$WRAP_UP_TERMINALS_SNAPSHOT" ]; then
    cp "$WRAP_UP_TERMINALS_SNAPSHOT" "$tmp/terminals" && terminals_ok && terminals_shared=1 && terminals_from_snapshot=1
  elif [ -s "$tmp/local-terminals" ]; then
    cp "$tmp/local-terminals" "$tmp/terminals" && terminals_ok && terminals_shared=1
  fi
  if [ "$terminals_shared" -eq 0 ]; then "$orca" terminal list --json > "$tmp/terminals" || : > "$tmp/terminals"; fi
  if terminals_ok; then
    jq -R . "$tmp/closing" | jq -s . > "$tmp/closing-handles"
    jq --slurpfile closing "$tmp/closing-handles" '.result.terminals |= map(select(.handle as $h | ($closing[0] | index($h)) | not))' "$tmp/terminals" > "$tmp/terminals.open" \
      && mv "$tmp/terminals.open" "$tmp/terminals" || : > "$tmp/terminals"
  fi
  if terminals_ok; then
    terminals_have=1
    if [ "$terminals_from_snapshot" -eq 0 ] && [ -n "${WRAP_UP_TERMINALS_SNAPSHOT:-}" ]; then cp "$tmp/terminals" "$WRAP_UP_TERMINALS_SNAPSHOT" 2>/dev/null || :; fi
    # Unknown ownership is retained too: a live terminal can belong to another Run.
    : > "$tmp/worker-pages"
    : > "$tmp/w-cursors"
    # #2383: a host holds thousands of past dispatches (blueDevil: 116 pages, 92 s). The pages the terminal step read, or the
    # ones an earlier repo of this round saved, stand in for a second full read; live pages (newest first) are read only
    # while they still bring a new or changed row.
    snapshot=${WRAP_UP_DISPATCH_SNAPSHOT:-} cached='' from_snapshot=0
    if [ -n "$snapshot" ] && [ -s "$snapshot.pages" ] && cp "$snapshot.pages" "$tmp/worker-pages" && cp "$snapshot.active" "$tmp/active"; then
      cached="$tmp/worker-pages" from_snapshot=1
      [ ! -s "$snapshot.run" ] || dispatch_run=1
    elif [ "$local_dispatches_ok" -eq 1 ] && [ -s "$tmp/h-local-pages" ]; then
      cp "$tmp/h-local-pages" "$tmp/worker-pages"; cached="$tmp/worker-pages"
      resolve_dispatch_rows "$tmp/worker-pages"
    fi
    [ -z "$cached" ] || { cp "$cached" "$tmp/workers-cached"; cached="$tmp/workers-cached"; }
    # The states that are not released first. With them read, the newest page is enough (#2836): following it would walk
    # every released dispatch. An Orca without the filter pages the whole list as before.
    : > "$tmp/open-pages"
    open_rc=0; read_open_workers '' "$tmp/open-pages" 0 || open_rc=$?
    case "$open_rc" in
      0)
        jq -s -c --slurpfile old "${cached:-/dev/null}" '([$old[].result.workers[] | {key: (.dispatchId // ""), value: .}] | from_entries) as $seen
          | {ok: true, result: {workers: ([.[].result.workers[] | select($seen[.dispatchId // ""] != .)] | unique_by(.dispatchId // tojson))}}' "$tmp/open-pages" > "$tmp/open-new"
        cat "$tmp/open-new" >> "$tmp/worker-pages"
        resolve_dispatch_rows "$tmp/open-new"
        # So the newest page below does not ask about the same rows again.
        cat "$tmp/open-new" >> "$tmp/workers-cached"; cached="$tmp/workers-cached" ;;
      9) ;;
      3) echo 'Warning: worker-list paging incomplete; retaining all worktrees.' >&2; fail_item 'worktrees' 'worker-list paging incomplete; all kept'
         mark_active_incomplete fail ;;
      2) echo 'Warning: unexpected worker-list page shape; retaining all worktrees.' >&2; fail_item 'worktrees' 'worker-list page unreadable; all kept'
         mark_active_incomplete fail ;;
      *) echo 'Warning: dispatch discovery failed; retaining all worktrees.' >&2; lookup_failed 'worktrees' 'dispatch discovery failed; all kept'
         if [ "$bounded_rc" -eq 124 ]; then mark_active_incomplete late; else mark_active_incomplete fail; fi ;;
    esac
    cursor=''
    while [ "$open_rc" -eq 0 ] || [ "$open_rc" -eq 9 ]; do
      args=(); [ -z "$cursor" ] || args=(--cursor "$cursor")
      page_rc=0; page_scope=any worker_page '' ${args[@]+"${args[@]}"} || page_rc=$?
      cp "$tmp/h-page" "$tmp/workers"
      if [ "$page_rc" -eq 1 ]; then
        echo 'Warning: dispatch discovery failed; retaining all worktrees.' >&2; lookup_failed 'worktrees' 'dispatch discovery failed; all kept'
        if [ "$bounded_rc" -eq 124 ]; then mark_active_incomplete late; else mark_active_incomplete fail; fi; break
      fi
      if [ "$page_rc" -ne 0 ]; then
        echo 'Warning: unexpected worker-list page shape; retaining all worktrees.' >&2; fail_item 'worktrees' 'worker-list page unreadable; all kept'
        mark_active_incomplete fail; break
      fi
      if [ -n "$cached" ]; then
        jq -c --slurpfile old "$cached" '([$old[].result.workers[] | {key: (.dispatchId // ""), value: .}] | from_entries) as $seen
          | .result.workers |= map(select($seen[.dispatchId // ""] != .))' "$tmp/workers" > "$tmp/workers.new"
        cat "$tmp/workers.new" >> "$tmp/worker-pages"
        resolve_dispatch_rows "$tmp/workers.new"
        # A page of known rows only: everything older is in the cached read. An empty page proves nothing, so it is followed.
        ! jq -e --slurpfile new "$tmp/workers.new" '(.result.workers | length) > 0 and ($new[0].result.workers | length) == 0' "$tmp/workers" >/dev/null || break
      else
        cat "$tmp/workers" >> "$tmp/worker-pages"
        resolve_dispatch_rows "$tmp/workers"
      fi
      [ "$open_rc" -ne 0 ] || break
      if ! cursor=$(next_page_cursor "$tmp/workers") || grep -Fxq -- "$cursor" "$tmp/w-cursors"; then
        echo 'Warning: worker-list paging incomplete; retaining all worktrees.' >&2; fail_item 'worktrees' 'worker-list paging incomplete; all kept'
        mark_active_incomplete fail; break
      fi
      [ -n "$cursor" ] || break
      printf '%s\n' "$cursor" >> "$tmp/w-cursors"
    done
    # Saved only when whole: a later repo of this round reads it instead. The pages file goes last, so it marks a full set.
    if [ -n "$snapshot" ] && [ "$from_snapshot" -eq 0 ] && ! grep -Fxq '*' "$tmp/active"; then
      cp "$tmp/active" "$snapshot.active" && printf '%s' "$dispatch_run" > "$snapshot.run" \
        && cp "$tmp/worker-pages" "$snapshot.pages.tmp" && mv "$snapshot.pages.tmp" "$snapshot.pages" || :
    fi
    inventory_read=1
    # Discard terminals positively owned only by settled dispatches. Unknown owners stay safe.
    jq -s "$(jq_dispatch_ended_def)"'[.[].result.workers[] | .agentTerminalHandle //= (.terminal | strings)] | group_by(.agentTerminalHandle) | map(select(all(.[]; ended)) | .[0].agentTerminalHandle) | map(select(. != null))' "$tmp/worker-pages" > "$tmp/ended-handles"
    # A preview leaves the terminals it plans to close open; apply has closed them, so count them as gone in both.
    jq -R . "$tmp/closing" | jq -s . > "$tmp/closing-handles"
    jq -r --slurpfile ended "$tmp/ended-handles" --slurpfile closing "$tmp/closing-handles" '.result.terminals[] | select(.handle as $h | ($ended[0] | index($h) | not) and ($closing[0] | index($h) | not)) | .cwd // .worktreePath // empty' "$tmp/terminals" >> "$tmp/active"
  else
    echo 'Warning: Orca terminal inventory incomplete; retaining all worktrees.' >&2; lookup_failed 'worktrees' 'terminal inventory incomplete; all kept'
    if [ "$bounded_rc" -eq 124 ]; then inventory_unavailable_late=1; mark_active_incomplete late; else mark_active_incomplete fail; fi
  fi
elif [ "$worktrees_only" -eq 1 ]; then
  # A fleet host with no Orca CLI cannot prove a worktree is idle, so it keeps them all.
  echo 'Warning: Orca unavailable; retaining all worktrees.' >&2
  mark_active_incomplete fail
else
  echo 'Warning: Orca unavailable; skipping active dispatch check.' >&2
fi
# Git canonicalizes paths; Orca can report the symlink spelling (for example /var on macOS).
while IFS= read -r active_path; do
  if [ "$active_path" = '*' ]; then echo '*'
  elif [ -d "$active_path" ]; then (cd "$active_path" && pwd -P)
  else printf '%s\n' "$active_path"
  fi
done < "$tmp/active" > "$tmp/active-normalized"
mv "$tmp/active-normalized" "$tmp/active"
# Missing or malformed safety metadata never authorizes a branch deletion.
protection_ok=1; protection_late=0; protection_fail=0
: > "$tmp/protected"
default_branch=''; default_rc=0
if bounded gh repo view --json defaultBranchRef > "$tmp/default" 2>/dev/null; then
  default_branch=$(jq -er '.defaultBranchRef.name | select(type == "string" and length > 0)' "$tmp/default" 2>/dev/null) || default_branch=''
else default_rc=$bounded_rc
fi
if [ -z "$default_branch" ]; then
  default_branch=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || default_branch=''
  default_branch=${default_branch#refs/remotes/origin/}
fi
if [ -z "$default_branch" ]; then
  protection_ok=0
  if [ "$default_rc" -eq 124 ]; then protection_late=1; else protection_fail=1; fi
fi
pages_branch=''
if bounded gh api 'repos/{owner}/{repo}/pages' > "$tmp/pages" 2> "$tmp/pages-err"; then
  if jq -e 'type == "object" and (.source == null or (.source.branch | type == "string" and length > 0))' "$tmp/pages" >/dev/null 2>&1; then
    pages_branch=$(jq -r '.source.branch // empty' "$tmp/pages")
  else protection_ok=0; protection_fail=1
  fi
elif ! grep -Eq 'HTTP 404|HTTP/[^ ]+ 404' "$tmp/pages-err"; then
  protection_ok=0
  if [ "$bounded_rc" -eq 124 ]; then protection_late=1; else protection_fail=1; fi
fi
if bounded gh api --paginate 'repos/{owner}/{repo}/branches?protected=true&per_page=100' > "$tmp/protection-pages" 2>/dev/null \
  && jq -es 'length > 0 and all(.[]; type == "array" and all(.[]; .name | type == "string" and length > 0))' "$tmp/protection-pages" >/dev/null 2>&1; then
  jq -rs '.[][] | .name' "$tmp/protection-pages" > "$tmp/protected"
else
  protection_ok=0
  if [ "$bounded_rc" -eq 124 ]; then protection_late=1; else protection_fail=1; fi
fi
protected() {
  protected_reason=protected
  [ -n "$1" ] || return 1
  if [ "$1" = "$default_branch" ]; then protected_reason='default branch'; return 0; fi
  if [ "$1" = gh-pages ] || { [ -n "$pages_branch" ] && [ "$1" = "$pages_branch" ]; }; then
    protected_reason='GitHub Pages branch'; return 0
  fi
  if [ "$prune" -eq 1 ]; then
    case "$1" in main|staging|production|*/staging|*/production|HEAD) return 0 ;; esac
  else
    case "$1" in main|master|staging|production|web2/*|*/staging|*/production|HEAD|lead-queue|*/lead-queue) return 0 ;; esac
  fi
  grep -Fxq -- "$1" "$tmp/protected" && return 0
  if [ "$protection_ok" -eq 0 ]; then protected_reason='branch protection lookup unavailable'; return 0; fi
  return 1
}
eligible() {
  reason='unmerged without closed PR'
  if [ -n "$2" ] && grep -Fxq -- "$2" "$tmp/open"; then reason='open PR'; return 1; fi
  if git merge-base --is-ancestor "$1" origin/main; then
    # git branch -d also wants the branch inside its own upstream, so the plan asks the same.
    if [ "${1#refs/heads/}" = "$1" ] || ! git show-ref --verify --quiet "refs/remotes/origin/${1#refs/heads/}" \
      || git merge-base --is-ancestor "$1" "refs/remotes/origin/${1#refs/heads/}"; then reason=ancestor; return 0; fi
    reason='ancestor of main but not of its own upstream'
  fi
  if [ -n "$2" ] && grep -Fxq -- "$2" "$tmp/closed"; then reason='closed PR'; return 0; fi
  # Squash or rebase merges: every commit has a patch-equivalent on origin/main.
  if [ "$pr_ok" -eq 1 ] && [ -n "$2" ] && cherry=$(git cherry origin/main "$1") && ! grep -q '^+' <<< "$cherry"; then reason='patch-merged'; return 0; fi
  return 1
}
# Last copy rule: a remote branch whose commits are not in origin/main, have no patch equivalent there and sit on no other
# ref (a local branch of the same name goes with it) is the only copy of that work, so it stays. An unreadable answer keeps it too.
last_copy_kept=0
last_copy() { # <sha> <branch>
  local others cherry
  git merge-base --is-ancestor "$1" origin/main 2>/dev/null && return 1
  cherry=$(git cherry origin/main "$1" 2>/dev/null) || return 0
  if ! grep -q '^+' <<< "$cherry"; then return 1; fi
  others=$(git for-each-ref --contains "$1" --format='%(refname)' refs/heads refs/remotes/origin 2>/dev/null) || return 0
  [ -z "$(grep -vFx -e "refs/remotes/origin/$2" -e "refs/heads/$2" <<< "$others")" ]
}
# True when every status line is an untracked image (screenshot dirt).
# A worktree counts as clean when every changed path is an untracked image or the hook state file continual-learning.json
# (modified or untracked), or sits in the .node_modules.store-tmp.* folder an interrupted store clone left (#2898). Any other
# change keeps it dirty.
only_ignorable_changes() {
  ! grep -qviE '^\?\? "?([^"]*/)?\.node_modules\.store-tmp\.|^\?\? .*\.(png|jpe?g|gif|webp)"?$|^\?\? (.*/)?\.remote-heavy-lock-sha$|^.. \.cursor/hooks/state/continual-learning\.json$' "$1"
}
# A worktree HEAD is safe to drop when it is already in origin/main or named by a remote tracking branch.
head_on_origin() {
  git merge-base --is-ancestor "$1" origin/main 2>/dev/null && return 0
  git branch -r --contains "$1" 2>/dev/null | grep -q .
}
# A squash merge leaves no remote branch holding the head and the head is not in main, so the last copy guard kept the worktree
# for ever. A MERGED PR (no open PR on that branch) that ended at exactly this commit means the work is in main. A closed PR
# without a merge still counts as a last copy (#1533: 23 finished worktrees on one host stayed for this reason).
head_in_merged_pr() { [ -n "$1" ] && grep -Fxq -- "$1" "$tmp/merged-heads"; }
archive_worktree_changes() { # <worktree-path> <archive-dir>
  local wt=$1 dest=$2 untracked
  [ ! -e "$dest" ] || dest="$dest-$(date +%Y%m%d%H%M%S)"
  mkdir -p "$dest" || return 1
  git -C "$wt" diff HEAD > "$dest/changes.patch" 2>/dev/null || return 1
  untracked=$(git -C "$wt" ls-files -o --exclude-standard 2>/dev/null) || return 1
  if [ -n "$untracked" ]; then
    git -C "$wt" ls-files -o --exclude-standard -z 2>/dev/null | tar -czf "$dest/scratch.tgz" -C "$wt" --null -T - 2>/dev/null || return 1
  fi
  return 0
}
# Holder checks return true for busy OR unknown, with the reason in $busy.
# fuser checks inodes, not directory trees: enumerate descendants as well as the
# target so a nested cwd or open file cannot be mistaken for an idle directory.
fuser_busy() {
  local entry holders status batch bytes
  if [ -d "$1" ]; then
    if ! find "$1" -print0 > "$tmp/holder-paths" 2> "$tmp/holder-err" || [ -s "$tmp/holder-err" ]; then
      busy='fuser traversal failed'; return 0
    fi
  else printf '%s\0' "$1" > "$tmp/holder-paths"
  fi
  while :; do
    batch=(); bytes=0
    while IFS= read -r -d '' entry; do
      batch+=("$entry"); bytes=$((bytes + ${#entry} + 1))
      # Bound argument count and size, including worktrees with long paths.
      [ "${#batch[@]}" -lt 64 ] && [ "$bytes" -lt 16384 ] || break
    done
    [ "${#batch[@]}" -gt 0 ] || break
    status=0
    # psmisc fuser rejects --; these paths are absolute, so no terminator is needed.
    holders=$(fuser "${batch[@]}" 2> "$tmp/holder-err") || status=$?
    if [ "$status" -eq 0 ] || [ -n "$holders" ]; then busy='held open by a running process'; return 0; fi
    if [ "$status" -ne 1 ] || [ -s "$tmp/holder-err" ]; then busy='fuser failed'; return 0; fi
  done < "$tmp/holder-paths"
  return 1
}
# Tests inject a disposable proc tree; production always defaults to /proc.
proc_root=${WRAP_UP_TEST_PROC_ROOT:-/proc}
# Only known proc lifecycle/access errors may be ignored. Inspect every diagnostic
# so a mixed or unrecognized error cannot turn a partial scan into idle proof.
proc_error_skippable() {
  local line seen=0
  while IFS= read -r line; do
    case "$line" in
      *': No such file or directory') seen=1 ;;
      *': Permission denied') [ "$1" = own-uid ] || return 1; seen=1 ;;
      *) return 1 ;;
    esac
  done < "$tmp/holder-err"
  [ "$seen" -eq 1 ]
}
proc_busy() {
  local pid link dest target pids current_uid owner_uid readlink_flags=(--)
  # GNU/BusyBox readlink otherwise hides errno diagnostics. BSD (test hosts)
  # lacks -v; silent failures there remain unknown and fail closed.
  if readlink --help >/dev/null 2>&1; then readlink_flags=(-v --); fi
  busy='proc inspection failed'
  current_uid=$(id -u 2> "$tmp/holder-err") || return 0
  case "$current_uid" in ''|*[!0-9]*) return 0 ;; esac
  [ ! -s "$tmp/holder-err" ] || return 0
  [ -d "$proc_root" ] && [ -r "$proc_root" ] && [ -x "$proc_root" ] || return 0
  target=$(readlink -f -- "$1" 2> "$tmp/holder-err") || return 0
  [ -n "$target" ] && [ ! -s "$tmp/holder-err" ] || return 0
  # Use a shell glob: a find subprocess would list itself and then disappear,
  # making every scan fail closed on that vanished PID.
  pids=("$proc_root"/[0-9]*)
  # An empty or hidden process inventory cannot prove idleness.
  [ "${pids[0]}" != "$proc_root/[0-9]*" ] || return 0
  for pid in "${pids[@]}"; do
    case "${pid##*/}" in *[!0-9]*) return 0 ;; esac
    # Other users' proc entries normally deny access; inspect only our uid.
    # GNU and BSD stat use different flags (fixtures run on either platform).
    if ! owner_uid=$(LC_ALL=C stat -c %u -- "$pid" 2> "$tmp/holder-err"); then
      proc_error_skippable vanished && continue
      if ! owner_uid=$(LC_ALL=C stat -f %u "$pid" 2> "$tmp/holder-err"); then
        proc_error_skippable vanished && continue
        return 0
      fi
    fi
    case "$owner_uid" in ''|*[!0-9]*) return 0 ;; esac
    [ ! -s "$tmp/holder-err" ] || return 0
    [ "$owner_uid" = "$current_uid" ] || continue
    printf '%s\0' "$pid/cwd" "$pid/root" > "$tmp/proc-links"
    # Own-uid non-dumpable system processes deny these reads; vanished pids
    # are normal during a scan. Every other inspection failure retains items.
    if ! LC_ALL=C find "$pid/fd" -mindepth 1 -maxdepth 1 -print0 >> "$tmp/proc-links" 2> "$tmp/holder-err" \
      || [ -s "$tmp/holder-err" ]; then
      proc_error_skippable own-uid && continue
      return 0
    fi
    while IFS= read -r -d '' link; do
      if ! dest=$(LC_ALL=C readlink "${readlink_flags[@]}" "$link" 2> "$tmp/holder-err") \
        || [ -s "$tmp/holder-err" ]; then
        proc_error_skippable own-uid && continue 2
        return 0
      fi
      [ -n "$dest" ] || return 0
      # Match literal paths as well as Linux's marker for unlinked holders.
      case "$dest" in
        "$target"|"$target"/*|"$target (deleted)") busy='held open by a running process'; return 0 ;;
      esac
    done < "$tmp/proc-links"
  done
  busy=''; return 1
}
linux_holder_check_available() {
  case "$OSTYPE" in
    linux*) command -v fuser >/dev/null 2>&1 || { [ -d "$proc_root" ] && [ -r "$proc_root" ] && [ -x "$proc_root" ]; } ;;
    *) return 1 ;;
  esac
}
path_busy() {
  local holders status=0
  if command -v lsof >/dev/null 2>&1; then
    if [ -d "$1" ] && [ -n "${WRAP_UP_LSOF_SNAPSHOT:-}" ]; then
      # One listing of every open file, matched by path prefix. lsof +D walks the whole tree, node_modules included, and took
      # 9 to 13 s per project worktree on niteking, which is what ran the daily round out of time (#1533, #1535).
      holders=$(lsof -nP -Fn 2>"$tmp/lsof-err" | WANT_A="$1" WANT_B=$(cd -P "$1" 2>/dev/null && pwd) awk '
        BEGIN { a = ENVIRON["WANT_A"]; b = ENVIRON["WANT_B"] }
        substr($0, 1, 1) == "n" { n = substr($0, 2)
          if (n == a || index(n, a "/") == 1 || (b != "" && (n == b || index(n, b "/") == 1))) print "held" }') || status=$?
    elif [ -d "$1" ]; then holders=$(lsof -t +D "$1" 2>"$tmp/lsof-err") || status=$?
    else holders=$(lsof -t -- "$1" 2>"$tmp/lsof-err") || status=$?
    fi
    if [ -n "$holders" ]; then busy='held open by a running process'; return 0; fi
    if [ "$status" -gt 1 ] || [ -s "$tmp/lsof-err" ]; then busy='lsof failed'; return 0; fi
    return 1
  fi
  case "$OSTYPE" in
    linux*)
      # Scan the process inventory once, independently of the target tree size.
      # Only an unavailable proc root permits fallback; partial scans stay busy.
      if [ -d "$proc_root" ] && [ -r "$proc_root" ] && [ -x "$proc_root" ]; then proc_busy "$1"; return $?; fi
      if command -v fuser >/dev/null 2>&1; then fuser_busy "$1"; return $?; fi
      if [ -d "$proc_root" ]; then proc_busy "$1"; return $?; fi
      ;;
  esac
  busy='lsof unavailable'; return 0
}
# The one gate before anything is deleted because nothing runs there (worktrees,
# stale branches, build caches, Chrome clones, temp items). Both the holder check
# and ps must answer cleanly; unclassified inspection errors keep the item.
in_use() {
  local ps_status=0 line esc
  busy=''
  if path_busy "$1"; then return 0; fi
  if ! command -v ps >/dev/null 2>&1; then busy='ps unavailable'; return 0; fi
  ps -axo command= > "$tmp/ps" 2>"$tmp/ps-err" || ps_status=$?
  if [ "$ps_status" -ne 0 ] || [ -s "$tmp/ps-err" ]; then busy='ps failed'; return 0; fi
  # Also the shell escaped spelling (a\ b). After the path only an argument boundary counts, so a sibling prefix does not.
  esc=$(printf '%s' "$1" | sed 's/[^A-Za-z0-9_.\/:=-]/\\&/g')
  while IFS= read -r line; do
    case "$line" in
      *"$1"|*"$1"[/\ :=\"\',\;]*|*"$esc"|*"$esc"[/\ :=\"\',\;]*) busy='a process command line names it'; return 0 ;;
    esac
  done < "$tmp/ps"
  return 1
}
# Every destructive command below runs inside one of the guarded_* functions (wrap-up.test.sh lints this). Each one,
# as its last step before the command, re-reads the checkout inventory and runs in_use on every worktree the delete
# touches. Busy, unknown or a failed inventory keeps the item: it is reported and counted (in the counter named by the
# first argument) and the function returns non-zero. A failed inventory stops every later delete in this run.
inventory_failed=0
# The prune's restore log: one line per deleted worktree, local or origin branch (time, host, repo, scope, name or path, sha),
# appended and synced to disk before the delete. A branch comes back with git branch <name> <sha> (origin: git push origin
# <sha>:refs/heads/<name>) while git still has the commit. A failed write stops every later delete in this repo.
prune_log="${AGENT_STATE_DIR:-$HOME/agent-state}/branch-prune/$(date +%F).log"
prune_record() { # stdin: scope<TAB>name or path<TAB>sha lines
  perl -MIO::Handle -e 'my ($f, $pre) = @ARGV; open(my $fh, ">>", $f) or exit 1;
    while (my $l = <STDIN>) { print {$fh} $pre, $l or exit 1 } $fh->flush or exit 1; $fh->sync or exit 1; close($fh) or exit 1;' \
    "$prune_log" "$(date '+%Y-%m-%dT%H:%M:%S%z')"$'\t'"$(host_short || echo unknown)"$'\t'"$repo"$'\t' 2>/dev/null
}
prune_log_failed() { # <counter> <label>
  if [ "$prune_block" != 'restore log write failed' ]; then
    echo "Warning: could not write the restore log $prune_log; deleting nothing more in this repo." >&2
    prune_block='restore log write failed'; fail_item 'restore log' "could not write $prune_log; nothing more deleted"
  fi
  guard_keep "$1" "$2" 'restore log write failed'
}
guard_keep() { # <counter> <label> <why>
  printf 'Kept %s (%s)\n' "$2" "$3"
  printf -v "$1" '%s' "$(( ${!1} + 1 ))"
}
fresh_inventory() { # [what the warning says stops]
  [ "$inventory_failed" -eq 0 ] && git worktree list --porcelain > "$tmp/wt-now" && return 0
  [ "$inventory_failed" -eq 1 ] || echo "Warning: could not list worktrees; ${1:-deleting nothing more in this repo}." >&2
  inventory_failed=1; fail_item 'worktree inventory' 'could not list worktrees; nothing more deleted in this repo'; return 1
}
# The worktree that has the branch checked out in the fresh inventory, if any.
checkout_of() { awk -v b="branch refs/heads/$1" '/^worktree /{ p = substr($0, 10) } $0 == b { print p; exit }' "$tmp/wt-now"; }
guard_paths() { # <counter> <label> <path...>: fresh inventory, then in_use on each path
  local counter=$1 label=$2 p; shift 2
  fresh_inventory || { guard_keep "$counter" "$label" 'worktree inventory unavailable'; return 2; }
  for p in "$@"; do
    if in_use "$p"; then guard_keep "$counter" "$label" "$busy"; return 1; fi
  done
}
branch_free() { # <counter> <label> <branch>: after fresh_inventory, keeps the item when a worktree has the branch now
  local wt
  wt=$(checkout_of "$3") || { inventory_failed=1; fail_item 'worktree inventory' 'could not read; item kept'; guard_keep "$1" "$2" 'worktree inventory unavailable'; return 2; }
  [ -n "$wt" ] || return 0
  echo "Warning: $2 is checked out in a worktree now; kept." >&2
  if in_use "$wt"; then guard_keep "$1" "$2" "checked out in $wt, $busy"; else guard_keep "$1" "$2" "checked out in $wt"; fi
  return 1
}
worktree_orca_pin_unknown() { [ "${orca_pin_state:-}" = unknown ]; }
worktree_pinned_in_orca() {
  [ "${orca_pin_state:-}" = ok ] || return 1
  local p r
  p=$(real "$1")
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [ "$(real "$r" 2>/dev/null || printf '%s' "$r")" = "$p" ] && return 0
  done < "$tmp/orca-pinned"
  return 1
}
# Orca's board decides what may go: a worktree whose workspaceStatus is set and is not "completed" stays. One Orca does not
# list (no status) falls through to the checks below.
worktree_board_open() {
  [ "${orca_pin_state:-}" = ok ] || return 1
  local p r
  p=$(real "$1")
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [ "$(real "$r" 2>/dev/null || printf '%s' "$r")" = "$p" ] && return 0
  done < "$tmp/orca-board-open"
  return 1
}
# Orphan Orca record rm. Returns 0 removed (or already gone), 1 kept with a warning, 2 unknown (cut by the repo deadline:
# left alone, retried next run, never a keep or a failure). Not bounded: a failure here is a warning, never a failed round.
guarded_orca_worktree_rm() { # <counter> <label> <path> [hostId]
  local counter=$1 label=$2 path=$3 host=${4:-local} left t rc out code
  local env_args=(); [ "$host" = local ] || env_args=(--environment "$host")
  for _ in 1 2; do
    left=$((deadline-SECONDS))
    [ "$left" -ge 1 ] || return 2
    t=$call_timeout; [ "$left" -ge "$t" ] || t=$left
    rc=0; out=$(run_limited "$t" "$orca_bin" worktree rm --worktree "path:$path" ${env_args[@]+"${env_args[@]}"} --json 2>/dev/null) || rc=$?
    if [ "$rc" -eq 124 ] && [ "$t" -lt "$call_timeout" ]; then return 2; fi
    code=$(printf '%s' "$out" | jq -r 'if .ok == true then "ok" else (.error.code // "error") end' 2>/dev/null) || code=''
    if [ "$code" = selector_not_found ] || { [ "$code" = ok ] && [ "$rc" -eq 0 ]; }; then
      orca_removed=$((${orca_removed:-0}+1))
      return 0
    fi
  done
  echo "Warning: could not deregister Orca worktree for $label; kept." >&2
  guard_keep "$counter" "$label" 'orca worktree rm failed'
  return 1
}
# Makes a dead worktree deletable and drops its module folders and build caches first, within the time left (#2898). They are
# nearly all of the files and ignored by git, so a delete cut short here leaves a clean worktree for the next round. Orca's or
# git's own remove cut short leaves tracked files missing, which every later round keeps as uncommitted changes. Returns 124
# when the time ran out.
guarded_clear_modules() { # <path>: only from guarded_worktree_remove and guarded_finished_worktree_rm, after their checks
  local left=$((deadline-SECONDS)) rc=0
  [ "$left" -ge 1 ] || return 124
  export -f dirs_writable
  run_limited "$left" bash -c 'dirs_writable "$1"
    find "$1" -name .git -prune -o -type d \( -name node_modules -o -name ".node_modules.store-tmp.*" -o -name .next \) -prune -exec rm -rf -- {} + 2>/dev/null
    exit 0' _ "$1" || rc=$?
  [ "$rc" -ne 124 ] || return 124
}
guarded_worktree_remove() { # <counter> <label> <path> [--force]
  local orca_rm orca_ok=0 remove_rc=0 left
  guard_paths "$1" "$2" "$3" || return
  if [ "$prune" -eq 1 ] && [ -n "${prune_head:-}" ]; then
    printf 'worktree\t%s\t%s\n' "$3" "$prune_head" | prune_record || { prune_log_failed "$1" "$2"; return 1; }
  fi
  # Without --force the caller saw a clean tree. One that changed since is live, so nothing in it is touched.
  if [ "${4:-}" != --force ] && [ -n "$(git -C "$3" status --porcelain --untracked-files=all 2>/dev/null || echo unreadable)" ]; then
    guard_keep "$1" "$2" 'changed before removal'; return 1
  fi
  # process_worktree sets merged_state for a merged worktree (#3053): its removal goes to the sweep's log first.
  if [ -n "${merged_state:-}" ] && ! sweep_log_removal "$3" "${branch:-(detached)}" "$head" - "$merged_state"; then
    fail_item "$2" "could not write $sweep_log; kept"; guard_keep "$1" "$2" 'removal log write failed'; return 1
  fi
  if ! guarded_clear_modules "$3"; then
    defer_item "$2" 'removal ran out of time'; guard_keep "$1" "$2" 'removal ran out of time, next round'; return 1
  fi
  if [ "$inventory_read" -eq 1 ] && command -v "$orca_bin" >/dev/null 2>&1; then
    orca_rm=(worktree rm --worktree "path:$3")
    [ "${4:-}" = --force ] && orca_rm+=(--force)
    if bounded "$orca_bin" "${orca_rm[@]}" >/dev/null 2>&1; then
      orca_ok=1
      if [ ! -d "$3" ]; then
        git worktree prune
        if ! worktree_present_after_remove "$3"; then
          orca_removed=$((${orca_removed:-0}+1))
          return 0
        fi
      fi
    fi
  fi
  # A non-zero exit after the worktree is already gone is a finished remove, not a failure.
  # Past the deadline it is not started. A started one gets at least 10 s, so it is not cut off mid delete.
  left=$((deadline-SECONDS))
  if [ "$left" -lt 1 ] && [ -d "$3" ]; then remove_rc=124
  else
    [ "$left" -ge 10 ] || left=10
    run_limited "$left" git worktree remove ${4:+"$4"} -- "$3" || remove_rc=$?
  fi
  git worktree prune
  if worktree_present_after_remove "$3"; then
    if [ "$remove_rc" -eq 124 ]; then
      defer_item "$2" 'removal ran out of time'; guard_keep "$1" "$2" 'removal ran out of time, next round'
    elif [ "$remove_rc" -ne 0 ]; then
      echo "Warning: could not remove $2; kept." >&2; fail_item "$2" 'remove failed'; guard_keep "$1" "$2" 'remove failed'
    else
      echo "Warning: $2 still present after remove; kept." >&2
      fail_item "$2" "worktree still present after remove: $3"
      guard_keep "$1" "$2" "worktree still present after remove: $3"
    fi
    return 1
  fi
  [ "$orca_ok" -eq 0 ] || orca_removed=$((${orca_removed:-0}+1))
  return 0
}
# A local branch with a commit on no origin ref holds work that exists only on this host: no delete path removes it,
# whatever made it eligible, and an unreadable count keeps it too.
unpushed_why=''
local_unpushed() { # name; succeeds when the local branch has a commit on no origin ref or the count is unreadable; sets unpushed_why
  local n
  git show-ref --verify --quiet "refs/heads/$1" || return 1
  unpushed_why='unpushed commits: count unreadable'
  n=$(git rev-list --count "refs/heads/$1" --not --remotes=origin 2>/dev/null) || return 0
  case "$n" in ''|*[!0-9]*) return 0 ;; esac
  [ "$n" -gt 0 ] || return 1
  unpushed_why="unpushed commits: $n"
}
guarded_local_branch_delete() { # <counter> <label> <branch> [eligibility reason]
  local del_ok=0
  fresh_inventory || { guard_keep "$1" "$2" 'worktree inventory unavailable'; return 2; }
  branch_free "$1" "$2" "$3" || return
  if [ "${4:-}" = prune ]; then
    printf 'local\t%s\t%s\n' "$3" "$(git rev-parse "refs/heads/$3")" | prune_record || { prune_log_failed "$1" "$2"; return 1; }
  elif local_unpushed "$3"; then guard_keep "$1" "$2" "$unpushed_why"; return 1
  fi
  if [ "${4:-}" = ancestor ]; then
    # -d checks HEAD/upstream, so give it the authoritative merge target.
    git -c "branch.$3.remote=origin" -c "branch.$3.merge=refs/heads/main" branch -d -- "$3" && del_ok=1
  else
    git branch -D -- "$3" && del_ok=1
  fi
  if [ "$del_ok" -ne 1 ]; then
    echo "Warning: could not delete $2; kept." >&2; fail_item "$2" 'delete failed'; guard_keep "$1" "$2" 'delete failed'; return 1
  fi
  if git show-ref --verify --quiet "refs/heads/$3"; then
    echo "Warning: $2 ref still exists after delete; kept." >&2
    fail_item "$2" "branch ref still exists after delete: $3"
    guard_keep "$1" "$2" "branch ref still exists after delete: $3"
    return 1
  fi
  return 0
}
guarded_remote_branch_delete() { # <name...>: sets remote_gone to how many went; kept ones count in kept
  local name status=0 live=() leases=()
  remote_gone=0
  remote_live "$@" || status=1
  [ ${#live[@]} -gt 0 ] || return "$status"
  if [ "$prune" -eq 1 ]; then
    for name in "${live[@]}"; do
      printf 'remote\t%s\t%s\n' "$name" "$(awk -v r="refs/remotes/origin/$name" '$1 == r { print $2 }' "$tmp/remote-planned")"
    done | prune_record || { for name in "${live[@]}"; do prune_log_failed kept "remote $name"; done; return 1; }
  fi
  if bounded git push origin --delete "${live[@]}" "${leases[@]}" --atomic; then remote_gone=${#live[@]}; return "$status"; fi
  # One bad ref fails the whole push; retry one by one, each behind a fresh inventory, so only the failing ones are kept.
  for name in "${live[@]}"; do
    remote_live "$name" || { status=1; continue; }
    if bounded git push origin --delete "$name" "${leases[@]}"; then remote_gone=$((remote_gone+1)); continue; fi
    echo "Warning: could not delete remote $name; kept." >&2
    delete_failed "remote $name" 'delete failed'
    guard_keep kept "remote $name" 'delete failed'; status=1
  done
  return "$status"
}
remote_live() { # <name...>: fresh checkout inventory and live SHA; also sets caller's push leases
  local name status=0 expected actual
  live=()
  leases=()
  if ! fresh_inventory; then
    for name in "$@"; do guard_keep kept "remote $name" 'worktree inventory unavailable'; done
    return 2
  fi
  # The prune deletes hundreds of branches in a short step, so it reads the live remote once per batch, not once per branch.
  if [ "$prune" -eq 1 ] && ! bounded git ls-remote --heads origin > "$tmp/remote-all"; then
    for name in "$@"; do lookup_failed "remote $name" 'live lookup failed'; guard_keep kept "remote $name" 'live remote lookup failed'; done
    return 1
  fi
  for name in "$@"; do
    if ! branch_free kept "remote $name" "$name"; then status=1; continue; fi
    expected=$(awk -v r="refs/remotes/origin/$name" '$1 == r { print $2 }' "$tmp/remote-planned")
    if [ "$prune" -eq 1 ]; then cp "$tmp/remote-all" "$tmp/remote-now"
    elif ! bounded git ls-remote --heads origin "refs/heads/$name" > "$tmp/remote-now"; then
      lookup_failed "remote $name" 'live lookup failed'
      guard_keep kept "remote $name" 'live remote lookup failed'; status=1; continue
    fi
    actual=$(awk -v r="refs/heads/$name" '$2 == r { print $1 }' "$tmp/remote-now")
    if [ -z "$actual" ]; then
      guard_keep kept "remote $name" 'vanished from remote'; status=1; continue
    fi
    if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
      guard_keep kept "remote $name" 'remote SHA changed since fetch'; status=1; continue
    fi
    if [ "$prune" -eq 0 ] && last_copy "$actual" "$name"; then
      guard_keep kept "remote $name" 'last copy of unmerged work'; last_copy_kept=$((last_copy_kept+1)); status=1; continue
    fi
    live+=("$name")
    # Keep the check atomic if a writer races the ls-remote response.
    leases+=("--force-with-lease=refs/heads/$name:$expected")
  done
  return "$status"
}
guarded_rm() { # <counter> <label> <rf|dir> <path> [more paths to probe]
  local counter=$1 label=$2 mode=$3 target=$4 rc=0; shift 3
  guard_paths "$counter" "$label" "$@" || return
  if [ "$mode" = dir ]; then
    rmdir -- "$target" || rc=$?
  else
    rm -rf -- "$target" || rc=$?
  fi
  if [ "$rc" -eq 0 ] || { [ ! -e "$target" ] && [ ! -L "$target" ]; }; then return 0; fi
  echo "Warning: could not remove $label; kept." >&2; fail_item "$label" 'remove failed'; guard_keep "$counter" "$label" 'remove failed'; return 1
}
active_worktree() {
  local active_path
  while IFS= read -r active_path; do
    case "$active_path" in
      '*'|"$1"|"$1"/*) return 0 ;;
    esac
  done < "$tmp/active"
  return 1
}
removed=0; orca_removed=0; local_deleted=0; remote_deleted=0; kept=0; stale_deleted=0
orca_pin_state=unavailable
: > "$tmp/orca-pinned"
: > "$tmp/orca-board-open"
if [ "$inventory_read" -eq 1 ] && command -v "$orca_bin" >/dev/null 2>&1; then
  orca_pin_state=unknown
  # A scheduled child needs only its own repo's records, so it asks for that repo (a host with many repos answers the whole
  # list in minutes under load, #1314). A path Orca does not know as a repo falls back to the whole list.
  orca_wt_ok() { jq -e '.ok != false and ((.result.worktrees // []) | type == "array") and (.result.truncated != true)' "$tmp/orca-worktrees" >/dev/null 2>&1; }
  orca_wt_read=0; wt_rc=0
  if [ -n "${WRAP_UP_SCHEDULED_CHILD:-}" ] && [ "$host_wide" -eq 0 ]; then
    orca_call worktree list --repo "path:$repo" --json > "$tmp/orca-worktrees" 2>/dev/null || wt_rc=$?
    if [ "$wt_rc" -eq 0 ] && orca_wt_ok; then orca_wt_read=1; fi
  fi
  # A timed out scoped call is not retried with the slower whole list: that would spend the budget again.
  if [ "$orca_wt_read" -eq 0 ] && [ "$wt_rc" -ne 124 ] && orca_call worktree list --json > "$tmp/orca-worktrees" 2>/dev/null && orca_wt_ok; then
    orca_wt_read=1; orca_wt_full=1
  fi
  if [ "$orca_wt_read" -eq 1 ]; then
    orca_pin_state=ok
    jq -r '.result.worktrees[]? | select(.pinned == true) | (.path // .workspacePath // empty)' "$tmp/orca-worktrees" > "$tmp/orca-pinned"
    jq -r '.result.worktrees[]? | select((.workspaceStatus // "completed") != "completed") | (.path // .workspacePath // empty)' "$tmp/orca-worktrees" > "$tmp/orca-board-open"
  fi
fi
keep() { printf 'Kept %s (%s)\n' "$1" "$2"; kept=$((kept+1)); }
: > "$tmp/kept-branches"
: > "$tmp/merged-branches"
: > "$tmp/kept-worktrees"
: > "$tmp/stale-ok"
refresh_refs
# The prune deletes on missing proof of activity, so any lookup it cannot read stops it: nothing is deleted in this repo.
if [ "$prune" -eq 1 ]; then
  prune_block_late=0
  # Check real failures before timeouts so a real failure in the same run is never hidden by a deferred lookup.
  if [ "$fetch_ok" -eq 0 ] && [ "$fetch_late" -eq 0 ]; then prune_block='git fetch failed'
  elif { [ "$pr_ok" -eq 0 ] && [ "$pr_late" -eq 0 ]; } || { [ "$open_prs_ok" -eq 0 ] && [ "$open_prs_late" -eq 0 ]; }; then prune_block='open PR list unreadable'
  elif [ "$inventory_read" -ne 1 ] && [ "$inventory_unavailable_late" -eq 0 ]; then prune_block='Orca worker inventory unavailable'
  elif grep -Fxq '*' "$tmp/active" && { [ "$active_fail" -ne 0 ] || [ "$active_late" -eq 0 ]; }; then prune_block='Orca worker or terminal inventory incomplete'
  elif [ "$protection_ok" -eq 0 ] && { [ "$protection_fail" -ne 0 ] || [ "$protection_late" -eq 0 ]; }; then prune_block='branch protection lookup failed'
  elif [ "$apply" -eq 1 ] && ! { mkdir -p "$(dirname "$prune_log")" && [ -w "$(dirname "$prune_log")" ] && { [ ! -e "$prune_log" ] || [ -w "$prune_log" ]; }; } 2>/dev/null; then
    prune_block='restore log not writable'
  elif [ "$fetch_ok" -eq 0 ]; then prune_block='git fetch failed'; prune_block_late=1
  elif [ "$pr_ok" -eq 0 ] || [ "$open_prs_ok" -eq 0 ]; then prune_block='open PR list unreadable'; prune_block_late=1
  elif [ "$inventory_read" -ne 1 ]; then prune_block='Orca worker inventory unavailable'; prune_block_late=1
  elif grep -Fxq '*' "$tmp/active"; then prune_block='Orca worker or terminal inventory incomplete'; prune_block_late=1
  elif [ "$protection_ok" -eq 0 ]; then prune_block='branch protection lookup failed'; prune_block_late=1
  fi
  if [ -n "$prune_block" ]; then
    echo "Warning: prune stopped in this repo ($prune_block); nothing deleted." >&2
    if [ "$prune_block_late" -eq 1 ]; then defer_item 'prune' "$prune_block; nothing deleted in this repo"
    else fail_item 'prune' "$prune_block; nothing deleted in this repo"; fi
  fi
fi
git worktree list --porcelain -z > "$tmp/worktrees"
main_checkout=''
path=''; branch=''; head=''; locked=0
# The finished worktree sweep, and the removal log and merged branch delete that process_worktree shares with it (#3053).
# shellcheck source=sweep-finished-worktrees.sh
. "$here/sweep-finished-worktrees.sh"
# A settled dispatch is not a dead session: the lead and correction-pass workers keep working after their first
# worker_done (2026-10-26: a lead's clean detached worktree was removed mid-edit). Keep a worktree whose git
# HEAD or index, or any file outside node_modules, .next and .git, changed in the last WRAP_UP_RECENT_MIN minutes.
recent_worktree() {
  local min=${WRAP_UP_RECENT_MIN:-30} gd
  [ "$min" -gt 0 ] || return 1
  gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 0
  [ -n "$(find "$gd/HEAD" "$gd/index" -mmin -"$min" 2>/dev/null)" ] && return 0
  [ -n "$(find "$1" \( -name node_modules -o -name .next -o -name .git \) -prune -o -type f -mmin -"$min" -print -quit 2>/dev/null)" ]
}
# A scheduled child gives this loop its own budget (#1535), so slow per worktree checks cannot spend the repo's whole time
# before branch cleanup and the cache step run. A worktree reached after it is kept and retried next round.
worktree_step_start=$SECONDS
worktree_budget_spent() {
  [ -n "${WRAP_UP_SCHEDULED_CHILD:-}" ] && [ -n "${WRAP_UP_WORKTREE_BUDGET:-}" ] \
    && [ $((SECONDS - worktree_step_start)) -ge "$WRAP_UP_WORKTREE_BUDGET" ]
}
# Worktrees that remote-heavy.sh made under ~/orca-rh for a run on this host (#2898). Any of them goes only when its commit is
# merged and nothing in it changed for 24 hours; a lead-* one (lead-train) is reused by every train and always stays.
orca_rh_root=$(real "${WRAP_UP_ORCA_RH_ROOT:-$HOME/orca-rh}")
# Asked in the worktree's own repo, since the sweep sees every repo's. merged-heads holds this run's repo only, so the sweep keeps
# another repo's squash merged one for that repo's own run.
commit_merged() { # <worktree> <sha>: in origin/main, or part of a merged PR
  local m
  git -C "$1" merge-base --is-ancestor "$2" origin/main 2>/dev/null && return 0
  while IFS= read -r m; do
    git -C "$1" merge-base --is-ancestor "$2" "$m" 2>/dev/null && return 0
  done < "$tmp/merged-heads"
  return 1
}
orca_rh_kept() { # <path> <head>: true with why set when it stays; false leaves it to the other rules
  case "$1" in "$orca_rh_root"/*) ;; *) return 1 ;; esac
  case "${1#"$orca_rh_root"/}" in lead-*) why='lead worktree'; return 0 ;; esac
  if [ -e "$1.lock" ]; then why='a remote run holds its lock'; return 0; fi
  if WRAP_UP_RECENT_MIN=1440 recent_worktree "$1"; then why='remote run worktree changed in the last 24 hours'; return 0; fi
  if ! commit_merged "$1" "$2"; then why='remote run worktree not merged'; return 0; fi
  return 1
}
if [ "$sweep_only" -eq 1 ]; then # nothing of the per repo cleanup below runs, for this repo either (#3053)
  sweep_finished_worktrees
  if [ "$apply" -eq 0 ]; then echo 'Planned counts (nothing deleted):'; else echo 'Completed counts:'; fi
  printf 'finished worktrees removed=%s deleted local=%s\n' "$(grep -cx remove "$tmp/sweep-counts" 2>/dev/null || true)" "$local_deleted"
  finish
fi
# The prune keeps only active work and the race guards; the policy keeps of the chain below do not apply (#1853).
prune_worktree_why() { # sets why, or reason for a removal
  reason='not active work'
  if [ -n "$prune_block" ]; then why="prune stopped: $prune_block"
  elif worktree_budget_spent; then why='worktree step budget spent, next round'
  elif orca_rh_kept "$path" "$head"; then :
  elif [ -z "$branch" ] && case "${path##*/}" in _*) true ;; *) false ;; esac; then why='script-owned _ worktree'
  elif protected "$branch"; then why=$protected_reason
  elif [ "$locked" -eq 1 ]; then why='locked'
  elif ! git -C "$path" status --porcelain --untracked-files=all > "$tmp/status"; then why='unreadable'
  elif [ -s "$tmp/status" ] && ! only_ignorable_changes "$tmp/status"; then why='uncommitted changes'
  elif active_worktree "$path"; then why='active or unknown Orca terminal'
  elif { [ -n "$branch" ] && grep -Fxq -- "$branch" "$tmp/open"; } || grep -Fxq -- "$head" "$tmp/open-heads"; then why='open PR'
  elif recent_worktree "$path"; then why="changed in the last ${WRAP_UP_RECENT_MIN:-30} minutes"
  elif in_use "$path"; then why=$busy
  fi
}
# An automation "Run now" leaves a mingster/auto-<job>-run-<n>-<time> worktree whose agent replies once and goes idle (#1946).
# Such a worktree goes, whatever its board status, when it is clean, has no commit beyond origin/main and every terminal in
# it has exited or been silent for 30 minutes. Anything else falls through to the other worktree rules.
# One listing per run for all of them (#1314): the one this run already made, else one made at the first candidate.
auto_listed=0
auto_terminals() {
  if [ "$auto_listed" -eq 0 ]; then
    auto_listed=1
    if [ -s "$tmp/local-terminals" ]; then cp "$tmp/local-terminals" "$tmp/auto-terminals"
    else orca_call terminal list --json > "$tmp/auto-terminals" 2>/dev/null || : > "$tmp/auto-terminals"
    fi
  fi
  jq -e '.ok != false and (.result.terminals | type == "array") and (.result.truncated != true)' "$tmp/auto-terminals" >/dev/null 2>&1
}
automation_run_idle() { # <path> <branch> <head>; sets run_terminals to the handles still connected there
  local ahead status_out rows handle at connected tp now gd real_path
  run_terminals=()
  case "${1##*/}" in auto-*-run-*) ;; *) return 1 ;; esac
  case "${2##*/}" in auto-*-run-*) ;; *) return 1 ;; esac
  ! worktree_budget_spent || return 1
  [ "$locked" -eq 0 ] && [ -z "$prune_block" ] && [ "$inventory_read" -eq 1 ] || return 1
  ! grep -Fxq '*' "$tmp/active" || return 1
  ! protected "$2" && ! worktree_orca_pin_unknown && ! worktree_pinned_in_orca "$1" || return 1
  ahead=$(git rev-list --count "origin/main..$3" 2>/dev/null) || return 1
  [ "$ahead" = 0 ] || return 1
  status_out=$(git -C "$1" status --porcelain --untracked-files=all) || return 1
  [ -z "$status_out" ] || return 1
  auto_terminals || return 1
  rows=$(jq -r '.result.terminals[] | [.handle // "-", (.lastOutputAt | if type == "number" then floor else "-" end),
    (if .connected == false or .writable == false then 0 else 1 end), .worktreePath // .cwd // "-"] | @tsv' "$tmp/auto-terminals") || return 1
  real_path=$(real "$1")
  now=$(date +%s)
  while IFS=$'\t' read -r handle at connected tp; do
    [ -n "$handle" ] || continue
    case "$(real "$tp")" in "$real_path"|"$real_path"/*) ;; *) continue ;; esac
    ! grep -Fxq -- "$handle" "$tmp/closing" || continue # this run already closed it
    [ "$handle" != "${ORCA_TERMINAL_HANDLE:-}" ] || return 1
    [ "$connected" = 1 ] || continue
    [ "$at" != - ] && [ $((now - at / 1000)) -ge 1800 ] || return 1
    run_terminals+=("$handle")
  done <<< "$rows"
  # No terminal at all also describes a run that is still starting, so the checkout itself must be 30 minutes old.
  if [ ${#run_terminals[@]} -eq 0 ]; then
    gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    [ -z "$(find "$gd/HEAD" -mmin -30 2>/dev/null)" ] || return 1
  fi
}
clean_automation_run() { # <path> <branch> <head>
  local handle why='' how=ancestor
  if [ "$apply" -eq 0 ]; then
    printf 'Clean automation run %s (idle, no commits beyond origin/main)\n' "$1"
    removed=$((removed+1)); printf '%s\n' "$1" >> "$tmp/removed-paths"; return 0
  fi
  for handle in ${run_terminals[@]+"${run_terminals[@]}"}; do
    close_terminal --terminal "$handle" || { why=$close_terminal_err; break; }
    term_closed=$((term_closed+1))
  done
  # A stopped agent can take a moment to let go of its directory.
  if [ -z "$why" ]; then
    for _ in 1 2 3 4 5; do in_use "$1" || break; sleep 1; done
    [ "$prune" -eq 0 ] || { how=prune; prune_head=$3; }
  fi
  if [ -z "$why" ] && guarded_worktree_remove kept "worktree $1" "$1"; then
    prune_head=''
    removed=$((removed+1)); printf '%s\n' "$1" >> "$tmp/removed-paths"
    if ! git show-ref --verify --quiet "refs/heads/$2" || guarded_local_branch_delete kept "local $2" "$2" "$how"; then
      local_deleted=$((local_deleted+1))
      printf 'Cleaned automation run %s (branch %s)\n' "$1" "$2"
    fi
    return 0
  fi
  prune_head=''
  [ -z "$why" ] || keep "worktree $1" "$why"
  printf '%s\n' "$1" >> "$tmp/kept-worktrees"
  printf '%s\n' "$2" >> "$tmp/kept-branches"
}
process_worktree() {
  local why='' force='' dest='' merged_state=''
  reason='on a remote branch'
  if [ -z "$main_checkout" ]; then main_checkout=$path; why='main checkout'
  elif automation_run_idle "$path" "$branch" "$head"; then clean_automation_run "$path" "$branch" "$head"; return 0
  elif [ "$prune" -eq 1 ]; then prune_worktree_why
  elif worktree_budget_spent; then why='worktree step budget spent, next round'
  elif orca_rh_kept "$path" "$head"; then :
  elif [ -z "$branch" ] && case "${path##*/}" in _*) true ;; *) false ;; esac; then why='script-owned _ worktree'
  elif protected "$branch"; then why=$protected_reason
  elif archive_branch "$branch"; then why='archive branch'
  elif [ "$locked" -eq 1 ]; then why='locked'
  elif worktree_orca_pin_unknown; then why='Orca pin lookup failed'
  elif worktree_pinned_in_orca "$path"; then why='pinned in Orca'
  elif worktree_board_open "$path"; then why='Orca board status is not completed'
  elif ! git -C "$path" status --porcelain --untracked-files=all > "$tmp/status"; then why='unreadable'
  elif active_worktree "$path"; then why='active or unknown Orca terminal'
  # A coordinator's worktree goes only when it is merged and clean (#3053); the pushed or archived removals below are not for it.
  elif case "${path##*/}" in lead-*) true ;; *) false ;; esac && { [ -s "$tmp/status" ] || ! commit_merged "$path" "$head"; }; then
    why='lead worktree with unmerged or unsaved work'
  elif recent_worktree "$path"; then why="changed in the last ${WRAP_UP_RECENT_MIN:-30} minutes"
  elif [ -n "${WRAP_UP_STRICT_KEEP:-}" ] && [ "$pr_ok" -eq 0 ] && ! { [ "${merged_prs_ok:-0}" -eq 1 ] && [ "$open_prs_ok" -eq 1 ] && head_in_merged_pr "$head"; }; then why='PR lookup unavailable'
  elif [ -n "${WRAP_UP_STRICT_KEEP:-}" ] && { { [ -n "$branch" ] && grep -Fxq -- "$branch" "$tmp/open"; } || grep -Fxq -- "$head" "$tmp/open-heads"; }; then why='open PR'
  elif ! head_on_origin "$head" && ! head_in_merged_pr "$head"; then why='commits not on any remote (last copy)'
  elif [ -n "$branch" ] && ! head_in_merged_pr "$head" && local_unpushed "$branch"; then why="$unpushed_why"
  elif in_use "$path"; then why=$busy
  elif [ -n "${WRAP_UP_STRICT_KEEP:-}" ] && [ -s "$tmp/status" ] && ! only_ignorable_changes "$tmp/status"; then why='uncommitted changes'
  elif [ -s "$tmp/status" ] && ! only_ignorable_changes "$tmp/status"; then
    dest=${WRAP_UP_WT_ARCHIVE_ROOT:-$HOME/.claude/state/wt-archive}/$(basename "$repo")_${path##*/}
    printf 'Archive worktree %s to %s\n' "$path" "$dest"
    if [ "$apply" -eq 1 ] && ! archive_worktree_changes "$path" "$dest"; then why='dirty, archive failed'
    else reason='archived scratch'
    fi
  elif git merge-base --is-ancestor "$head" origin/main 2>/dev/null; then
    if [ -z "$branch" ]; then reason='detached at merged commit'; else reason=ancestor; fi
  elif [ -z "$branch" ]; then reason='detached at published commit'
  elif head_in_merged_pr "$head"; then reason='PR merged at this commit'
  fi
  [ ! -s "$tmp/status" ] || force=--force
  if [ -n "$why" ]; then
    keep "worktree $path" "$why"
    printf '%s\n' "$path" >> "$tmp/kept-worktrees"
    [ -z "$branch" ] || printf '%s\n' "$branch" >> "$tmp/kept-branches"
  else
    printf 'Remove worktree %s (%s)\n' "$path" "$reason"
    if head_in_merged_pr "$head"; then merged_state=MERGED
    elif git merge-base --is-ancestor "$head" origin/main 2>/dev/null; then merged_state=IN_MAIN
    fi
    prune_head=$head
    if [ "$apply" -eq 0 ] || guarded_worktree_remove kept "worktree $path" "$path" "$force"; then
      prune_head=''
      removed=$((removed+1))
      printf '%s\n' "$path" >> "$tmp/removed-paths"
      # A squash merged branch goes here: its commits are on no remote ref, so the branch step below would keep it as unpushed.
      # That step takes a branch in origin/main, and the prune takes every branch by its own rules. An open PR, or a PR list
      # that may be cut short, leaves the branch.
      if [ "$prune" -eq 0 ] && [ "$merged_state" = MERGED ] && [ -n "$branch" ] && [ "$open_prs_ok" -eq 1 ] && ! grep -Fxq -- "$branch" "$tmp/open"; then
        merged_branch_step "$(git rev-parse --path-format=absolute --git-common-dir)" "$branch" "$head" "$path"
        [ "$apply" -eq 1 ] || printf '%s\n' "$branch" >> "$tmp/merged-branches"
      fi
    else
      prune_head=''
      printf '%s\n' "$path" >> "$tmp/kept-worktrees"
      [ -z "$branch" ] || printf '%s\n' "$branch" >> "$tmp/kept-branches"
    fi
  fi
}
# The walk (#2590): the main checkout (record 0) first, then the others from the cursor that the last round saved when its
# worktree budget ran out, wrapping to the top. A cursor for a worktree that is gone starts from the top.
# walk_worktrees <first> <end>: process the records whose index is in [first, end), in list order.
wt_spent=''
walk_worktrees() {
  local idx=-1 take=0 field
  while IFS= read -r -d '' field; do
    case "$field" in
      'worktree '*)
        idx=$((idx+1)); take=0
        [ "$idx" -ge "$1" ] && [ "$idx" -lt "$2" ] && take=1
        path=${field#worktree }; branch=''; head=''; locked=0 ;;
      'HEAD '*) head=${field#HEAD } ;;
      'branch refs/heads/'*) branch=${field#branch refs/heads/} ;;
      locked*) locked=1 ;;
      '')
        [ "$take" -eq 1 ] || continue
        if [ -z "$wt_spent" ] && [ "$idx" -gt 0 ] && worktree_budget_spent; then wt_spent=$path; fi
        process_worktree ;;
    esac
  done < "$tmp/worktrees"
}
wt_cursor_file=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}/wrap-up-worktree-cursor.${repo//\//_}
wt_cursor=$(cat "$wt_cursor_file" 2>/dev/null) || wt_cursor=''
wt_start=$(tr '\0' '\n' < "$tmp/worktrees" | sed -n 's/^worktree //p' \
  | awk -v c="$wt_cursor" 'NR > 1 && $0 == c { print NR - 1; found = 1; exit } END { if (!found) print 1 }')
walk_worktrees 0 1
walk_worktrees "$wt_start" 1000000000
walk_worktrees 1 "$wt_start"
if [ "$apply" -eq 1 ]; then
  if [ -n "$wt_spent" ]; then
    mkdir -p "$(dirname "$wt_cursor_file")" && printf '%s\n' "$wt_spent" > "$wt_cursor_file" \
      || echo "Warning: could not save the worktree cursor; the next round starts from the top." >&2
  else
    : > "$wt_cursor_file" 2>/dev/null || true # an empty cursor file means the walk starts from the top
  fi
fi
[ "$apply" -eq 0 ] || git worktree prune || fail_item 'git worktree prune' 'failed'
if [ "$terminals_read" -eq 1 ] && [ -s "$tmp/removed-paths" ]; then
  terminal_step_start=$SECONDS
  while IFS= read -r env_id; do
    [ -z "$env_id" ] || ! terminal_budget_spent || continue
    [ -z "$env_id" ] || close_finished_terminals "$env_id" 1
  done < "$tmp/env-ids"
fi
[ -z "${WRAP_UP_SCHEDULED_CHILD:-}" ] || printf 'step worktrees seconds=%s\n' "$SECONDS"
# Release is after terminal and worktree cleanup. A failed release is recorded and does not undo a close.
if [ "$terminals_read" -eq 1 ]; then release_finished_workers; fi
# The prune deletes every local branch that is not named, checked out in a kept worktree, or the head of an open PR.
# A branch goes only when its tip commit is older than WRAP_UP_PRUNE_MIN_AGE seconds (default 1 day, #1923).
prune_min_age=${WRAP_UP_PRUNE_MIN_AGE:-86400}
case "$prune_min_age" in ''|*[!0-9]*) prune_min_age=86400 ;; esac
prune_now=$(date +%s)
# One round, one time limit for the branch deletes: a first prune on a host with hundreds of branches deletes what fits, in the
# order oldest first, and the rest waits for the next round instead of the child being killed with nothing done (#1923).
# WRAP_UP_PRUNE_STEP seconds, else what is left of the child's budget less 60 s for the steps after it.
if [ -n "${WRAP_UP_PRUNE_STEP:-}" ]; then prune_deadline=$((SECONDS + WRAP_UP_PRUNE_STEP)); else prune_deadline=$((deadline - 60)); fi
prune_time_up() { [ "$SECONDS" -ge "$prune_deadline" ]; }
prune_time_up_noted=0
prune_stop_note() {
  [ "$prune_time_up_noted" -eq 0 ] || return 0
  prune_time_up_noted=1
  echo "Warning: prune stopped at its time limit; the rest waits for the next round." >&2
}
prune_branch_why() { # <name> <sha> <tip commit time>: sets why when the branch stays
  why=''
  if [ -n "$prune_block" ]; then why="prune stopped: $prune_block"
  elif protected "$1"; then why=$protected_reason
  elif grep -Fxq -- "$1" "$tmp/kept-branches"; then why='checked out in kept worktree'
  elif grep -Fxq -- "$1" "$tmp/open" || grep -Fxq -- "$2" "$tmp/open-heads"; then why='open PR'
  elif [ $((prune_now - ${3:-0})) -lt "$prune_min_age" ]; then why="tip newer than $prune_min_age seconds"
  fi
}
while IFS=' ' read -r branch branch_sha branch_time; do
  if [ "$prune" -eq 1 ]; then
    prune_branch_why "$branch" "$branch_sha" "$branch_time"
    if [ -n "$why" ]; then keep "local $branch" "$why"; printf '%s\n' "$branch" >> "$tmp/kept-branches"; continue; fi
    if [ "$apply" -eq 1 ] && prune_time_up; then
      prune_stop_note; keep "local $branch" 'prune time limit, next round'; printf '%s\n' "$branch" >> "$tmp/kept-branches"; continue
    fi
    printf 'Delete local %s (not active work)\n' "$branch"
    if [ "$apply" -eq 0 ] || guarded_local_branch_delete kept "local $branch" "$branch" prune; then
      local_deleted=$((local_deleted+1))
    else
      printf '%s\n' "$branch" >> "$tmp/kept-branches"
    fi
  elif grep -Fxq -- "$branch" "$tmp/merged-branches"; then : # a preview named it with its worktree above
  elif protected "$branch"; then
    keep "local $branch" "$protected_reason"
  elif archive_branch "$branch"; then
    keep "local $branch" 'archive branch'
  elif grep -Fxq -- "$branch" "$tmp/kept-branches"; then
    keep "local $branch" 'checked out in kept worktree'
  elif eligible "refs/heads/$branch" "$branch" && local_unpushed "$branch"; then
    keep "local $branch" "$unpushed_why"
    printf '%s\n' "$branch" >> "$tmp/kept-branches"
  elif eligible "refs/heads/$branch" "$branch"; then
    printf 'Delete local %s (%s)\n' "$branch" "$reason"
    if [ "$apply" -eq 0 ] || guarded_local_branch_delete kept "local $branch" "$branch" "$reason"; then
      local_deleted=$((local_deleted+1))
    else
      printf '%s\n' "$branch" >> "$tmp/kept-branches"
    fi
  else keep "local $branch" "$reason"
  fi
done < <(git for-each-ref --sort=committerdate --format='%(refname:strip=2) %(objectname) %(committerdate:unix)' refs/heads)
# Build caches (WRAP_UP_BUILD_CACHE_DIRS, default .next) take up to 10G each. Drop them in every worktree kept above when no
# process has its cwd or open files there and no process command line names it. Top level and one level down (web/.next).
build_cache_dirs=${WRAP_UP_BUILD_CACHE_DIRS-.next}
cache_removed=0; cache_kept=0; cache_bytes=0
drop_build_caches() {
  local wt wt_real cache parent parent_real name kb found names=() valid=()
  read -r -a names <<< "$build_cache_dirs"
  # Plain directory names, or a relative path of them (node_modules/.cache): a leading or trailing slash, "." or ".."
  # could point outside the worktree.
  for name in ${names[@]+"${names[@]}"}; do
    case "/$name/" in
      //*|*//*|*/./*|*/../*) echo "Warning: ignoring build cache name '$name' (must be a plain directory name or relative path)." >&2 ;;
      *) valid+=("$name") ;;
    esac
  done
  [ ${#valid[@]} -gt 0 ] || return 0
  while IFS= read -r wt; do
    [ -d "$wt" ] || continue
    wt_real=$(cd "$wt" && pwd -P) || continue
    found=()
    for name in "${valid[@]}"; do
      for cache in "$wt/$name" "$wt"/*/"$name"; do
        [ -d "$cache" ] && [ ! -L "$cache" ] || continue
        # The real parent must be the worktree root or a real child of it, so no symlinked ancestor can leak out.
        parent=${cache%/*}
        parent_real=$(cd "$parent" && pwd -P) || continue
        if [ "$parent_real" != "$wt_real" ] && [ "${parent_real%/*}" != "$wt_real" ] \
          && { [ "${name#*/}" = "$name" ] || [ "${parent_real#"$wt_real"/}" = "$parent_real" ]; }; then
          echo "Warning: build cache $cache resolves outside the worktree; skipped." >&2; continue
        fi
        found+=("$cache")
      done
    done
    [ ${#found[@]} -gt 0 ] || continue
    in_use "$wt" || true
    for cache in "${found[@]}"; do
      if [ -n "$busy" ]; then
        printf 'Kept build cache %s (%s)\n' "$cache" "$busy"; cache_kept=$((cache_kept+1)); continue
      fi
      kb=$(du -sk -- "$cache" 2>/dev/null | cut -f1) || kb=0
      kb=${kb:-0}
      printf 'Remove build cache %s (%s KB)\n' "$cache" "$kb"
      if [ "$apply" -eq 0 ] || guarded_rm cache_kept "build cache $cache" rf "$cache" "$wt"; then
        cache_removed=$((cache_removed+1)); cache_bytes=$((cache_bytes + kb * 1024))
      fi
    done
  done < "$tmp/kept-worktrees"
}
drop_build_caches
missing_lsof_summary() {
  if ! command -v lsof >/dev/null 2>&1 && ! linux_holder_check_available; then
    printf 'lsof unavailable: kept all worktrees=%s and Chrome clones=%s\n' "$(wc -l < "$tmp/kept-worktrees" | tr -d ' ')" "${clone_kept:-0}"
  fi
}
update_main() {
  local main_t left
  if [ "$(git -C "$main_checkout" symbolic-ref --quiet --short HEAD || true)" = main ] && main_checkout_clean; then
    # A daily child skips the pull: sync_checkouts already did it at the start of the round (#2592).
    [ -n "${WRAP_UP_MAIN_SYNCED:-}" ] || echo 'Fast forward main checkout'
    if [ "$apply" -eq 1 ] && [ -z "${WRAP_UP_MAIN_SYNCED:-}" ]; then
      if [ -n "${WRAP_UP_MAIN_TIMEOUT:-}" ]; then
        main_t=$WRAP_UP_MAIN_TIMEOUT
        left=$((deadline-SECONDS))
        [ "$left" -ge "$main_t" ] || main_t=$left
        [ "$main_t" -gt 0 ] || main_t=1
        bounded_rc=0 bounded_noted=0
        timed "$main_t" git -C "$main_checkout" -c pull.rebase=false pull --ff-only origin main || { bounded_rc=$?; lookup_failed 'main update' 'git pull failed or timed out'; }
      else
        bounded git -C "$main_checkout" -c pull.rebase=false pull --ff-only origin main || lookup_failed 'main update' 'git pull failed or timed out'
      fi
    fi
    # The merged preset reaches Orca only through setup-orca.sh; prefer the copy from the freshly updated checkout.
    if [ -f "$main_checkout/.orca/presets.json" ]; then
      setup_orca="$main_checkout/script/setup-orca.sh"; [ -f "$setup_orca" ] || setup_orca="$here/setup-orca.sh"
      echo 'Install merged Orca preset'
      [ "$apply" -eq 0 ] || DOTFILES="$main_checkout" bash "$setup_orca"
    fi
  else keep 'main update' 'checkout is not on main or is dirty'
  fi
}
# Browser sweep (issue 571). Candidates only: a main Chrome Dev or Chromium process on a throwaway profile under a temp
# root, and an agent-browser daemon. Stable Chrome and any profile outside temp are never candidates. Test seams:
# WRAP_UP_PS_CMD (list | show PID | cwd PID) and WRAP_UP_KILL_CMD (PID). Stops by pid with TERM after rereading the pid.
# Process lines are tab separated: pid, ppid, age in seconds, start time, command.
browser_closed=0; browser_kept=0
ps_real() {
  case "$1" in
    list|show)
      local pargs=(-axww); [ "$1" = list ] || pargs=(-ww -p "$2")
      ps "${pargs[@]}" -o pid=,ppid=,etime=,lstart=,command= | awk '{
        t = $3; d = 0
        if (index(t, "-")) { split(t, dp, "-"); d = dp[1]; t = dp[2] }
        n = split(t, a, ":")
        s = (n == 3) ? a[1]*3600 + a[2]*60 + a[3] : a[1]*60 + a[2]; s += d*86400
        cmd = $9; for (i = 10; i <= NF; i++) cmd = cmd " " $i
        printf "%s\t%s\t%s\t%s %s %s %s %s\t%s\n", $1, $2, s, $4, $5, $6, $7, $8, cmd }' ;;
    cwd) command -v lsof >/dev/null 2>&1 || return 1
      local out; out=$(lsof -a -p "$2" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1); [ -n "$out" ] && printf '%s\n' "$out" ;;
  esac
}
ps_do() { if [ -n "${WRAP_UP_PS_CMD:-}" ]; then "$WRAP_UP_PS_CMD" "$@"; else ps_real "$@"; fi; }
kill_do() { if [ -n "${WRAP_UP_KILL_CMD:-}" ]; then "$WRAP_UP_KILL_CMD" "$1"; else kill -TERM "$1"; fi; }
alive_do() {
  if [ -n "${WRAP_UP_ALIVE_CMD:-}" ]; then "$WRAP_UP_ALIVE_CMD" "$1"
  elif [ -n "${WRAP_UP_KILL_CMD:-}" ]; then return 1
  else kill -0 "$1" 2>/dev/null; fi
}
squash_path() { printf '%s' "$1" | sed 's#//*#/#g; s#/$##'; }
is_temp_path() {
  local p root; p=$(squash_path "$1")
  case "$p" in /*) : ;; *) return 1 ;; esac
  case "$p" in */../*|*/..|*/./*|*/.) return 1 ;; esac
  for root in /tmp /private/tmp /var/folders /private/var/folders "$(squash_path "${TMPDIR:-}")"; do
    [ -n "$root" ] || continue
    case "$p" in "$root"/*) return 0 ;; esac
  done
  return 1
}
browser_profile() { local p=${1#*--user-data-dir=}; [ "$p" != "$1" ] || return 1; printf '%s' "${p%% --*}"; }
is_main_browser() {
  case "$1" in *' --type='*) return 1 ;; esac
  case "$1" in "/"*"/Google Chrome Dev.app/"*|"/"*"/Chromium.app/"*) return 0 ;; esac
  return 1
}
# Any Chrome family browser, for the "a daemon may drive it" checks. Only Chrome Dev and Chromium can be closed.
is_any_browser() {
  case "$1" in *' --type='*) return 1 ;; esac
  case "$1" in "/"*"/Google Chrome"*".app/"*|"/"*"/Chromium.app/"*|"/"*"/Microsoft Edge"*".app/"*) return 0 ;; esac
  return 1
}
# Whether a command line runs head-checks, QA admission or the heavy gate. Skips interpreters, env, flags and NAME=value,
# then reads the path up to its first flag (a checkout path may hold a space). A stray match only keeps a browser.
is_gated_run() {
  local rest=$1 w
  while [ -n "$rest" ]; do
    w=${rest%%[[:space:]]*}
    case "$w" in -*|*=*) ;; *) case "${w##*/}" in env|bash|sh|zsh|[Pp]ython|[Pp]ython[0-9]*|node|bun|uv|run) ;; *) break ;; esac ;; esac
    rest=${rest#"$w"}; rest=${rest#"${rest%%[![:space:]]*}"}
  done
  rest=${rest%%[[:space:]]-*}
  case "$rest" in head-checks*|qa-admission*|heavy-gate*|*/head-checks*|*/qa-admission*|*/heavy-gate*) return 0 ;; esac
  return 1
}
is_agent_daemon() {
  local w1 w2; read -r w1 w2 _ <<< "$1"
  case "${w1##*/}" in *agent-browser*) return 0 ;; node|bun) case "${w2:-}" in *agent-browser*) return 0 ;; esac ;; esac
  return 1
}
in_active_path() {
  local target=$1 a
  [ -n "$target" ] || return 1
  [ ! -d "$target" ] || target=$(cd "$target" && pwd -P)
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    case "$target" in "$a"|"$a"/*) return 0 ;; esac
  done < "$tmp/active"
  return 1
}
browser_keep() { printf 'Kept browser %s (%s)\n' "$1" "$2"; browser_kept=$((browser_kept+1)); }
sweep_browsers() {
  local pid ppid age started cmd kind profile cwdir cppid cmdl now_line n_started n_cmd outside gated_active
  [ "$browser_sweep" -eq 1 ] || return 0
  begin_optional
  if ! ps_do list > "$tmp/procs" 2>/dev/null; then echo 'Warning: process list unavailable; closing no browsers.' >&2; return 0; fi
  # Signs that a browser is in use: a running head-checks, QA or heavy-gate run, or an active dispatch.
  # A standing Chrome Dev (9223) or stable Chrome debugging port does not spare orphaned agent-browser daemons.
  gated_active=''
  while IFS=$'\t' read -r _ _ _ _ cmd; do
    if is_gated_run "$cmd"; then gated_active=1; fi
  done < "$tmp/procs"
  run_active=${dispatch_run:-$gated_active}
  while IFS=$'\t' read -r pid ppid age started cmd; do
    [ -n "$pid" ] || continue
    optional_ok || { optional_stop 'browser sweep'; break; }
    kind=''; profile=''
    if is_main_browser "$cmd"; then
      profile=$(browser_profile "$cmd") || continue
      is_temp_path "$profile" || continue
      kind='stale throwaway browser profile'
    elif is_agent_daemon "$cmd"; then kind='stale agent-browser daemon'
    else continue; fi
    if [ "$inventory_read" -eq 0 ] || grep -Fxq '*' "$tmp/active"; then browser_keep "$pid" 'no complete dispatch inventory'; continue; fi
    case "$age" in ''|*[!0-9]*) browser_keep "$pid" 'age unknown'; continue ;; esac
    if [ "$age" -lt 7200 ]; then browser_keep "$pid" 'younger than 2 hours'; continue; fi
    # Parent pid 1 proves nothing: a macOS app launched through LaunchServices has it too.
    # Orphaned agent-browser daemons outside active worktrees are still reaped when unrelated workers are active.
    if [ "$kind" = 'stale agent-browser daemon' ]; then
      if [ -n "$gated_active" ]; then browser_keep "$pid" 'a head-checks, QA or gated run is active'; continue; fi
    elif [ -n "$run_active" ]; then browser_keep "$pid" 'a head-checks, QA or gated run is active'; continue; fi
    if [ "$ppid" != 1 ] && [ "$ppid" != 0 ] && awk -F'\t' -v p="$ppid" '$1 == p { f = 1 } END { exit !f }' "$tmp/procs"; then browser_keep "$pid" 'parent still running'; continue; fi
    if ! cwdir=$(ps_do cwd "$pid" 2>/dev/null) || [ -z "$cwdir" ]; then browser_keep "$pid" 'working directory unreadable'; continue; fi
    if in_active_path "$cwdir" || in_active_path "$profile"; then browser_keep "$pid" 'inside an active dispatch path'; continue; fi
    if [ "$kind" = 'stale agent-browser daemon' ]; then
      outside=''
      while IFS=$'\t' read -r _ cppid _ _ cmdl; do
        [ "$cppid" = "$pid" ] && is_any_browser "$cmdl" || continue
        profile=$(browser_profile "$cmdl") || { outside=1; continue; }
        is_temp_path "$profile" || outside=1
      done < "$tmp/procs"
      case "$cmd" in *--cdp*) [ -z "$run_active" ] || outside=1 ;; esac
      if [ -n "$outside" ]; then browser_keep "$pid" 'drives a browser outside temp'; continue; fi
    fi
    if [ "$apply" -eq 1 ]; then
      # Age moves on a live host, so identity is the start time and the command.
      now_line=$(ps_do show "$pid" 2>/dev/null | head -n 1) || now_line=''
      IFS=$'\t' read -r _ _ _ n_started n_cmd <<< "$now_line"
      if [ -z "$now_line" ] || [ "$n_started" != "$started" ] || [ "$n_cmd" != "$cmd" ]; then browser_keep "$pid" 'process changed since listed'; continue; fi
      if ! kill_do "$pid" >/dev/null 2>&1; then browser_keep "$pid" 'stop failed'; continue; fi
      for _ in {1..25}; do alive_do "$pid" || break; sleep 0.2; done
      if alive_do "$pid"; then
        echo "Warning: browser pid $pid still alive after kill." >&2
        fail_item "browser $pid" "browser pid $pid still alive after kill"
        browser_keep "$pid" "browser pid $pid still alive after kill"
        continue
      fi
    fi
    printf 'Close browser %s (%s)\n' "$pid" "$kind"
    browser_closed=$((browser_closed+1))
  done < "$tmp/procs"
  printf 'browsers closed=%s kept=%s\n' "$browser_closed" "$browser_kept"
}
# Stale old-hash orca-terminal-host processes left after an Orca upgrade (#3275).
# Only reaps an orca-terminal-host binary from an older hash when a strictly newer
# terminal-host-<hash> daemon is active, age >= 2h, and it has zero child processes.
terminal_host_closed=0; terminal_host_kept=0
terminal_host_keep() { printf 'Kept stale orca-terminal-host %s (%s)\n' "$1" "$2"; terminal_host_kept=$((terminal_host_kept+1)); }
terminal_host_hash() {
  local rest=$1 h
  case "$rest" in /*daemon-host/macos/terminal-host-*) ;; *) return 1 ;; esac
  rest=${rest#*daemon-host/macos/terminal-host-}
  h=${rest%%/*}
  h=${h%%[[:space:]]*}
  case "$h" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  printf '%s' "$h"
}
is_orca_terminal_host() {
  local prefix
  case "$1" in
    /*/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*/app.noindex/Orca\ Agents.app/Contents/MacOS/orca-terminal-host|\
    /*/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*/app.noindex/Orca\ Agents.app/Contents/MacOS/orca-terminal-host\ *|\
    /*/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*/app.noindex/Orca\ Agents.app/Contents/Resources/daemon/bin/orca-terminal-host|\
    /*/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*/app.noindex/Orca\ Agents.app/Contents/Resources/daemon/bin/orca-terminal-host\ *)
      prefix=${1%%/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*}
      case "$prefix" in ''|*' '*|*$'\t'*) return 1 ;; esac
      return 0 ;;
  esac
  return 1
}
is_orca_agents_daemon() {
  local prefix
  case "$1" in
    /*/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*/app.noindex/Orca\ Agents.app/Contents/MacOS/Orca\ Agents|\
    /*/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*/app.noindex/Orca\ Agents.app/Contents/MacOS/Orca\ Agents\ *)
      prefix=${1%%/Library/Application\ Support/orca/daemon-host/macos/terminal-host-*}
      case "$prefix" in ''|*' '*|*$'\t'*) return 1 ;; esac
      return 0 ;;
  esac
  return 1
}
sweep_terminal_hosts() {
  local pid ppid age started cmd host_hash newest_hash newest_age newest_is_agent is_agent now_line n_started n_cmd
  [ "$browser_sweep" -eq 1 ] || return 0
  begin_optional
  if [ ! -s "$tmp/procs" ]; then
    if ! ps_do list > "$tmp/procs" 2>/dev/null; then echo 'Warning: process list unavailable; closing no stale terminal-hosts.' >&2; return 0; fi
  fi
  # Prefer an active Orca Agents daemon to identify the current hash; fall back to the youngest orca-terminal-host.
  newest_hash=''; newest_age=''; newest_is_agent=0
  while IFS=$'\t' read -r _ _ age _ cmd; do
    is_agent=0
    if is_orca_agents_daemon "$cmd"; then is_agent=1
    elif is_orca_terminal_host "$cmd"; then is_agent=0
    else continue; fi
    host_hash=$(terminal_host_hash "$cmd") || continue
    case "$age" in ''|*[!0-9]*) echo 'Warning: unreadable age on Orca daemon-host process; skipping stale terminal-host sweep.' >&2; return 0 ;; esac
    if [ "$is_agent" -gt "$newest_is_agent" ] || { [ "$is_agent" -eq "$newest_is_agent" ] && { [ -z "$newest_age" ] || [ "$age" -lt "$newest_age" ]; }; }; then
      newest_is_agent=$is_agent; newest_age=$age; newest_hash=$host_hash
    fi
  done < "$tmp/procs"
  [ -n "$newest_hash" ] || return 0
  while IFS=$'\t' read -r pid ppid age started cmd; do
    [ -n "$pid" ] || continue
    optional_ok || { optional_stop 'terminal-host sweep'; break; }
    is_orca_terminal_host "$cmd" || continue
    host_hash=$(terminal_host_hash "$cmd") || continue
    [ "$host_hash" != "$newest_hash" ] || continue
    case "$age" in ''|*[!0-9]*) terminal_host_keep "$pid" 'age unknown'; continue ;; esac
    if [ "$age" -lt 7200 ]; then terminal_host_keep "$pid" 'younger than 2 hours'; continue; fi
    if [ "$age" -le "$newest_age" ]; then terminal_host_keep "$pid" 'not older than active hash'; continue; fi
    if awk -F'\t' -v p="$pid" '$2 == p { f = 1 } END { exit !f }' "$tmp/procs"; then
      terminal_host_keep "$pid" 'has child processes'; continue
    fi
    if [ "$apply" -eq 1 ]; then
      now_line=$(ps_do show "$pid" 2>/dev/null | head -n 1) || now_line=''
      IFS=$'\t' read -r _ _ _ n_started n_cmd <<< "$now_line"
      if [ -z "$now_line" ] || [ "$n_started" != "$started" ] || [ "$n_cmd" != "$cmd" ]; then
        terminal_host_keep "$pid" 'process changed since listed'; continue
      fi
      if ! kill_do "$pid" >/dev/null 2>&1; then terminal_host_keep "$pid" 'stop failed'; continue; fi
      for _ in {1..25}; do alive_do "$pid" || break; sleep 0.2; done
      if alive_do "$pid"; then
        echo "Warning: stale orca-terminal-host pid $pid still alive after kill." >&2
        fail_item "terminal-host $pid" "stale orca-terminal-host pid $pid still alive after kill"
        terminal_host_keep "$pid" 'still alive after kill'
        continue
      fi
    fi
    printf 'Close stale orca-terminal-host %s (hash %s)\n' "$pid" "$host_hash"
    terminal_host_closed=$((terminal_host_closed+1))
  done < "$tmp/procs"
  if [ "$terminal_host_closed" -gt 0 ] || [ "$terminal_host_kept" -gt 0 ]; then
    printf 'terminal-hosts closed=%s kept=%s\n' "$terminal_host_closed" "$terminal_host_kept"
  fi
}
[ "$host_wide" -eq 0 ] || sweep_browsers
[ "$host_wide" -eq 0 ] || sweep_terminal_hosts
# Orphan test and build runners (#1954): the same script fleet-watch runs each pass. Real ps only, never under a test seam.
if [ "$host_wide" -eq 1 ] && [ "$browser_sweep" -eq 1 ] && [ -z "${WRAP_UP_PS_CMD:-}" ]; then
  reap_args=(); [ "$apply" -eq 1 ] || reap_args=(--dry-run)
  bash "$here/reap-orphan-tests.sh" ${reap_args[@]+"${reap_args[@]}"} || echo 'Warning: reap-orphan-tests failed.' >&2
fi
# Finished worktrees (#2220, #3053): merged, or settled and pushed; clean and no live worker. Runs on a fleet host
# too, ahead of its early exit below. Rules: script/sweep-finished-worktrees.sh and docs/agents/fleet-install.md.
[ "$host_wide" -eq 0 ] || sweep_finished_worktrees
# A fleet host runs worktrees and local branches only: the coordinator run deletes remote branches once. With
# --main-update it also fast forwards a clean main checkout and installs the merged preset.
if [ "$worktrees_only" -eq 1 ]; then
  [ "$main_update" -eq 0 ] || update_main
  if [ "$apply" -eq 0 ]; then echo 'Planned counts (nothing deleted):'; else echo 'Completed counts:'; fi
  printf 'removed worktrees=%s orca records=%s deleted local=%s deleted remote=0 kept=%s stale=0 stale deleted=0\n' "$removed" "$orca_removed" "$local_deleted" "$kept"
  printf 'build caches removed=%s kept=%s bytes=%s\n' "$cache_removed" "$cache_kept" "$cache_bytes"
  missing_lsof_summary
  finish
fi
batch=()
flush_remote() {
  [ ${#batch[@]} -gt 0 ] || return 0
  if [ "$apply" -eq 1 ]; then
    guarded_remote_branch_delete "${batch[@]}" || true
    remote_deleted=$((remote_deleted+remote_gone))
  fi
  batch=()
}
# Every branch checked out in an Orca worktree on this host or a paired one (the fleet), into $tmp/fleet-checkouts. A worktree
# this run removed does not count. Any host the local list does not cover makes the answer unreadable. A paired host's own
# omitted hosts are its peers, not this host's (#1853): this host reads each of its environments directly, so they are ignored.
prune_fleet_checkouts() {
  local env scope
  prune_fleet_late=0
  : > "$tmp/fleet-checkouts"
  if ! orca_call environment list --json > "$tmp/prune-envs" 2>/dev/null; then
    [ "$bounded_rc" -ne 124 ] || prune_fleet_late=1
    return 1
  fi
  jq -e '.ok != false and (.result.environments | type == "array") and (.result.truncated != true)' "$tmp/prune-envs" >/dev/null 2>&1 || return 1
  jq '[.result.environments[] | "runtime:" + (.id // "")]' "$tmp/prune-envs" > "$tmp/prune-env-ids"
  jq -R . "$tmp/removed-paths" | jq -s . > "$tmp/prune-removed"
  while IFS= read -r env; do
    scope=(); [ -z "$env" ] || scope=(--environment "$env")
    if ! orca_call worktree list ${scope[@]+"${scope[@]}"} --json > "$tmp/prune-wt" 2>/dev/null; then
      [ "$bounded_rc" -ne 124 ] || prune_fleet_late=1
      return 1
    fi
    jq -e --slurpfile envs "$tmp/prune-env-ids" --arg remote "$env" '.ok != false and (.result.worktrees | type == "array") and (.result.truncated != true)
      and ($remote != "" or all((.result.hostScope.omittedHostIds // [])[]; . as $h | $envs[0] | index($h)))' "$tmp/prune-wt" >/dev/null 2>&1 || return 1
    jq -r --slurpfile gone "$tmp/prune-removed" --arg local "$([ -z "$env" ] && echo 1)" '.result.worktrees[]
      | select($local != "1" or ((.path // "") as $p | $gone[0] | index($p) | not)) | .branch // empty | sub("^refs/heads/"; "")' "$tmp/prune-wt" >> "$tmp/fleet-checkouts"
  done < <(printf '\n'; jq -r '.result.environments[] | .id // .name // empty' "$tmp/prune-envs")
}
prune_remote_block=''
if [ "$prune" -eq 1 ] && [ "$prune_remote" -eq 1 ] && [ -z "$prune_block" ] && ! prune_fleet_checkouts; then
  prune_remote_block='Orca worktree list of the fleet unreadable'
  echo "Warning: $prune_remote_block; deleting no origin branch." >&2
  if [ "$prune_fleet_late" -eq 1 ]; then defer_item 'prune remote' "$prune_remote_block; no origin branch deleted"
  else fail_item 'prune remote' "$prune_remote_block; no origin branch deleted"; fi
fi
[ "$prune" -eq 0 ] || [ "$prune_remote" -eq 1 ] || echo 'Origin branches: left to the coordinator host round.'
# The prune deletes in batches of 50 that each stay done, so it gets a longer step than the 20 s default (#1923).
if [ "$prune" -eq 1 ]; then begin_optional "${WRAP_UP_PRUNE_STEP:-120}"; else begin_optional; fi
while IFS=' ' read -r ref ref_sha ref_time; do
  [ "$prune" -eq 0 ] || [ "$prune_remote" -eq 1 ] || break
  [ "$prune" -eq 0 ] || [ "$apply" -eq 0 ] || ! prune_time_up || { prune_stop_note; break; }
  optional_ok || { optional_stop 'remote branch cleanup'; break; }
  branch=${ref#refs/remotes/origin/}
  if [ "$prune" -eq 1 ]; then
    prune_branch_why "$branch" "$ref_sha" "$ref_time"
    if [ -z "$why" ] && [ -n "$prune_remote_block" ]; then why=$prune_remote_block
    elif [ -z "$why" ] && grep -Fxq -- "$branch" "$tmp/fleet-checkouts"; then why='checked out in an Orca worktree on the fleet'
    fi
    if [ -n "$why" ]; then keep "remote $branch" "$why"; continue; fi
    printf 'Delete remote %s (not active work)\n' "$branch"
    batch+=("$branch")
    [ "$apply" -eq 1 ] || remote_deleted=$((remote_deleted+1))
    [ ${#batch[@]} -lt 50 ] || flush_remote
  elif protected "$branch"; then
    keep "remote $branch" "$protected_reason"
  elif archive_branch "$branch"; then
    keep "remote $branch" 'archive branch'
  elif grep -Fxq -- "$branch" "$tmp/kept-branches"; then
    keep "remote $branch" 'checked out in kept worktree'
  elif eligible "$ref" "$branch" && last_copy "$(git rev-parse "$ref")" "$branch"; then
    keep "remote $branch" 'last copy of unmerged work'; last_copy_kept=$((last_copy_kept+1))
  elif eligible "$ref" "$branch"; then
    printf 'Delete remote %s (%s)\n' "$branch" "$reason"
    batch+=("$branch")
    [ "$apply" -eq 1 ] || remote_deleted=$((remote_deleted+1))
    [ ${#batch[@]} -lt 50 ] || flush_remote
  else keep "remote $branch" "$reason"
  fi
done < <(git for-each-ref --sort=committerdate --format='%(refname) %(objectname) %(committerdate:unix)' refs/remotes/origin)
flush_remote
# Each Chrome launch leaves a code_sign_clone under the per-user temp dir (macOS), in the T dir or its sibling X dir.
# Remove those no process holds open.
clone_removed=0; clone_kept=0
clone_root=${WRAP_UP_CLONE_ROOT-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}
clone_dirs=()
if [ -n "$clone_root" ] && [ "$host_wide" -eq 1 ]; then
  clone_root=${clone_root%/}
  clone_dirs=("$clone_root")
  case "$clone_root" in */T) clone_dirs+=("${clone_root%/T}/X") ;; esac
fi
for clone_dir in ${clone_dirs[@]+"${clone_dirs[@]}"}; do
  [ -d "$clone_dir" ] || continue
  for clone in "$clone_dir"/com.google.Chrome*.code_sign_clone/code_sign_clone.*; do
    [ -d "$clone" ] || continue
    if in_use "$clone"; then
      printf 'Kept Chrome clone %s (%s)\n' "$clone" "$busy"; clone_kept=$((clone_kept+1))
    else
      printf 'Remove Chrome clone %s\n' "$clone"
      if [ "$apply" -eq 0 ] || guarded_rm clone_kept "Chrome clone $clone" rf "$clone"; then clone_removed=$((clone_removed+1)); fi
    fi
  done
done
# Agent temp files (inventory: docs/agents/wrap-up-temp-files.md). Removable when nothing holds the item open and either
# its worktree is gone or nothing in it changed for 24 h. The coordinator inbox waiter files are never touched.
temp_removed=0; temp_kept=0; temp_bytes=0
scratch_root=${WRAP_UP_SCRATCH_ROOT-/tmp/claude-$(id -u)}
loose_root=${WRAP_UP_LOOSE_ROOT-/tmp}
if [ "$host_wide" -eq 0 ]; then scratch_root=''; loose_root=''; fi
state_dir=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
# Slug of a path as the Claude Code scratch tree names it: every non alphanumeric character becomes a dash.
# Pure bash, no fork: the walk below can visit tens of thousands of entries. Letters are listed, since a locale range matches é.
slug_alnum=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789
# True when some directory on disk has this slug. Walks down from / matching entries, so dashes need no guessing.
slug_exists() {
  local dir=$1 rest=$2 entry name s rc
  if [ -n "${optional_deadline:-}" ] && [ "$SECONDS" -ge "$optional_deadline" ]; then return 2; fi
  for entry in "$dir"/* "$dir"/.[!.]*; do
    [ -d "$entry" ] || continue
    name=${entry##*/}; s=${name//[!$slug_alnum]/-}
    if [ "$rest" = "$s" ]; then return 0; fi
    case "$rest" in
      "$s"-*)
        rc=0
        slug_exists "$entry" "${rest#"$s"-}" || rc=$?
        [ "$rc" -eq 1 ] || return "$rc"
        ;;
    esac
  done
  return 1
}
# temp_item <path> <worktree gone: 0|1>
temp_item() {
  local item=$1 gone=$2 why='' kb sid
  case "${item##*/}" in elon-wait.sh|elon-waiter.json) return 0 ;; esac
  case "$item" in "$state_dir"|"$state_dir"/*) return 0 ;; esac
  kb=$(du -sk -- "$item" | cut -f1)
  for sid in "${CLAUDE_CODE_SESSION_ID:-}" "${CLAUDE_SESSION_ID:-}"; do
    [ -z "$sid" ] || [ "${item##*/}" != "$sid" ] || why="current session's own scratch dir"
  done
  case "$PWD/" in "$item"/*) why="current session's own scratch dir" ;; esac
  if [ -n "$why" ]; then :
  elif [ "$gone" -eq 0 ] && [ -n "$(find "$item" -mmin -1440 -print -quit)" ]; then why='touched in the last 24 h'
  elif in_use "$item"; then why=$busy
  fi
  if [ -n "$why" ]; then
    printf 'Kept temp %s (%s)\n' "$item" "$why"; temp_kept=$((temp_kept+1)); return 0
  fi
  if [ "$gone" -eq 1 ]; then why='worktree gone'; else why='untouched for 24 h'; fi
  printf 'Remove temp %s (%s KB, %s)\n' "$item" "$kb" "$why"
  if [ "$apply" -eq 0 ] || guarded_rm temp_kept "temp $item" rf "$item"; then
    temp_removed=$((temp_removed+1)); temp_bytes=$((temp_bytes + kb * 1024))
  fi
}
if [ -d "$scratch_root" ]; then
  begin_optional
  for entry in "$scratch_root"/*/; do
    optional_ok || { optional_stop 'temp cleanup'; break; }
    entry=${entry%/}; [ -d "$entry" ] || continue
    case "${entry##*/}" in
      -*)
        slug=${entry##*/}; gone=1; rc=0
        slug_exists '' "${slug#-}" || rc=$?
        if [ "$rc" -eq 2 ]; then optional_stop 'temp cleanup'; break; fi
        [ "$rc" -eq 0 ] && gone=0
        for session in "$entry"/*/; do
          session=${session%/}; [ -d "$session" ] || continue
          temp_item "$session" "$gone"
        done
        # The emptied slug parent goes too, unless something may still run there.
        if [ -z "$(ls -A -- "$entry" 2>/dev/null)" ]; then
          if in_use "$entry"; then printf 'Kept temp %s (%s)\n' "$entry" "$busy"; temp_kept=$((temp_kept+1))
          elif [ "$apply" -eq 1 ]; then guarded_rm temp_kept "temp $entry" dir "$entry" || true
          fi
        fi ;;
      qa-*) temp_item "$entry" 0 ;;
    esac
  done
fi
if [ -d "$loose_root" ]; then
  for entry in "$loose_root"/[0-9][0-9]*-*.log "$loose_root"/[0-9][0-9]*-*.sh; do
    [ -f "$entry" ] && [ -O "$entry" ] || continue
    temp_item "$entry" 0
  done
  for entry in "$loose_root"/playwright-artifacts-* "$loose_root"/playwright_chromiumdev_profile-*; do
    [ -d "$entry" ] && [ -O "$entry" ] || continue
    temp_item "$entry" 0
  done
fi
# Stale: unmerged, no open PR, at least 8 h old, nothing running. Deleted with --apply.
# A local branch with a commit on no origin ref holds work that exists only on this host: it is never deleted, and an
# unreadable count keeps it too. Checked again right before the delete.
stale_found=0
# The prune already deleted every stale branch it may.
if [ "$pr_ok" -eq 1 ] && [ "$prune" -eq 0 ]; then
  begin_optional
  now=$(date +%s)
  {
    git for-each-ref --format='%(refname:strip=2)' refs/heads
    git for-each-ref --format='%(refname:strip=3)' refs/remotes/origin
  } | sort -u > "$tmp/names"
  while IFS= read -r name; do
    optional_ok || { optional_stop 'stale branch cleanup'; break; }
    [ -n "$name" ] && ! protected "$name" || continue
    wt=$(awk -F'\t' -v n="$name" '$1 == n { print substr($0, length(n) + 2); exit }' "$tmp/stale-ok")
    if [ -z "$wt" ] && grep -Fxq -- "$name" "$tmp/kept-branches"; then continue; fi
    refs=()
    for ref in "refs/heads/$name" "refs/remotes/origin/$name"; do
      git show-ref --verify --quiet "$ref" || continue
      ! eligible "$ref" "$name" || continue
      [ "$reason" != 'open PR' ] || { refs=(); break; }
      refs+=("$ref")
    done
    [ ${#refs[@]} -gt 0 ] || continue
    newest=0
    for ref in "${refs[@]}"; do
      t=$(git log -1 --format=%ct "$ref"); [ "$t" -le "$newest" ] || newest=$t
    done
    [ $((now - newest)) -ge 28800 ] || continue
    case "$name" in archive/*) keep "stale $name" 'archive branch'; continue ;; esac
    if [ -n "$wt" ] && in_use "$wt"; then keep "stale $name" "$busy"; continue; fi
    if local_unpushed "$name"; then keep "stale $name" "$unpushed_why"; continue; fi
    if [ "$stale_found" -eq 0 ]; then echo 'Stale (eligible for cleanup)'; fi
    stale_found=$((stale_found+1))
    subject=$(git log --reverse --format=%s "origin/main..${refs[0]}" | sed -n 1p)
    printf '  %s, %sh old, %s\n' "$name" $(( (now - newest) / 3600 )) "$subject"
    # A worker may have checked the branch out since the listing above; once the inventory fails, nothing more goes.
    if [ "$apply" -eq 1 ]; then
      if ! fresh_inventory 'deleting no more stale branches'; then keep "stale $name" 'worktree inventory unavailable'; continue; fi
      if local_unpushed "$name"; then keep "stale $name" "$unpushed_why"; continue; fi
      now_wt=$(checkout_of "$name")
      if [ -n "$now_wt" ] && [ "$now_wt" != "$wt" ]; then
        if in_use "$now_wt"; then keep "stale $name" "checked out in $now_wt, $busy"
        else keep "stale $name" "checked out in $now_wt"
        fi
        continue
      fi
    fi
    printf 'Delete stale %s\n' "$name"
    stale_failed=0
    if [ "$apply" -eq 1 ]; then
      # A kept worktree keeps its refs too. The local branch comes first in refs, so a kept one keeps the remote one.
      if [ -n "$wt" ] && ! guarded_worktree_remove kept "stale $name" "$wt" --force; then stale_failed=1; fi
      for ref in "${refs[@]}"; do
        [ "$stale_failed" -eq 0 ] || break
        case "$ref" in
          refs/heads/*) guarded_local_branch_delete kept "local $name" "$name" || stale_failed=1 ;;
          *) guarded_remote_branch_delete "$name" || stale_failed=1 ;;
        esac
      done
    fi
    [ "$stale_failed" -eq 1 ] || stale_deleted=$((stale_deleted+1))
  done < "$tmp/names"
fi
# Drop Orca sidebar entries whose git worktree is already gone (for example a prior run removed git but not Orca).
if [ "$apply" -eq 1 ] && [ "$orca_pin_state" = ok ]; then
  repo_real=$(cd "$repo" && pwd -P)
  orca_repo_id='' orca_host_id=''
  while IFS=$'\t' read -r rid mp hid; do
    [ -n "$rid" ] && [ -n "$mp" ] || continue
    if [ "$(real "$mp" 2>/dev/null || printf '%s' "$mp")" = "$repo_real" ]; then
      orca_repo_id=$rid orca_host_id=$hid
      break
    fi
  done < <(jq -r '.result.worktrees[]? | select(.isMainWorktree == true or .git.isMainWorktree == true) | [.repoId // empty, (.path // .workspacePath // empty), (.hostId // "local")] | @tsv' "$tmp/orca-worktrees")
  if [ -z "$orca_repo_id" ]; then
    echo "Orca orphan sweep skipped: no main worktree record for $repo_real"
  else
    while IFS= read -r op; do
      [ -n "$op" ] || continue
      [ -d "$op" ] && continue
      worktree_pinned_in_orca "$op" && continue
      if [ $((deadline-SECONDS)) -lt 1 ]; then
        echo 'Warning: Orca record sweep stopped at the repo time limit; the rest waits for the next run.' >&2
        break
      fi
      printf 'Remove orca record %s (git worktree already gone)\n' "$op"
      guarded_orca_worktree_rm kept "orca record $op" "$op" "$orca_host_id" || true
    done < <(jq -r --arg rid "$orca_repo_id" --arg hid "$orca_host_id" '
      .result.worktrees[]? | select(.repoId == $rid and (.hostId // "local") == $hid)
      | select((.isMainWorktree == true or .git.isMainWorktree == true) | not)
      | select(.pinned != true and .isPinned != true)
      | (.path // .workspacePath // empty) | select(. != "")' "$tmp/orca-worktrees")
  fi
fi
# Counts first: a caller that times out inside the pane step has still seen them.
if [ "$apply" -eq 0 ]; then echo 'Planned counts (nothing deleted):'; else echo 'Completed counts:'; fi
printf 'removed worktrees=%s orca records=%s deleted local=%s deleted remote=%s kept=%s stale=%s stale deleted=%s\n' "$removed" "$orca_removed" "$local_deleted" "$remote_deleted" "$kept" "$stale_found" "$stale_deleted"
printf 'terminals closed=%s kept=%s\n' "$term_closed" "$term_kept"
printf 'workers released=%s\n' "$released_count"
printf 'workers needing no action=%s\n' "$no_action_count"
printf 'last copies kept=%s\n' "$last_copy_kept"
if [ "$prune" -eq 1 ]; then
  printf 'prune %s; restore log %s\n' "${prune_block:+stopped: $prune_block}${prune_block:-ran}" "$([ "$apply" -eq 1 ] && echo "$prune_log" || echo 'not written (dry run)')"
fi
printf 'build caches removed=%s kept=%s bytes=%s\n' "$cache_removed" "$cache_kept" "$cache_bytes"
printf 'chrome clones removed=%s kept=%s\n' "$clone_removed" "$clone_kept"
printf 'temp removed=%s kept=%s bytes=%s\n' "$temp_removed" "$temp_kept" "$temp_bytes"
missing_lsof_summary
# Leftover worktrees whose work is merged or abandoned (#1188). Read only; prints nothing when clean.
# It only lists, so it gets what is left of the repo's time: its own 120 s ran a child into the round's kill (exit 124, #2898).
stale_limit=${WRAP_UP_STALE_CHECK_TIMEOUT:-120}
[ "$((deadline-SECONDS))" -ge "$stale_limit" ] || stale_limit=$((deadline-SECONDS))
if [ -x "$here/check-stale-worktrees.sh" ] && [ "$stale_limit" -ge 1 ]; then
  stale_out=$(run_limited "$stale_limit" "$here/check-stale-worktrees.sh" "$repo" 2>/dev/null) || true
  [ -z "$stale_out" ] || { echo 'Stale worktrees left behind (path reason dirty-count):'; echo "$stale_out"; }
fi
pane_script=${WORKER_PANE_CLOSE:-$HOME/.claude/skills/orca-team/worker-pane-close.sh}
if [ "$host_wide" -eq 1 ] && [ -f "$pane_script" ]; then
  echo 'Close ended worker panes'
  if [ "$apply" -eq 1 ]; then
    pane_left=${WRAP_UP_PANE_TIMEOUT:-1800}
    round_left=$((deadline-SECONDS))
    if [ "$round_left" -lt "$pane_left" ]; then
      pane_left=$round_left
    fi
    [ "$pane_left" -gt 0 ] || pane_left=1
    rc=0
    pane_out="$tmp/pane-close"
    ORCA_PANE_CLOSE_TIMEOUT=$pane_left ORCA_PANE_CALL_TIMEOUT=${WRAP_UP_PANE_CALL_TIMEOUT:-10} run_limited "$pane_left" bash "$pane_script" >"$pane_out" 2>&1 || rc=$?
    sed -n '/^sweep: /p' "$pane_out"
    guarded_scratch_rm f "$pane_out"
    # 124 is the sweep running out of its budget: it keeps its records and resumes next round, so it is a note, not a failure.
    if [ "$rc" -eq 124 ]; then echo "Warning: worker-pane-close timed out after ${pane_left}s; retried next run" >&2
    elif [ "$rc" -ne 0 ]; then fail_item 'worker panes' "worker-pane-close exited $rc"; fi
  fi
fi
update_main
# --fleet: run the same cleanup on every host in the untracked fleet config (worktrees and local branches only), then
# fast forward that host's clean main checkout and install the merged preset; a dirty or off main checkout is reported.
# Config: {"hosts": [{"host": "<ssh host>", "repo_dir": "<checkout on that host>"}]}; see wrap-up-fleet.config.example.json.
# An unreachable or failing host only warns. The script and arguments travel as base64 so a login shell's own output
# never reaches the parse; the remote output is framed between tagged markers.
if [ "$fleet" -eq 1 ]; then
  fleet_config=${WRAP_UP_FLEET_CONFIG:-$here/wrap-up-fleet.config.json}
  ssh_cmd=${WRAP_UP_FLEET_SSH:-ssh}
  t_hosts=0; t_up=0; t_removed=$removed; t_local=$local_deleted; t_kept=$kept
  # read, not $(cat <<...): bash 3.2 misparses the case pattern's ')' inside a command substitution.
  IFS= read -r -d '' remote_script <<'REMOTE' || true
d() { printf '%s' "$1" | base64 -d; }
repo=$(d "$1") flags=$(d "$2") tag=$(d "$3")
case "$repo" in '~'|'~/'*) repo="$HOME${repo#\~}" ;; esac
export PATH="$PATH:$HOME/.local/bin:$HOME/.orca/cli/bin:/opt/homebrew/bin:/usr/local/bin"
root=${DOTFILES_DIR:-$HOME/dotfiles}
[ ! -d "$HOME/dotfiles-main" ] || root="$HOME/dotfiles-main"
printf '%s\n' "@@begin-$tag@@"
status=0
# shellcheck disable=SC2086 # flags is a fixed word list built by the caller
bash "$root/script/wrap-up.sh" --worktrees-only --main-update $flags --repo "$repo" 2>&1 || status=$?
printf '\n%s\n' "@@end-$tag-$status@@"
REMOTE
  b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
  if [ ! -f "$fleet_config" ] || ! jq -e '.hosts | type == "array"' "$fleet_config" >/dev/null 2>&1; then
    echo "Warning: fleet config $fleet_config missing or invalid; no fleet host cleaned." >&2
  else
    flags=--dry-run; [ "$apply" -eq 0 ] || flags=--apply
    while IFS=$'\t' read -r fhost frepo; do
      [ -n "$fhost" ] || continue
      t_hosts=$((t_hosts+1))
      printf '\n== Fleet host %s ==\n' "$fhost"
      case "$fhost" in -*|*[!A-Za-z0-9._-]*) echo "Warning: bad host name in fleet config; skipped." >&2; continue ;; esac
      [ -n "$frepo" ] || { echo "Warning: no repo_dir for $fhost; skipped." >&2; continue; }
      ftag="wrap-up-$$-$RANDOM"
      fstatus=0
      fwrap=("$ssh_cmd" -o BatchMode=yes -o ConnectTimeout=10 "$fhost" bash -c "\"\$(echo $(b64 "$remote_script") | base64 -d)\"" wrap-up "$(b64 "$frepo")" "$(b64 "$flags")" "$(b64 "$ftag")")
      if command -v timeout >/dev/null 2>&1; then fwrap=(timeout "${WRAP_UP_FLEET_TIMEOUT:-900}" "${fwrap[@]}"); fi
      "${fwrap[@]}" < /dev/null > "$tmp/fleet-out" 2> "$tmp/fleet-err" || fstatus=$?
      rstatus=$(sed -n "s/^@@end-$ftag-\([0-9][0-9]*\)@@\$/\1/p" "$tmp/fleet-out" | tail -n 1)
      if [ "$fstatus" -ne 0 ] || [ -z "$rstatus" ]; then
        echo "Warning: fleet host $fhost unreachable or incomplete (status $fstatus); skipped." >&2
        if [ "$fstatus" -eq 124 ]; then defer_item "fleet host $fhost" 'timed out'; else fail_item "fleet host $fhost" "unreachable or incomplete (status $fstatus)"; fi
        continue
      fi
      awk -v t="$ftag" '$0 == "@@begin-" t "@@" { on = 1; next } index($0, "@@end-" t "-") == 1 { on = 0; next } on' "$tmp/fleet-out" > "$tmp/fleet-body"
      cat "$tmp/fleet-body"
      if [ "$rstatus" -ne 0 ]; then echo "Warning: wrap-up failed on fleet host $fhost (status $rstatus); not counted." >&2; fail_item "fleet host $fhost" "wrap-up exited $rstatus"; continue; fi
      counts=$(sed -n 's/^removed worktrees=\([0-9][0-9]*\)\( orca records=[0-9][0-9]*\)\{0,1\} deleted local=\([0-9][0-9]*\) deleted remote=[0-9]* kept=\([0-9][0-9]*\) .*$/\1 \3 \4/p' "$tmp/fleet-body" | tail -n 1)
      if [ -z "$counts" ]; then echo "Warning: no counts line from fleet host $fhost; not counted." >&2; continue; fi
      read -r c_removed c_local c_kept <<< "$counts"
      t_up=$((t_up+1)); t_removed=$((t_removed+c_removed)); t_local=$((t_local+c_local)); t_kept=$((t_kept+c_kept))
    done < <(jq -r '.hosts[] | [.host // "", .repo_dir // ""] | @tsv' "$fleet_config")
  fi
  printf '\nFleet total (local plus %s of %s hosts reached):\n' "$t_up" "$t_hosts"
  printf 'removed worktrees=%s deleted local=%s kept=%s\n' "$t_removed" "$t_local" "$t_kept"
  if [ -x "$here/fleet-toolchain-check.sh" ]; then
    tc=$("$here/fleet-toolchain-check.sh" --drift 2>&1) || true
    [ -z "$tc" ] || echo "$tc"
  fi
  # The last 12 hourly fleet-watch metrics lines (#1957).
  if [ -f "$here/fleet-watch.py" ] && command -v python3 >/dev/null 2>&1; then
    metrics=$(run_limited 30 python3 "$here/fleet-watch.py" --metrics-digest 12 2>/dev/null) || metrics=
    if [ -n "$metrics" ]; then printf '\nFleet metrics (last 12 hours):\n%s\n' "$metrics"; fi
  fi
  # Fresh Orca reply shapes for this version (#990). A scratch run, never the coordinator.
  if [ -f "$here/fleet-watch-record.py" ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      fail_item 'fleet-watch contract' 'python3 missing'
    else
      contract_rc=0
      contract_out=$(run_limited 300 python3 "$here/fleet-watch-record.py" --dry 2>&1) || contract_rc=$?
      if [ "$contract_rc" -eq 124 ]; then defer_item 'fleet-watch contract' 'timed out'
      elif [ "$contract_rc" -ne 0 ]; then
        printf '%s\n' "$contract_out" >&2
        fail_item 'fleet-watch contract' "shape or version mismatch (status ${contract_rc})"
      fi
    fi
  fi
fi
finish
