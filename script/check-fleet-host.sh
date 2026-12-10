#!/usr/bin/env bash
# Read-only readiness check for a macOS or Linux fleet host.
# Verifies never-sleep settings, Spotlight exclusions and Orca daemon hygiene (macOS),
# core CLIs, heavy-gate slots.conf, and optional TCP reachability. Never mutates host state.
#
# Usage: script/check-fleet-host.sh [--probe-tcp host:port]... [-h|--help]
#
# Injectable env overrides for testing:
#   FLEET_CHECK_OS             Override uname -s (Darwin or Linux)
#   FLEET_CHECK_PMSET_CMD      Override pmset command (default: pmset)
#   FLEET_CHECK_SYSTEMCTL_CMD  Override systemctl command (default: systemctl)
#   FLEET_CHECK_SLOTS_CONF     Override slots.conf path (default: ~/.config/heavy-gate/slots.conf)
#   FLEET_CHECK_REQUIRED_CLIS  Override space-separated CLI list
#   FLEET_CHECK_TCP_PROBE_CMD  Override TCP probe helper (called with host:port)
#   FLEET_CHECK_TCP_TIMEOUT    TCP probe timeout in seconds (default: 3)
#   FLEET_CHECK_PS_CMD         Override ps command for Orca daemon check (default: ps)
#   FLEET_CHECK_LAUNCHCTL_CMD  Override launchctl command for Orca daemon check (default: launchctl)
set -euo pipefail

usage() {
  sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
}

probes=()
while [ $# -gt 0 ]; do
  case "$1" in
    --probe-tcp)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "check-fleet-host: --probe-tcp requires host:port" >&2
        exit 2
      fi
      probes+=("$2")
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "check-fleet-host: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

os_name="${FLEET_CHECK_OS:-$(uname -s)}"
pmset_cmd="${FLEET_CHECK_PMSET_CMD:-pmset}"
systemctl_cmd="${FLEET_CHECK_SYSTEMCTL_CMD:-systemctl}"
slots_conf="${FLEET_CHECK_SLOTS_CONF:-$HOME/.config/heavy-gate/slots.conf}"
required_clis="${FLEET_CHECK_REQUIRED_CLIS:-git gh jq bun node python3 orca}"
tcp_probe_cmd="${FLEET_CHECK_TCP_PROBE_CMD:-}"
tcp_timeout="${FLEET_CHECK_TCP_TIMEOUT:-3}"
ps_cmd="${FLEET_CHECK_PS_CMD:-ps}"
launchctl_cmd="${FLEET_CHECK_LAUNCHCTL_CMD:-launchctl}"

pass_count=0
fail_count=0

record_pass() {
  pass_count=$((pass_count + 1))
  printf 'PASS %s: %s\n' "$1" "$2"
}

record_fail() {
  fail_count=$((fail_count + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

check_macos_pmset() {
  if ! command -v "$pmset_cmd" >/dev/null 2>&1; then
    record_fail "pmset" "command not found ($pmset_cmd)"
    return 0
  fi

  local pmset_out
  if ! pmset_out="$("$pmset_cmd" -g 2>/dev/null)"; then
    record_fail "pmset" "failed to read pmset -g"
    return 0
  fi

  local spec key expected actual
  for spec in \
    "sleep:0" \
    "disksleep:0" \
    "displaysleep:0" \
    "womp:1" \
    "autorestart:1" \
    "powernap:0" \
    "tcpkeepalive:1" \
    "ttyskeepawake:1"; do
    key="${spec%%:*}"
    expected="${spec#*:}"
    actual="$(printf '%s\n' "$pmset_out" | awk -v k="$key" '$1 == k { print $2; exit }')"
    if [ "$actual" = "$expected" ]; then
      record_pass "pmset $key" "$actual"
    else
      record_fail "pmset $key" "expected $expected, got ${actual:-unset}"
    fi
  done
}

check_macos_spotlight() {
  local path
  for path in \
    "$HOME/orca/workspaces/.metadata_never_index" \
    "$HOME/.node-modules-store/.metadata_never_index"; do
    if [ -e "$path" ]; then
      record_pass "spotlight" "$path present"
    else
      record_fail "spotlight" "missing $path"
    fi
  done
}

check_macos_orca_daemon() {
  local ps_out="" launchctl_out="" live_agents_hash="" live_pty_hash="" live_vers="" stale_jobs=""
  local had_fail=0 launchctl_ok=0

  if ! command -v "$ps_cmd" >/dev/null 2>&1; then
    record_fail "orca-daemon" "command not found ($ps_cmd)"
    return 0
  fi
  if ! ps_out="$("$ps_cmd" -A -o pid=,args= 2>/dev/null)"; then
    record_fail "orca-daemon" "failed to read process list ($ps_cmd)"
    return 0
  fi

  if [ -n "$ps_out" ]; then
    live_agents_hash="$(printf '%s\n' "$ps_out" | awk '
      /terminal-host-/ && /Orca Agents\.app\/Contents\/MacOS\/Orca Agents/ {
        if (match($0, /terminal-host-[A-Za-z0-9_-]+/)) {
          print substr($0, RSTART, RLENGTH)
          exit
        }
      }
    ')"
    live_pty_hash="$(printf '%s\n' "$ps_out" | awk '
      /terminal-host-/ && /orca-terminal-host/ {
        if (match($0, /terminal-host-[A-Za-z0-9_-]+/)) {
          print substr($0, RSTART, RLENGTH)
          exit
        }
      }
    ')"
  fi

  if [ -n "$live_agents_hash" ] && [ -n "$live_pty_hash" ] && [ "$live_agents_hash" != "$live_pty_hash" ]; then
    record_fail "orca-daemon" "orca-terminal-host ($live_pty_hash) differs from Orca Agents ($live_agents_hash); restart Orca when idle or run script/fleet-toolchain-check.sh --apply"
    had_fail=1
  fi

  if ! command -v "$launchctl_cmd" >/dev/null 2>&1; then
    record_fail "orca-daemon" "command not found ($launchctl_cmd)"
    had_fail=1
  elif ! launchctl_out="$("$launchctl_cmd" list 2>/dev/null)"; then
    record_fail "orca-daemon" "failed to read launchd jobs ($launchctl_cmd list)"
    had_fail=1
  else
    launchctl_ok=1
  fi

  live_vers="$({
    if [ "$launchctl_ok" -eq 1 ]; then
      printf '%s\n' "$launchctl_out" | awk '
        $1 ~ /^[0-9]+$/ && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+$/ {
          if (match($3, /\.v[0-9]+$/)) print substr($3, RSTART + 1, RLENGTH - 1)
        }
      '
    fi
    printf '%s\n' "$ps_out" | awk '
      /Orca Agents\.app\/Contents\/MacOS\/Orca Agents/ && /daemon-v[0-9]+\.sock/ {
        if (match($0, /daemon-v[0-9]+\.sock/)) {
          print substr($0, RSTART + 7, RLENGTH - 12)
        }
      }
    '
  } | sort -u)"

  if [ "$launchctl_ok" -eq 1 ] && [ -n "$live_vers" ] && [ -n "$launchctl_out" ]; then
    stale_jobs="$(printf '%s\n' "$launchctl_out" | awk '
      $1 == "-" && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+$/ {
        if (match($3, /\.v[0-9]+$/)) print substr($3, RSTART + 1, RLENGTH - 1) " " $3
      }
    ' | while IFS=' ' read -r ver label; do
      [ -n "$label" ] || continue
      printf '%s\n' "$live_vers" | grep -qxF "$ver" || printf '%s\n' "$label"
    done | paste -sd' ' -)"
  fi

  if [ -n "$stale_jobs" ]; then
    record_fail "orca-daemon" "stale unloaded launchd jobs ($stale_jobs); run script/fleet-toolchain-check.sh --prune-orca-stale"
    had_fail=1
  fi

  if [ "$had_fail" -eq 0 ]; then
    if [ -n "$live_agents_hash" ] && [ -n "$live_pty_hash" ]; then
      record_pass "orca-daemon" "orca-terminal-host matches Orca Agents ($live_agents_hash), no stale launchd jobs"
    else
      record_pass "orca-daemon" "no daemon hash mismatch or stale launchd jobs"
    fi
  fi
}

check_linux_systemd() {
  if ! command -v "$systemctl_cmd" >/dev/null 2>&1; then
    record_fail "systemd" "command not found ($systemctl_cmd)"
    return 0
  fi

  local target state
  for target in sleep.target suspend.target; do
    state="$("$systemctl_cmd" is-enabled "$target" 2>/dev/null || true)"
    if [ "$state" = "masked" ]; then
      record_pass "systemd $target" "masked"
    else
      record_fail "systemd $target" "expected masked, got ${state:-unknown}"
    fi
  done
}

check_clis() {
  local cli
  for cli in $required_clis; do
    if command -v "$cli" >/dev/null 2>&1; then
      record_pass "cli $cli" "$(command -v "$cli")"
    else
      record_fail "cli $cli" "not found on PATH"
    fi
  done
}

check_slots_conf() {
  if [ -s "$slots_conf" ]; then
    record_pass "slots.conf" "$slots_conf present"
  else
    record_fail "slots.conf" "missing or empty: $slots_conf"
  fi
}

probe_tcp_target() {
  local target="$1"
  local host="${target%:*}"
  local port="${target##*:}"

  if [ "$host" = "$target" ] || [ -z "$host" ] || ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    record_fail "tcp $target" "invalid host:port format"
    return 0
  fi

  if [ -n "$tcp_probe_cmd" ]; then
    if "$tcp_probe_cmd" "$target" >/dev/null 2>&1; then
      record_pass "tcp $target" "reachable"
    else
      record_fail "tcp $target" "unreachable"
    fi
    return 0
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    record_fail "tcp $target" "python3 not found for TCP probe"
    return 0
  fi

  if python3 - "$host" "$port" "$tcp_timeout" <<'PY' >/dev/null 2>&1
import socket
import sys

host = sys.argv[1]
port = int(sys.argv[2])
timeout = float(sys.argv[3])
with socket.create_connection((host, port), timeout=timeout):
    pass
PY
  then
    record_pass "tcp $target" "reachable"
  else
    record_fail "tcp $target" "unreachable"
  fi
}

case "$os_name" in
  Darwin)
    check_macos_pmset
    check_macos_spotlight
    check_macos_orca_daemon
    ;;
  Linux)
    check_linux_systemd
    ;;
  *)
    record_fail "os" "unsupported OS: $os_name"
    ;;
esac

check_clis
check_slots_conf

if [ "${#probes[@]}" -gt 0 ]; then
  for target in "${probes[@]}"; do
    probe_tcp_target "$target"
  done
fi

printf 'fleet-host-check: %d passed, %d failed\n' "$pass_count" "$fail_count"
[ "$fail_count" -eq 0 ]
