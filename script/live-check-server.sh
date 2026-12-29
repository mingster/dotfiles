#!/usr/bin/env bash
# Shared live-check dev server lock and lifecycle helper for qa-sdet verifiers.
# Takes an exclusive lock on the live-check host (waiting up to 30 minutes by
# default), reuses one running dev server on the requested ref when healthy
# (default latest origin/main), starts it once when down or on a different
# commit, and releases the lock on exit without stopping the shared server.
# An unresolvable --ref fails before that server is stopped.
# lock/owner records mode=run|acquire, pid, and dispatch and terminal when ORCA_DISPATCH_ID and
# ORCA_TERMINAL_HANDLE are set (Orca sets the second in every worker terminal).
# A run lock whose pid is dead is reaped on the next poll. An acquire lock outlives its
# process, so it ends by release, by its lease, or by worker-pane-close.sh for its dispatch.
#
# Per-host config lives in untracked script/ship.local.json under
# "live_check_server" (overlaid onto script/ship.config.example.json via
# script/apply-local-overlay.py), keyed by repo slug/name or "default":
#   "live_check_server": {
#     "<owner/repo-or-default>": {
#       "host": "<ssh-host-or-empty-for-local>",
#       "dir": "<checkout-path-on-host>",
#       "sub": "<optional-subdir>",
#       "port": 3100,
#       "url": "http://127.0.0.1:3100",
#       "start_cmd": "<dev-server-command>",
#       "state_dir": "<optional-state-dir>",
#       "wait_seconds": 1800,
#       "ready_seconds": 120
#     }
#   }
#
# Usage:
#   live-check-server.sh [options] -- <verifier-command...>
#   live-check-server.sh [options] acquire
#   live-check-server.sh [options] release
#   live-check-server.sh [options] status
#   live-check-server.sh [options] stop
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat >&2 <<'EOF'
Usage:
  live-check-server.sh [options] -- <command...>
  live-check-server.sh [options] acquire|release|status|stop

Options:
  --repo <slug>            Config key under live_check_server (default: origin repo or "default")
  --config <path>          Local config overlay path (default: script/ship.local.json)
  --host <host>            Live-check SSH host, or "local"
  --dir <path>             Shared checkout directory on the live-check host
  --sub <subdir>           Optional subdirectory inside --dir where start_cmd runs
  --port <port>            Dev server TCP port (default: 3100)
  --url <url>              Readiness URL (default: http://127.0.0.1:<port>)
  --start-cmd <cmd>        Command to start the dev server in foreground
  --state-dir <path>       Directory for lock/, server.pid, server.sha, server.log
  --wait-seconds <sec>     Lock wait limit in seconds before failing (default: 1800 = 30m)
  --poll-seconds <sec>     Lock poll interval in seconds (default: 2)
  --ready-seconds <sec>    Server readiness timeout in seconds (default: 120)
  --lease-seconds <sec>    Lease length for acquire before the lock counts as stale (default: 600)
  --token <token>          Owner token printed by acquire; release must present it (or LIVE_CHECK_TOKEN)
  --ref <sha|ref>          Commit or ref to serve (default: origin/main, or LIVE_CHECK_REF)
EOF
}

die() {
  echo "live-check-server: $*" >&2
  exit 1
}

repo_key="${LIVE_CHECK_REPO:-}"
config_file="${LIVE_CHECK_CONFIG:-$script_dir/ship.local.json}"
host="${LIVE_CHECK_HOST:-}"
dir="${LIVE_CHECK_DIR:-}"
sub="${LIVE_CHECK_SUB:-}"
port="${LIVE_CHECK_PORT:-}"
url="${LIVE_CHECK_URL:-}"
start_cmd="${LIVE_CHECK_START_CMD:-}"
state_dir="${LIVE_CHECK_STATE_DIR:-}"
wait_seconds="${LIVE_CHECK_WAIT_SECONDS:-}"
poll_seconds="${LIVE_CHECK_POLL_SECONDS:-}"
ready_seconds="${LIVE_CHECK_READY_SECONDS:-}"
token="${LIVE_CHECK_TOKEN:-}"
lease_seconds="${LIVE_CHECK_LEASE_SECONDS:-}"
ref="${LIVE_CHECK_REF:-}"
need_value() { echo "live-check-server: $1 needs a value" >&2; exit 2; }
action=""
cmd_args=()

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) [ $# -ge 2 ] || need_value "$1"; repo_key="${2:-}"; shift 2 ;;
    --config) [ $# -ge 2 ] || need_value "$1"; config_file="${2:-}"; shift 2 ;;
    --host) [ $# -ge 2 ] || need_value "$1"; host="${2:-}"; shift 2 ;;
    --dir) [ $# -ge 2 ] || need_value "$1"; dir="${2:-}"; shift 2 ;;
    --sub) [ $# -ge 2 ] || need_value "$1"; sub="${2:-}"; shift 2 ;;
    --port) [ $# -ge 2 ] || need_value "$1"; port="${2:-}"; shift 2 ;;
    --url) [ $# -ge 2 ] || need_value "$1"; url="${2:-}"; shift 2 ;;
    --start-cmd) [ $# -ge 2 ] || need_value "$1"; start_cmd="${2:-}"; shift 2 ;;
    --state-dir) [ $# -ge 2 ] || need_value "$1"; state_dir="${2:-}"; shift 2 ;;
    --wait-seconds) [ $# -ge 2 ] || need_value "$1"; wait_seconds="${2:-}"; shift 2 ;;
    --poll-seconds) [ $# -ge 2 ] || need_value "$1"; poll_seconds="${2:-}"; shift 2 ;;
    --ready-seconds) [ $# -ge 2 ] || need_value "$1"; ready_seconds="${2:-}"; shift 2 ;;
    --lease-seconds) [ $# -ge 2 ] || need_value "$1"; lease_seconds="${2:-}"; shift 2 ;;
    --token) [ $# -ge 2 ] || need_value "$1"; token="${2:-}"; shift 2 ;;
    --ref) [ $# -ge 2 ] || need_value "$1"; [ -n "${2:-}" ] || need_value "$1"; ref="${2}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    acquire|release|status|stop)
      action="$1"
      shift
      break
      ;;
    run)
      action="run"
      shift
      [ "${1:-}" = "--" ] && shift
      cmd_args=("$@")
      break
      ;;
    --)
      action="run"
      shift
      cmd_args=("$@")
      break
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$action" ] || { usage; exit 2; }
if [ "$action" = "run" ] && [ "${#cmd_args[@]}" -eq 0 ]; then
  die "run requires a command after --"
fi

detect_repo_key() {
  if [ -n "$repo_key" ]; then
    printf '%s\n' "$repo_key"
    return
  fi
  local remote=""
  remote=$(git remote get-url origin 2>/dev/null || true)
  if [ -n "$remote" ]; then
    remote="${remote%.git}"
    remote=$(printf '%s\n' "$remote" | sed -E 's#^.*[:/]([^/:]+/[^/:]+)$#\1#')
    if [ -n "$remote" ]; then
      printf '%s\n' "$remote"
      return
    fi
  fi
  printf 'default\n'
}

load_config() {
  local key cfg
  key=$(detect_repo_key)
  cfg=$(python3 "$script_dir/apply-local-overlay.py" \
    "$script_dir/ship.config.example.json" "$config_file" 2>/dev/null || printf '{}')
  eval "$(python3 -c '
import json, shlex, sys
data, key = json.loads(sys.argv[1]), sys.argv[2]
lcs = data.get("live_check_server") or {}
entry = {}
if isinstance(lcs, dict):
    if isinstance(lcs.get("dir"), str) or isinstance(lcs.get("start_cmd"), str):
        entry = lcs
    else:
        base = key.split("/")[-1] if "/" in key else key
        entry = lcs.get(key) or lcs.get(base) or lcs.get("default") or {}
if not isinstance(entry, dict):
    entry = {}
for k in ("host", "dir", "sub", "port", "url", "start_cmd", "state_dir", "wait_seconds", "poll_seconds", "ready_seconds"):
    v = entry.get(k, "")
    if v is None:
        v = ""
    print(f"cfg_{k}={shlex.quote(str(v))}")
' "$cfg" "$key")"

  [ -n "$host" ] || host="${cfg_host:-}"
  [ -n "$dir" ] || dir="${cfg_dir:-}"
  [ -n "$sub" ] || sub="${cfg_sub:-}"
  [ -n "$port" ] || port="${cfg_port:-3100}"
  [ -n "$url" ] || url="${cfg_url:-http://127.0.0.1:${port}}"
  [ -n "$start_cmd" ] || start_cmd="${cfg_start_cmd:-}"
  [ -n "$state_dir" ] || state_dir="${cfg_state_dir:-}"
  [ -n "$wait_seconds" ] || wait_seconds="${cfg_wait_seconds:-1800}"
  [ -n "$poll_seconds" ] || poll_seconds="${cfg_poll_seconds:-2}"
  [ -n "$ready_seconds" ] || ready_seconds="${cfg_ready_seconds:-120}"
  [ -n "$lease_seconds" ] || lease_seconds=600
}

load_config

is_remote_host() {
  [ -n "$host" ] || return 1
  [ "$host" != "local" ] || return 1
  [ "$host" != "localhost" ] || return 1
  [ "$host" != "127.0.0.1" ] || return 1
  local here_host
  here_host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf '')
  [ "$host" != "$here_host" ]
}

if is_remote_host; then
  # shellcheck disable=SC2088 # literal ~ on purpose: the remote shell expands it
  remote_cmd=("~/dotfiles/script/live-check-server.sh" "--host" "local")
  [ -z "$repo_key" ] || remote_cmd+=("--repo" "$repo_key")
  [ -z "$dir" ] || remote_cmd+=("--dir" "$dir")
  [ -z "$sub" ] || remote_cmd+=("--sub" "$sub")
  [ -z "$port" ] || remote_cmd+=("--port" "$port")
  [ -z "$url" ] || remote_cmd+=("--url" "$url")
  [ -z "$start_cmd" ] || remote_cmd+=("--start-cmd" "$start_cmd")
  [ -z "$state_dir" ] || remote_cmd+=("--state-dir" "$state_dir")
  [ -z "$wait_seconds" ] || remote_cmd+=("--wait-seconds" "$wait_seconds")
  [ -z "$poll_seconds" ] || remote_cmd+=("--poll-seconds" "$poll_seconds")
  [ -z "$ready_seconds" ] || remote_cmd+=("--ready-seconds" "$ready_seconds")
  [ -z "$lease_seconds" ] || remote_cmd+=("--lease-seconds" "$lease_seconds")
  [ -z "$token" ] || remote_cmd+=("--token" "$token")
  [ -z "$ref" ] || remote_cmd+=("--ref" "$ref")
  if [ "$action" = "run" ]; then
    remote_cmd+=("--" "${cmd_args[@]}")
  else
    remote_cmd+=("$action")
  fi
  quoted=""
  # ssh drops the environment, and the remote lock must name the worker that holds it.
  [ -z "${ORCA_DISPATCH_ID:-}" ] || quoted="ORCA_DISPATCH_ID=$(printf '%q' "$ORCA_DISPATCH_ID") "
  [ -z "${ORCA_TERMINAL_HANDLE:-}" ] || quoted="${quoted}ORCA_TERMINAL_HANDLE=$(printf '%q' "$ORCA_TERMINAL_HANDLE") "
  for arg in "${remote_cmd[@]}"; do
    # shellcheck disable=SC2088 # literal ~ on purpose: matches the unexpanded remote command
    if [ "$arg" = "~/dotfiles/script/live-check-server.sh" ]; then
      quoted="$quoted\$HOME/dotfiles/script/live-check-server.sh"
    else
      quoted="$quoted $(printf '%q' "$arg")"
    fi
  done
  exec ssh "$host" "$quoted"
fi

# Exit 3: this host has no checkout configured, so the phone check cannot run here.
case "$action" in
  status|acquire|run)
    [ -n "$dir" ] || {
      echo "live-check-server: no checkout on this host: set live_check_server.$(detect_repo_key).dir in script/ship.local.json (host setup, see the header comment of script/live-check-server.sh)" >&2
      exit 3
    }
    ;;
esac

# Resolved here so a remote host uses its own TMPDIR, not the caller's.
[ -n "$state_dir" ] || state_dir="${TMPDIR:-/tmp}/live-check-server-${port}"
mkdir -p "$state_dir"
lock_dir="$state_dir/lock"
pid_file="$state_dir/server.pid"
sha_file="$state_dir/server.sha"
log_file="$state_dir/server.log"
lock_token=""

owner_field() {
  sed -n "s/^$1=//p" "$lock_dir/owner" 2>/dev/null || true
}

dispatch_is_settled() { # <dispatch_id>
  local dispatch="$1" orca_bin="${ORCA_CLI_COMMAND:-orca}" out=""
  [ -n "$dispatch" ] || return 1
  if ! command -v "$orca_bin" >/dev/null 2>&1 && [ ! -x "$orca_bin" ]; then
    return 1
  fi
  out=$("$orca_bin" orchestration worker-show --dispatch "$dispatch" --json 2>/dev/null || true)
  [ -n "$out" ] || return 1
  python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if not isinstance(data, dict) or data.get("ok") is False:
    sys.exit(1)
res = data.get("result") or {}
w = res.get("worker") if isinstance(res.get("worker"), dict) else res
if not isinstance(w, dict):
    sys.exit(1)
proj = w.get("projection") if isinstance(w.get("projection"), dict) else {}
disp = w.get("dispatch") if isinstance(w.get("dispatch"), dict) else {}
stage = proj.get("stage") if isinstance(proj.get("stage"), dict) else (w.get("stage") if isinstance(w.get("stage"), dict) else {})
live = proj.get("liveness") if isinstance(proj.get("liveness"), dict) else w.get("liveness")
live_verdict = live.get("verdict") if isinstance(live, dict) else live
states = [
    str(v or "").lower()
    for v in (w.get("state"), w.get("workerState"), w.get("dispatchStatus"), disp.get("status"), proj.get("outcome"))
]
stage_val = str(stage.get("dispatch") or stage.get("worker") or (w.get("stage") if isinstance(w.get("stage"), str) else "") or "").lower()
term_state = str(w.get("terminalState") or "").lower()
settled = {"succeeded", "completed", "failed", "cancelled", "canceled", "released", "stopped"}
if any(s in settled for s in states) or stage_val == "released" or term_state == "released" or str(live_verdict or "").lower() == "exited":
    sys.exit(0)
sys.exit(1)
' "$out"
}

lock_dir_is_orphaned() {
  [ ! -f "$lock_dir/owner" ] && [ ! -f "$lock_dir/pid" ] && [ ! -f "$lock_dir/expires" ] || return 1
  python3 -c '
import os, sys, time
try:
    age = time.time() - os.path.getmtime(sys.argv[1])
except OSError:
    sys.exit(1)
sys.exit(0 if age >= float(sys.argv[2]) else 1)
' "$lock_dir" "${LIVE_CHECK_ORPHAN_GRACE_SECONDS:-5}"
}

lock_is_stale() {
  local mode expires holder dispatch
  mode=$(owner_field mode)
  if [ "$mode" = "run" ]; then
    holder=$(owner_field pid)
    [ -n "$holder" ] || holder=$(cat "$lock_dir/pid" 2>/dev/null || true)
    [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null || return 1
    echo "live-check-server: warning: reaping stale lock: run holder pid $holder is dead" >&2
    return 0
  fi
  if [ "$mode" = "acquire" ]; then
    dispatch=$(owner_field dispatch)
    if [ -n "$dispatch" ] && dispatch_is_settled "$dispatch"; then
      echo "live-check-server: warning: reaping stale lock: acquire dispatch $dispatch is settled" >&2
      return 0
    fi
    expires=$(cat "$lock_dir/expires" 2>/dev/null || true)
    if [ -n "$expires" ] && [ "$(date +%s)" -ge "$expires" ]; then
      echo "live-check-server: warning: reaping stale lock: acquire lease expired" >&2
      return 0
    fi
    return 1
  fi
  holder=$(owner_field pid)
  [ -n "$holder" ] || holder=$(cat "$lock_dir/pid" 2>/dev/null || true)
  if [ -n "$holder" ]; then
    if ! kill -0 "$holder" 2>/dev/null; then
      echo "live-check-server: warning: reaping stale lock: holder pid $holder is dead" >&2
      return 0
    fi
    return 1
  fi
  expires=$(cat "$lock_dir/expires" 2>/dev/null || true)
  if [ -n "$expires" ]; then
    if [ "$(date +%s)" -ge "$expires" ]; then
      echo "live-check-server: warning: reaping stale lock: lease expired" >&2
      return 0
    fi
    return 1
  fi
  if lock_dir_is_orphaned; then
    echo "live-check-server: warning: reaping stale lock: orphaned lock directory without metadata" >&2
    return 0
  fi
  return 1
}

# Removes the lock only when $1 matches the token stored in it.
remove_lock_if_owner() {
  local stored
  stored=$(cat "$lock_dir/token" 2>/dev/null || true)
  [ -n "$1" ] && [ "$stored" = "$1" ] || return 1
  rm -rf "$lock_dir" 2>/dev/null || true
}

release_lock() {
  if [ -n "$lock_token" ]; then
    remove_lock_if_owner "$lock_token" || true
    lock_token=""
  fi
}

# mode "run": held while this process lives (pid). mode "lease": held until
# released with the token or until the lease expires, whatever the caller's shell does.
acquire_lock() {
  local mode="$1" waited=0 holder="" new_token
  while ! mkdir "$lock_dir" 2>/dev/null; do
    if lock_is_stale; then
      rm -rf "$lock_dir" 2>/dev/null || true
      continue
    fi
    holder=$(owner_field pid)
    [ -n "$holder" ] || holder=$(cat "$lock_dir/pid" 2>/dev/null || true)
    if [ "$waited" -ge "$wait_seconds" ]; then
      echo "live-check-server: blocked: lock held${holder:+ by pid $holder} after ${wait_seconds}s (30m wait limit)" >&2
      exit 75
    fi
    sleep "$poll_seconds"
    waited=$((waited + poll_seconds))
  done
  {
    if [ "$mode" = "lease" ]; then echo "mode=acquire"; else echo "mode=run"; fi
    echo "pid=$$"
    [ -z "${ORCA_DISPATCH_ID:-}" ] || printf 'dispatch=%s\n' "$ORCA_DISPATCH_ID"
    [ -z "${ORCA_TERMINAL_HANDLE:-}" ] || printf 'terminal=%s\n' "$ORCA_TERMINAL_HANDLE"
  } > "$lock_dir/owner"
  new_token="$$-$(date +%s)-$RANDOM$RANDOM"
  printf '%s\n' "$new_token" > "$lock_dir/token"
  if [ "$mode" = "lease" ]; then
    printf '%s\n' "$(($(date +%s) + lease_seconds))" > "$lock_dir/expires"
  else
    printf '%s\n' "$$" > "$lock_dir/pid"
  fi
  lock_token="$new_token"
}

probe_url() {
  curl -fsS --max-time 2 "$url" >/dev/null 2>&1
}

server_pid_alive() {
  [ -f "$pid_file" ] || return 1
  local srv_pid
  srv_pid=$(cat "$pid_file" 2>/dev/null || true)
  [ -n "$srv_pid" ] && kill -0 "$srv_pid" 2>/dev/null
}

stop_recorded_server() {
  if [ -f "$pid_file" ]; then
    local old_pid
    old_pid=$(cat "$pid_file" 2>/dev/null || true)
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
      kill "$old_pid" 2>/dev/null || true
      local i=0
      while kill -0 "$old_pid" 2>/dev/null && [ "$i" -lt 20 ]; do
        sleep 0.2
        i=$((i + 1))
      done
    fi
    rm -f "$pid_file"
  fi
}

# Prints the SHA for $1 after fetching origin. A ref that is not already local
# is fetched by name. FETCH_HEAD is used only when that named fetch succeeds,
# so a bad ref cannot resolve to the previous fetch.
resolve_requested_ref() {
  local wanted="$1" sha="" missing_before=0 named_fetch=0
  if ! git -C "$dir" rev-parse --verify -q -- "${wanted}^{commit}" >/dev/null 2>&1; then
    missing_before=1
  fi
  if git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    git -C "$dir" fetch -q origin 2>/dev/null || true
    if [ "$missing_before" -eq 1 ] && git -C "$dir" fetch -q origin -- "$wanted" 2>/dev/null; then
      named_fetch=1
    fi
  fi
  sha=$(git -C "$dir" rev-parse --verify -q -- "${wanted}^{commit}" 2>/dev/null || true)
  if [ -z "$sha" ]; then
    sha=$(git -C "$dir" rev-parse --verify -q -- "refs/remotes/origin/${wanted}^{commit}" 2>/dev/null || true)
  fi
  if [ -z "$sha" ] && [ "$named_fetch" -eq 1 ]; then
    sha=$(git -C "$dir" rev-parse --verify -q FETCH_HEAD 2>/dev/null || true)
  fi
  if [ -z "$sha" ]; then
    echo "live-check-server: cannot resolve ref: $wanted" >&2
    return 1
  fi
  printf '%s\n' "$sha"
}

resolve_target_sha() {
  [ -n "$dir" ] && { [ -d "$dir/.git" ] || [ -f "$dir/.git" ]; } || die "--dir must point to a git checkout (got: ${dir:-<empty>})"
  if [ -n "$ref" ]; then
    resolve_requested_ref "$ref" || return 1
    return 0
  fi
  if git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    git -C "$dir" fetch -q origin main 2>/dev/null || true
  fi
  git -C "$dir" rev-parse --verify -q refs/remotes/origin/main \
    || git -C "$dir" rev-parse --verify -q refs/heads/main \
    || git -C "$dir" rev-parse HEAD
}

start_server_once() {
  local target_sha="$1"
  local work_dir="$dir"
  [ -z "$sub" ] || work_dir="$dir/$sub"
  [ -d "$work_dir" ] || die "work_dir does not exist: $work_dir"
  [ -n "$start_cmd" ] || die "--start-cmd (or live_check_server.start_cmd) is required to start the dev server"

  stop_recorded_server
  git -C "$dir" checkout -q --detach "$target_sha"

  (
    cd "$work_dir"
    export PORT="$port" LIVE_CHECK_PORT="$port" LIVE_CHECK_URL="$url"
    nohup bash -c "$start_cmd" >"$log_file" 2>&1 </dev/null &
    printf '%s\n' "$!" > "$pid_file"
  )
  printf '%s\n' "$target_sha" > "$sha_file"

  local elapsed=0 srv_pid
  srv_pid=$(cat "$pid_file" 2>/dev/null || true)
  while [ "$elapsed" -lt "$ready_seconds" ]; do
    if [ -n "$srv_pid" ] && ! kill -0 "$srv_pid" 2>/dev/null; then
      return 1
    fi
    if probe_url; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

ensure_server() {
  local target_sha current_sha="" srv_pid=""
  target_sha=$(resolve_target_sha) || return 1
  current_sha=$(cat "$sha_file" 2>/dev/null || true)
  if server_pid_alive && [ "$current_sha" = "$target_sha" ] && probe_url; then
    srv_pid=$(cat "$pid_file")
    echo "live-check-server: reusing server pid=$srv_pid sha=$target_sha url=$url" >&2
    return 0
  fi

  if ! start_server_once "$target_sha"; then
    echo "live-check-server: first server start failed; retrying once" >&2
    if ! start_server_once "$target_sha"; then
      stop_recorded_server
      echo "live-check-server: server failed to become ready at $url within ${ready_seconds}s" >&2
      return 1
    fi
  fi
  srv_pid=$(cat "$pid_file")
  echo "live-check-server: started server pid=$srv_pid sha=$target_sha url=$url" >&2
}

case "$action" in
  status)
    srv_pid=$(cat "$pid_file" 2>/dev/null || true)
    srv_sha=$(cat "$sha_file" 2>/dev/null || true)
    holder=$(owner_field pid)
    [ -n "$holder" ] || holder=$(cat "$lock_dir/pid" 2>/dev/null || true)
    if server_pid_alive && probe_url; then
      printf 'status=running pid=%s sha=%s url=%s lock_holder=%s\n' "$srv_pid" "${srv_sha:-none}" "$url" "${holder:-none}"
      exit 0
    fi
    printf 'status=stopped pid=%s sha=%s url=%s lock_holder=%s\n' "${srv_pid:-none}" "${srv_sha:-none}" "$url" "${holder:-none}"
    exit 1
    ;;
  stop)
    stop_recorded_server
    rm -f "$sha_file"
    exit 0
    ;;
  release)
    if [ ! -d "$lock_dir" ]; then
      exit 0
    fi
    if ! remove_lock_if_owner "$token"; then
      echo "live-check-server: release refused: lock is owned by another holder (pass the --token printed by acquire)" >&2
      exit 1
    fi
    exit 0
    ;;
  acquire)
    acquire_lock lease
    if ! ensure_server; then
      release_lock
      exit 1
    fi
    srv_pid=$(cat "$pid_file")
    srv_sha=$(cat "$sha_file")
    printf 'LIVE_CHECK_URL=%s\nLIVE_CHECK_PORT=%s\nLIVE_CHECK_SHA=%s\nLIVE_CHECK_PID=%s\nLIVE_CHECK_TOKEN=%s\n' \
      "$url" "$port" "$srv_sha" "$srv_pid" "$lock_token"
    lock_token=""
    exit 0
    ;;
  run)
    trap 'release_lock' EXIT INT TERM
    acquire_lock run
    ensure_server
    srv_pid=$(cat "$pid_file")
    srv_sha=$(cat "$sha_file")
    export LIVE_CHECK_URL="$url" LIVE_CHECK_PORT="$port" LIVE_CHECK_SHA="$srv_sha" LIVE_CHECK_PID="$srv_pid"
    "${cmd_args[@]}"
    ;;
esac
