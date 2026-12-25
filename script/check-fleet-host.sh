#!/usr/bin/env bash
# Read-only readiness check for a macOS or Linux fleet host.
# Verifies power settings, Spotlight exclusions (macOS), core CLIs, heavy-gate slots.conf,
# Orca daemon hygiene, and optional TCP reachability. Never mutates host state.
#
# Usage: script/check-fleet-host.sh [--probe-tcp host:port]... [-h|--help]
#
# Injectable env overrides for testing:
#   FLEET_CHECK_OS             Override uname -s (Darwin or Linux)
#   FLEET_CHECK_PMSET_CMD      Override pmset command (default: pmset)
#   FLEET_CHECK_IS_LAPTOP      1 laptop, 0 desktop. Unset reads `pmset -g batt`.
#   FLEET_CHECK_HAS_BUILTIN_DISPLAY  1 built-in display, 0 headless. Unset reads the Mac model.
#   FLEET_CHECK_SYSCTL_CMD     Override sysctl command (default: sysctl)
#   FLEET_CHECK_SYSTEM_PROFILER_CMD  Override system_profiler command (default: system_profiler)
#   FLEET_CHECK_SYSTEMCTL_CMD  Override systemctl command (default: systemctl)
#   FLEET_CHECK_SLOTS_CONF     Override slots.conf path (default: ~/.config/heavy-gate/slots.conf)
#   FLEET_CHECK_REQUIRED_CLIS  Override space-separated CLI list
#   FLEET_CHECK_TCP_PROBE_CMD  Override TCP probe helper (called with host:port)
#   FLEET_CHECK_TCP_TIMEOUT    TCP probe timeout in seconds (default: 3)
#   FLEET_CHECK_PS_CMD         Override ps for the Orca daemon check
#   FLEET_CHECK_LAUNCHCTL_CMD  Override launchctl for the Orca daemon check
set -euo pipefail

usage() {
  sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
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
sysctl_cmd="${FLEET_CHECK_SYSCTL_CMD:-sysctl}"
system_profiler_cmd="${FLEET_CHECK_SYSTEM_PROFILER_CMD:-system_profiler}"
systemctl_cmd="${FLEET_CHECK_SYSTEMCTL_CMD:-systemctl}"
slots_conf="${FLEET_CHECK_SLOTS_CONF:-$HOME/.config/heavy-gate/slots.conf}"
required_clis="${FLEET_CHECK_REQUIRED_CLIS:-git gh jq bun node python3 orca}"
tcp_probe_cmd="${FLEET_CHECK_TCP_PROBE_CMD:-}"
tcp_timeout="${FLEET_CHECK_TCP_TIMEOUT:-3}"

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

# An older iMac has an iMac* hw.model. A newer one has a Mac* hw.model that a headless Mac
# shares, so its model name decides. No reading means no built-in display.
is_imac() {
  local model
  model="$("$sysctl_cmd" -n hw.model 2>/dev/null || true)"
  [[ "$model" == iMac* ]] && return 0
  model="$("$system_profiler_cmd" SPHardwareDataType 2>/dev/null || true)"
  [[ "$model" == *"Model Name: iMac"* ]]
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

  # A laptop names InternalBattery and a charge percent. A desktop says there is no battery.
  # A UPS charge percent is not a laptop. No reading stays a desktop.
  local laptop=0 batt
  if [ "${FLEET_CHECK_IS_LAPTOP:-}" = 1 ]; then
    laptop=1
  elif [ "${FLEET_CHECK_IS_LAPTOP:-}" != 0 ]; then
    batt="$("$pmset_cmd" -g batt 2>/dev/null || true)"
    if ! printf '%s\n' "$batt" | grep -Eqi 'no batter' &&
      printf '%s\n' "$batt" | grep -Eqi 'internalbattery' &&
      printf '%s\n' "$batt" | grep -Eq '[0-9]+%'; then
      laptop=1
    fi
  fi

  local builtin_display="$laptop"
  case "${FLEET_CHECK_HAS_BUILTIN_DISPLAY:-}" in
    1) builtin_display=1 ;;
    0) ;;
    *) if [ "$laptop" = 0 ] && is_imac; then builtin_display=1; fi ;;
  esac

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
    if [ "$laptop" = 1 ] && [ "$key" = autorestart ]; then
      continue
    fi
    if [ "$builtin_display" = 1 ] && [ "$key" = displaysleep ]; then
      if [[ "$actual" =~ ^[0-9]+$ ]]; then
        record_pass "pmset $key" "$actual"
      else
        record_fail "pmset $key" "expected a non-negative integer, got ${actual:-unset}"
      fi
      continue
    fi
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

check_orca_daemon() {
  local report line rc=0 named=0 here
  here="$(cd "$(dirname "$0")" && pwd)"
  # shellcheck source=script/lib/orca-daemon.sh disable=SC1091
  . "$here/lib/orca-daemon.sh"
  # The report returns non zero on a failed reading and names it in its output
  report="$(
    FLEET_PROBE_OS="$os_name"
    FLEET_PROBE_PS_CMD="${FLEET_CHECK_PS_CMD:-${FLEET_PROBE_PS_CMD:-ps}}"
    FLEET_PROBE_LAUNCHCTL_CMD="${FLEET_CHECK_LAUNCHCTL_CMD:-${FLEET_PROBE_LAUNCHCTL_CMD:-launchctl}}"
    orca_report
  )" || rc=$?
  while IFS= read -r line; do
    case "$line" in
      "orca_probe_error "*) record_fail "orca-daemon" "$line" ;;
      "orca_daemon_mismatch "*) record_fail "orca-daemon" "$line. $(orca_mismatch_help "${line##* }")" ;;
      "orca_stale_launchd "*) record_fail "orca-daemon" "$line. Prune with: bash script/fleet-toolchain-check.sh --prune-orca-stale" ;;
      *) continue ;;
    esac
    named=1
  done <<<"$report"
  if [ "$named" = 0 ]; then
    if [ "$rc" = 0 ]; then
      record_pass "orca-daemon" "no mismatched pty host or stale launchd job"
    else
      record_fail "orca-daemon" "the Orca report failed with exit $rc"
    fi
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
check_orca_daemon

if [ "${#probes[@]}" -gt 0 ]; then
  for target in "${probes[@]}"; do
    probe_tcp_target "$target"
  done
fi

printf 'fleet-host-check: %d passed, %d failed\n' "$pass_count" "$fail_count"
[ "$fail_count" -eq 0 ]
