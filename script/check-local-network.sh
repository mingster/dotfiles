#!/usr/bin/env bash
# Can programs started from the terminal app on this Mac reach the LAN? (#3051)
# After the app updates, macOS can keep its Local Network switch on in System Settings and still refuse LAN connections from
# node, bun or python3 with EHOSTUNREACH, while Apple's own nc and ssh work. This script owns that verdict.
# Usage:
#   check-local-network.sh                      probe lan_endpoints from this process
#   check-local-network.sh --host NAME          probe them from a new Orca terminal on NAME (this host or a paired one)
#   check-local-network.sh --endpoint HOST:PORT [--endpoint ...]   probe these instead of lan_endpoints
# --host uses a terminal because the permission belongs to the app that owns the process: a probe over ssh or from launchd
# does not run under that app and would miss the fault.
# Config: lan_endpoints, a list of "host:port", in the fleet pull config (FLEET_PULL_CONFIG, else the agent-state copy, else
# fleet-pull.config.json beside this script).
# Exit: 0 no endpoints, not macOS, or every endpoint connects. 20 the permission fault, with one stdout line
# "local-network-tcc: host=<h> needs ...". 1 no verdict (an endpoint is down, or the probe could not run). 2 bad usage or config.
# Tests replace the probes with LAN_CHECK_OS, LAN_CHECK_CONNECT and LAN_CHECK_NC (commands called with <host> <port>).
set -euo pipefail

TCC_EXIT=20
here=$(cd "$(dirname "$0")" && pwd)
orca=${ORCA_CLI_COMMAND:-orca}
agent_state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}

die() { echo "check-local-network: $*" >&2; exit 2; }
no_verdict() { echo "check-local-network: $*" >&2; exit 1; }

config_file() { # the same order as worker-startup.sh
  local f
  if [ -n "${FLEET_PULL_CONFIG:-}" ]; then printf '%s\n' "$FLEET_PULL_CONFIG"; return; fi
  for f in "$agent_state_dir/fleet-pull.json" "$agent_state_dir/fleet-config.json"; do
    if [ -f "$f" ] && { [ "$f" != "$agent_state_dir/fleet-config.json" ] || jq -e 'has("repos") or has("hosts")' "$f" >/dev/null 2>&1; }; then
      printf '%s\n' "$f"
      return
    fi
  done
  printf '%s\n' "$here/fleet-pull.config.json"
}

tcc_line() { echo "local-network-tcc: host=$1 needs System Settings -> Privacy & Security -> Local Network toggle"; }

# The first python3 that is not Apple's: /usr/bin/python3 is signed by Apple, so macOS never refuses it.
other_python() {
  local p
  while IFS= read -r p; do
    case "$p" in /usr/bin/*) continue ;; esac
    if "$p" -c '' >/dev/null 2>&1; then printf '%s\n' "$p"; return 0; fi
  done < <(type -aP python3)
  return 1
}

connect() { # <host> <port>: prints "connected" or the errno name
  if [ -n "${LAN_CHECK_CONNECT:-}" ]; then "$LAN_CHECK_CONNECT" "$1" "$2"; return; fi
  # The alarm bounds a slow name lookup, which the connect timeout does not cover.
  "$python" -c '
import errno, signal, socket, sys
signal.alarm(3)
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), 1).close()
    print("connected")
except OSError as error:
    print(errno.errorcode.get(error.errno, type(error).__name__))
' "$1" "$2" 2>/dev/null || echo "no answer"
}

apple_nc() { # <host> <port>
  if [ -n "${LAN_CHECK_NC:-}" ]; then "$LAN_CHECK_NC" "$1" "$2"; return; fi
  /usr/bin/nc -z -w 1 -G 1 "$1" "$2" >/dev/null 2>&1
}

probe_here() {
  local e h p got rc=0
  [ "${LAN_CHECK_OS:-$(uname -s)}" = Darwin ] || exit 0
  python=
  [ -n "${LAN_CHECK_CONNECT:-}" ] || python=$(other_python) || no_verdict "no python3 outside /usr/bin to probe with"
  for e in "${endpoints[@]}"; do
    h=${e%:*} p=${e##*:}
    got=$(connect "$h" "$p")
    if [ "$got" = EHOSTUNREACH ] && apple_nc "$h" "$p"; then
      got=$(connect "$h" "$p") # again, since the host may have woken up between the two probes
      if [ "$got" = EHOSTUNREACH ]; then
        tcc_line "$(hostname -s | tr '[:upper:]' '[:lower:]')"
        exit "$TCC_EXIT"
      fi
    fi
    [ "$got" != connected ] || continue
    echo "check-local-network: $e: $got" >&2
    rc=1
  done
  exit "$rc"
}

env=() handle=
close_terminal() {
  [ -z "$handle" ] || "$orca" terminal close ${env[@]+"${env[@]}"} --terminal "$handle" --json >/dev/null 2>&1 || true
  handle=
}

# The terminal stays open after its command, so the command prints a result line and this reads until it shows.
# The EXIT trap closes the terminal on every way out, so probes never pile up open terminals.
probe_in_terminal() { # <host>
  local host=$1 me wt e rc='' deadline
  # shellcheck disable=SC2016 # $HOME is the probed host's
  local cmd='bash "$HOME/dotfiles/script/check-local-network.sh"'
  me=$(hostname -s | tr '[:upper:]' '[:lower:]')
  [ "$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')" = "$me" ] || env=(--environment "$host")
  # A paired host refuses a terminal without a worktree.
  wt=$("$orca" worktree list ${env[@]+"${env[@]}"} --json 2>/dev/null \
    | jq -r '[.result.worktrees[]? | select(.path and (.isArchived | not))] | sort_by(.isMainWorktree | not) | .[0].path // empty' 2>/dev/null) || wt=
  [ -n "$wt" ] || no_verdict "no worktree to open a terminal in on $host"
  for e in "${endpoints[@]}"; do cmd="$cmd --endpoint $e"; done
  trap close_terminal EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  handle=$("$orca" terminal create ${env[@]+"${env[@]}"} --worktree "path:$wt" --title local-network-check --json \
    --command "$cmd; echo LAN_CHECK_RC=\$?" 2>/dev/null | jq -r '.result.terminal.handle // empty' 2>/dev/null) || handle=
  [ -n "$handle" ] || no_verdict "could not open a terminal on $host"
  deadline=$((SECONDS + ${LAN_CHECK_WAIT:-20}))
  while [ -z "$rc" ] && [ "$SECONDS" -lt "$deadline" ]; do
    sleep "${LAN_CHECK_SLEEP:-1}"
    rc=$("$orca" terminal read ${env[@]+"${env[@]}"} --terminal "$handle" --json 2>/dev/null \
      | jq -r '[.result.terminal.tail[]? | capture("^LAN_CHECK_RC=(?<rc>[0-9]+)\\s*$").rc] | first // empty' 2>/dev/null) || rc=
  done
  case "$rc" in
    0) exit 0 ;;
    "$TCC_EXIT") tcc_line "$host"; exit "$TCC_EXIT" ;;
    *) no_verdict "no verdict from $host (${rc:-no answer})" ;;
  esac
}

host='' endpoints=()
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host=${2:-}; [ -n "$host" ] || die "--host needs a name"; shift 2 ;;
    --endpoint) [ -n "${2:-}" ] || die "--endpoint needs HOST:PORT"; endpoints+=("$2"); shift 2 ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done

if [ "${#endpoints[@]}" -eq 0 ]; then
  cfg=$(config_file)
  [ -f "$cfg" ] || exit 0
  listed=$(jq -r '(.lan_endpoints // []) | if type == "array" and all(.[]; type == "string") then .[] else error("not a list of strings") end' \
    "$cfg" 2>/dev/null) || die "cannot read lan_endpoints in $cfg (want a list of \"host:port\")"
  while IFS= read -r e; do
    [ -z "$e" ] || endpoints+=("$e")
  done <<<"$listed"
fi
[ "${#endpoints[@]}" -gt 0 ] || exit 0
# Endpoints go into a command line on another host, so only plain names, IPv4 addresses and ports pass.
for e in "${endpoints[@]}"; do
  [[ "$e" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}$ ]] || die "bad endpoint $e (want host:port)"
done

[ -z "$host" ] || probe_in_terminal "$host"
probe_here
