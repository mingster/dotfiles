#!/usr/bin/env bash
# toolchain-probe.sh drift_bun_path (#2588): the line appears only with --drift (FLEET_DRIFT=1), when ~/.bun/bin/bun exists
# and the non-login PATH the probe received does not include ~/.bun/bin.
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"

# Stub ps, launchctl and kill, as in the other toolchain tests, so the probe never reads the real Orca.
mkdir -p "$tmp/home/.bun/bin" "$tmp/safe-bin" "$tmp/no-apps" "$tmp/ws-empty" "$tmp/store-empty" "$tmp/bin"
printf '#!/usr/bin/env bash\necho "    1     0 /sbin/launchd"\n' > "$tmp/safe-bin/ps"
printf '#!/usr/bin/env bash\necho "PID Status Label"\n' > "$tmp/safe-bin/launchctl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/safe-bin/kill"
chmod +x "$tmp/safe-bin"/*
printf '#!/bin/sh\necho "1.4.4"\n' > "$tmp/home/.bun/bin/bun"; chmod +x "$tmp/home/.bun/bin/bun"
export HOME="$tmp/home" APP_PATH_DIRS="$tmp/no-apps" FLEET_ORCA_APP="$tmp/no-apps/Orca.app"
export FLEET_PROBE_OS=Linux FLEET_PROBE_PS_CMD="$tmp/safe-bin/ps" \
  FLEET_PROBE_LAUNCHCTL_CMD="$tmp/safe-bin/launchctl" FLEET_PROBE_KILL_CMD="$tmp/safe-bin/kill"
export FLEET_DRIFT_WORKSPACES="$tmp/ws-empty" NODE_MODULES_STORE="$tmp/store-empty"

pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

# probe <PATH> [FLEET_DRIFT]: the probe's output with the given PATH, the drift scan only when FLEET_DRIFT=1
probe() { env PATH="$1" FLEET_DRIFT="${2:-0}" bash "$here/lib/toolchain-probe.sh" 2>/dev/null; }

out=$(probe "$tmp/bin:/usr/bin:/bin" 1)
grep -qx drift_bun_path <<<"$out"; check "--drift reports drift_bun_path when the non-login PATH lacks ~/.bun/bin" $?

out=$(probe "$HOME/.bun/bin:$tmp/bin:/usr/bin:/bin" 1)
! grep -q '^drift_bun_path' <<<"$out"; check "no drift_bun_path when the non-login PATH includes ~/.bun/bin" $?

out=$(probe "$tmp/bin:/usr/bin:/bin" 0)
! grep -q '^drift_' <<<"$out"; check "without --drift no drift line is printed" $?

rm -f "$HOME/.bun/bin/bun"
out=$(probe "$tmp/bin:/usr/bin:/bin" 1)
! grep -q '^drift_bun_path' <<<"$out"; check "no drift_bun_path when ~/.bun/bin/bun is missing" $?

echo "toolchain-probe-bun-path: $pass passed, $fail failed"
[ "$fail" = 0 ]
