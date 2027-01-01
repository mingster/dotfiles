#!/usr/bin/env bash
# Hermetic unit tests for fleet memory/swap/fseventsd audit and safe auto-heal (#3513).
# Covers host-telemetry.sh, fleet-health-check.sh, and fleet-health-heal.sh.
# Uses temp dirs and stub binaries only; never runs sudo, real kill, or real simctl shutdown.
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh disable=SC1091
. "$here/lib/asdf-pin.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1" >&2; }

mkdir -p "$tmp/bin" "$tmp/dotfiles/script"
cp -R "$root/script/lib" "$tmp/dotfiles/script/"
cp "$root/script/heavy-gate.py" "$tmp/dotfiles/script/"

stub() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$tmp/bin/$1"
  chmod +x "$tmp/bin/$1"
}

stub agy 'exit 1'
stub claude 'exit 1'
stub orca '
case "${1:-} ${2:-}" in
  "orchestration worker-list")
    if [ -n "${TEST_ORCA_RC:-}" ] && [ "${TEST_ORCA_RC}" != "0" ]; then exit "$TEST_ORCA_RC"; fi
    if [ -n "${TEST_ORCA_WORKERS_FILE:-}" ]; then cat "$TEST_ORCA_WORKERS_FILE"; else echo "{\"ok\":true,\"result\":{\"workers\":[],\"scope\":{\"source\":\"all\"}}}"; fi
    ;;
  *) echo "1.0.0" ;;
esac'
stub uname 'cat "$TEST_OS_FILE"'
stub hostname 'echo "${TEST_HOST:-testhost}"'
stub sysctl '
case "${1:-}" in
  -n)
    if [ "${2:-}" = "hw.model" ]; then echo "Mac17,4"; else echo "68719476736"; fi
    ;;
  vm.swapusage)
    echo "vm.swapusage: total = 32768.00M  used = ${TEST_SWAP:-0.00M}  free = 32768.00M  (encrypted)"
    ;;
esac'
stub vm_stat '
echo "Mach Virtual Memory Statistics: (page size of 16384 bytes)"
echo "Pages free: 2000000."
echo "Pages inactive: 1000000."
echo "Pages speculative: 0."'
stub memory_pressure 'echo "System-wide memory free percentage: ${TEST_MEMPCT:-85}%"'
stub ps '
if [ "${1:-}" = "-axo" ] && [ "${2:-}" = "pgid=,pid=,ppid=,uid=,stat=,comm=" ]; then
  exec /bin/ps "$@"
fi
if [ "${TEST_PS_RC:-0}" != "0" ]; then exit "$TEST_PS_RC"; fi
cat "$TEST_PS_FILE"'
stub xcrun '
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "list" ]; then
  cat "$TEST_SIM_FILE"
  exit 0
fi
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "shutdown" ]; then
  echo "xcrun $*" >>"$TEST_LOG"
  exit 0
fi
exit 1'
stub fakekill 'echo "kill $*" >>"$TEST_LOG"; exit 0'
stub sudo '
echo "sudo $*" >>"$TEST_LOG"
rc=${TEST_SUDO_RC:-1}
if [ "$rc" = "0" ] && [ -n "${TEST_PS_AFTER_SUDO:-}" ]; then
  cp "$TEST_PS_AFTER_SUDO" "$TEST_PS_FILE"
fi
exit "$rc"'
stub sleep ':'

export PATH="$tmp/bin:/usr/bin:/bin"

# --- 1. host-telemetry.sh tests
tel_out="$tmp/tel-ok.json"
echo Darwin >"$tmp/os-darwin"
echo Linux >"$tmp/os-linux"
echo '{"devices":{"ios":[{"udid":"U1","state":"Booted"}]}}' >"$tmp/sims-1.json"
echo '{"devices":{}}' >"$tmp/sims-0.json"
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  100 20480 /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd' \
  '  200 2097152 /usr/bin/java -cp g.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.10' \
  >"$tmp/ps-idle.txt"
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  200 2097152 /usr/bin/java -cp g.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.10' \
  '  201 102400 /usr/bin/java -cp g.jar org.gradle.wrapper.GradleWrapperMain assembleDebug' \
  '  300 512000 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test' \
  >"$tmp/ps-active.txt"
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  100 16588800 /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd' \
  >"$tmp/ps-fseventsd.txt"
printf '%s\n' '    1     0 /sbin/init' >"$tmp/ps-linux.txt"

mkdir -p "$tmp/hg-tel/slot-dead" "$tmp/hg-tel/slot-live"
echo "999999" >"$tmp/hg-tel/slot-dead/pid"
echo "$$" >"$tmp/hg-tel/slot-live/pid"

HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-b \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat" \
  HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=85 TEST_SWAP=512.00M TEST_PS_FILE="$tmp/ps-idle.txt" TEST_SIM_FILE="$tmp/sims-1.json" \
  bash "$root/script/host-telemetry.sh" --out "$tel_out"

if python3 - "$tel_out" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["memory"]
assert m["memtotal_gb"] == 64.0
assert m["memfree_gb"] == 45.8
assert m["mempct"] == 85
assert m["swapused_gb"] == 0.5
assert m["fseventsd_mb"] == 20
assert m["idle_jvm_daemons"] == 1
assert m["gradle_wrapper_active"] is False
assert m["booted_simulators"] == 1
assert m["idle_simulators"] == 1
assert m["xcode_build_active"] is False
assert m["dead_heavy_gate_slots"] == 1
assert m["status"] == "ok"
assert m["alerts"] == []
PY
then
  ok "host-telemetry macOS healthy collects all 8 memory metrics"
else
  bad "host-telemetry macOS healthy collects all 8 memory metrics"
fi

tel_breach="$tmp/tel-breach.json"
HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-a \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat" \
  HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=46 TEST_SWAP=22.10G TEST_PS_FILE="$tmp/ps-fseventsd.txt" TEST_SIM_FILE="$tmp/sims-0.json" \
  bash "$root/script/host-telemetry.sh" --out "$tel_breach"

if python3 - "$tel_breach" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["memory"]
assert m["status"] == "fail"
joined = "\n".join(m["alerts"])
assert "low_mempct" not in joined, joined
assert "high_swap" in joined, joined
assert "ssh -t mac-a 'sudo killall fseventsd'" in joined, joined
PY
then
  ok "host-telemetry macOS flags hard swap and fseventsd leak without false low_mempct at 46%"
else
  bad "host-telemetry macOS flags hard swap and fseventsd leak without false low_mempct at 46%"
fi

tel_low22="$tmp/tel-low22.json"
HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-a \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat" \
  HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=22 TEST_SWAP=1.00G TEST_PS_FILE="$tmp/ps-idle.txt" TEST_SIM_FILE="$tmp/sims-0.json" \
  bash "$root/script/host-telemetry.sh" --out "$tel_low22"

if python3 - "$tel_low22" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["memory"]
assert m["status"] == "fail", m
joined = "\n".join(m["alerts"])
assert "low_mempct" in joined and "high_swap" not in joined, joined
PY
then
  ok "host-telemetry macOS flags low_mempct below 25%"
else
  bad "host-telemetry macOS flags low_mempct below 25%"
fi

tel_busy_ok="$tmp/tel-busy-ok.json"
HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-b \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat" \
  HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=42 TEST_SWAP=3.00G TEST_PS_FILE="$tmp/ps-idle.txt" TEST_SIM_FILE="$tmp/sims-0.json" \
  bash "$root/script/host-telemetry.sh" --out "$tel_busy_ok"

tel_lazy_ok="$tmp/tel-lazy-ok.json"
HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-b \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat" \
  HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=85 TEST_SWAP=8.50G TEST_PS_FILE="$tmp/ps-idle.txt" TEST_SIM_FILE="$tmp/sims-0.json" \
  bash "$root/script/host-telemetry.sh" --out "$tel_lazy_ok"

if python3 - "$tel_busy_ok" "$tel_lazy_ok" <<'PY'
import json, sys
for path in sys.argv[1:]:
    m = json.load(open(path))["memory"]
    assert m["status"] == "ok" and m["alerts"] == [], (path, m)
PY
then
  ok "host-telemetry macOS keeps busy healthy (42%, 3G) and lazy swap (85%, 8.5G) ok"
else
  bad "host-telemetry macOS keeps busy healthy (42%, 3G) and lazy swap (85%, 8.5G) ok"
fi

tel_active="$tmp/tel-active.json"
HOST_TELEMETRY_OS=Darwin HOST_TELEMETRY_HOSTNAME=mac-b \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_SYSCTL="$tmp/bin/sysctl" HOST_TELEMETRY_VM_STAT="$tmp/bin/vm_stat" \
  HOST_TELEMETRY_MEMORY_PRESSURE="$tmp/bin/memory_pressure" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_XCRUN="$tmp/bin/xcrun" HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=85 TEST_SWAP=0.00M TEST_PS_FILE="$tmp/ps-active.txt" TEST_SIM_FILE="$tmp/sims-1.json" \
  bash "$root/script/host-telemetry.sh" --out "$tel_active"

if python3 - "$tel_active" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["memory"]
assert m["gradle_wrapper_active"] is True
assert m["idle_jvm_daemons"] == 0
assert m["xcode_build_active"] is True
assert m["booted_simulators"] == 1
assert m["idle_simulators"] == 0
PY
then
  ok "host-telemetry marks active builds as non-idle"
else
  bad "host-telemetry marks active builds as non-idle"
fi

cat >"$tmp/meminfo-linux" <<'EOF'
MemTotal:       33554432 kB
MemAvailable:   25165824 kB
SwapTotal:       8388608 kB
SwapFree:        8388608 kB
EOF
tel_linux="$tmp/tel-linux.json"
HOST_TELEMETRY_OS=Linux HOST_TELEMETRY_HOSTNAME=linux-a HOST_TELEMETRY_PG_ENABLED=0 \
  HOST_TELEMETRY_AGY="$tmp/bin/agy" HOST_TELEMETRY_CLAUDE="$tmp/bin/claude" HOST_TELEMETRY_ORCA="$tmp/bin/orca" \
  HOST_TELEMETRY_MEMINFO="$tmp/meminfo-linux" HOST_TELEMETRY_PS="$tmp/bin/ps" \
  HOST_TELEMETRY_HEAVY_GATE_DIR="$tmp/hg-none" TEST_PS_FILE="$tmp/ps-linux.txt" \
  bash "$root/script/host-telemetry.sh" --out "$tel_linux"

if python3 - "$tel_linux" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["memory"]
assert m["memtotal_gb"] == 32.0
assert m["memfree_gb"] == 24.0
assert m["mempct"] == 75
assert m["swapused_gb"] == 0.0
assert m["fseventsd_mb"] == 0
assert m["booted_simulators"] == 0
assert m["status"] == "ok"
PY
then
  ok "host-telemetry Linux healthy passes with fseventsd_mb=0"
else
  bad "host-telemetry Linux healthy passes with fseventsd_mb=0"
fi

# --- 2. fleet-health-heal.sh memory tests
run_heal() {
  local case_dir="$1" os_name="$2" host_name="$3" ps_file="$4" sim_file="$5" hg_dir="$6"
  rm -rf "$case_dir"
  mkdir -p "$case_dir/home/.local/state/agent-team"
  : >"$case_dir/log"
  HOME="$case_dir/home" \
  FLEET_HEALTH_DOTFILES="$tmp/dotfiles" \
  FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" \
  FLEET_HEALTH_HEAL_STATE="$case_dir/state.json" \
  FLEET_HEALTH_HEAVY_GATE_DIR="$hg_dir" \
  FLEET_PROBE_PS_CMD="$tmp/bin/ps" \
  FLEET_PROBE_KILL_CMD="$tmp/bin/fakekill" \
  FLEET_PROBE_SUDO_CMD="$tmp/bin/sudo" \
  FLEET_PROBE_XCRUN_CMD="$tmp/bin/xcrun" \
  FLEET_PROBE_ORCA_CMD="$tmp/bin/orca" \
  FLEET_HEALTH_FSEVENTSD_WAIT_SECS=0 \
  TEST_OS_FILE="$tmp/os-$(echo "$os_name" | tr '[:upper:]' '[:lower:]')" \
  TEST_HOST="$host_name" \
  TEST_PS_FILE="$ps_file" \
  TEST_SIM_FILE="$sim_file" \
  TEST_LOG="$case_dir/log" \
  bash "$root/script/fleet-health-heal.sh" --host "$host_name" memory >"$case_dir/out" 2>&1
}

# Positive path (sudo -n refused fallback): cleans idle JVM daemons, idle simulator, dead slot, falls back to alert
hg_pos="$tmp/hg-pos"
mkdir -p "$hg_pos/slot-dead" "$hg_pos/slot-live" "$hg_pos/slot-nopid" "$hg_pos/slot-badpid"
echo "999999" >"$hg_pos/slot-dead/pid"
echo "$$" >"$hg_pos/slot-live/pid"
echo "not-a-pid" >"$hg_pos/slot-badpid/pid"
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  100 16588800 /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd' \
  '  200 1500000 /usr/bin/java -cp g.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.10' \
  '  202 800000 /usr/bin/java -cp k.jar org.jetbrains.kotlin.daemon.KotlinCompileDaemon' \
  >"$tmp/ps-heal-pos.txt"

TEST_SUDO_RC=1 run_heal "$tmp/h-pos" Darwin mac-a "$tmp/ps-heal-pos.txt" "$tmp/sims-1.json" "$hg_pos"
if grep -Fxq "kill 200" "$tmp/h-pos/log" &&
  grep -Fxq "kill 202" "$tmp/h-pos/log" &&
  grep -Fxq "xcrun simctl shutdown all" "$tmp/h-pos/log" &&
  grep -Fxq "sudo -n /usr/bin/killall fseventsd" "$tmp/h-pos/log" &&
  [ ! -d "$hg_pos/slot-dead" ] &&
  [ -d "$hg_pos/slot-live" ] &&
  [ -d "$hg_pos/slot-nopid" ] &&
  [ -d "$hg_pos/slot-badpid" ] &&
  grep -Fq "ssh -t mac-a 'sudo killall fseventsd'" "$tmp/h-pos/out" &&
  grep -Fq "sudo -n refused" "$tmp/h-pos/out" &&
  grep -Eq '^heal	memory	healed	' "$tmp/h-pos/out" &&
  grep -Eq '^heal	memory	escalate	' "$tmp/h-pos/out"; then
  ok "heal_memory cleans idle daemons/sim/dead slot, keeps live/invalid slots, falls back cleanly when sudo -n refused"
else
  cat "$tmp/h-pos/out" "$tmp/h-pos/log" >&2
  bad "heal_memory cleans idle daemons/sim/dead slot, keeps live/invalid slots, falls back cleanly when sudo -n refused"
fi

# Positive path (sudo -n succeeds and fseventsd respawns below threshold)
cp "$tmp/ps-fseventsd.txt" "$tmp/ps-sudo-ok.txt"
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  101 20480 /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd' \
  >"$tmp/ps-sudo-after-ok.txt"
TEST_SUDO_RC=0 TEST_PS_AFTER_SUDO="$tmp/ps-sudo-after-ok.txt" \
  run_heal "$tmp/h-sudo-ok" Darwin mac-a "$tmp/ps-sudo-ok.txt" "$tmp/sims-0.json" "$tmp/hg-none"
if grep -Fxq "sudo -n /usr/bin/killall fseventsd" "$tmp/h-sudo-ok/log" &&
  grep -Fq "restarted fseventsd via sudo -n (16200 MB -> 20 MB)" "$tmp/h-sudo-ok/out" &&
  grep -Eq '^heal	memory	healed	' "$tmp/h-sudo-ok/out" &&
  ! grep -Eq '^heal	memory	(failed|escalate)	' "$tmp/h-sudo-ok/out"; then
  ok "heal_memory restarts fseventsd via sudo -n and verifies respawn below threshold"
else
  cat "$tmp/h-sudo-ok/out" "$tmp/h-sudo-ok/log" >&2
  bad "heal_memory restarts fseventsd via sudo -n and verifies respawn below threshold"
fi

# Negative path (sudo -n exits 0 but fseventsd stays above threshold)
cp "$tmp/ps-fseventsd.txt" "$tmp/ps-sudo-stuck.txt"
TEST_SUDO_RC=0 TEST_PS_AFTER_SUDO="$tmp/ps-fseventsd.txt" \
  run_heal "$tmp/h-sudo-stuck" Darwin mac-a "$tmp/ps-sudo-stuck.txt" "$tmp/sims-0.json" "$tmp/hg-none"
if grep -Fxq "sudo -n /usr/bin/killall fseventsd" "$tmp/h-sudo-stuck/log" &&
  grep -Fq "did not recover" "$tmp/h-sudo-stuck/out" &&
  grep -Eq '^heal	memory	failed	' "$tmp/h-sudo-stuck/out" &&
  grep -Eq '^heal	memory	escalate	' "$tmp/h-sudo-stuck/out"; then
  ok "heal_memory reports failed and escalates when fseventsd stays above threshold after sudo -n"
else
  cat "$tmp/h-sudo-stuck/out" "$tmp/h-sudo-stuck/log" >&2
  bad "heal_memory reports failed and escalates when fseventsd stays above threshold after sudo -n"
fi

# Negative path (sudo -n exits 0 but fseventsd is missing / never respawned -> NOT healed)
cp "$tmp/ps-fseventsd.txt" "$tmp/ps-sudo-gone.txt"
printf '%s\n' '    1     0 /sbin/launchd' >"$tmp/ps-sudo-missing.txt"
TEST_SUDO_RC=0 TEST_PS_AFTER_SUDO="$tmp/ps-sudo-missing.txt" \
  run_heal "$tmp/h-sudo-gone" Darwin mac-a "$tmp/ps-sudo-gone.txt" "$tmp/sims-0.json" "$tmp/hg-none"
if grep -Fxq "sudo -n /usr/bin/killall fseventsd" "$tmp/h-sudo-gone/log" &&
  grep -Fq "did not respawn" "$tmp/h-sudo-gone/out" &&
  grep -Eq '^heal	memory	failed	' "$tmp/h-sudo-gone/out" &&
  grep -Eq '^heal	memory	escalate	' "$tmp/h-sudo-gone/out" &&
  ! grep -Eq '^heal	memory	healed	' "$tmp/h-sudo-gone/out"; then
  ok "heal_memory reports failed and escalates when fseventsd does not respawn after sudo -n"
else
  cat "$tmp/h-sudo-gone/out" "$tmp/h-sudo-gone/log" >&2
  bad "heal_memory reports failed and escalates when fseventsd does not respawn after sudo -n"
fi

# Regression: sudo -n refused with no other leak emits escalate cleanly (no "no recoverable memory leaks found")
cp "$tmp/ps-fseventsd.txt" "$tmp/ps-sudo-only.txt"
TEST_SUDO_RC=1 run_heal "$tmp/h-sudo-only" Darwin mac-a "$tmp/ps-sudo-only.txt" "$tmp/sims-0.json" "$tmp/hg-none"
if grep -Fq "ssh -t mac-a 'sudo killall fseventsd'" "$tmp/h-sudo-only/out" &&
  ! grep -Fq "no recoverable memory leaks found" "$tmp/h-sudo-only/out"; then
  ok "heal_memory emits clean escalate without contradictory deferred line when only sudo -n fails"
else
  cat "$tmp/h-sudo-only/out" "$tmp/h-sudo-only/log" >&2
  bad "heal_memory emits clean escalate without contradictory deferred line when only sudo -n fails"
fi

# Regression: ps failure must fail closed (no daemon kill, no simctl shutdown, no sudo)
TEST_PS_RC=1 run_heal "$tmp/h-ps-fail" Darwin mac-a "$tmp/ps-fseventsd.txt" "$tmp/sims-1.json" "$tmp/hg-none"
if [ ! -s "$tmp/h-ps-fail/log" ] &&
  grep -Fq "skipped simulators (ps unreadable)" "$tmp/h-ps-fail/out" &&
  grep -Fq "skipped JVM daemons (ps unreadable)" "$tmp/h-ps-fail/out" &&
  grep -Eq '^heal	memory	deferred	' "$tmp/h-ps-fail/out"; then
  ok "heal_memory fails closed when ps fails (no kills, no simctl shutdown, no sudo)"
else
  cat "$tmp/h-ps-fail/out" "$tmp/h-ps-fail/log" >&2
  bad "heal_memory fails closed when ps fails (no kills, no simctl shutdown, no sudo)"
fi

# Regression: active orca emulator command and active Orca worker both block simulator shutdown
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  500 10000 /usr/local/bin/orca emulator tap 100 200' \
  >"$tmp/ps-orca-emu.txt"
run_heal "$tmp/h-orca-emu" Darwin mac-b "$tmp/ps-orca-emu.txt" "$tmp/sims-1.json" "$tmp/hg-none"
if [ ! -s "$tmp/h-orca-emu/log" ] &&
  grep -Fq "skipped 1 booted simulator(s)" "$tmp/h-orca-emu/out"; then
  ok "heal_memory skips simulator shutdown when orca emulator process is active"
else
  cat "$tmp/h-orca-emu/out" "$tmp/h-orca-emu/log" >&2
  bad "heal_memory skips simulator shutdown when orca emulator process is active"
fi

echo '{"ok":true,"result":{"workers":[{"id":"w1"}],"scope":{"source":"all"}}}' >"$tmp/workers-busy.json"
TEST_ORCA_WORKERS_FILE="$tmp/workers-busy.json" \
  run_heal "$tmp/h-orca-busy" Darwin mac-b "$tmp/ps-linux.txt" "$tmp/sims-1.json" "$tmp/hg-none"
if [ ! -s "$tmp/h-orca-busy/log" ] &&
  grep -Fq "active Orca workers: 1" "$tmp/h-orca-busy/out"; then
  ok "heal_memory skips simulator shutdown when an Orca worker is active"
else
  cat "$tmp/h-orca-busy/out" "$tmp/h-orca-busy/log" >&2
  bad "heal_memory skips simulator shutdown when an Orca worker is active"
fi

TEST_ORCA_RC=1 run_heal "$tmp/h-orca-err" Darwin mac-b "$tmp/ps-linux.txt" "$tmp/sims-1.json" "$tmp/hg-none"
if [ ! -s "$tmp/h-orca-err/log" ] &&
  grep -Fq "Orca worker list unreadable" "$tmp/h-orca-err/out"; then
  ok "heal_memory skips simulator shutdown when Orca worker list is unreadable"
else
  cat "$tmp/h-orca-err/out" "$tmp/h-orca-err/log" >&2
  bad "heal_memory skips simulator shutdown when Orca worker list is unreadable"
fi

# Regression: heavy-gate dead owner slots with live group, missing groups-ready, or quarantine+running MUST stay;
# dead owner slots with free recorded groups or prelaunch are safely reclaimed.
hg_groups="$tmp/hg-groups"
mkdir -p "$hg_groups/slot-livegrp" "$hg_groups/slot-freegrp" "$hg_groups/slot-quar" "$hg_groups/slot-noready" "$hg_groups/slot-prelaunch"
echo "999999" >"$hg_groups/slot-livegrp/pid"
live_pgid="$(python3 -c 'import os; print(os.getpgrp())')"
printf '[%s]\n' "$live_pgid" >"$hg_groups/slot-livegrp/groups"
: >"$hg_groups/slot-livegrp/groups-ready"
echo "999999" >"$hg_groups/slot-freegrp/pid"
echo '[999998]' >"$hg_groups/slot-freegrp/groups"
: >"$hg_groups/slot-freegrp/groups-ready"
echo "999999" >"$hg_groups/slot-quar/pid"
: >"$hg_groups/slot-quar/quarantine"
: >"$hg_groups/slot-quar/running"
echo "999999" >"$hg_groups/slot-noready/pid"
echo '[999998]' >"$hg_groups/slot-noready/groups"
echo "999999" >"$hg_groups/slot-prelaunch/pid"
: >"$hg_groups/slot-prelaunch/prelaunch"
run_heal "$tmp/h-hg-groups" Darwin mac-b "$tmp/ps-linux.txt" "$tmp/sims-0.json" "$hg_groups"
if [ -d "$hg_groups/slot-livegrp" ] &&
  [ ! -d "$hg_groups/slot-freegrp" ] &&
  [ -d "$hg_groups/slot-quar" ] &&
  [ -d "$hg_groups/slot-noready" ] &&
  [ ! -d "$hg_groups/slot-prelaunch" ] &&
  grep -Fq "removed 2 dead heavy-gate slot(s)" "$tmp/h-hg-groups/out" &&
  grep -Fq "kept 3 held heavy-gate slot(s)" "$tmp/h-hg-groups/out"; then
  ok "heal_memory enforces heavy-gate dead_owner_state before deleting slots"
else
  cat "$tmp/h-hg-groups/out" "$tmp/h-hg-groups/log" >&2
  bad "heal_memory enforces heavy-gate dead_owner_state before deleting slots"
fi

# Negative path: active GradleWrapperMain and active xcodebuild must prevent kills and shutdown
hg_neg="$tmp/hg-neg"
mkdir -p "$hg_neg/slot-live"
echo "$$" >"$hg_neg/slot-live/pid"
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  200 1500000 /usr/bin/java -cp g.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.10' \
  '  201 120000 /usr/bin/java -cp g.jar org.gradle.wrapper.GradleWrapperMain assembleDebug' \
  '  202 800000 /usr/bin/java -cp k.jar org.jetbrains.kotlin.daemon.KotlinCompileDaemon' \
  '  300 500000 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild build' \
  >"$tmp/ps-heal-neg.txt"

run_heal "$tmp/h-neg" Darwin mac-b "$tmp/ps-heal-neg.txt" "$tmp/sims-1.json" "$hg_neg"
if [ ! -s "$tmp/h-neg/log" ] &&
  [ -d "$hg_neg/slot-live" ] &&
  grep -Fq "skipped 2 JVM daemon(s)" "$tmp/h-neg/out" &&
  grep -Fq "skipped 1 booted simulator(s)" "$tmp/h-neg/out" &&
  grep -Eq '^heal	memory	deferred	' "$tmp/h-neg/out"; then
  ok "heal_memory refuses to kill daemons, shut down simulators, or remove live slot during active builds"
else
  cat "$tmp/h-neg/out" "$tmp/h-neg/log" >&2
  bad "heal_memory refuses to kill daemons, shut down simulators, or remove live slot during active builds"
fi

# Negative path: active simctl boot worker must block simulator shutdown
printf '%s\n' \
  '    1     0 /sbin/launchd' \
  '  400 10000 /usr/bin/xcrun simctl boot SIM-1' \
  >"$tmp/ps-heal-simctl.txt"
run_heal "$tmp/h-simctl" Darwin mac-b "$tmp/ps-heal-simctl.txt" "$tmp/sims-1.json" "$hg_neg"
if [ ! -s "$tmp/h-simctl/log" ] &&
  grep -Fq "skipped 1 booted simulator(s)" "$tmp/h-simctl/out"; then
  ok "heal_memory skips simulator shutdown when simctl boot worker is active"
else
  cat "$tmp/h-simctl/out" "$tmp/h-simctl/log" >&2
  bad "heal_memory skips simulator shutdown when simctl boot worker is active"
fi

# Negative path: healthy Linux host with no fseventsd -> zero kills, zero alerts, zero sudo
run_heal "$tmp/h-linux" Linux linux-a "$tmp/ps-linux.txt" "$tmp/sims-0.json" "$tmp/hg-none"
if [ ! -s "$tmp/h-linux/log" ] &&
  ! grep -Eq '^heal	memory	(healed|failed|escalate)	' "$tmp/h-linux/out" &&
  grep -Fq "no recoverable memory leaks found" "$tmp/h-linux/out"; then
  ok "heal_memory on healthy Linux host is a clean no-op with zero kills"
else
  cat "$tmp/h-linux/out" "$tmp/h-linux/log" >&2
  bad "heal_memory on healthy Linux host is a clean no-op with zero kills"
fi

# --- 3. fleet-health-check.sh probe + evaluation tests (via --probe + check_memory)
probe_mem_out="$(
  HOME="$tmp/h-probe" \
  FLEET_HEALTH_SYSCTL="$tmp/bin/sysctl" \
  FLEET_HEALTH_VM_STAT="$tmp/bin/vm_stat" \
  FLEET_HEALTH_MEMORY_PRESSURE="$tmp/bin/memory_pressure" \
  FLEET_HEALTH_PS="$tmp/bin/ps" \
  FLEET_HEALTH_XCRUN="$tmp/bin/xcrun" \
  FLEET_HEALTH_HEAVY_GATE_DIR="$tmp/hg-tel" \
  TEST_MEMPCT=46 TEST_SWAP=12.00G TEST_PS_FILE="$tmp/ps-fseventsd.txt" TEST_SIM_FILE="$tmp/sims-1.json" \
  bash -c '
    eval "$(sed -n "/^bounded()/,/^}/p; /^probe_memory()/,/^}/p" "$1")"
    probe_memory Darwin
  ' _ "$root/script/fleet-health-check.sh"
)"
if grep -Fxq "mempct 46" <<<"$probe_mem_out" &&
  grep -Fxq "swapused_gb 12" <<<"$probe_mem_out" &&
  grep -Fxq "fseventsd_mb 16200" <<<"$probe_mem_out" &&
  grep -Fxq "booted_simulators 1" <<<"$probe_mem_out" &&
  grep -Fxq "idle_simulators 1" <<<"$probe_mem_out" &&
  grep -Fxq "dead_heavy_gate_slots 1" <<<"$probe_mem_out" &&
  grep -Fxq "memory_read 1" <<<"$probe_mem_out"; then
  ok "fleet-health-check probe_memory emits all memory metrics accurately"
else
  echo "$probe_mem_out" >&2
  bad "fleet-health-check probe_memory emits all memory metrics accurately"
fi

# End-to-end fleet-health-check.sh --tier fast consuming host-telemetry.json memory section
fhc_home="$tmp/fhc-home"
mkdir -p "$fhc_home/.local/state/agent-team" "$tmp/fhc-out"
cp "$tel_breach" "$fhc_home/.local/state/agent-team/host-telemetry.json"
# Update timestamp to now so telemetry is fresh
python3 - "$fhc_home/.local/state/agent-team/host-telemetry.json" <<'PY'
import json, sys, time
from datetime import datetime, timezone
p = sys.argv[1]
d = json.load(open(p))
now = int(time.time())
d["generated_at_epoch"] = now
d["generated_at"] = datetime.fromtimestamp(now, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump(d, open(p, "w"))
PY
fhc_ssh="$tmp/fhc-ssh"
cat >"$fhc_ssh" <<EOF
#!/usr/bin/env bash
remote=\${*: -1}
export HOME="$fhc_home"
FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" bash -c "\$remote"
EOF
chmod +x "$fhc_ssh"

fhc_rc=0
FLEET_HEALTH_HOSTS=mac-a FLEET_HEALTH_LOCAL_HOST=coord FLEET_HEALTH_SSH="$fhc_ssh" \
  HOME="$fhc_home" bash "$root/script/fleet-health-check.sh" --tier fast --json --out-dir "$tmp/fhc-out" \
  >"$tmp/fhc-bad.json" 2>"$tmp/fhc-bad.err" || fhc_rc=$?
if [ "$fhc_rc" -eq 1 ] && python3 - "$tmp/fhc-bad.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert "memory" in checks
assert checks["memory"]["level"] == "P1"
d = checks["memory"]["detail"]
assert "mempct 46% < 50%" not in d
assert "swapused_gb 22.1 >= 12" in d
assert "fseventsd_mb 16200 > 4096" in d
assert "ssh -t mac-a 'sudo killall fseventsd'" in d
PY
then
  ok "fleet-health-check flags P1 memory breach with ssh -t hint from telemetry"
else
  cat "$tmp/fhc-bad.json" "$tmp/fhc-bad.err" >&2
  bad "fleet-health-check flags P1 memory breach with ssh -t hint from telemetry (rc=$fhc_rc)"
fi

# Helper to run fleet-health-check.sh --tier fast against a synthetic telemetry memory payload.
run_fhc_memory_case() {
  local case_id="$1" host_name="$2" mem_json="$3"
  local case_home="$tmp/fhc-case-$case_id/home" case_out="$tmp/fhc-case-$case_id/out"
  local case_ssh="$tmp/fhc-case-$case_id/ssh"
  mkdir -p "$case_home/.local/state/agent-team" "$case_out"
  python3 - "$tel_out" "$case_home/.local/state/agent-team/host-telemetry.json" "$host_name" "$mem_json" <<'PY'
import json, sys, time
from datetime import datetime, timezone
base = json.load(open(sys.argv[1]))
now = int(time.time())
base["host"] = sys.argv[3]
base["generated_at_epoch"] = now
base["generated_at"] = datetime.fromtimestamp(now, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
base["memory"] = json.loads(sys.argv[4])
json.dump(base, open(sys.argv[2], "w"))
PY
  cat >"$case_ssh" <<EOF
#!/usr/bin/env bash
remote=\${*: -1}
export HOME="$case_home"
FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" bash -c "\$remote"
EOF
  chmod +x "$case_ssh"
  fhc_case_rc=0
  FLEET_HEALTH_HOSTS="$host_name" FLEET_HEALTH_LOCAL_HOST=coord FLEET_HEALTH_SSH="$case_ssh" \
    HOME="$case_home" bash "$root/script/fleet-health-check.sh" --tier fast --json --out-dir "$case_out" \
    >"$tmp/fhc-case-$case_id.json" 2>"$tmp/fhc-case-$case_id.err" || fhc_case_rc=$?
}

# Busy healthy Mac (mempct=42%, memfree_gb=6.8, swapused_gb=3.0, fseventsd_mb=6) -> ok (no P1 alert)
run_fhc_memory_case busy-healthy blueDevil \
  '{"memfree_gb":6.8,"memtotal_gb":24.0,"mempct":42,"swapused_gb":3.0,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if python3 - "$tmp/fhc-case-busy-healthy.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "ok", checks["memory"]
d = checks["memory"]["detail"]
for token in ("memfree_gb=6.8", "memtotal_gb=24.0", "mempct=42%", "swapused_gb=3.0", "fseventsd_mb=6"):
    assert token in d, (token, d)
PY
then
  ok "fleet-health-check treats busy healthy Mac (mempct=42%, swap=3.0) as ok with full telemetry"
else
  cat "$tmp/fhc-case-busy-healthy.json" "$tmp/fhc-case-busy-healthy.err" >&2
  bad "fleet-health-check treats busy healthy Mac (mempct=42%, swap=3.0) as ok with full telemetry"
fi

# Lazy macOS swap after recovery (mempct=85%, memfree_gb=21.1, swapused_gb=8.5) -> ok (no P1 alert)
run_fhc_memory_case lazy-swap blueDevil \
  '{"memfree_gb":21.1,"memtotal_gb":24.0,"mempct":85,"swapused_gb":8.5,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if python3 - "$tmp/fhc-case-lazy-swap.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "ok", checks["memory"]
d = checks["memory"]["detail"]
for token in ("memfree_gb=21.1", "mempct=85%", "swapused_gb=8.5", "fseventsd_mb=6"):
    assert token in d, (token, d)
PY
then
  ok "fleet-health-check treats lazy macOS swap (8.5 GB at 85% free) as ok"
else
  cat "$tmp/fhc-case-lazy-swap.json" "$tmp/fhc-case-lazy-swap.err" >&2
  bad "fleet-health-check treats lazy macOS swap (8.5 GB at 85% free) as ok"
fi

# Genuine pressure: mempct=22% (< 25%) -> P1 alert
run_fhc_memory_case low-mempct mini5 \
  '{"memfree_gb":6.0,"memtotal_gb":32.0,"mempct":22,"swapused_gb":2.0,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if [ "$fhc_case_rc" -eq 1 ] && python3 - "$tmp/fhc-case-low-mempct.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "P1", checks["memory"]
assert "mempct 22% < 25%" in checks["memory"]["detail"], checks["memory"]
PY
then
  ok "fleet-health-check raises P1 when mempct < 25%"
else
  cat "$tmp/fhc-case-low-mempct.json" "$tmp/fhc-case-low-mempct.err" >&2
  bad "fleet-health-check raises P1 when mempct < 25%"
fi

# Genuine pressure: mempct=32% (< 35%) + swapused_gb=6.5 (>= 6) -> P1 alert
run_fhc_memory_case combined-swap mini5 \
  '{"memfree_gb":6.0,"memtotal_gb":32.0,"mempct":32,"swapused_gb":6.5,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if [ "$fhc_case_rc" -eq 1 ] && python3 - "$tmp/fhc-case-combined-swap.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "P1", checks["memory"]
d = checks["memory"]["detail"]
assert "mempct 32% < 35%" in d and "swapused_gb 6.5 >= 6" in d, d
PY
then
  ok "fleet-health-check raises P1 when mempct < 35% with swapused_gb >= 6"
else
  cat "$tmp/fhc-case-combined-swap.json" "$tmp/fhc-case-combined-swap.err" >&2
  bad "fleet-health-check raises P1 when mempct < 35% with swapused_gb >= 6"
fi

# Genuine pressure: mempct=32% (< 35%) + memfree_gb=3.5 (< 4) -> P1 alert
run_fhc_memory_case combined-free mini5 \
  '{"memfree_gb":3.5,"memtotal_gb":32.0,"mempct":32,"swapused_gb":2.0,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if [ "$fhc_case_rc" -eq 1 ] && python3 - "$tmp/fhc-case-combined-free.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "P1", checks["memory"]
d = checks["memory"]["detail"]
assert "mempct 32% < 35%" in d and "memfree_gb 3.5 < 4" in d, d
PY
then
  ok "fleet-health-check raises P1 when mempct < 35% with memfree_gb < 4"
else
  cat "$tmp/fhc-case-combined-free.json" "$tmp/fhc-case-combined-free.err" >&2
  bad "fleet-health-check raises P1 when mempct < 35% with memfree_gb < 4"
fi

# Genuine pressure: active swap >= 8 when mempct < 50% -> P1 alert
run_fhc_memory_case active-swap mini5 \
  '{"memfree_gb":10.0,"memtotal_gb":32.0,"mempct":46,"swapused_gb":8.5,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if [ "$fhc_case_rc" -eq 1 ] && python3 - "$tmp/fhc-case-active-swap.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "P1", checks["memory"]
d = checks["memory"]["detail"]
assert "swapused_gb 8.5 >= 8 with mempct 46% < 50%" in d and "mempct 46% < 50%;" not in d, d
PY
then
  ok "fleet-health-check raises P1 when swapused_gb >= 8 with mempct < 50%"
else
  cat "$tmp/fhc-case-active-swap.json" "$tmp/fhc-case-active-swap.err" >&2
  bad "fleet-health-check raises P1 when swapused_gb >= 8 with mempct < 50%"
fi

# Genuine pressure: swapused_gb >= 12 even with high mempct -> P1 alert
run_fhc_memory_case hard-swap mini5 \
  '{"memfree_gb":20.0,"memtotal_gb":32.0,"mempct":85,"swapused_gb":12.5,"fseventsd_mb":6,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if [ "$fhc_case_rc" -eq 1 ] && python3 - "$tmp/fhc-case-hard-swap.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "P1", checks["memory"]
assert "swapused_gb 12.5 >= 12" in checks["memory"]["detail"], checks["memory"]
PY
then
  ok "fleet-health-check raises P1 when swapused_gb >= 12 regardless of mempct"
else
  cat "$tmp/fhc-case-hard-swap.json" "$tmp/fhc-case-hard-swap.err" >&2
  bad "fleet-health-check raises P1 when swapused_gb >= 12 regardless of mempct"
fi

# Genuine leak: fseventsd_mb > 4096 even with healthy RAM/swap -> P1 alert
run_fhc_memory_case fseventsd-leak mini5 \
  '{"memfree_gb":20.0,"memtotal_gb":32.0,"mempct":85,"swapused_gb":1.0,"fseventsd_mb":5000,"idle_jvm_daemons":0,"gradle_wrapper_active":false,"booted_simulators":0,"idle_simulators":0,"xcode_build_active":false,"dead_heavy_gate_slots":0}'
if [ "$fhc_case_rc" -eq 1 ] && python3 - "$tmp/fhc-case-fseventsd-leak.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "P1", checks["memory"]
d = checks["memory"]["detail"]
assert "fseventsd_mb 5000 > 4096" in d and "ssh -t mini5 'sudo killall fseventsd'" in d, d
PY
then
  ok "fleet-health-check raises P1 when fseventsd_mb > 4096"
else
  cat "$tmp/fhc-case-fseventsd-leak.json" "$tmp/fhc-case-fseventsd-leak.err" >&2
  bad "fleet-health-check raises P1 when fseventsd_mb > 4096"
fi

# Missing/malformed memory telemetry fails safe without crashing
run_fhc_memory_case malformed mini5 \
  '{"memfree_gb":"bad","memtotal_gb":null,"mempct":"na","swapused_gb":"unknown","fseventsd_mb":"oops"}'
if python3 - "$tmp/fhc-case-malformed.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "ok", checks["memory"]
d = checks["memory"]["detail"]
for token in ("memfree_gb=na", "mempct=na", "swapused_gb=na", "fseventsd_mb=0"):
    assert token in d, (token, d)
PY
then
  ok "fleet-health-check handles missing and malformed memory telemetry without crashing"
else
  cat "$tmp/fhc-case-malformed.json" "$tmp/fhc-case-malformed.err" >&2
  bad "fleet-health-check handles missing and malformed memory telemetry without crashing"
fi

# Healthy Linux telemetry passes cleanly with zero false alarms
mkdir -p "$tmp/fhc-linux-home/.local/state/agent-team" "$tmp/fhc-linux-out"
cp "$tel_linux" "$tmp/fhc-linux-home/.local/state/agent-team/host-telemetry.json"
python3 - "$tmp/fhc-linux-home/.local/state/agent-team/host-telemetry.json" <<'PY'
import json, sys, time
from datetime import datetime, timezone
p = sys.argv[1]
d = json.load(open(p))
now = int(time.time())
d["generated_at_epoch"] = now
d["generated_at"] = datetime.fromtimestamp(now, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump(d, open(p, "w"))
PY
fhc_lin_ssh="$tmp/fhc-lin-ssh"
cat >"$fhc_lin_ssh" <<EOF
#!/usr/bin/env bash
remote=\${*: -1}
export HOME="$tmp/fhc-linux-home"
FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" bash -c "\$remote"
EOF
chmod +x "$fhc_lin_ssh"

fhc_lin_rc=0
FLEET_HEALTH_HOSTS=linux-a FLEET_HEALTH_LOCAL_HOST=coord FLEET_HEALTH_SSH="$fhc_lin_ssh" \
  HOME="$tmp/fhc-linux-home" bash "$root/script/fleet-health-check.sh" --tier fast --json --out-dir "$tmp/fhc-linux-out" \
  >"$tmp/fhc-lin.json" 2>"$tmp/fhc-lin.err" || fhc_lin_rc=$?
if python3 - "$tmp/fhc-lin.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["memory"]["level"] == "ok"
assert "fseventsd_mb=0" in checks["memory"]["detail"]
PY
then
  ok "fleet-health-check Linux healthy memory check is ok"
else
  cat "$tmp/fhc-lin.json" "$tmp/fhc-lin.err" >&2
  bad "fleet-health-check Linux healthy memory check is ok (rc=$fhc_lin_rc)"
fi

# Medium tier end-to-end: fleet-health-check.sh runs check-fleet-host.sh (host_readiness).
# Busy healthy Mac (mempct=42, swap=3.0G) and lazy swap (mempct=85, swap=8.5G) must NOT raise host_readiness memory P1,
# while genuine pressure (mempct=22) MUST raise host_readiness P1.
run_fhc_medium_case() {
  local case_id="$1" host_name="$2" mempct_val="$3" swap_val="$4"
  local case_home="$tmp/fhc-med-$case_id/home" case_out="$tmp/fhc-med-$case_id/out"
  local case_ssh="$tmp/fhc-med-$case_id/ssh"
  mkdir -p "$case_home/.local/state/agent-team" "$case_out"
  ln -sfn "$root" "$case_home/dotfiles"
  cat >"$case_ssh" <<EOF
#!/usr/bin/env bash
remote=\${*: -1}
export HOME="$case_home"
export FLEET_CHECK_OS=Darwin FLEET_CHECK_HOSTNAME="$host_name"
export FLEET_CHECK_SYSCTL_CMD="$tmp/bin/sysctl"
export FLEET_CHECK_VM_STAT_CMD="$tmp/bin/vm_stat"
export FLEET_CHECK_MEMORY_PRESSURE_CMD="$tmp/bin/memory_pressure"
export FLEET_CHECK_PS_CMD="$tmp/bin/ps"
export FLEET_CHECK_XCRUN_CMD="$tmp/bin/xcrun"
export FLEET_CHECK_HEAVY_GATE_DIR="$tmp/hg-none"
export TEST_MEMPCT="$mempct_val" TEST_SWAP="$swap_val"
export TEST_PS_FILE="$tmp/ps-linux.txt" TEST_SIM_FILE="$tmp/sims-0.json"
FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" bash -c "\$remote"
EOF
  chmod +x "$case_ssh"
  FLEET_HEALTH_HOSTS="$host_name" FLEET_HEALTH_LOCAL_HOST=coord FLEET_HEALTH_SSH="$case_ssh" \
    HOME="$case_home" bash "$root/script/fleet-health-check.sh" --tier medium --json --out-dir "$case_out" \
    >"$tmp/fhc-med-$case_id.json" 2>"$tmp/fhc-med-$case_id.err" || true
}

run_fhc_medium_case busy-healthy blueDevil 42 3.00G
if python3 - "$tmp/fhc-med-busy-healthy.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert "host_readiness" in checks, checks
assert "memory:" not in checks["host_readiness"]["detail"], checks["host_readiness"]
PY
then
  ok "fleet-health-check --tier medium host_readiness has no memory P1 on busy healthy Mac (mempct=42%)"
else
  cat "$tmp/fhc-med-busy-healthy.json" "$tmp/fhc-med-busy-healthy.err" >&2
  bad "fleet-health-check --tier medium host_readiness has no memory P1 on busy healthy Mac (mempct=42%)"
fi

run_fhc_medium_case lazy-swap blueDevil 85 8.50G
if python3 - "$tmp/fhc-med-lazy-swap.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert "host_readiness" in checks, checks
assert "memory:" not in checks["host_readiness"]["detail"], checks["host_readiness"]
PY
then
  ok "fleet-health-check --tier medium host_readiness has no memory P1 on lazy swap (8.5G at 85%)"
else
  cat "$tmp/fhc-med-lazy-swap.json" "$tmp/fhc-med-lazy-swap.err" >&2
  bad "fleet-health-check --tier medium host_readiness has no memory P1 on lazy swap (8.5G at 85%)"
fi

run_fhc_medium_case real-pressure mini5 22 1.00G
if python3 - "$tmp/fhc-med-real-pressure.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
checks = {c["name"]: c for c in r["hosts"][0]["checks"]}
assert checks["host_readiness"]["level"] == "P1", checks["host_readiness"]
assert "memory: mempct 22% < 25%" in checks["host_readiness"]["detail"], checks["host_readiness"]
PY
then
  ok "fleet-health-check --tier medium host_readiness raises memory P1 on genuine pressure (mempct=22%)"
else
  cat "$tmp/fhc-med-real-pressure.json" "$tmp/fhc-med-real-pressure.err" >&2
  bad "fleet-health-check --tier medium host_readiness raises memory P1 on genuine pressure (mempct=22%)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
