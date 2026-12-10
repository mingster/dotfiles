#!/usr/bin/env bash
# Hermetic tests for script/check-fleet-host.sh (no sudo, no real pmset/systemctl).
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
  # Hermetic ps and launchctl stubs so macOS tests never depend on host Orca daemons.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/bin/ps"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/bin/launchctl"
  chmod +x "$dir/bin/ps" "$dir/bin/launchctl"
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

# 10. macOS Orca daemon hygiene check: matching hashes + clean launchctl PASS
T_ORCA="$TMP/mac-orca-hygiene"
make_stub_env "$T_ORCA"
cp "$T_MAC/bin/pmset" "$T_ORCA/bin/pmset"
cat >"$T_ORCA/bin/ps-match" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' \
  "11320 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-aaa111/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --socket /Users/u/Library/Application Support/orca/daemon/daemon-v74.sock" \
  "91158 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-aaa111/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen /Users/u/Library/Application Support/orca/daemon/pty-host-v1.sock"
EOF
cat >"$T_ORCA/bin/ps-mismatch" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' \
  "11320 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-aaa111/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --socket /Users/u/Library/Application Support/orca/daemon/daemon-v74.sock" \
  "91158 /Users/u/Library/Application Support/orca/daemon-host/macos/terminal-host-bbb222/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen /Users/u/Library/Application Support/orca/daemon/pty-host-v1.sock"
EOF
lctl_calls="$T_ORCA/lctl.log"; : >"$lctl_calls"
cat >"$T_ORCA/bin/lctl-clean" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$lctl_calls"
printf '11320\t0\tcom.stablyai.orca.terminal.abc.v74\n'
printf -- '-\t0\tcom.stablyai.orca.terminal.abc.v74\n'
EOF
cat >"$T_ORCA/bin/lctl-stale" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$lctl_calls"
printf '11320\t0\tcom.stablyai.orca.terminal.abc.v74\n'
printf -- '-\t0\tcom.stablyai.orca.terminal.abc.v72\n'
EOF
chmod +x "$T_ORCA/bin/ps-match" "$T_ORCA/bin/ps-mismatch" "$T_ORCA/bin/lctl-clean" "$T_ORCA/bin/lctl-stale"

out="$(HOME="$T_ORCA/home" PATH="$T_ORCA/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin \
  FLEET_CHECK_PS_CMD="$T_ORCA/bin/ps-match" FLEET_CHECK_LAUNCHCTL_CMD="$T_ORCA/bin/lctl-clean" \
  bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'PASS orca-daemon: orca-terminal-host matches Orca Agents (terminal-host-aaa111)' <<<"$out"; then
  ok "macOS orca-daemon passes when hashes match and no stale launchd jobs exist"
else
  bad "macOS orca-daemon passes when hashes match (rc=$rc, out=$out)"
fi

# 11. macOS Orca daemon hygiene fails on hash mismatch with remediation
out="$(HOME="$T_ORCA/home" PATH="$T_ORCA/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin \
  FLEET_CHECK_PS_CMD="$T_ORCA/bin/ps-mismatch" FLEET_CHECK_LAUNCHCTL_CMD="$T_ORCA/bin/lctl-clean" \
  bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL orca-daemon: orca-terminal-host (terminal-host-bbb222) differs from Orca Agents (terminal-host-aaa111)' <<<"$out"; then
  ok "macOS orca-daemon fails on hash mismatch with remediation"
else
  bad "macOS orca-daemon fails on hash mismatch (rc=$rc, out=$out)"
fi

# 12. macOS Orca daemon hygiene fails on stale unloaded launchd job with remediation and stays read-only
out="$(HOME="$T_ORCA/home" PATH="$T_ORCA/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin \
  FLEET_CHECK_PS_CMD="$T_ORCA/bin/ps-match" FLEET_CHECK_LAUNCHCTL_CMD="$T_ORCA/bin/lctl-stale" \
  bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL orca-daemon: stale unloaded launchd jobs (com.stablyai.orca.terminal.abc.v72)' <<<"$out" && grep -q -- '--prune-orca-stale' <<<"$out"; then
  ok "macOS orca-daemon fails on stale unloaded launchd job with remediation"
else
  bad "macOS orca-daemon fails on stale unloaded launchd job (rc=$rc, out=$out)"
fi

if ! grep -qv '^list$' "$lctl_calls"; then
  ok "macOS orca-daemon check is strictly read-only (only calls launchctl list)"
else
  bad "macOS orca-daemon check called mutating launchctl subcommand: $(cat "$lctl_calls")"
fi

# 13. macOS Orca daemon hygiene fails when ps or launchctl fails
printf '#!/usr/bin/env bash\nexit 1\n' >"$T_ORCA/bin/cmd-fail"
chmod +x "$T_ORCA/bin/cmd-fail"

out="$(HOME="$T_ORCA/home" PATH="$T_ORCA/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin \
  FLEET_CHECK_PS_CMD="$T_ORCA/bin/cmd-fail" FLEET_CHECK_LAUNCHCTL_CMD="$T_ORCA/bin/lctl-clean" \
  bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL orca-daemon: failed to read process list' <<<"$out"; then
  ok "macOS orca-daemon fails when ps command fails"
else
  bad "macOS orca-daemon fails when ps command fails (rc=$rc, out=$out)"
fi

out="$(HOME="$T_ORCA/home" PATH="$T_ORCA/bin:/usr/bin:/bin" FLEET_CHECK_OS=Darwin \
  FLEET_CHECK_PS_CMD="$T_ORCA/bin/ps-match" FLEET_CHECK_LAUNCHCTL_CMD="$T_ORCA/bin/cmd-fail" \
  bash "$SCRIPT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'FAIL orca-daemon: failed to read launchd jobs' <<<"$out"; then
  ok "macOS orca-daemon fails when launchctl command fails"
else
  bad "macOS orca-daemon fails when launchctl command fails (rc=$rc, out=$out)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
