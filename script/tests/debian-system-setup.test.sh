#!/usr/bin/env bash
# Tests for headless debian/system_setup.sh (#3095).
# All package, firewall, service, sshd, dpkg, curl, shell, and config-dir calls
# are stubbed or redirected into a temp directory so running even as root has
# zero host side effects and makes zero network requests.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd -P)"
SCRIPT="$ROOT/debian/system_setup.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1: $2" >&2; fails=1; }

assert_contains() {
  local label=$1 haystack=$2 needle=$3
  if grep -qF -- "$needle" <<<"$haystack"; then
    pass "$label"
  else
    fail "$label" "missing '$needle' in output"
  fi
}

assert_not_contains() {
  local label=$1 haystack=$2 needle=$3
  if grep -qiF -- "$needle" <<<"$haystack"; then
    fail "$label" "unexpectedly found '$needle'"
  else
    pass "$label"
  fi
}

assert_not_contains_exact() {
  local label=$1 haystack=$2 needle=$3
  if grep -qF -- "$needle" <<<"$haystack"; then
    fail "$label" "unexpectedly found '$needle'"
  else
    pass "$label"
  fi
}

assert_not_token() {
  local label=$1 haystack=$2 token=$3
  if grep -qE "(^|[[:space:]])${token}([[:space:]]|\$)" <<<"$haystack"; then
    fail "$label" "unexpectedly found package token '$token'"
  else
    pass "$label"
  fi
}

assert_before() {
  local label=$1 text=$2 first=$3 second=$4 l1 l2
  l1=$(grep -nF -- "$first" <<<"$text" | head -n1 | cut -d: -f1 || true)
  l2=$(grep -nF -- "$second" <<<"$text" | head -n1 | cut -d: -f1 || true)
  if [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ]; then
    pass "$label"
  else
    fail "$label" "expected '$first' (line ${l1:-none}) before '$second' (line ${l2:-none})"
  fi
}

assert_has_line() {
  local label=$1 haystack=$2 line=$3
  if grep -qxF -- "$line" <<<"$haystack"; then
    pass "$label"
  else
    fail "$label" "missing exact line '$line'"
  fi
}

assert_line_before() {
  local label=$1 text=$2 first=$3 second=$4 l1 l2
  l1=$(grep -nxF -- "$first" <<<"$text" | head -n1 | cut -d: -f1 || true)
  l2=$(grep -nxF -- "$second" <<<"$text" | head -n1 | cut -d: -f1 || true)
  if [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ]; then
    pass "$label"
  else
    fail "$label" "expected exact line '$first' (line ${l1:-none}) before '$second' (line ${l2:-none})"
  fi
}

# Build stub bin directory, fake dotfiles root, and isolated config paths.
STUB_BIN="$TMP/bin"
FAKE_ROOT="$TMP/repo"
FAKE_HOME="$TMP/home"
HARDEN_DIR="$TMP/sshd_config.d"
CONF_FILE="$HARDEN_DIR/00-hardening.conf"
APT_CONF_DIR="$TMP/apt.conf.d"
APT_KEYRING_DIR="$TMP/keyrings"
APT_SOURCES_DIR="$TMP/sources.list.d"
SYSTEMD_RUN_DIR="$TMP/run/systemd/system"
FAKE_SHELLS="$TMP/shells"
LOG="$TMP/calls.log"
BACKUP_TMP="$TMP/tmpdir"
mkdir -p \
  "$STUB_BIN" \
  "$FAKE_ROOT/script" \
  "$FAKE_ROOT/.config/tmux" \
  "$FAKE_HOME" \
  "$HARDEN_DIR" \
  "$APT_CONF_DIR" \
  "$APT_KEYRING_DIR" \
  "$APT_SOURCES_DIR" \
  "$SYSTEMD_RUN_DIR" \
  "$BACKUP_TMP"
printf '/bin/bash\n' > "$FAKE_SHELLS"
: > "$LOG"

ssh-keygen -q -t ed25519 -N "" -f "$TMP/test_id_ed25519"
TEST_VALID_PUBKEY="$(cat "$TMP/test_id_ed25519.pub")"
TEST_PRIVATE_KEY="$(cat "$TMP/test_id_ed25519")"

cat > "$FAKE_ROOT/script/install_asdf.sh" <<'EOF'
#!/bin/sh
echo "stub install_asdf"
EOF
cat > "$FAKE_ROOT/script/install_node.sh" <<'EOF'
#!/bin/sh
echo "stub install_node"
EOF

# Stubs for every privileged or external command.
cat > "$STUB_BIN/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "${TEST_SUDO_WRAP:+sudo }apt-get $*" >> "$TEST_LOG"
exit 0
EOF

cat > "$STUB_BIN/dpkg" <<'EOF'
#!/usr/bin/env bash
echo "dpkg $*" >> "$TEST_LOG"
if [ "${1:-}" = "--print-architecture" ]; then
  echo "amd64"
fi
exit 0
EOF

cat > "$STUB_BIN/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TEST_LOG"
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ] && [ $# -ge 2 ]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
if [ -n "$out" ]; then
  printf 'fake-keyring\n' > "$out"
fi
exit 0
EOF

cat > "$STUB_BIN/bun" <<'EOF'
#!/usr/bin/env bash
echo "bun $*" >> "$TEST_LOG"
exit 0
EOF

cat > "$STUB_BIN/ufw" <<'EOF'
#!/usr/bin/env bash
echo "${TEST_SUDO_WRAP:+sudo }ufw $*" >> "$TEST_LOG"
if [ "${1:-}" = "status" ]; then
  printf '%s\n' "${TEST_UFW_STATUS:-Status: inactive}"
fi
exit 0
EOF

cat > "$STUB_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "${TEST_SUDO_WRAP:+sudo }systemctl $*" >> "$TEST_LOG"
if [ "${1:-}" = "reload" ] && [ "${2:-}" = "ssh" ] && [ "${TEST_SSH_UNIT_MISSING:-0}" -eq 1 ]; then
  exit 5
fi
exit 0
EOF

cat > "$STUB_BIN/sshd" <<'EOF'
#!/usr/bin/env bash
echo "${TEST_SUDO_WRAP:+sudo }sshd $*" >> "$TEST_LOG"
if [ "${1:-}" = "-T" ]; then
  if [ -n "${TEST_SSHD_T_AFTER:-}" ] && [ -f "$TEST_CONF_FILE" ]; then
    printf '%s\n' "$TEST_SSHD_T_AFTER"
  else
    printf '%s\n' "${TEST_SSHD_T:-passwordauthentication yes}"
  fi
  exit 0
fi
if [ "${1:-}" = "-t" ]; then
  exit "${TEST_SSHD_T_RC:-0}"
fi
exit 0
EOF

cat > "$STUB_BIN/chsh" <<'EOF'
#!/usr/bin/env bash
echo "chsh $*" >> "$TEST_LOG"
exit 0
EOF

cat > "$STUB_BIN/systemd-detect-virt" <<'EOF'
#!/usr/bin/env bash
echo kvm
EOF

# sudo stub delegates command stubs and restricts file operations strictly to $TEST_TMP.
cat > "$STUB_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-}"
base="$(basename "$cmd")"
shift || true
if [ "$base" = "env" ]; then
  while [ $# -gt 0 ]; do
    case "$1" in
      *=*) shift ;;
      *) break ;;
    esac
  done
  cmd="${1:-}"
  base="$(basename "$cmd")"
  shift || true
fi
case "$base" in
  apt-get|ufw|systemctl|sshd)
    TEST_SUDO_WRAP=1 exec "$TEST_STUB_BIN/$base" "$@"
    ;;
  mkdir|cp|rm|chmod|tee)
    for arg in "$@"; do
      case "$arg" in
        -*) continue ;;
        [0-7][0-7][0-7][0-7]|go+r|u+x) continue ;;
        "$TEST_TMP"/*|"$TEST_TMP") continue ;;
        *)
          echo "sudo stub refused path outside TEST_TMP: $arg" >&2
          exit 99
          ;;
      esac
    done
    echo "sudo $base $*" >> "$TEST_LOG"
    if [ -x "/usr/bin/$base" ]; then
      exec "/usr/bin/$base" "$@"
    else
      exec "/bin/$base" "$@"
    fi
    ;;
  *)
    echo "sudo $cmd $*" >> "$TEST_LOG"
    exit 99
    ;;
esac
EOF

chmod +x "$STUB_BIN/"*

# Build an isolated view of /usr/bin:/bin without gh or bun so tests are
# deterministic on hosts where /usr/bin/gh is preinstalled (such as CI runners).
SYS_BIN="$TMP/sysbin"
mkdir -p "$SYS_BIN"
for dir in /usr/bin /bin; do
  [ -d "$dir" ] || continue
  for entry in "$dir"/*; do
    [ -e "$entry" ] || continue
    name="$(basename "$entry")"
    case "$name" in
      gh|bun) continue ;;
    esac
    [ -e "$SYS_BIN/$name" ] || ln -sfn "$entry" "$SYS_BIN/$name"
  done
done

run_setup() {
  : > "$LOG"
  if [ "${KEEP_CONF:-0}" -ne 1 ]; then
    rm -f "$CONF_FILE"
  fi
  rm -rf "$APT_CONF_DIR" "$APT_KEYRING_DIR" "$APT_SOURCES_DIR"
  mkdir -p "$APT_CONF_DIR" "$APT_KEYRING_DIR" "$APT_SOURCES_DIR"
  if [ "${TEST_NO_SYSTEMD:-0}" -eq 1 ]; then
    rm -rf "$SYSTEMD_RUN_DIR"
  else
    mkdir -p "$SYSTEMD_RUN_DIR"
  fi
  find "$BACKUP_TMP" -mindepth 1 -delete
  rm -rf "$FAKE_HOME/.ssh"
  if [ "${TEST_WITH_VALID_KEY:-0}" -eq 1 ]; then
    mkdir -p "$FAKE_HOME/.ssh"
    printf '%s\n' "$TEST_VALID_PUBKEY" > "$FAKE_HOME/.ssh/authorized_keys"
  elif [ "${TEST_WRITE_AUTH_KEYS:-0}" -eq 1 ]; then
    mkdir -p "$FAKE_HOME/.ssh"
    printf '%s' "${TEST_AUTH_KEYS_CONTENT:-}" > "$FAKE_HOME/.ssh/authorized_keys"
  fi
  printf '/bin/bash\n' > "$FAKE_SHELLS"
  local stub_dir="$STUB_BIN"
  if [ "${TEST_OMIT_BUN:-0}" -eq 1 ]; then
    mkdir -p "$TMP/nobun"
    for f in "$STUB_BIN"/*; do
      [ "$(basename "$f")" = "bun" ] && continue
      ln -sfn "$f" "$TMP/nobun/$(basename "$f")"
    done
    stub_dir="$TMP/nobun"
  fi
  if [ "${TEST_HAS_GH:-0}" -eq 1 ]; then
    mkdir -p "$TMP/withgh"
    for f in "$stub_dir"/*; do
      ln -sfn "$f" "$TMP/withgh/$(basename "$f")"
    done
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/withgh/gh"
    chmod +x "$TMP/withgh/gh"
    stub_dir="$TMP/withgh"
  fi
  local use_path="$stub_dir:$SYS_BIN"
  HOME="$FAKE_HOME" \
  SUDO_USER="" \
  SHELL="/bin/bash" \
  TMPDIR="$BACKUP_TMP" \
  DOTFILES_ROOT="$FAKE_ROOT" \
  SSHD_HARDENING_DIR="$HARDEN_DIR" \
  APT_CONF_DIR="$APT_CONF_DIR" \
  APT_KEYRING_DIR="$APT_KEYRING_DIR" \
  APT_SOURCES_DIR="$APT_SOURCES_DIR" \
  SYSTEMD_RUN_DIR="$SYSTEMD_RUN_DIR" \
  ETC_SHELLS="$FAKE_SHELLS" \
  PATH="$use_path" \
  TEST_TMP="$TMP" \
  TEST_STUB_BIN="$STUB_BIN" \
  TEST_LOG="$LOG" \
  TEST_CONF_FILE="$CONF_FILE" \
  bash "$SCRIPT" "$@"
}

# 1. --help
out=$(run_setup --help 2>&1)
rc=$?
[ "$rc" -eq 0 ] && pass "--help exits 0" || fail "--help exits 0" "got $rc"
assert_contains "--help mentions --ssh-allow" "$out" "--ssh-allow"
assert_contains "--help mentions --harden-ssh" "$out" "--harden-ssh"
assert_contains "--help mentions --skip-ufw" "$out" "--skip-ufw"
assert_contains "--help mentions --dry-run" "$out" "--dry-run"
assert_contains "--help mentions 00-hardening.conf" "$out" "00-hardening.conf"
[ ! -s "$LOG" ] && pass "--help makes no stub calls" || fail "--help makes no stub calls" "$(cat "$LOG")"

# 2. --dry-run (default)
out=$(TEST_OMIT_BUN=1 run_setup --dry-run 2>&1)
rc=$?
[ "$rc" -eq 0 ] && pass "--dry-run exits 0" || fail "--dry-run exits 0" "got $rc: $out"
[ ! -s "$LOG" ] && pass "--dry-run makes no privileged calls" || fail "--dry-run makes no privileged calls" "$(cat "$LOG")"
assert_contains "--dry-run runs apt-get update" "$out" "sudo apt-get update"
assert_contains "--dry-run uses DEBIAN_FRONTEND=noninteractive apt-get install -y" "$out" "DEBIAN_FRONTEND=noninteractive apt-get install -y"
for pkg in git curl ca-certificates gnupg jq ripgrep fd-find zsh tmux stow rsync openssh-client python3 python3-venv unzip shellcheck ufw unattended-upgrades apt-listchanges; do
  assert_contains "--dry-run includes $pkg" "$out" " $pkg"
done
assert_contains "--dry-run installs gh via official apt repo" "$out" "githubcli-archive-keyring.gpg"
assert_contains "--dry-run configures 20auto-upgrades" "$out" "20auto-upgrades"
assert_contains "--dry-run configures 52unattended-upgrades-local" "$out" "52unattended-upgrades-local"
assert_contains "--dry-run sets Automatic-Reboot false" "$out" 'Unattended-Upgrade::Automatic-Reboot "false";'
assert_contains "--dry-run skips enabling apt timers" "$out" "skip enabling apt-daily timers under --dry-run"
assert_before "--dry-run ufw allow 22/tcp before default deny" "$out" "sudo ufw allow 22/tcp" "sudo ufw default deny incoming"
assert_before "--dry-run ufw default deny before enable" "$out" "sudo ufw default deny incoming" "sudo ufw --force enable"
assert_before "--dry-run ufw enable before systemctl enable ufw" "$out" "sudo ufw --force enable" "sudo systemctl enable ufw"
assert_contains "--dry-run runs install_asdf.sh" "$out" "script/install_asdf.sh"
assert_contains "--dry-run runs install_node.sh" "$out" "script/install_node.sh"
assert_contains "--dry-run mentions bun install when missing" "$out" "would install bun if missing"
assert_contains "--dry-run audits sshd -T" "$out" "sudo sshd -T"

# Regression checks against desktop bloat, stale paths, apt-key, focal PPA, and unsafe ports.
src=$(cat "$SCRIPT")
pkg_block=$(awk '/^PACKAGES=\(/{flag=1; next} /^\)/{flag=0} flag' "$SCRIPT")
apt_line=$(grep -F "DEBIAN_FRONTEND=noninteractive apt-get install -y" <<<"$out" | head -n1 || true)
assert_not_token "PACKAGES omits lf" "$pkg_block" "lf"
assert_not_token "apt-get dry-run omits lf" "$apt_line" "lf"
for bad in \
  xorg chromium firefox kdiff3 kitty fastfetch micro libreoffice mpv inkscape \
  gsettings papirus apt-key focal shiftkey github-desktop browsh passmenu \
  phinger-cursors nerd-fonts Hack.zip install_deb/ "config/index.theme" \
  ubuntu-advantage ubuntu-pro-client software-properties-common \
  qemu-kvm virt-manager install_java_dev install_zed setup-cursor \
  link-cursor-user 5900 1935 "allow 80" "allow 443" syncthing \
  systemd-detect-virt 99-hardening.conf; do
  assert_not_contains "source omits $bad" "$src" "$bad"
  assert_not_contains "dry-run omits $bad" "$out" "$bad"
done

# 3. --dry-run --ssh-allow (repeated flags accumulate; scoped before delete)
out=$(run_setup --dry-run --ssh-allow 10.0.0.1 --ssh-allow 192.168.1.0/24,2001:db8::/32 2>&1)
assert_contains "--ssh-allow allows 10.0.0.1" "$out" "sudo ufw allow from 10.0.0.1 to any port 22 proto tcp"
assert_contains "--ssh-allow allows 192.168.1.0/24" "$out" "sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp"
assert_contains "--ssh-allow allows 2001:db8::/32" "$out" "sudo ufw allow from 2001:db8::/32 to any port 22 proto tcp"
assert_not_contains "--ssh-allow omits ufw allow 22/tcp" "$out" "sudo ufw allow 22/tcp"
assert_before "--ssh-allow adds scoped rules before delete allow 22/tcp" "$out" "sudo ufw allow from 2001:db8::/32 to any port 22 proto tcp" "sudo ufw delete allow 22/tcp"
assert_before "--ssh-allow deletes broad 22 before default deny" "$out" "sudo ufw delete allow 22" "sudo ufw default deny incoming"
assert_before "--ssh-allow deletes OpenSSH before default deny" "$out" "sudo ufw delete allow OpenSSH" "sudo ufw default deny incoming"
assert_before "--ssh-allow adds scoped rules before delete limit 22/tcp" "$out" "sudo ufw allow from 2001:db8::/32 to any port 22 proto tcp" "sudo ufw delete limit 22/tcp"
assert_line_before "--ssh-allow deletes broad limit 22 before default deny" "$out" "would run: sudo ufw delete limit 22" "would run: sudo ufw default deny incoming"
assert_before "--ssh-allow deletes broad limit OpenSSH before default deny" "$out" "sudo ufw delete limit OpenSSH" "sudo ufw default deny incoming"
assert_before "--ssh-allow default deny before enable" "$out" "sudo ufw default deny incoming" "sudo ufw --force enable"

# 4. --dry-run --harden-ssh
out=$(run_setup --dry-run --ssh-allow=10.20.30.40/32 --harden-ssh 2>&1)
assert_before "--harden-ssh dry-run checks authorized_keys before writing 00-hardening.conf" "$out" "authorized_keys" "would write: $CONF_FILE"
assert_contains "--harden-ssh dry-run writes 00-hardening.conf" "$out" "00-hardening.conf"
assert_contains "--harden-ssh dry-run sets PasswordAuthentication no" "$out" "PasswordAuthentication no"
assert_contains "--harden-ssh dry-run sets KbdInteractiveAuthentication no" "$out" "KbdInteractiveAuthentication no"
assert_before "--harden-ssh dry-run runs sshd -t before reload" "$out" "sudo sshd -t" "sudo systemctl reload ssh"
assert_before "--harden-ssh dry-run reloads before post-check sshd -T" "$out" "sudo systemctl reload ssh" "sudo sshd -T (verify"
assert_contains "source resolves sshd via /usr/sbin:/sbin" "$src" 'PATH="$PATH:/usr/sbin:/sbin"'

# 5. --dry-run --skip-ufw
out=$(run_setup --dry-run --skip-ufw 2>&1)
assert_not_contains "--skip-ufw omits ufw allow" "$out" "sudo ufw allow"
assert_not_contains "--skip-ufw omits ufw enable" "$out" "sudo ufw --force enable"
assert_not_contains "--skip-ufw omits systemctl enable ufw" "$out" "sudo systemctl enable ufw"

# 6. Negative-path validation: exit 2 with no side effects
bad_cases=(
  "--bogus"
  "--ssh-allow"
  "--ssh-allow="
  "--ssh-allow=10.0.0.1,"
  "--ssh-allow=,10.0.0.1"
  "--ssh-allow=10.0.0.1,,10.0.0.2"
  "--ssh-allow=256.0.0.1"
  "--ssh-allow=10.0.0.1/33"
  "--ssh-allow=10.0.0.1/08"
  "--ssh-allow=01.02.03.04"
  "--ssh-allow=2001:db8::/129"
  "--ssh-allow=2001::db8::1"
  "--ssh-allow=not-an-ip"
  "--ssh-allow=10.0.0.1;id"
)
for case_arg in "${bad_cases[@]}"; do
  set +e
  err=$(run_setup "$case_arg" 2>&1 >/dev/null)
  rc=$?
  set -e
  if [ "$rc" -eq 2 ] && [ -n "$err" ] && [ ! -s "$LOG" ]; then
    pass "rejects '$case_arg' (exit 2, no side effects)"
  else
    fail "rejects '$case_arg'" "rc=$rc err='$err' log='$(cat "$LOG")'"
  fi
done

# Reject combining --skip-ufw with --ssh-allow
set +e
err=$(run_setup --skip-ufw --ssh-allow 10.0.0.1 2>&1 >/dev/null)
rc=$?
set -e
if [ "$rc" -eq 2 ] && grep -qF -- "--skip-ufw" <<<"$err" && [ ! -s "$LOG" ]; then
  pass "rejects --skip-ufw with --ssh-allow (exit 2, no side effects)"
else
  fail "rejects --skip-ufw with --ssh-allow" "rc=$rc err='$err' log='$(cat "$LOG")'"
fi

# 7. Stubbed default run: gh repo, unattended-upgrades config + timers, KVM does NOT skip UFW, sshd -T warning
set +e
run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "stubbed default run exits 0" || fail "stubbed default run exits 0" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_contains "installs gh package" "$log_content" "apt-get install -y gh"
assert_contains "github-cli.list references signed-by keyring" "$(cat "$APT_SOURCES_DIR/github-cli.list")" "signed-by=$APT_KEYRING_DIR/githubcli-archive-keyring.gpg"
assert_contains "20auto-upgrades enables Update-Package-Lists" "$(cat "$APT_CONF_DIR/20auto-upgrades")" 'APT::Periodic::Update-Package-Lists "1";'
assert_contains "20auto-upgrades enables Unattended-Upgrade" "$(cat "$APT_CONF_DIR/20auto-upgrades")" 'APT::Periodic::Unattended-Upgrade "1";'
assert_contains "52unattended-upgrades-local clears Allowed-Origins" "$(cat "$APT_CONF_DIR/52unattended-upgrades-local")" '#clear Unattended-Upgrade::Allowed-Origins;'
assert_contains "52unattended-upgrades-local clears Origins-Pattern" "$(cat "$APT_CONF_DIR/52unattended-upgrades-local")" '#clear Unattended-Upgrade::Origins-Pattern;'
assert_contains "52unattended-upgrades-local includes Debian-Security" "$(cat "$APT_CONF_DIR/52unattended-upgrades-local")" "Debian-Security"
assert_contains "52unattended-upgrades-local includes Ubuntu security" "$(cat "$APT_CONF_DIR/52unattended-upgrades-local")" 'origin=Ubuntu,archive=${distro_codename}-security,label=Ubuntu'
assert_contains "52unattended-upgrades-local disables automatic reboot" "$(cat "$APT_CONF_DIR/52unattended-upgrades-local")" 'Unattended-Upgrade::Automatic-Reboot "false";'
assert_contains "enables apt-daily timers when systemd present" "$log_content" "systemctl enable --now apt-daily.timer apt-daily-upgrade.timer"
assert_before "KVM still enables UFW with SSH allow first" "$log_content" "ufw allow 22/tcp" "ufw default deny incoming"
assert_before "UFW default deny before enable (stubbed)" "$log_content" "ufw default deny incoming" "ufw --force enable"
assert_before "UFW enable before systemctl enable ufw (stubbed)" "$log_content" "ufw --force enable" "systemctl enable ufw"
assert_contains "warns when passwordauthentication yes" "$(cat "$TMP/stderr.txt")" "PasswordAuthentication yes"
assert_not_contains "no reload without --harden-ssh" "$log_content" "systemctl reload ssh"
[ -L "$FAKE_HOME/.config/tmux" ] && pass "links .config/tmux" || fail "links .config/tmux" "tmux symlink missing"

# 8. Stubbed run with gh already installed skips GitHub CLI apt repo setup
set +e
TEST_HAS_GH=1 run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "gh-present run exits 0" || fail "gh-present run exits 0" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_not_contains "skips apt-get install gh when already present" "$log_content" "apt-get install -y gh"
assert_contains "logs gh already installed" "$(cat "$TMP/stdout.txt")" "gh already installed, skipping."

# 9. Stubbed run without systemd skips apt timers and ufw service enable cleanly
set +e
TEST_NO_SYSTEMD=1 run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "no-systemd run exits 0" || fail "no-systemd run exits 0" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_not_contains "skips apt-daily timers when systemd absent" "$log_content" "apt-daily.timer"
assert_not_contains "skips systemctl enable ufw when systemd absent" "$log_content" "systemctl enable ufw"

# 9. Stubbed default run preserves existing scoped 22/tcp rule in ufw status
set +e
TEST_UFW_STATUS=$'Status: active\n\nTo                         Action      From\n--                         ------      ----\n22/tcp                     ALLOW       10.0.0.0/24\n' \
  run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "preserves scoped rule run exits 0" || fail "preserves scoped rule run exits 0" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_not_contains "does not re-add broad 22/tcp when scoped rule exists" "$log_content" "ufw allow 22/tcp"
assert_contains "logs preserving SSH rules" "$(cat "$TMP/stdout.txt")" "preserving existing"

# 9b. Stubbed default run preserves existing LIMIT and inbound scoped ALLOW rules without adding broad allow
for preserved_case in \
  $'22/tcp                     LIMIT       10.0.0.5' \
  $'22/tcp                     LIMIT       Anywhere' \
  $'22/tcp                     LIMIT IN    Anywhere' \
  $'OpenSSH                    LIMIT IN    10.0.0.0/24' \
  $'22/tcp                     ALLOW IN    203.0.113.5'; do
  set +e
  TEST_UFW_STATUS=$'Status: active\n\nTo                         Action      From\n--                         ------      ----\n'"$preserved_case"$'\n' \
    run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] && pass "preserves inbound rule ($preserved_case) exits 0" || fail "preserves inbound rule ($preserved_case)" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
  assert_not_contains "no broad allow beside inbound rule ($preserved_case)" "$(cat "$LOG")" "ufw allow 22/tcp"
done

# An OUT rule before a real inbound scoped rule must not stop scanning.
set +e
TEST_UFW_STATUS=$'Status: active\n\nTo                         Action      From\n--                         ------      ----\n22/tcp                     ALLOW OUT   Anywhere\n22/tcp                     ALLOW IN    203.0.113.5\n' \
  run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "OUT rule followed by inbound ALLOW IN exits 0" || fail "OUT rule followed by inbound ALLOW IN" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
assert_not_contains "no broad allow when inbound ALLOW IN follows OUT rule" "$(cat "$LOG")" "ufw allow 22/tcp"

# 9c. Negative path: active UFW with no SSH rule (only non-SSH or DENY) still allows 22/tcp before deny/enable
for no_ssh_case in \
  $'80/tcp                     ALLOW       Anywhere' \
  $'22/tcp                     DENY        Anywhere'; do
  set +e
  TEST_UFW_STATUS=$'Status: active\n\nTo                         Action      From\n--                         ------      ----\n'"$no_ssh_case"$'\n' \
    run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] && pass "no SSH rule ($no_ssh_case) exits 0" || fail "no SSH rule ($no_ssh_case)" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
  log_content=$(cat "$LOG")
  assert_before "allows 22/tcp before deny ($no_ssh_case)" "$log_content" "ufw allow 22/tcp" "ufw default deny incoming"
  assert_before "denies before enable ($no_ssh_case)" "$log_content" "ufw default deny incoming" "ufw --force enable"
done

# 9d. Negative path: outbound (OUT) or forwarded (FWD) SSH rules do not count as inbound SSH access
for outbound_case in \
  $'22/tcp                     LIMIT OUT   Anywhere' \
  $'22/tcp                     LIMIT OUT   203.0.113.5' \
  $'22/tcp                     ALLOW OUT   Anywhere' \
  $'22/tcp                     ALLOW OUT   203.0.113.5' \
  $'22                         ALLOW OUT   203.0.113.5' \
  $'22                         LIMIT OUT   Anywhere' \
  $'OpenSSH                    LIMIT OUT   Anywhere' \
  $'OpenSSH                    ALLOW OUT   Anywhere' \
  $'OpenSSH                    ALLOW OUT   203.0.113.5' \
  $'22/tcp (v6)                ALLOW OUT   Anywhere (v6)' \
  $'22/tcp (v6)                LIMIT OUT   2001:db8::1' \
  $'22/tcp                     ALLOW FWD   203.0.113.5' \
  $'22/tcp                     LIMIT FWD   Anywhere'; do
  set +e
  TEST_UFW_STATUS=$'Status: active\n\nTo                         Action      From\n--                         ------      ----\n'"$outbound_case"$'\n' \
    run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] && pass "non-inbound SSH rule ($outbound_case) exits 0" || fail "non-inbound SSH rule ($outbound_case)" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
  log_content=$(cat "$LOG")
  assert_before "adds ufw allow 22/tcp before deny ($outbound_case)" "$log_content" "ufw allow 22/tcp" "ufw default deny incoming"
  assert_before "denies before enable ($outbound_case)" "$log_content" "ufw default deny incoming" "ufw --force enable"
  assert_not_contains "does not claim preserving existing ($outbound_case)" "$(cat "$TMP/stdout.txt")" "preserving existing"
done

# 10. Stubbed --ssh-allow adds scoped rules first then deletes broad allow and limit rules
set +e
run_setup --ssh-allow 10.0.0.1 --ssh-allow 192.168.10.0/24 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "stubbed --ssh-allow exits 0" || fail "stubbed --ssh-allow exits 0" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_before "scoped 10.0.0.1 before delete 22/tcp" "$log_content" "ufw allow from 10.0.0.1 to any port 22 proto tcp" "ufw delete allow 22/tcp"
assert_before "scoped 192.168.10.0/24 before delete 22/tcp" "$log_content" "ufw allow from 192.168.10.0/24 to any port 22 proto tcp" "ufw delete allow 22/tcp"
assert_has_line "deletes broad allow 22" "$log_content" "sudo ufw delete allow 22"
assert_contains "deletes broad OpenSSH" "$log_content" "ufw delete allow OpenSSH"
assert_before "scoped 192.168.10.0/24 before delete limit 22/tcp" "$log_content" "ufw allow from 192.168.10.0/24 to any port 22 proto tcp" "ufw delete limit 22/tcp"
assert_line_before "deletes broad limit 22 before default deny" "$log_content" "sudo ufw delete limit 22" "sudo ufw default deny incoming"
assert_before "deletes broad limit OpenSSH before default deny" "$log_content" "ufw delete limit OpenSSH" "ufw default deny incoming"

# 10b. Stubbed --harden-ssh stops with clear error and writes nothing without a usable key in authorized_keys
set +e
TEST_SSHD_T="passwordauthentication yes" \
TEST_SSHD_T_AFTER=$'passwordauthentication no\nkbdinteractiveauthentication no' \
TEST_SSHD_T_RC=0 \
  run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "--harden-ssh fails when authorized_keys is missing" || fail "--harden-ssh fails when authorized_keys is missing" "expected non-zero exit"
assert_contains "--harden-ssh missing key mentions authorized_keys" "$(cat "$TMP/stderr.txt")" "authorized_keys"
[ ! -e "$CONF_FILE" ] && pass "--harden-ssh writes nothing when authorized_keys is missing" || fail "--harden-ssh writes nothing when missing" "00-hardening.conf was created"
assert_not_contains_exact "--harden-ssh skips sshd -t when authorized_keys is missing" "$(cat "$LOG")" "sshd -t"
assert_not_contains "--harden-ssh skips reload when authorized_keys is missing" "$(cat "$LOG")" "systemctl reload ssh"

for bad_key_case in "empty:" "comments:# just a comment"$'\n\n' "garbage:not a valid key"$'\n' "private:$TEST_PRIVATE_KEY"$'\n'; do
  bad_label="${bad_key_case%%:*}"
  bad_body="${bad_key_case#*:}"
  set +e
  TEST_WRITE_AUTH_KEYS=1 TEST_AUTH_KEYS_CONTENT="$bad_body" \
  TEST_SSHD_T="passwordauthentication yes" \
  TEST_SSHD_T_AFTER=$'passwordauthentication no\nkbdinteractiveauthentication no' \
  TEST_SSHD_T_RC=0 \
    run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] && pass "--harden-ssh fails for $bad_label authorized_keys" || fail "--harden-ssh fails for $bad_label authorized_keys" "expected non-zero exit"
  assert_contains "--harden-ssh $bad_label reports authorized_keys" "$(cat "$TMP/stderr.txt")" "authorized_keys"
  [ ! -e "$CONF_FILE" ] && pass "--harden-ssh writes nothing for $bad_label authorized_keys" || fail "--harden-ssh writes nothing for $bad_label" "00-hardening.conf was created"
  assert_not_contains "--harden-ssh skips reload for $bad_label authorized_keys" "$(cat "$LOG")" "systemctl reload ssh"
done

# Pre-existing 00-hardening.conf stays untouched when authorized_keys has no usable key
printf '# keep me intact\n' > "$CONF_FILE"
set +e
KEEP_CONF=1 \
TEST_SSHD_T="passwordauthentication yes" \
TEST_SSHD_T_AFTER=$'passwordauthentication no\nkbdinteractiveauthentication no' \
TEST_SSHD_T_RC=0 \
  run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "--harden-ssh fails with pre-existing conf and no key" || fail "--harden-ssh fails with pre-existing conf and no key" "expected non-zero exit"
assert_contains "--harden-ssh pre-existing conf reports authorized_keys" "$(cat "$TMP/stderr.txt")" "authorized_keys"
assert_contains "pre-existing conf untouched when no key" "$(cat "$CONF_FILE")" "# keep me intact"
[ -z "$(ls -A "$BACKUP_TMP")" ] && pass "no stray backup files when no key" || fail "no stray backup files when no key" "found $(ls -A "$BACKUP_TMP")"

# 11. Stubbed --harden-ssh with valid sshd -t and effective sshd -T returning no after write
set +e
TEST_WITH_VALID_KEY=1 \
TEST_SSHD_T="passwordauthentication yes" \
TEST_SSHD_T_AFTER=$'passwordauthentication no\nkbdinteractiveauthentication no' \
TEST_SSHD_T_RC=0 \
  run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "--harden-ssh succeeds when sshd -t passes and sshd -T verifies" || fail "--harden-ssh succeeds" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_before "--harden-ssh runs sshd -t before reload (stubbed)" "$log_content" "sshd -t" "systemctl reload ssh"
reload_line=$(grep -nF "systemctl reload ssh" <<<"$log_content" | head -n1 | cut -d: -f1 || true)
last_sshd_T_line=$(grep -nF "sshd -T" <<<"$log_content" | tail -n1 | cut -d: -f1 || true)
if [ -n "$reload_line" ] && [ -n "$last_sshd_T_line" ] && [ "$reload_line" -lt "$last_sshd_T_line" ]; then
  pass "--harden-ssh reloads before post-check sshd -T (stubbed)"
else
  fail "--harden-ssh reloads before post-check sshd -T (stubbed)" "reload=${reload_line:-none} last_sshd_T=${last_sshd_T_line:-none}"
fi
assert_contains "00-hardening.conf has PasswordAuthentication no" "$(cat "$CONF_FILE")" "PasswordAuthentication no"
assert_contains "00-hardening.conf has KbdInteractiveAuthentication no" "$(cat "$CONF_FILE")" "KbdInteractiveAuthentication no"
assert_contains "logs verified hardening" "$(cat "$TMP/stdout.txt")" "verified sshd PasswordAuthentication"
[ -z "$(ls -A "$BACKUP_TMP")" ] && pass "no stray backup temp files after success" || fail "no stray backup temp files" "found $(ls -A "$BACKUP_TMP")"

# 11b. Stubbed --harden-ssh succeeds with valid key carrying OpenSSH options after comments
set +e
TEST_WRITE_AUTH_KEYS=1 \
TEST_AUTH_KEYS_CONTENT=$'# owner key\n\nfrom="10.0.0.1",no-pty '"$TEST_VALID_PUBKEY"$'\n' \
TEST_SSHD_T="passwordauthentication yes" \
TEST_SSHD_T_AFTER=$'passwordauthentication no\nkbdinteractiveauthentication no' \
TEST_SSHD_T_RC=0 \
  run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "--harden-ssh succeeds with options-prefixed key" || fail "--harden-ssh succeeds with options-prefixed key" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"

# 12. Stubbed --harden-ssh falls back to systemctl reload sshd when ssh unit missing
set +e
TEST_WITH_VALID_KEY=1 \
TEST_SSH_UNIT_MISSING=1 \
TEST_SSHD_T="passwordauthentication yes" \
TEST_SSHD_T_AFTER=$'passwordauthentication no\nkbdinteractiveauthentication no' \
TEST_SSHD_T_RC=0 \
  run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "--harden-ssh falls back to reload sshd" || fail "--harden-ssh falls back to reload sshd" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
assert_contains "calls reload sshd fallback" "$(cat "$LOG")" "systemctl reload sshd"

# 13. Stubbed --harden-ssh fails when sshd -T still allows PasswordAuthentication yes after reload
set +e
TEST_WITH_VALID_KEY=1 \
TEST_SSHD_T="passwordauthentication yes" \
TEST_SSHD_T_AFTER="passwordauthentication yes" \
TEST_SSHD_T_RC=0 \
  run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "--harden-ssh fails when sshd -T stays yes" || fail "--harden-ssh fails when sshd -T stays yes" "expected non-zero exit"
assert_contains "--harden-ssh reports still allows PasswordAuthentication yes" "$(cat "$TMP/stderr.txt")" "still allows PasswordAuthentication yes"

# 14. Stubbed --harden-ssh refuses reload and removes new file when sshd -t fails
set +e
TEST_WITH_VALID_KEY=1 TEST_SSHD_T_RC=1 run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "--harden-ssh fails when sshd -t fails (new file)" || fail "--harden-ssh fails when sshd -t fails" "expected non-zero exit"
log_content=$(cat "$LOG")
assert_not_contains "--harden-ssh refuses reload on failed sshd -t" "$log_content" "systemctl reload ssh"
assert_contains "--harden-ssh prints refusal message on stderr" "$(cat "$TMP/stderr.txt")" "refusing to reload sshd"
[ ! -e "$CONF_FILE" ] && pass "--harden-ssh removes unvalidated config on failed sshd -t" || fail "--harden-ssh removes unvalidated config" "file still exists"
[ -z "$(ls -A "$BACKUP_TMP")" ] && pass "no stray backup temp files after new-file rollback" || fail "no stray backup temp files" "found $(ls -A "$BACKUP_TMP")"

# 15. Stubbed --harden-ssh restores pre-existing temp file when sshd -t fails
printf '# previous hardening\nPasswordAuthentication yes\n' > "$CONF_FILE"
set +e
TEST_WITH_VALID_KEY=1 KEEP_CONF=1 TEST_SSHD_T_RC=1 run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "--harden-ssh fails when sshd -t fails (existing file)" || fail "--harden-ssh fails (existing file)" "expected non-zero exit"
log_content=$(cat "$LOG")
assert_not_contains "--harden-ssh refuses reload on restore path" "$log_content" "systemctl reload ssh"
assert_contains "restores pre-existing 00-hardening.conf content" "$(cat "$CONF_FILE")" "# previous hardening"
[ -z "$(ls -A "$BACKUP_TMP")" ] && pass "no stray backup temp files after restore" || fail "no stray backup temp files after restore" "found $(ls -A "$BACKUP_TMP")"

# 16. Removed files are gone and debian/system_setup.sh + debian/README.md exist
[ -x "$ROOT/debian/system_setup.sh" ] && pass "debian/system_setup.sh is executable" || fail "debian/system_setup.sh is executable" "not executable"
[ -f "$ROOT/debian/README.md" ] && pass "debian/README.md exists" || fail "debian/README.md exists" "missing"
for gone in \
  debian/dev_setup.sh \
  debian/aleph_setup.sh \
  debian/install_mega.sh \
  debian/launch.sh \
  debian/pi-os-upgrade.sh \
  debian/index.theme \
  debian/wallpaper/wallpaper.png \
  debian/wallpaper/wallpaper.svg; do
  [ ! -e "$ROOT/$gone" ] && pass "removed $gone" || fail "removed $gone" "still exists"
done

exit "$fails"
