#!/usr/bin/env bash
# Hermetic tests for script/lib/orca-daemon.sh: the live daemon version probe (#2593).
# Fixtures match Orca 1.4.309 on macOS: a launchd label with a .primary-ho style suffix after .v<N>,
# daemon/daemon-v<N>.pid naming the live daemon, and no daemon-v<N>.sock in the daemon command.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=script/lib/orca-daemon.sh
. "$ROOT/script/lib/orca-daemon.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

SUPPORT="$TMP/Application Support/orca"
AGENT_DIR="$SUPPORT/daemon-host/macos/terminal-host-b65bc5f701deeabfb0fc7de6633e88b13cc6e152"
export FLEET_ORCA_SUPPORT_DIR="$SUPPORT" FLEET_ORCA_REMOTE_DIR="$TMP/orca-remote"
export FLEET_PROBE_OS=Darwin
mkdir -p "$SUPPORT/daemon" "$AGENT_DIR" "$TMP/bin"
export FLEET_PROBE_PS_CMD="$TMP/bin/ps" FLEET_PROBE_LAUNCHCTL_CMD="$TMP/bin/launchctl"

# Live Orca Agents daemon (pid 80094), with the pty host in the same folder.
AGENT_ROW="80094     1 $AGENT_DIR/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --max-semi-space-size=4 $AGENT_DIR/app.noindex/Orca Agents.app/Contents/Resources/daemon/out/main/daemon-entry.js --socket $SUPPORT/daemon/.ho-284dffeb.sock --token $SUPPORT/daemon/.ho-284dffeb.tok"
HOST_ROW="95707     1 $AGENT_DIR/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen $SUPPORT/daemon/pty-host-v1.sock"
PS_WITH_AGENT="    1     0 /sbin/launchd
$AGENT_ROW
$HOST_ROW"
PS_NO_AGENT="    1     0 /sbin/launchd"

LC_HEADER="PID	Status	Label"
LC_SHIPIT="-	0	com.stablyai.orca.ShipIt"
LC_ORCA="80094	0	com.stablyai.orca.terminal.011affc04526afa3.v74.primary-ho"

# Writes the fake ps and launchctl outputs for one case.
fixture() { # <ps text> <launchctl text>
  printf '#!/usr/bin/env bash\ncat <<'\''EOF'\''\n%s\nEOF\n' "$1" >"$TMP/bin/ps"
  printf '#!/usr/bin/env bash\ncat <<'\''EOF'\''\n%s\nEOF\n' "$2" >"$TMP/bin/launchctl"
  chmod +x "$TMP/bin/ps" "$TMP/bin/launchctl"
}
pid_record() { # <pid>: the daemon pid record Orca writes
  printf '{"pid":%s,"startedAtMs":1797163157322,"appVersion":"1.4.309","launchSocketPath":"%s/daemon/.ho-284dffeb.sock"}\n' "$1" "$SUPPORT" \
    >"$SUPPORT/daemon/daemon-v74.pid"
}

# 1. Live format: version 74 from the suffixed launchd label and the pid record. Clean report, rc 0.
fixture "$PS_WITH_AGENT" "$LC_HEADER
$LC_SHIPIT
$LC_ORCA"
pid_record 80094
orca_snapshot
versions=$(orca_live_versions)
report=$(orca_report)
rc=$?
if [ "$versions" = "74 " ] && [ "$rc" -eq 0 ] && [ -z "$report" ]; then
  ok "live format reads version 74 and gives a clean report"
else
  bad "live format reads version 74 and gives a clean report (versions=[$versions] rc=$rc report=[$report])"
fi

# 2. Live format, no launchd job: the version still comes from the pid record.
fixture "$PS_WITH_AGENT" "$LC_HEADER
$LC_SHIPIT"
orca_snapshot
versions=$(orca_live_versions)
if [ "$versions" = "74 " ]; then
  ok "pid record alone gives version 74"
else
  bad "pid record alone gives version 74 (got [$versions])"
fi

# 3. Rejection: an Orca agent runs, a leftover v73 file exists, but no live version is readable.
# The probe fails rather than calling v73 stale against an invented live version.
fixture "$PS_WITH_AGENT" "$LC_HEADER
$LC_SHIPIT"
rm -f "$SUPPORT/daemon/daemon-v74.pid"
printf '{"pid":11111}\n' >"$SUPPORT/daemon/daemon-v73.pid"
orca_snapshot
report=$(orca_report)
rc=$?
rm -f "$SUPPORT/daemon/daemon-v73.pid"
if [ "$rc" -ne 0 ] && [ "$report" = "orca_probe_error no live daemon version found in launchd or the daemon commands" ]; then
  ok "agent with no readable version returns a non-zero probe error"
else
  bad "agent with no readable version returns a non-zero probe error (rc=$rc report=[$report])"
fi

# 4. Rejection: the pid record names a process that is not running, so it is not a live version.
pid_record 99999
orca_snapshot
report=$(orca_report)
rc=$?
if [ "$rc" -ne 0 ] && [ "$report" = "orca_probe_error no live daemon version found in launchd or the daemon commands" ]; then
  ok "pid record for a dead process is not a live version"
else
  bad "pid record for a dead process is not a live version (rc=$rc report=[$report])"
fi

# 5. No Orca daemon running: nothing to compare with, so a clean report and no error.
fixture "$PS_NO_AGENT" "$LC_HEADER
$LC_SHIPIT"
pid_record 80094
orca_snapshot
report=$(orca_report)
rc=$?
if [ "$rc" -eq 0 ] && [ -z "$report" ]; then
  ok "no daemon running gives a clean report"
else
  bad "no daemon running gives a clean report (rc=$rc report=[$report])"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
