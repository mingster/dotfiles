#!/usr/bin/env bash
# Hermetic tests for script/check-fleet-host.sh (no sudo, no real pmset/systemctl).
# Also covers its Orca daemon check, from lib/orca-daemon.sh (#2430).
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/script/check-fleet-host.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

# The Orca daemon check never reads the real processes, launchd or Orca folders here.
mkdir -p "$TMP/safe-bin"
printf '#!/usr/bin/env bash\necho "    1     0 /sbin/launchd"\n' >"$TMP/safe-bin/ps"
printf '#!/usr/bin/env bash\necho "PID Status Label"\n' >"$TMP/safe-bin/launchctl"
chmod +x "$TMP/safe-bin"/*
export FLEET_CHECK_PS_CMD="$TMP/safe-bin/ps" FLEET_CHECK_LAUNCHCTL_CMD="$TMP/safe-bin/launchctl"
# A headless desktop model, so no result depends on the Mac that runs the tests.
printf '#!/usr/bin/env bash\necho "Mac17,4"\n' >"$TMP/safe-bin/sysctl"
printf '#!/usr/bin/env bash\necho "      Model Name: Mac mini"\n' >"$TMP/safe-bin/system_profiler"
chmod +x "$TMP/safe-bin"/*
export FLEET_CHECK_SYSCTL_CMD="$TMP/safe-bin/sysctl" FLEET_CHECK_SYSTEM_PROFILER_CMD="$TMP/safe-bin/system_profiler"
export FLEET_ORCA_SUPPORT_DIR="$TMP/orca-support" FLEET_ORCA_REMOTE_DIR="$TMP/orca-remote"

if [ ! -x "$SCRIPT" ]; then
  bad "script/check-fleet-host.sh exists and is executable"
  printf '\n%d passed, %d failed\n' "$pass" "$fail"
  exit 1
fi

# Helper: create a clean stub PATH with all required CLIs plus standard POSIX tools.
make_stub_env() {
  local dir="$1"
  mkdir -p "$dir/bin" "$dir/home/orca/workspaces" "$dir/home/.node-modules-store" "$dir/home/.config/heavy-gate"
  touch "$dir/home/orca/workspaces/.metadata_never_index"
  touch "$dir/home/.node-modules-store/.metadata_never_index"
  printf 'slots=2\n' >"$dir/home/.config/heavy-gate/slots.conf"

  local cli
  for cli in git gh jq bun node python3 orca; do
    if [ "$cli" = "python3" ]; then
      ln -sf "$(command -v python3)" "$dir/bin/python3"
    else
      printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/bin/$cli"
      chmod +x "$dir/bin/$cli"
    fi
  done
}

# 1. --help prints usage and exits 0
help_out="$(bash "$SCRIPT" --help 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q -- '--probe-tcp' <<<"$help_out"; then
  ok "--help prints usage and exits 0"
else
  bad "--help prints usage and exits 0 (rc=$rc)"
fi

# 2. Unknown flag exits 2
bash "$SCRIPT" --bogus-flag >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 2 ]; then
  ok "unknown option exits 2"
else
  bad "unknown option exits 2 (got $rc)"
fi

# 3. macOS happy path passes with stub pmset
T_MAC="$TMP/mac-pass"
make_stub_env "$T_MAC"
cat >"$T_MAC/bin/pmset" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
System-wide power settings:
Currently in use:
 standby              0
 womp                 1
 autorestart          1
 powernap             0
 displaysleep         0
 disksleep            0
 sleep                0 (sleep prevented by powerd)
 tcpkeepalive         1
 ttyskeepawake        1
OUT
EOF
chmod +x "$T_MAC/bin/pmset"

out="$(HOME="$T_MAC/home" PATH="$T_MAC/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '0 failed' <<<"$out"; then
  ok "macOS happy path passes"
else
  bad "macOS happy path passes (rc=$rc, out=$out)"
fi

# 3b. A laptop may sleep the display and omit autorestart. A desktop with the same
# settings still fails both keys. sleep and disksleep stay required on a laptop.
write_power_pmset() { # <dir> <batt: percent|none|ups> [sleep minutes] [disksleep minutes]
  local mode="$2" sleep_min="${3:-0}" disk_min="${4:-0}"
  cat >"$1/bin/pmset" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-g" ] && [ "\${2:-}" = "batt" ]; then
  case "$mode" in
    none) echo "No battery" ;;
    ups)
      echo "Now drawing from 'UPS Power'"
      echo " -CP1500 100%; charging; present: true"
      ;;
    *) echo " -InternalBattery-0 (id=1) 80%; charged; present: true" ;;
  esac
  exit 0
fi
cat <<'OUT'
Currently in use:
 womp                 1
 powernap             0
 displaysleep         10
 disksleep            ${disk_min}
 sleep                ${sleep_min}
 tcpkeepalive         1
 ttyskeepawake        1
OUT
EOF
  chmod +x "$1/bin/pmset"
}

T_LAPTOP="$TMP/mac-laptop"
make_stub_env "$T_LAPTOP"
write_power_pmset "$T_LAPTOP" percent
out="$(HOME="$T_LAPTOP/home" PATH="$T_LAPTOP/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && ! grep -q 'FAIL pmset displaysleep' <<<"$out" && ! grep -q 'FAIL pmset autorestart' <<<"$out"; then
  ok "laptop with displaysleep 10 and no autorestart passes"
else
  bad "laptop with displaysleep 10 and no autorestart passes (rc=$rc, out=$out)"
fi

out="$(HOME="$T_LAPTOP/home" PATH="$T_LAPTOP/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin FLEET_CHECK_IS_LAPTOP=0 bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL pmset displaysleep' <<<"$out" && grep -q 'FAIL pmset autorestart' <<<"$out"; then
  ok "desktop with displaysleep 10 and no autorestart fails both keys"
else
  bad "desktop with displaysleep 10 and no autorestart fails both keys (rc=$rc, out=$out)"
fi

T_LAPTOP_ENV="$TMP/mac-laptop-env"
make_stub_env "$T_LAPTOP_ENV"
write_power_pmset "$T_LAPTOP_ENV" none
out="$(HOME="$T_LAPTOP_ENV/home" PATH="$T_LAPTOP_ENV/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin FLEET_CHECK_IS_LAPTOP=1 bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && ! grep -q 'FAIL pmset displaysleep' <<<"$out" && ! grep -q 'FAIL pmset autorestart' <<<"$out"; then
  ok "FLEET_CHECK_IS_LAPTOP=1 passes displaysleep 10 with no autorestart"
else
  bad "FLEET_CHECK_IS_LAPTOP=1 passes displaysleep 10 with no autorestart (rc=$rc, out=$out)"
fi

T_LAPTOP_SLEEP="$TMP/mac-laptop-sleep"
make_stub_env "$T_LAPTOP_SLEEP"
write_power_pmset "$T_LAPTOP_SLEEP" percent 10
out="$(HOME="$T_LAPTOP_SLEEP/home" PATH="$T_LAPTOP_SLEEP/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin FLEET_CHECK_IS_LAPTOP=1 bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL pmset sleep' <<<"$out"; then
  ok "laptop still fails when sleep is not 0"
else
  bad "laptop still fails when sleep is not 0 (rc=$rc, out=$out)"
fi

T_LAPTOP_DISK="$TMP/mac-laptop-disk"
make_stub_env "$T_LAPTOP_DISK"
write_power_pmset "$T_LAPTOP_DISK" percent 0 10
out="$(HOME="$T_LAPTOP_DISK/home" PATH="$T_LAPTOP_DISK/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin FLEET_CHECK_IS_LAPTOP=1 bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL pmset disksleep' <<<"$out"; then
  ok "laptop still fails when disksleep is not 0"
else
  bad "laptop still fails when disksleep is not 0 (rc=$rc, out=$out)"
fi

T_UPS="$TMP/mac-ups"
make_stub_env "$T_UPS"
write_power_pmset "$T_UPS" ups
out="$(HOME="$T_UPS/home" PATH="$T_UPS/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL pmset displaysleep' <<<"$out" && grep -q 'FAIL pmset autorestart' <<<"$out"; then
  ok "desktop UPS charge is not a laptop and fails both keys"
else
  bad "desktop UPS charge is not a laptop and fails both keys (rc=$rc, out=$out)"
fi

# 3c. A desktop with a built-in display may sleep the display and still needs autorestart.
# A headless desktop keeps displaysleep 0.
T_IMAC="$TMP/mac-imac"
make_stub_env "$T_IMAC"
printf '#!/usr/bin/env bash\necho "iMac21,1"\n' >"$T_IMAC/bin/sysctl-imac"
printf '#!/usr/bin/env bash\necho "      Model Name: iMac"\n' >"$T_IMAC/bin/profiler-imac"
printf '#!/usr/bin/env bash\nexit 1\n' >"$T_IMAC/bin/fails"
chmod +x "$T_IMAC/bin/sysctl-imac" "$T_IMAC/bin/profiler-imac" "$T_IMAC/bin/fails"
desktop_run() { # <displaysleep, empty for unset> <autorestart> <sleep> [VAR=value]...
  local display_line=""
  [ -z "$1" ] || display_line=" displaysleep $1"
  cat >"$T_IMAC/bin/pmset" <<EOF
#!/usr/bin/env bash
if [ "\${2:-}" = batt ]; then echo "Now drawing from 'AC Power'"; exit 0; fi
cat <<'OUT'
Currently in use:
 womp                 1
 autorestart          $2
 powernap             0
$display_line
 disksleep            0
 sleep                $3
 tcpkeepalive         1
 ttyskeepawake        1
OUT
EOF
  chmod +x "$T_IMAC/bin/pmset"
  shift 3
  env HOME="$T_IMAC/home" PATH="$T_IMAC/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin "$@" bash "$SCRIPT" 2>&1
}
desktop_case() { # <name> <expected FAIL line, empty for a full pass> <desktop_run args>...
  local name="$1" want="$2" want_rc=0 out rc fails
  [ -z "$want" ] || want_rc=1
  shift 2
  out="$(desktop_run "$@")"
  rc=$?
  fails="$(grep '^FAIL' <<<"$out")"
  if [ "$fails" = "$want" ] && [ "$rc" -eq "$want_rc" ]; then
    ok "$name"
  else
    bad "$name (rc=$rc, out=$out)"
  fi
}
BUILTIN=FLEET_CHECK_HAS_BUILTIN_DISPLAY=1
HEADLESS=FLEET_CHECK_HAS_BUILTIN_DISPLAY=0
IMAC="FLEET_CHECK_SYSCTL_CMD=$T_IMAC/bin/sysctl-imac"
IMAC_NAME="FLEET_CHECK_SYSTEM_PROFILER_CMD=$T_IMAC/bin/profiler-imac"
STRICT="FAIL pmset displaysleep: expected 0, got 5"
desktop_case "built-in display override allows displaysleep 5" "" 5 1 0 "$BUILTIN"
desktop_case "iMac hw.model allows displaysleep 5" "" 5 1 0 "$IMAC"
desktop_case "iMac allows displaysleep 0" "" 0 1 0 "$IMAC"
desktop_case "iMac with a Mac hw.model is found by its model name" "" 5 1 0 "$IMAC_NAME"
desktop_case "iMac with displaysleep 5 fails only autorestart 0" "FAIL pmset autorestart: expected 1, got 0" 5 0 0 "$IMAC"
desktop_case "iMac with displaysleep 5 fails only sleep 10" "FAIL pmset sleep: expected 0, got 10" 5 1 10 "$IMAC"
desktop_case "iMac with a non-numeric displaysleep fails" "FAIL pmset displaysleep: expected a non-negative integer, got never" never 1 0 "$IMAC"
desktop_case "iMac with an unset displaysleep fails" "FAIL pmset displaysleep: expected a non-negative integer, got unset" "" 1 0 "$BUILTIN"
desktop_case "headless desktop model with displaysleep 5 fails" "$STRICT" 5 1 0
desktop_case "headless override beats an iMac model" "$STRICT" 5 1 0 "$HEADLESS" "$IMAC"
desktop_case "unreadable model stays strict" "$STRICT" 5 1 0 "FLEET_CHECK_SYSCTL_CMD=$T_IMAC/bin/fails" "FLEET_CHECK_SYSTEM_PROFILER_CMD=$T_IMAC/bin/fails"

# 4. macOS fails when pmset sleep is non-zero or powernap is 1
T_PMSET_BAD="$TMP/mac-pmset-bad"
make_stub_env "$T_PMSET_BAD"
cat >"$T_PMSET_BAD/bin/pmset" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
Currently in use:
 womp                 1
 autorestart          1
 powernap             1
 displaysleep         0
 disksleep            0
 sleep                10
 tcpkeepalive         1
 ttyskeepawake        1
OUT
EOF
chmod +x "$T_PMSET_BAD/bin/pmset"

out="$(HOME="$T_PMSET_BAD/home" PATH="$T_PMSET_BAD/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL pmset sleep' <<<"$out" && grep -q 'FAIL pmset powernap' <<<"$out"; then
  ok "macOS fails when pmset sleep=10 and powernap=1"
else
  bad "macOS fails when pmset sleep=10 and powernap=1 (rc=$rc, out=$out)"
fi

# 5. macOS fails when .metadata_never_index or slots.conf is missing
T_MISSING="$TMP/mac-missing"
make_stub_env "$T_MISSING"
cp "$T_MAC/bin/pmset" "$T_MISSING/bin/pmset"
rm -f "$T_MISSING/home/.node-modules-store/.metadata_never_index" "$T_MISSING/home/.config/heavy-gate/slots.conf"

out="$(HOME="$T_MISSING/home" PATH="$T_MISSING/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'node-modules-store' <<<"$out" && grep -q 'slots.conf' <<<"$out"; then
  ok "macOS fails when .metadata_never_index and slots.conf are missing"
else
  bad "macOS fails when .metadata_never_index and slots.conf are missing (rc=$rc, out=$out)"
fi

# 6. Missing required CLI fails
T_NOCLI="$TMP/mac-nocli"
make_stub_env "$T_NOCLI"
cp "$T_MAC/bin/pmset" "$T_NOCLI/bin/pmset"
rm -f "$T_NOCLI/bin/orca"

out="$(HOME="$T_NOCLI/home" PATH="$T_NOCLI/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL cli orca' <<<"$out"; then
  ok "missing required CLI fails"
else
  bad "missing required CLI fails (rc=$rc, out=$out)"
fi

# 7. Linux happy path passes when sleep.target and suspend.target are masked
T_LIN="$TMP/linux-pass"
make_stub_env "$T_LIN"
cat >"$T_LIN/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "is-enabled" ]; then
  echo "masked"
  exit 0
fi
exit 1
EOF
chmod +x "$T_LIN/bin/systemctl"

out="$(HOME="$T_LIN/home" PATH="$T_LIN/bin:/usr/bin:/bin" FLEET_CHECK_OS=Linux bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '0 failed' <<<"$out"; then
  ok "Linux happy path passes when sleep targets are masked"
else
  bad "Linux happy path passes when sleep targets are masked (rc=$rc, out=$out)"
fi

# 8. Linux fails when suspend.target is not masked
T_LIN_BAD="$TMP/linux-bad"
make_stub_env "$T_LIN_BAD"
cat >"$T_LIN_BAD/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "is-enabled" ] && [ "${2:-}" = "sleep.target" ]; then
  echo "masked"
  exit 0
fi
echo "static"
exit 0
EOF
chmod +x "$T_LIN_BAD/bin/systemctl"

out="$(HOME="$T_LIN_BAD/home" PATH="$T_LIN_BAD/bin:/usr/bin:/bin" FLEET_CHECK_OS=Linux bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL systemd suspend.target' <<<"$out"; then
  ok "Linux fails when suspend.target is not masked"
else
  bad "Linux fails when suspend.target is not masked (rc=$rc, out=$out)"
fi

# 9. --probe-tcp succeeds against a stub probe and fails when unreachable
T_TCP="$TMP/tcp-test"
make_stub_env "$T_TCP"
cp "$T_MAC/bin/pmset" "$T_TCP/bin/pmset"
cat >"$T_TCP/bin/fake-probe" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "127.0.0.1:4242" ] && exit 0
exit 1
EOF
chmod +x "$T_TCP/bin/fake-probe"

out="$(HOME="$T_TCP/home" PATH="$T_TCP/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin FLEET_CHECK_TCP_PROBE_CMD="$T_TCP/bin/fake-probe" bash "$SCRIPT" --probe-tcp 127.0.0.1:4242 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'PASS tcp 127.0.0.1:4242' <<<"$out"; then
  ok "--probe-tcp passes for reachable target"
else
  bad "--probe-tcp passes for reachable target (rc=$rc, out=$out)"
fi

out="$(HOME="$T_TCP/home" PATH="$T_TCP/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin FLEET_CHECK_TCP_PROBE_CMD="$T_TCP/bin/fake-probe" bash "$SCRIPT" --probe-tcp 127.0.0.1:9999 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL tcp 127.0.0.1:9999' <<<"$out"; then
  ok "--probe-tcp fails for unreachable target"
else
  bad "--probe-tcp fails for unreachable target (rc=$rc, out=$out)"
fi

# 10. Orca daemon check: PASS on a clean host, FAIL with a named reason when a reading fails
T_ORCA="$TMP/orca"
make_stub_env "$T_ORCA"
cp "$T_MAC/bin/pmset" "$T_ORCA/bin/pmset"
S="$T_ORCA/support"
D="$S/daemon-host/macos"
mkdir -p "$S/daemon" "$D/terminal-host-live" "$D/terminal-host-old"
: >"$S/daemon/daemon-v73.sock"
touch -t 202001010000 "$D/terminal-host-old"
cat >"$T_ORCA/bin/ps" <<'EOF'
#!/usr/bin/env bash
cat "$ORCA_FIX/ps"
EOF
cat >"$T_ORCA/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$ORCA_FIX/launchctl.log"
cat "$ORCA_FIX/lc"
EOF
printf '#!/usr/bin/env bash\nexit 1\n' >"$T_ORCA/bin/fails"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T_ORCA/bin/silent"
chmod +x "$T_ORCA/bin/ps" "$T_ORCA/bin/launchctl" "$T_ORCA/bin/fails" "$T_ORCA/bin/silent"
orca_fix() { # a healthy host: matched daemons, no stale job
  {
    echo "    1     0 /sbin/launchd"
    echo "  100     1 $D/terminal-host-live/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --socket $S/daemon/daemon-v74.sock"
    echo "  101   100 $D/terminal-host-live/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen x"
  } >"$T_ORCA/ps"
  printf '%s\n' 'PID Status Label' '100 0 com.stablyai.orca.terminal.abc.v74' >"$T_ORCA/lc"
  : >"$T_ORCA/launchctl.log"
}
orca_run() { # [ps cmd] [launchctl cmd]
  HOME="$T_ORCA/home" PATH="$T_ORCA/bin:/usr/bin:/bin" ORCA_FIX="$T_ORCA" FLEET_CHECK_OS=Darwin FLEET_ORCA_SUPPORT_DIR="$S" \
    FLEET_CHECK_PS_CMD="${1:-$T_ORCA/bin/ps}" FLEET_CHECK_LAUNCHCTL_CMD="${2:-$T_ORCA/bin/launchctl}" bash "$SCRIPT" 2>&1
}
orca_fix
out="$(orca_run)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^PASS orca-daemon' <<<"$out"; then
  ok "healthy Orca daemons pass"
else
  bad "healthy Orca daemons pass (rc=$rc, out=$out)"
fi

orca_fail() { # <name> <expected text> [ps cmd] [launchctl cmd]
  local out rc
  out="$(orca_run "${3:-}" "${4:-}")"
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q "^FAIL orca-daemon: .*$2" <<<"$out" && ! grep -q '^PASS orca-daemon' <<<"$out" &&
    [ -e "$S/daemon/daemon-v73.sock" ] && [ -d "$D/terminal-host-old" ] && [ -d "$D/terminal-host-live" ]; then
    ok "$1"
  else
    bad "$1 (rc=$rc, out=$out)"
  fi
}
orca_fail "F1 ps missing" "ps not found" "$T_ORCA/no-ps"
orca_fail "F2 ps exits 1" "ps failed" "$T_ORCA/bin/fails"
orca_fail "F3 ps prints nothing" "ps printed nothing" "$T_ORCA/bin/silent"
echo "  999     7 /usr/sbin/sshd" >"$T_ORCA/ps"
orca_fail "F4 ps has no PID 1 row" "no PID 1 row"
orca_fix
orca_fail "F5 launchctl missing" "launchctl not found" "" "$T_ORCA/no-launchctl"
orca_fail "F6 launchctl list fails" "launchctl list failed" "" "$T_ORCA/bin/fails"

orca_fix
echo "  500     1 $D/terminal-host-other/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen x" >>"$T_ORCA/ps"
echo "- 0 com.stablyai.orca.terminal.abc.v73" >>"$T_ORCA/lc"
orca_fail "K12 mismatch names the PID and the manual steps" "orca_daemon_mismatch terminal-host-other terminal-host-live 500.*does not clear it.*kill 500"
orca_fail "stale launchd job fails the check" "orca_stale_launchd com.stablyai.orca.terminal.abc.v73"
if [ -s "$T_ORCA/launchctl.log" ] && ! grep -qvx list "$T_ORCA/launchctl.log"; then
  ok "K12 only launchctl list is called"
else
  bad "K12 only launchctl list is called ($(cat "$T_ORCA/launchctl.log"))"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
