#!/usr/bin/env bash
# Tests for headless arch/system_setup.sh (#3096).
# All package, firewall, service, and sshd calls are stubbed or run under --dry-run.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd -P)"
SCRIPT="$ROOT/arch/system_setup.sh"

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

# Build stub bin directory and fake dotfiles root so nothing touches the host.
STUB_BIN="$TMP/bin"
FAKE_ROOT="$TMP/repo"
FAKE_HOME="$TMP/home"
LOG="$TMP/calls.log"
CONF_COPY="$TMP/99-hardening.conf"
mkdir -p "$STUB_BIN" "$FAKE_ROOT/arch/bin" "$FAKE_ROOT/script" "$FAKE_ROOT/.config/tmux" "$FAKE_HOME"
: > "$LOG"

cat > "$FAKE_ROOT/arch/bin/demo-helper.sh" <<'EOF'
#!/bin/sh
echo demo
EOF
cat > "$FAKE_ROOT/script/install_asdf.sh" <<'EOF'
#!/bin/sh
echo "stub install_asdf"
EOF
cat > "$FAKE_ROOT/script/install_node.sh" <<'EOF'
#!/bin/sh
echo "stub install_node"
EOF

# Stub sudo logs every call, redirects tee/rm on /etc/ssh/sshd_config.d/99-hardening.conf
# to $CONF_COPY, and forwards sshd/pacman/ufw/systemctl to their stubs.
cat > "$STUB_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$TEST_LOG"
case "${1:-}" in
  tee)
    shift
    target=""
    if [ "${1:-}" = "-a" ]; then shift; fi
    target="${1:-}"
    if [ "$target" = "/etc/ssh/sshd_config.d/99-hardening.conf" ]; then
      cat > "$TEST_CONF_COPY"
    else
      cat >/dev/null
    fi
    exit 0
    ;;
  rm)
    if [[ "$*" == *"99-hardening.conf"* ]]; then
      rm -f "$TEST_CONF_COPY"
    fi
    exit 0
    ;;
  mkdir|cp)
    exit 0
    ;;
  sshd)
    shift
    if [ "${1:-}" = "-T" ]; then
      printf '%s\n' "${TEST_SSHD_T:-passwordauthentication yes}"
      exit 0
    fi
    if [ "${1:-}" = "-t" ]; then
      exit "${TEST_SSHD_T_RC:-0}"
    fi
    exit 0
    ;;
  pacman|ufw|systemctl)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF

cat > "$STUB_BIN/sshd" <<'EOF'
#!/usr/bin/env bash
echo "sshd $*" >> "$TEST_LOG"
if [ "${1:-}" = "-T" ]; then
  printf '%s\n' "${TEST_SSHD_T:-passwordauthentication yes}"
  exit 0
fi
if [ "${1:-}" = "-t" ]; then
  exit "${TEST_SSHD_T_RC:-0}"
fi
exit 0
EOF

cat > "$STUB_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$TEST_LOG"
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

chmod +x "$STUB_BIN/"*

run_setup() {
  : > "$LOG"
  rm -f "$CONF_COPY"
  HOME="$FAKE_HOME" \
  SHELL="/bin/bash" \
  DOTFILES_ROOT="$FAKE_ROOT" \
  PATH="$STUB_BIN:/usr/bin:/bin" \
  TEST_LOG="$LOG" \
  TEST_CONF_COPY="$CONF_COPY" \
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
[ ! -s "$LOG" ] && pass "--help makes no stub calls" || fail "--help makes no stub calls" "$(cat "$LOG")"

# 2. --dry-run (default)
out=$(run_setup --dry-run 2>&1)
rc=$?
[ "$rc" -eq 0 ] && pass "--dry-run exits 0" || fail "--dry-run exits 0" "got $rc: $out"
[ ! -s "$LOG" ] && pass "--dry-run makes no privileged calls" || fail "--dry-run makes no privileged calls" "$(cat "$LOG")"
assert_contains "--dry-run uses pacman --noconfirm --needed" "$out" "sudo pacman -S --noconfirm --needed"
for pkg in git base-devel openssh rsync curl ca-certificates unzip jq ripgrep fd github-cli zsh tmux stow python shellcheck ufw cronie lsof postgresql; do
  assert_contains "--dry-run includes $pkg" "$out" " $pkg"
done
assert_before "--dry-run ufw allow 22/tcp before default deny" "$out" "sudo ufw allow 22/tcp" "sudo ufw default deny incoming"
assert_before "--dry-run ufw default deny before enable" "$out" "sudo ufw default deny incoming" "sudo ufw --force enable"
assert_contains "--dry-run runs install_asdf.sh" "$out" "script/install_asdf.sh"
assert_contains "--dry-run runs install_node.sh" "$out" "script/install_node.sh"
assert_contains "--dry-run audits sshd -T" "$out" "sudo sshd -T"

# Regression checks against desktop bloat and unsafe ports in dry-run and script source.
src=$(cat "$SCRIPT")
for bad in chromium firefox kdiff3 kitty lf fastfetch nano-syntax-highlighting nanorc micro cplazygit Hack.zip bluez blueman xset install_java_dev install_zed setup-cursor link-cursor-user setup-vscode cursor-bin "gh auth login" install_misc_software 5900 1935 "allow 80" "allow 443" systemd-detect-virt "pacman -Syu"; do
  assert_not_contains "source omits $bad" "$src" "$bad"
  assert_not_contains "dry-run omits $bad" "$out" "$bad"
done

# 3. --dry-run --ssh-allow (IPv4, IPv4/CIDR, IPv6/CIDR)
out=$(run_setup --dry-run --ssh-allow 10.0.0.1,192.168.1.0/24,2001:db8::/32 2>&1)
assert_contains "--ssh-allow allows 10.0.0.1" "$out" "sudo ufw allow from 10.0.0.1 to any port 22 proto tcp"
assert_contains "--ssh-allow allows 192.168.1.0/24" "$out" "sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp"
assert_contains "--ssh-allow allows 2001:db8::/32" "$out" "sudo ufw allow from 2001:db8::/32 to any port 22 proto tcp"
assert_not_contains "--ssh-allow omits wildcard 22/tcp" "$out" "sudo ufw allow 22/tcp"
assert_before "--ssh-allow rules before default deny" "$out" "sudo ufw allow from 2001:db8::/32 to any port 22 proto tcp" "sudo ufw default deny incoming"
assert_before "--ssh-allow default deny before enable" "$out" "sudo ufw default deny incoming" "sudo ufw --force enable"

# 4. --dry-run --harden-ssh
out=$(run_setup --dry-run --ssh-allow=10.20.30.40/32 --harden-ssh 2>&1)
assert_contains "--harden-ssh dry-run writes 99-hardening.conf" "$out" "/etc/ssh/sshd_config.d/99-hardening.conf"
assert_contains "--harden-ssh dry-run sets PasswordAuthentication no" "$out" "PasswordAuthentication no"
assert_contains "--harden-ssh dry-run sets KbdInteractiveAuthentication no" "$out" "KbdInteractiveAuthentication no"
assert_before "--harden-ssh dry-run runs sshd -t before reload" "$out" "sudo sshd -t" "sudo systemctl reload sshd"

# 5. --dry-run --skip-ufw
out=$(run_setup --dry-run --skip-ufw 2>&1)
assert_not_contains "--skip-ufw omits ufw allow" "$out" "sudo ufw allow"
assert_not_contains "--skip-ufw omits ufw enable" "$out" "sudo ufw --force enable"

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

# 7. Stubbed execution: KVM does NOT skip UFW; sshd -T warning emitted
set +e
run_setup 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "stubbed default run exits 0" || fail "stubbed default run exits 0" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_before "KVM still enables UFW with SSH allow first" "$log_content" "sudo ufw allow 22/tcp" "sudo ufw default deny incoming"
assert_before "UFW default deny before enable (stubbed)" "$log_content" "sudo ufw default deny incoming" "sudo ufw --force enable"
assert_contains "warns when passwordauthentication yes" "$(cat "$TMP/stderr.txt")" "PasswordAuthentication yes"
assert_not_contains "no reload without --harden-ssh" "$log_content" "systemctl reload sshd"
assert_not_contains "postgresql.service not enabled" "$log_content" "enable --now postgresql"
[ -x "$FAKE_HOME/.local/bin/demo-helper.sh" ] && pass "copies arch/bin helpers" || fail "copies arch/bin helpers" "demo-helper.sh missing"
[ -L "$FAKE_HOME/.config/tmux" ] && pass "links .config/tmux" || fail "links .config/tmux" "tmux symlink missing"

# 8. Stubbed --harden-ssh with valid sshd -t
set +e
TEST_SSHD_T_RC=0 run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -eq 0 ] && pass "--harden-ssh succeeds when sshd -t passes" || fail "--harden-ssh succeeds when sshd -t passes" "rc=$rc stderr=$(cat "$TMP/stderr.txt")"
log_content=$(cat "$LOG")
assert_before "--harden-ssh runs sshd -t before reload (stubbed)" "$log_content" "sudo sshd -t" "sudo systemctl reload sshd"
assert_contains "99-hardening.conf has PasswordAuthentication no" "$(cat "$CONF_COPY")" "PasswordAuthentication no"
assert_contains "99-hardening.conf has KbdInteractiveAuthentication no" "$(cat "$CONF_COPY")" "KbdInteractiveAuthentication no"

# 9. Stubbed --harden-ssh refuses reload and removes file when sshd -t fails
set +e
TEST_SSHD_T_RC=1 run_setup --harden-ssh 2>"$TMP/stderr.txt" >"$TMP/stdout.txt"
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "--harden-ssh fails when sshd -t fails" || fail "--harden-ssh fails when sshd -t fails" "expected non-zero exit"
log_content=$(cat "$LOG")
assert_not_contains "--harden-ssh refuses reload on failed sshd -t" "$log_content" "systemctl reload sshd"
assert_contains "--harden-ssh prints refusal message on stderr" "$(cat "$TMP/stderr.txt")" "refusing to reload sshd"
[ ! -e "$CONF_COPY" ] && pass "--harden-ssh removes unvalidated config on failed sshd -t" || fail "--harden-ssh removes unvalidated config on failed sshd -t" "file still exists"

# 10. Kept files exist and removed files are gone
[ -f "$ROOT/arch/install_PostgreSQL.sh" ] && pass "keeps arch/install_PostgreSQL.sh" || fail "keeps arch/install_PostgreSQL.sh" "missing"
[ -d "$ROOT/arch/bin" ] && pass "keeps arch/bin/" || fail "keeps arch/bin/" "missing"
for gone in \
  arch/install_chinese_font.sh \
  arch/install_github_desktop.sh \
  arch/install_misc_software.sh \
  arch/install_mongodb.sh \
  arch/install_mssql.sh \
  arch/install_mysql.sh \
  arch/install_nvidia_driver.md \
  arch/install_vnc.md \
  arch/install_ytdlp.sh \
  arch/shortcuts.kksrc \
  arch/pkglist.txt \
  arch/pkglist_aur.txt \
  script/tests/arch-install-github-desktop.test.sh \
  script/tests/arch-install-mongodb.test.sh; do
  [ ! -e "$ROOT/$gone" ] && pass "removed $gone" || fail "removed $gone" "still exists"
done

exit "$fails"
