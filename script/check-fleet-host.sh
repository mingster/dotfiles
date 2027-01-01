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
#   FLEET_CHECK_PS_CMD         Override ps for the Orca daemon and memory checks
#   FLEET_CHECK_LAUNCHCTL_CMD  Override launchctl for the Orca daemon check
#   FLEET_CHECK_MEMORY_PRESSURE_CMD  Override memory_pressure command (default: memory_pressure)
#   FLEET_CHECK_VM_STAT_CMD    Override vm_stat command (default: vm_stat)
#   FLEET_CHECK_MEMINFO_PATH   Override /proc/meminfo path on Linux
#   FLEET_CHECK_XCRUN_CMD      Override xcrun command (default: xcrun)
#   FLEET_CHECK_HEAVY_GATE_DIR Override heavy-gate state dir (default: ~/.cache/heavy-gate)
#   FLEET_CHECK_HOSTNAME       Override host name for fseventsd manual command hint
set -euo pipefail

usage() {
  sed -n '/^# Read-only/,/^set -/{ /^set -/d; p; }' "$0" | sed 's/^# \{0,1\}//'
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

check_memory() {
  if ! command -v python3 >/dev/null 2>&1; then
    return 0
  fi
  local host_hint report line rc=0
  host_hint="${FLEET_CHECK_HOSTNAME:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo localhost)}"
  report="$(
    MEM_OS="$os_name" \
    MEM_HOST="$host_hint" \
    MEM_SYSCTL="$sysctl_cmd" \
    MEM_MP="${FLEET_CHECK_MEMORY_PRESSURE_CMD:-memory_pressure}" \
    MEM_VM="${FLEET_CHECK_VM_STAT_CMD:-vm_stat}" \
    MEM_MEMINFO="${FLEET_CHECK_MEMINFO_PATH:-/proc/meminfo}" \
    MEM_PS="${FLEET_CHECK_PS_CMD:-${FLEET_PROBE_PS_CMD:-ps}}" \
    MEM_XCRUN="${FLEET_CHECK_XCRUN_CMD:-xcrun}" \
    MEM_HG_DIR="${FLEET_CHECK_HEAVY_GATE_DIR:-${HEAVY_GATE_STATE_DIR:-$HOME/.cache/heavy-gate}}" \
    python3 - <<'PY' 2>/dev/null
import json, os, re, shutil, subprocess

os_name = os.environ.get("MEM_OS", "")
host = (os.environ.get("MEM_HOST") or "localhost").split(".")[0]

def find_cmd(raw):
    if not raw:
        return None
    if os.path.sep in raw:
        return raw if (os.path.isfile(raw) and os.access(raw, os.X_OK)) else None
    return shutil.which(raw)

def run_cmd(cmd, timeout=5):
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=timeout)
        return proc.returncode, proc.stdout or ""
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""

def parse_swap_gb(text):
    m = re.search(r"\bused\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGTP]?)", text or "", re.I)
    if not m:
        return None
    val = float(m.group(1))
    unit = (m.group(2) or "M").upper()
    scale = {"K": 1 / (1024 * 1024), "M": 1 / 1024, "G": 1.0, "T": 1024.0, "P": 1024.0 * 1024.0}
    return round(val * scale.get(unit, 1 / 1024), 1)

def pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return False

memfree_gb = memtotal_gb = mempct = swapused_gb = None
if os_name == "Darwin":
    sysctl_bin = find_cmd(os.environ.get("MEM_SYSCTL"))
    if sysctl_bin:
        rc, out = run_cmd([sysctl_bin, "-n", "hw.memsize"])
        if rc == 0 and out.strip().isdigit():
            memtotal_gb = round(int(out.strip()) / (1024 ** 3), 1)
        rc, out = run_cmd([sysctl_bin, "vm.swapusage"])
        if rc == 0:
            swapused_gb = parse_swap_gb(out)
    vm_bin = find_cmd(os.environ.get("MEM_VM"))
    if vm_bin:
        rc, out = run_cmd([vm_bin])
        if rc == 0:
            pm = re.search(r"page size of (\d+) bytes", out)
            if pm:
                page_size = int(pm.group(1))
                pages = sum(int(m.group(1)) for lbl in ("Pages free", "Pages inactive", "Pages speculative") if (m := re.search(r"^" + lbl + r":\s+(\d+)", out, re.M)))
                memfree_gb = round((pages * page_size) / (1024 ** 3), 1)
    mp_bin = find_cmd(os.environ.get("MEM_MP"))
    if mp_bin:
        rc, out = run_cmd([mp_bin, "-Q"])
        if rc == 0:
            m = re.search(r"free percentage:\s*([0-9]+(?:\.[0-9]+)?)%", out, re.I)
            if m:
                val = float(m.group(1))
                mempct = int(val) if val.is_integer() else round(val, 1)
else:
    try:
        with open(os.environ.get("MEM_MEMINFO") or "/proc/meminfo", encoding="utf-8") as fh:
            kv = {m.group(1): int(m.group(2)) for m in re.finditer(r"^([A-Za-z_]+):\s+(\d+)", fh.read(), re.M)}
        if kv.get("MemTotal", 0) > 0:
            memtotal_gb = round(kv["MemTotal"] / 1048576, 1)
            if "MemAvailable" in kv:
                memfree_gb = round(kv["MemAvailable"] / 1048576, 1)
                val = round((kv["MemAvailable"] * 100.0) / kv["MemTotal"], 1)
                mempct = int(val) if val.is_integer() else val
        if "SwapTotal" in kv and "SwapFree" in kv:
            swapused_gb = round(max(0, kv["SwapTotal"] - kv["SwapFree"]) / 1048576, 1)
    except OSError:
        pass

fseventsd_kb = 0
jvm_daemons = 0
gradle_active = False
xcode_active = False
ps_bin = find_cmd(os.environ.get("MEM_PS"))
if ps_bin:
    rc, out = run_cmd([ps_bin, "-awwxo", "pid=,rss=,args="])
    if rc == 0:
        self_pid = os.getpid()
        inspectors = {"grep", "egrep", "fgrep", "rg", "awk", "sed", "vim", "less", "cat"}
        non_jvm = inspectors | {"sh", "bash", "zsh", "python", "python3"}
        for ln in out.splitlines():
            parts = ln.split(None, 2)
            if len(parts) < 3 or not parts[0].isdigit() or int(parts[0]) == self_pid:
                continue
            rss_kb = int(parts[1]) if parts[1].isdigit() else 0
            args = parts[2].strip()
            if not args:
                continue
            exe_base = os.path.basename(args.split()[0])
            if exe_base in inspectors:
                continue
            if exe_base == "fseventsd":
                fseventsd_kb += rss_kb
            if re.search(r"(?:^|[\s/.])GradleWrapperMain(?:\s|$)", args):
                gradle_active = True
            if exe_base not in non_jvm and re.search(r"(?:^|[\s/.])(?:GradleDaemon|KotlinCompileDaemon)(?:\s|$)", args):
                jvm_daemons += 1
            if (
                exe_base in {"xcodebuild", "xctest", "build-and-test.sh"}
                or re.search(r"(?:^|[\s/])build-and-test\.sh(?:\s|$)", args)
                or re.search(r"(?:^|[\s/])xcodebuild(?:\s|$)", args)
                or re.search(r"(?:^|[\s/])simctl\s+(?:boot|install|launch|spawn|io|erase)\b", args)
            ):
                xcode_active = True

fseventsd_mb = fseventsd_kb // 1024
idle_jvm = 0 if gradle_active else jvm_daemons

booted_sims = 0
if os_name == "Darwin":
    xcrun_bin = find_cmd(os.environ.get("MEM_XCRUN"))
    if xcrun_bin:
        rc, out = run_cmd([xcrun_bin, "simctl", "list", "devices", "booted", "-j"])
        if rc == 0 and out.strip():
            try:
                devices = json.loads(out).get("devices") or {}
                for grp in devices.values():
                    if isinstance(grp, list):
                        booted_sims += sum(1 for d in grp if isinstance(d, dict) and str(d.get("state") or "").lower() == "booted")
            except (ValueError, AttributeError):
                pass
idle_sims = 0 if xcode_active else booted_sims

dead_slots = 0
hg_dir = os.environ.get("MEM_HG_DIR") or ""
if hg_dir and os.path.isdir(hg_dir):
    try:
        for entry in os.scandir(hg_dir):
            if not entry.name.startswith("slot-") or entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                continue
            pid_file = os.path.join(entry.path, "pid")
            if not os.path.isfile(pid_file):
                continue
            try:
                raw = open(pid_file, encoding="utf-8").read(32).strip()
            except OSError:
                continue
            if raw.isdigit() and int(raw) > 0 and not pid_alive(int(raw)):
                dead_slots += 1
    except OSError:
        pass

summary = (
    f"memfree_gb={memfree_gb if memfree_gb is not None else 'na'} "
    f"memtotal_gb={memtotal_gb if memtotal_gb is not None else 'na'} "
    f"mempct={f'{mempct}%' if mempct is not None else 'na'} "
    f"swapused_gb={swapused_gb if swapused_gb is not None else 'na'} "
    f"fseventsd_mb={fseventsd_mb} "
    f"idle_jvm_daemons={idle_jvm} "
    f"idle_simulators={idle_sims} "
    f"dead_heavy_gate_slots={dead_slots}"
)
fails = []
if mempct is not None and mempct < 25:
    fails.append(f"mempct {mempct}% < 25%")
elif mempct is not None and mempct < 35:
    pressure_parts = []
    if swapused_gb is not None and swapused_gb >= 6:
        pressure_parts.append(f"swapused_gb {swapused_gb} >= 6")
    if memfree_gb is not None and memfree_gb < 4:
        pressure_parts.append(f"memfree_gb {memfree_gb} < 4")
    if pressure_parts:
        fails.append(f"mempct {mempct}% < 35% with {', '.join(pressure_parts)}")
if swapused_gb is not None:
    if swapused_gb >= 12:
        fails.append(f"swapused_gb {swapused_gb} >= 12")
    elif swapused_gb >= 8 and mempct is not None and mempct < 50:
        fails.append(f"swapused_gb {swapused_gb} >= 8 with mempct {mempct}% < 50%")
if fseventsd_mb > 4096:
    fails.append(f"fseventsd_mb {fseventsd_mb} > 4096 (run: ssh -t {host} 'sudo killall fseventsd')")

if fails:
    print(f"FAIL\t{'; '.join(fails)} ({summary})")
else:
    print(f"PASS\t{summary}")
PY
  )" || rc=$?
  [ "$rc" = 0 ] && [ -n "$report" ] || return 0
  line="$report"
  case "$line" in
    PASS$'\t'*) record_pass "memory" "${line#PASS$'\t'}" ;;
    FAIL$'\t'*) record_fail "memory" "${line#FAIL$'\t'}" ;;
  esac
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
check_memory

if [ "${#probes[@]}" -gt 0 ]; then
  for target in "${probes[@]}"; do
    probe_tcp_target "$target"
  done
fi

printf 'fleet-host-check: %d passed, %d failed\n' "$pass_count" "$fail_count"
[ "$fail_count" -eq 0 ]
