#!/usr/bin/env bash
# toolchain-probe.sh with stub grok and copilot CLIs (no network, no real Orca). A fast --version reads "ok", a stalled
# one reads "unreadable" within TOOLCHAIN_PROBE_TIMEOUT_SEC, the probe goes on to the next tool, and no sleeper is left (#2565).
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# A temp HOME and stub ps, launchctl and kill, as in fleet-toolchain-check.test.sh, so the probe never reads the real Orca.
mkdir -p "$tmp/home" "$tmp/no-apps" "$tmp/safe-bin" "$tmp/fast" "$tmp/stall"
printf '#!/usr/bin/env bash\necho "    1     0 /sbin/launchd"\n' > "$tmp/safe-bin/ps"
printf '#!/usr/bin/env bash\necho "PID Status Label"\n' > "$tmp/safe-bin/launchctl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/safe-bin/kill"
chmod +x "$tmp/safe-bin"/*
export HOME="$tmp/home" APP_PATH_DIRS="$tmp/no-apps" FLEET_ORCA_APP="$tmp/no-apps/Orca.app"
export FLEET_PROBE_OS=Linux FLEET_PROBE_PS_CMD="$tmp/safe-bin/ps" \
  FLEET_PROBE_LAUNCHCTL_CMD="$tmp/safe-bin/launchctl" FLEET_PROBE_KILL_CMD="$tmp/safe-bin/kill"

# Stubs. The sleep length is unique so a leftover sleeper is easy to find.
printf '#!/bin/sh\necho "GitHub Copilot CLI 1.0.122."\n' > "$tmp/fast/copilot"
printf '#!/bin/sh\necho "grok 0.1.0"\n' > "$tmp/fast/grok"
printf '#!/bin/sh\nsleep 317\n' > "$tmp/stall/copilot"
printf '#!/bin/sh\nsleep 317\n' > "$tmp/stall/grok"
chmod +x "$tmp/fast"/* "$tmp/stall"/*
# A PATH sleep that returns at once (the fleet test stubs one) must not mark a fast probe stalled.
printf '#!/bin/sh\nexit 0\n' > "$tmp/fast/sleep"
chmod +x "$tmp/fast/sleep"

pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

# run_probe <stub dir> [timeout seconds]: the probe's output, with the stub dir first on PATH.
run_probe() {
  if [ -n "${2:-}" ]; then
    TOOLCHAIN_PROBE_TIMEOUT_SEC="$2" FLEET_TOOLCHAIN_PATH="$1:/usr/bin:/bin" bash "$here/lib/toolchain-probe.sh" 2>/dev/null
  else
    FLEET_TOOLCHAIN_PATH="$1:/usr/bin:/bin" bash "$here/lib/toolchain-probe.sh" 2>/dev/null
  fi
}

# A fast probe keeps its normal line under the default timeout.
out=$(run_probe "$tmp/fast")
grep -qx 'copilot ok 1.0.122' <<<"$out"; check "fast copilot reads ok under the default timeout" $?

# A stalled probe with a 1 second limit: the probe exits in about 2 seconds, prints unreadable for both stalled tools,
# and leaves no sleeper behind.
start=$(date +%s)
out=$(run_probe "$tmp/stall" 1)
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -le 3 ]; check "stalled probes end within about 2 seconds (took ${elapsed}s)" $?
grep -qx 'grok unreadable' <<<"$out"; check "stalled grok prints unreadable and the probe continues" $?
grep -qx 'copilot unreadable' <<<"$out"; check "stalled copilot prints unreadable" $?
! pgrep -f 'sleep 317' >/dev/null 2>&1; check "no stray sleep left behind" $?

echo "toolchain-probe: $pass passed, $fail failed"
[ "$fail" = 0 ]
