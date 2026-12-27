#!/usr/bin/env bash
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# Test debian/system_setup.sh: CLI flags, validation, dry-run output, safe UFW ordering,
# unattended-upgrades config, SSH audit/hardening, and regression guards.
# Never modifies host apt, UFW, SSH, or systemd state.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
script="$root/debian/system_setup.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  echo "ok   $1"
}
bad() {
  fail=$((fail + 1))
  echo "FAIL $1"
}
check() {
  local desc=$1
  shift
  if "$@"; then
    ok "$desc"
  else
    bad "$desc"
  fi
}

# Build stubbed PATH for isolated execution (no real apt-get, ufw, sshd, systemctl, curl, gh, bun).
stubs="$tmp/bin"
mkdir -p "$stubs" "$tmp/home" "$tmp/root/etc/apt/apt.conf.d" "$tmp/root/etc/apt/keyrings" \
  "$tmp/root/etc/apt/sources.list.d" "$tmp/root/etc/ssh/sshd_config.d" \
  "$tmp/root/run/systemd/system" "$tmp/root/usr/sbin"
log="$tmp/calls.log"
: >"$log"

cat >"$stubs/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"${TEST_LOG:?}"
if [ "${1:-}" = "env" ]; then
  shift
  while [ $# -gt 0 ] && [[ "$1" == *=* ]]; do
    shift
  done
fi
case "${1:-}" in
  apt-get)
    exit 0
    ;;
  ufw)
    shift
    if [ "${1:-}" = "status" ]; then
      printf '%s\n' "${STUB_UFW_STATUS:-Status: active}"
    elif [ "${1:-}" = "show" ] && [ "${2:-}" = "added" ]; then
      printf '%s\n' "${STUB_UFW_ADDED:-}"
    fi
    exit 0
    ;;
  systemctl)
    shift
    exec systemctl "$@"
    ;;
  sshd|*/sshd)
    exec "$@"
    ;;
  install)
    shift
    args=()
    while [ $# -gt 0 ]; do
      case "$1" in
        -o|-g) shift 2 ;;
        *) args+=("$1"); shift ;;
      esac
    done
    exec install "${args[@]}"
    ;;
  mkdir|tee|cp|rm|cat)
    exec "$@"
    ;;
  *)
    exec "$@"
    ;;
esac
EOF

cat >"$stubs/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >>"${TEST_LOG:?}"
exit 0
EOF

cat >"$stubs/ufw" <<'EOF'
#!/usr/bin/env bash
echo "ufw $*" >>"${TEST_LOG:?}"
if [ "${1:-}" = "status" ]; then
  printf '%s\n' "${STUB_UFW_STATUS:-Status: active}"
elif [ "${1:-}" = "show" ] && [ "${2:-}" = "added" ]; then
  printf '%s\n' "${STUB_UFW_ADDED:-}"
fi
exit 0
EOF

cat >"$stubs/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"${TEST_LOG:?}"
if [ "${1:-}" = "reload" ] && [ "${2:-}" = "ssh" ]; then
  exit "${STUB_SYSTEMCTL_RELOAD_SSH_RC:-0}"
fi
if [ "${1:-}" = "reload" ] && [ "${2:-}" = "sshd" ]; then
  exit "${STUB_SYSTEMCTL_RELOAD_SSHD_RC:-0}"
fi
if [ "${1:-}" = "is-active" ]; then
  if [ "${STUB_SSH_SOCKET_ACTIVE:-0}" = "1" ]; then
    exit 0
  fi
  exit 3
fi
exit 0
EOF

cat >"$stubs/sshd" <<'EOF'
#!/usr/bin/env bash
echo "sshd $*" >>"${TEST_LOG:?}"
if [ "${1:-}" = "-t" ]; then
  exit "${STUB_SSHD_T_RC:-0}"
fi
if [ "${1:-}" = "-T" ]; then
  printf '%s\n' "${STUB_SSHD_T_OUTPUT:-passwordauthentication no}"
  exit 0
fi
exit 0
EOF

cat >"$stubs/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"${TEST_LOG:?}"
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ] && [ $# -ge 2 ]; then
    out=$2
    shift 2
  else
    shift
  fi
done
if [ -n "$out" ]; then
  echo "#!/bin/bash" >"$out"
fi
exit 0
EOF

cat >"$stubs/dpkg" <<'EOF'
#!/usr/bin/env bash
echo "amd64"
EOF

cat >"$stubs/gh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat >"$stubs/bun" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

chmod +x "$stubs"/*

# Helper to run script with stubbed environment.
run_script() {
  env HOME="$tmp/home" PATH="$stubs:$PATH" TEST_LOG="$log" \
    DEBIAN_SETUP_ROOT="$tmp/root" bash "$script" "$@"
}

# 1. ShellCheck clean and bash shebang.
check "shellcheck -x passes" shellcheck -x "$script"
first_line=$(head -1 "$script")
check "first line is #!/bin/bash" test "$first_line" = "#!/bin/bash"

# 2. --help output.
help_out=$(run_script --help)
check "--help prints usage" grep -q '^Usage: debian/system_setup.sh' <<<"$help_out"
check "--help lists --ssh-allow" grep -q -- '--ssh-allow' <<<"$help_out"
check "--help lists --harden-ssh" grep -q -- '--harden-ssh' <<<"$help_out"
check "--help lists --skip-ufw" grep -q -- '--skip-ufw' <<<"$help_out"
check "--help lists --dry-run" grep -q -- '--dry-run' <<<"$help_out"
check "--help documents 00-hardening.conf" grep -q '00-hardening.conf' <<<"$help_out"

# 3. Default --dry-run output (also verifies no real side effects).
: >"$log"
dry_out=$(run_script --dry-run)
check "dry-run makes zero sudo/external calls" test ! -s "$log"
check "dry-run includes apt-get update" grep -q 'would run: sudo apt-get update' <<<"$dry_out"
check "dry-run includes minimal headless packages" bash -c '
  out=$1
  for pkg in git curl ca-certificates gnupg jq ripgrep fd-find zsh tmux stow rsync openssh-client python3 python3-venv unzip shellcheck ufw unattended-upgrades apt-listchanges; do
    grep -qE "apt-get install -y.*\\b${pkg}\\b" <<<"$out" || { echo "missing pkg: $pkg"; exit 1; }
  done
' _ "$dry_out"
check "dry-run clears Unattended-Upgrade::Origins-Pattern" \
  grep -qF '#clear Unattended-Upgrade::Origins-Pattern;' <<<"$dry_out"
check "dry-run configures unattended-upgrades Automatic-Reboot false" \
  grep -q 'Unattended-Upgrade::Automatic-Reboot "false"' <<<"$dry_out"
check "dry-run configures security origins" \
  grep -q 'Debian-Security' <<<"$dry_out"
check "dry-run enables apt-daily timers" \
  grep -q 'systemctl enable --now apt-daily.timer apt-daily-upgrade.timer' <<<"$dry_out"
check "dry-run runs sshd -T audit" grep -qE 'would run: sudo .*/?sshd -T' <<<"$dry_out"

# Verify UFW allow 22/tcp appears strictly before default deny and enable.
allow_line=$(grep -n 'would run: sudo ufw allow 22/tcp' <<<"$dry_out" | head -1 | cut -d: -f1)
deny_line=$(grep -n 'would run: sudo ufw default deny incoming' <<<"$dry_out" | head -1 | cut -d: -f1)
enable_line=$(grep -n 'would run: sudo ufw --force enable' <<<"$dry_out" | head -1 | cut -d: -f1)
if [ -n "$allow_line" ] && [ -n "$deny_line" ] && [ -n "$enable_line" ] \
  && [ "$allow_line" -lt "$deny_line" ] && [ "$deny_line" -lt "$enable_line" ]; then
  ok "UFW allow 22/tcp precedes default deny and --force enable"
else
  bad "UFW ordering wrong: allow=$allow_line deny=$deny_line enable=$enable_line"
fi

# 4. --dry-run with missing gh and missing bun (isolated PATH excluding host gh/bun).
stubs_nogh="$tmp/bin-nogh"
mkdir -p "$stubs_nogh"
for b in sudo apt-get ufw systemctl sshd curl dpkg; do
  cp -p "$stubs/$b" "$stubs_nogh/$b"
done
for dir in /usr/bin /bin; do
  [ -d "$dir" ] || continue
  for tool in "$dir"/*; do
    [ -x "$tool" ] || continue
    base=$(basename "$tool")
    case "$base" in
      gh | bun) continue ;;
    esac
    [ -e "$stubs_nogh/$base" ] || ln -s "$tool" "$stubs_nogh/$base"
  done
done
dry_nogh=$(env HOME="$tmp/home-empty" PATH="$stubs_nogh" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" bash "$script" --dry-run)
check "dry-run installs gh from official repo when missing" \
  grep -q 'https://cli.github.com/packages stable main' <<<"$dry_nogh"
check "dry-run installs bun when missing" \
  grep -q 'https://bun.sh/install' <<<"$dry_nogh"

# 5. --ssh-allow scopes UFW rules, keeps allow-before-deny ordering, and deletes broad rules AFTER scoped adds.
allow_out=$(run_script --dry-run --ssh-allow '203.0.113.10,10.0.0.0/8,2001:db8::/32')
check "--ssh-allow adds IPv4 host rule" \
  grep -q 'would run: sudo ufw allow from 203.0.113.10 to any port 22 proto tcp' <<<"$allow_out"
check "--ssh-allow adds IPv4 CIDR rule" \
  grep -q 'would run: sudo ufw allow from 10.0.0.0/8 to any port 22 proto tcp' <<<"$allow_out"
check "--ssh-allow adds IPv6 CIDR rule" \
  grep -q 'would run: sudo ufw allow from 2001:db8::/32 to any port 22 proto tcp' <<<"$allow_out"
check "--ssh-allow omits broad 22/tcp add rule" \
  bash -c '! grep -q "ufw allow 22/tcp" <<<"$1"' _ "$allow_out"
check "--ssh-allow deletes broad 22/tcp rule" \
  grep -q 'would run: sudo ufw --force delete allow 22/tcp' <<<"$allow_out"
check "--ssh-allow deletes broad 22 rule" \
  grep -q 'would run: sudo ufw --force delete allow 22$' <<<"$allow_out"
check "--ssh-allow deletes broad OpenSSH rule" \
  grep -q 'would run: sudo ufw --force delete allow OpenSSH' <<<"$allow_out"
last_allow=$(grep -n 'would run: sudo ufw allow from ' <<<"$allow_out" | tail -1 | cut -d: -f1)
first_delete=$(grep -n 'would run: sudo ufw --force delete allow ' <<<"$allow_out" | head -1 | cut -d: -f1)
deny_allow=$(grep -n 'would run: sudo ufw default deny incoming' <<<"$allow_out" | head -1 | cut -d: -f1)
if [ -n "$last_allow" ] && [ -n "$first_delete" ] && [ -n "$deny_allow" ] \
  && [ "$last_allow" -lt "$first_delete" ] && [ "$first_delete" -lt "$deny_allow" ]; then
  ok "--ssh-allow adds scoped rules, then deletes broad rules, then denies incoming"
else
  bad "--ssh-allow ordering wrong: last_allow=$last_allow first_delete=$first_delete deny=$deny_allow"
fi

# 5b. No --ssh-allow on host with existing scoped 22/tcp rules keeps them without re-adding broad 22/tcp.
: >"$log"
scoped_status=$'Status: active\n\nTo                         Action      From\n--                         ------      ----\n22/tcp                     ALLOW       203.0.113.10'
keep_out=$(env HOME="$tmp/home" PATH="$stubs:$PATH" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" STUB_UFW_STATUS="$scoped_status" \
  bash "$script")
check "existing scoped SSH rules prevent re-adding broad 22/tcp" \
  bash -c '! grep -q "ufw allow 22/tcp" "$1"' _ "$log"
check "existing scoped SSH rules print keep message" \
  grep -q 'Keeping existing scoped SSH allow rules' <<<"$keep_out"

# 6. --skip-ufw omits all UFW rules.
skip_out=$(run_script --dry-run --skip-ufw)
check "--skip-ufw skips ufw commands" \
  bash -c '! grep -q "would run: sudo ufw " <<<"$1"' _ "$skip_out"

# 7. --harden-ssh dry-run output.
harden_dry=$(run_script --dry-run --harden-ssh)
check "--harden-ssh dry-run targets 00-hardening.conf" \
  grep -q '/etc/ssh/sshd_config.d/00-hardening.conf' <<<"$harden_dry"
check "--harden-ssh dry-run does not mention 99-hardening.conf" \
  bash -c '! grep -q "99-hardening.conf" <<<"$1"' _ "$harden_dry"
check "--harden-ssh dry-run sets PasswordAuthentication no" \
  grep -q 'PasswordAuthentication no' <<<"$harden_dry"
check "--harden-ssh dry-run sets KbdInteractiveAuthentication no" \
  grep -q 'KbdInteractiveAuthentication no' <<<"$harden_dry"
check "--harden-ssh dry-run validates with sshd -t before reload" \
  bash -c '
    t=$(grep -nE "would run: sudo .*/?sshd -t" <<<"$1" | head -1 | cut -d: -f1)
    r=$(grep -n "would run: sudo systemctl reload ssh" <<<"$1" | head -1 | cut -d: -f1)
    [ -n "$t" ] && [ -n "$r" ] && [ "$t" -lt "$r" ]
  ' _ "$harden_dry"

# 8. Negative-path CLI rejection (exit 2, stderr error, zero state changes).
assert_reject_2() {
  local desc=$1
  shift
  : >"$log"
  local rc=0 stderr_out
  stderr_out=$(run_script "$@" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 2 ] && [ -n "$stderr_out" ] && [ ! -s "$log" ]; then
    ok "$desc"
  else
    bad "$desc (rc=$rc stderr='$stderr_out' log='$(cat "$log")')"
  fi
}

assert_reject_2 "rejects unknown flag" --bogus-flag
assert_reject_2 "rejects --skip-ufw combined with --ssh-allow" --skip-ufw --ssh-allow "10.0.0.1"
assert_reject_2 "rejects missing --ssh-allow argument" --ssh-allow
assert_reject_2 "rejects empty --ssh-allow value" --ssh-allow ""
assert_reject_2 "rejects trailing comma in --ssh-allow" --ssh-allow "10.0.0.1,"
assert_reject_2 "rejects leading comma in --ssh-allow" --ssh-allow ",10.0.0.1"
assert_reject_2 "rejects double comma in --ssh-allow" --ssh-allow "10.0.0.1,,10.0.0.2"
assert_reject_2 "rejects out-of-range IPv4 octet" --ssh-allow "999.0.0.1"
assert_reject_2 "rejects invalid IPv4 CIDR prefix" --ssh-allow "10.0.0.1/33"
assert_reject_2 "rejects invalid IPv6 CIDR prefix" --ssh-allow "2001:db8::/129"
assert_reject_2 "rejects hostname in --ssh-allow" --ssh-allow "example.com"
assert_reject_2 "rejects bare integer in --ssh-allow" --ssh-allow "12345"
assert_reject_2 "rejects shell metacharacters in --ssh-allow" --ssh-allow "10.0.0.1;id"
assert_reject_2 "rejects leading zero octet in --ssh-allow" --ssh-allow "010.0.0.1"
assert_reject_2 "rejects newline in --ssh-allow" --ssh-allow $'10.0.0.1\n10.0.0.2'
assert_reject_2 "rejects --ssh-allow consuming next flag" --ssh-allow --dry-run

# 9. Real isolated config generation (Ubuntu vs Debian) + SSH audit warning.
printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$tmp/root/etc/os-release"
: >"$log"
audit_err=$(env HOME="$tmp/home" PATH="$stubs:$PATH" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" STUB_SSHD_T_OUTPUT="passwordauthentication yes" \
  bash "$script" 2>&1 >/dev/null)
check "warns when sshd -T reports passwordauthentication yes" \
  grep -q 'WARNING: effective sshd config allows PasswordAuthentication yes' <<<"$audit_err"
check "warning mentions 50-cloud-init.conf" \
  grep -q '50-cloud-init.conf' <<<"$audit_err"
check "ubuntu unattended-upgrades clears Origins-Pattern" \
  grep -qF '#clear Unattended-Upgrade::Origins-Pattern;' "$tmp/root/etc/apt/apt.conf.d/52unattended-upgrades-local"
check "ubuntu unattended-upgrades clears Allowed-Origins" \
  grep -qF '#clear Unattended-Upgrade::Allowed-Origins;' "$tmp/root/etc/apt/apt.conf.d/52unattended-upgrades-local"
# shellcheck disable=SC2016
check "ubuntu unattended-upgrades uses security Allowed-Origins" \
  grep -qF '${distro_id}:${distro_codename}-security' "$tmp/root/etc/apt/apt.conf.d/52unattended-upgrades-local"
check "ubuntu unattended-upgrades disables automatic reboot" \
  grep -q 'Unattended-Upgrade::Automatic-Reboot "false"' "$tmp/root/etc/apt/apt.conf.d/52unattended-upgrades-local"
check "20auto-upgrades enables periodic unattended upgrade" \
  grep -q 'APT::Periodic::Unattended-Upgrade "1"' "$tmp/root/etc/apt/apt.conf.d/20auto-upgrades"
check "enables apt-daily timers when systemd present" \
  grep -q 'sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer' "$log"

printf 'ID=debian\nVERSION_ID="12"\n' >"$tmp/root/etc/os-release"
: >"$log"
run_script --harden-ssh >/dev/null 2>&1
check "debian unattended-upgrades clears Origins-Pattern" \
  grep -qF '#clear Unattended-Upgrade::Origins-Pattern;' "$tmp/root/etc/apt/apt.conf.d/52unattended-upgrades-local"
check "debian unattended-upgrades uses Debian-Security origin" \
  grep -q 'Debian-Security' "$tmp/root/etc/apt/apt.conf.d/52unattended-upgrades-local"
check "--harden-ssh writes 00-hardening.conf" \
  grep -q 'PasswordAuthentication no' "$tmp/root/etc/ssh/sshd_config.d/00-hardening.conf"
check "--harden-ssh reloads ssh after passing sshd -t" \
  grep -q 'sudo systemctl reload ssh' "$log"

# 9b. sshd only in fake /usr/sbin outside PATH is still found for audit and --harden-ssh.
stubs_nosshd="$tmp/bin-nosshd"
mkdir -p "$stubs_nosshd"
for b in sudo apt-get ufw systemctl curl dpkg gh bun; do
  cp -p "$stubs/$b" "$stubs_nosshd/$b"
done
cp -p "$stubs/sshd" "$tmp/root/usr/sbin/sshd"
: >"$log"
sbin_err=$(env HOME="$tmp/home" PATH="$stubs_nosshd:/usr/bin:/bin" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" STUB_SSHD_T_OUTPUT="passwordauthentication yes" \
  bash "$script" --harden-ssh 2>&1 >/dev/null)
check "finds sshd in fake /usr/sbin outside PATH for audit" \
  grep -q 'WARNING: effective sshd config allows PasswordAuthentication yes' <<<"$sbin_err"
check "uses full /usr/sbin/sshd path for sshd -t" \
  grep -q "sudo $tmp/root/usr/sbin/sshd -t" "$log"
check "uses full /usr/sbin/sshd path for sshd -T" \
  grep -q "sudo $tmp/root/usr/sbin/sshd -T" "$log"

# 9c. Ubuntu 24.04 socket-activated ssh reload fallback.
: >"$log"
env HOME="$tmp/home" PATH="$stubs:$PATH" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" \
  STUB_SYSTEMCTL_RELOAD_SSH_RC=1 \
  STUB_SYSTEMCTL_RELOAD_SSHD_RC=1 \
  STUB_SSH_SOCKET_ACTIVE=1 \
  bash "$script" --harden-ssh >/dev/null 2>&1
check "socket-activated ssh falls back to try-reload-or-restart" \
  grep -q 'sudo systemctl try-reload-or-restart ssh.socket ssh' "$log"

# 10. sshd -t failure removes newly created 00-hardening.conf and refuses to reload sshd.
rm -f "$tmp/root/etc/ssh/sshd_config.d/00-hardening.conf"
: >"$log"
harden_fail_rc=0
harden_fail_err=$(env HOME="$tmp/home" PATH="$stubs:$PATH" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" STUB_SSHD_T_RC=1 \
  bash "$script" --harden-ssh 2>&1 >/dev/null) || harden_fail_rc=$?
check "sshd -t failure exits non-zero" test "$harden_fail_rc" -ne 0
check "sshd -t failure prints refusal error" grep -q 'refused to reload sshd' <<<"$harden_fail_err"
check "sshd -t failure does not reload ssh" bash -c '! grep -q "systemctl reload" "$1"' _ "$log"
check "sshd -t failure removes invalid 00-hardening.conf" test ! -e "$tmp/root/etc/ssh/sshd_config.d/00-hardening.conf"

# 10b. sshd -t failure restores pre-existing 00-hardening.conf with root ownership via install.
printf '# original hardening\nAllowUsers ops\n' >"$tmp/root/etc/ssh/sshd_config.d/00-hardening.conf"
: >"$log"
restore_rc=0
env HOME="$tmp/home" PATH="$stubs:$PATH" TEST_LOG="$log" \
  DEBIAN_SETUP_ROOT="$tmp/root" STUB_SSHD_T_RC=1 \
  bash "$script" --harden-ssh >/dev/null 2>&1 || restore_rc=$?
check "sshd -t failure with pre-existing file exits non-zero" test "$restore_rc" -ne 0
check "sshd -t failure restores pre-existing contents" \
  grep -q 'AllowUsers ops' "$tmp/root/etc/ssh/sshd_config.d/00-hardening.conf"
check "sshd -t failure restores with sudo install -m 0644 -o root -g root" \
  grep -q "sudo install -m 0644 -o root -g root .* $tmp/root/etc/ssh/sshd_config.d/00-hardening.conf" "$log"
check "sshd -t failure with pre-existing file does not reload ssh" \
  bash -c '! grep -q "systemctl reload" "$1"' _ "$log"

# 11. Absence of systemd skips timer enablement cleanly.
rm -rf "$tmp/root/run/systemd/system"
: >"$log"
nosysd_out=$(run_script --skip-ufw)
check "no systemd skips apt-daily timer enablement" \
  grep -q 'systemd not detected, skipping apt-daily timer enablement' <<<"$nosysd_out"
check "no systemd never calls systemctl enable" \
  bash -c '! grep -q "systemctl enable" "$1"' _ "$log"

# 12. Regression guards: no desktop, apt-key, stale install_deb, VNC 5900, RTMP 1935, or KVM UFW skip.
for banned in apt-key 'install_deb/' '5900' '1935' xorg gsettings papirus focal \
  chromium libreoffice inkscape github-desktop browsh passmenu qemu-kvm virt-manager \
  nerd-fonts phinger ubuntu-advantage systemd-detect-virt 'config/index.theme' '99-hardening.conf'; do
  check "script omits banned token: $banned" bash -c '! grep -qF -- "$1" "$2"' _ "$banned" "$script"
done

# 13. Obsolete files deleted.
for gone in debian/dev_setup.sh debian/aleph_setup.sh debian/install_mega.sh debian/launch.sh \
  debian/pi-os-upgrade.sh debian/index.theme debian/wallpaper/wallpaper.png debian/wallpaper/wallpaper.svg; do
  check "obsolete file removed: $gone" test ! -e "$root/$gone"
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
