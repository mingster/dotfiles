#!/bin/bash
# Headless agent-team-only setup for Debian 12/13 and Ubuntu 22/24.
# Installs minimal CLI packages, gh, bun, unattended security upgrades,
# safe SSH-first UFW rules, and audits (optionally hardens) SSH auth.
#
# Usage: debian/system_setup.sh [options]
#   --ssh-allow <ip,...>  Comma-separated IP or CIDR allowlist for SSH port 22/tcp.
#   --harden-ssh          Write /etc/ssh/sshd_config.d/99-hardening.conf disabling
#                         password and keyboard-interactive auth, validate with sshd -t,
#                         and reload sshd only when validation succeeds.
#   --skip-ufw            Skip UFW configuration.
#   --dry-run             Print planned actions without changing the system.
#   -h, --help            Print this usage message and exit.
set -euo pipefail

usage() {
  sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# Optional root prefix for isolated tests (empty on real hosts).
ROOT_PREFIX="${DEBIAN_SETUP_ROOT:-}"

dry_run=0
skip_ufw=0
harden_ssh=0
ssh_allow_raw=""
ssh_allow_set=0

while [ $# -gt 0 ]; do
  case "$1" in
    --ssh-allow)
      if [ $# -lt 2 ]; then
        echo "debian/system_setup.sh: error: --ssh-allow requires a comma-separated IP or CIDR list." >&2
        exit 2
      fi
      ssh_allow_raw=$2
      ssh_allow_set=1
      shift 2
      ;;
    --ssh-allow=*)
      ssh_allow_raw=${1#--ssh-allow=}
      ssh_allow_set=1
      shift
      ;;
    --harden-ssh)
      harden_ssh=1
      shift
      ;;
    --skip-ufw)
      skip_ufw=1
      shift
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "debian/system_setup.sh: error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

valid_ipv4_cidr() {
  local value=$1 addr prefix="" octet
  local -a octets=()

  if [[ "$value" == */* ]]; then
    addr=${value%%/*}
    prefix=${value#*/}
    [[ "$prefix" =~ ^[0-9]+$ ]] || return 1
    [ "$prefix" -le 32 ] || return 1
    case "$prefix" in
      0[0-9]*) return 1 ;;
    esac
  else
    addr=$value
  fi

  [[ "$addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  IFS='.' read -r -a octets <<<"$addr"
  [ "${#octets[@]}" -eq 4 ] || return 1
  for octet in "${octets[@]}"; do
    case "$octet" in
      0[0-9]*) return 1 ;;
    esac
    [ "$octet" -le 255 ] || return 1
  done
  return 0
}

valid_ip_or_cidr() {
  local value=$1
  [ -n "$value" ] || return 1
  [[ "$value" =~ ^[0-9a-fA-F:./]+$ ]] || return 1

  # Avoid bare integers or double slashes.
  case "$value" in
    */*/* | */ | /*) return 1 ;;
  esac
  if [[ "$value" != *.* && "$value" != *:* ]]; then
    return 1
  fi

  if [[ "$value" == *:* ]]; then
    if ! command -v python3 >/dev/null 2>&1; then
      echo "debian/system_setup.sh: error: python3 is required to validate IPv6 entry: $value" >&2
      return 1
    fi
    python3 -c '
import ipaddress, sys
val = sys.argv[1]
if "/" in val:
    addr, prefix = val.split("/", 1)
    if not prefix.isdigit() or (len(prefix) > 1 and prefix.startswith("0")):
        sys.exit(1)
    net = ipaddress.IPv6Network(val, strict=False)
else:
    ipaddress.IPv6Address(val)
' "$value" >/dev/null 2>&1
    return $?
  fi

  valid_ipv4_cidr "$value"
}

ssh_allow_list=()
if [ "$ssh_allow_set" -eq 1 ]; then
  if [ -z "$ssh_allow_raw" ]; then
    echo "debian/system_setup.sh: error: --ssh-allow value cannot be empty." >&2
    exit 2
  fi
  case "$ssh_allow_raw" in
    ,* | *, | *,,* | *$'\n'* | *$'\r'*)
      echo "debian/system_setup.sh: error: invalid --ssh-allow list: '$ssh_allow_raw'" >&2
      exit 2
      ;;
  esac
  IFS=',' read -r -a ssh_allow_list <<<"$ssh_allow_raw"
  if [ "${#ssh_allow_list[@]}" -eq 0 ]; then
    echo "debian/system_setup.sh: error: --ssh-allow value cannot be empty." >&2
    exit 2
  fi
  for entry in "${ssh_allow_list[@]}"; do
    if ! valid_ip_or_cidr "$entry"; then
      echo "debian/system_setup.sh: error: invalid --ssh-allow IP or CIDR: '$entry'" >&2
      exit 2
    fi
  done
fi

step() {
  printf '\n== %s\n' "$*"
}

run_sudo() {
  if [ "$dry_run" -eq 1 ]; then
    printf 'would run: sudo %s\n' "$*"
    return 0
  fi
  printf '+ sudo %s\n' "$*"
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

write_file_sudo() {
  local dest=$1
  if [ "$dry_run" -eq 1 ]; then
    printf 'would write %s:\n' "$dest"
    sed 's/^/  /'
    return 0
  fi
  printf '+ write %s\n' "$dest"
  if [ "$(id -u)" -eq 0 ]; then
    tee "$dest" >/dev/null
  else
    sudo tee "$dest" >/dev/null
  fi
}

has_systemd() {
  command -v systemctl >/dev/null 2>&1 && [ -d "${ROOT_PREFIX}/run/systemd/system" ]
}

detect_os_id() {
  local os_file="${ROOT_PREFIX}/etc/os-release"
  if [ -r "$os_file" ]; then
    # shellcheck source=/dev/null
    ( . "$os_file" && printf '%s' "${ID:-debian}" )
  else
    printf 'debian'
  fi
}

install_packages() {
  step "Installing headless agent-team packages"
  local -a packages=(
    git
    curl
    ca-certificates
    gnupg
    jq
    ripgrep
    fd-find
    zsh
    tmux
    stow
    rsync
    openssh-client
    python3
    python3-venv
    unzip
    shellcheck
    ufw
    unattended-upgrades
    apt-listchanges
  )

  run_sudo apt-get update
  run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
}

install_gh() {
  step "Ensuring GitHub CLI (gh)"
  if command -v gh >/dev/null 2>&1; then
    echo "gh already installed, skipping."
    return 0
  fi

  local keyring_dir="${ROOT_PREFIX}/etc/apt/keyrings"
  local keyring="${keyring_dir}/githubcli-archive-keyring.gpg"
  local list_file="${ROOT_PREFIX}/etc/apt/sources.list.d/github-cli.list"
  local arch="amd64"
  if command -v dpkg >/dev/null 2>&1; then
    arch=$(dpkg --print-architecture)
  fi

  run_sudo mkdir -p -m 755 "$keyring_dir"
  if [ "$dry_run" -eq 1 ]; then
    echo "would download GitHub CLI keyring to $keyring"
  else
    local tmp_key
    tmp_key=$(mktemp)
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o "$tmp_key"
    run_sudo install -m 0644 "$tmp_key" "$keyring"
    rm -f "$tmp_key"
  fi
  printf 'deb [arch=%s signed-by=%s] https://cli.github.com/packages stable main\n' "$arch" "$keyring" \
    | write_file_sudo "$list_file"
  run_sudo apt-get update
  run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y gh
}

install_bun() {
  step "Ensuring bun runtime"
  if command -v bun >/dev/null 2>&1 || [ -x "$HOME/.bun/bin/bun" ]; then
    echo "bun already installed, skipping."
    return 0
  fi
  if [ "$dry_run" -eq 1 ]; then
    echo "would install bun via https://bun.sh/install"
    return 0
  fi
  local tmp_installer
  tmp_installer=$(mktemp)
  curl -fsSL https://bun.sh/install -o "$tmp_installer"
  bash "$tmp_installer"
  rm -f "$tmp_installer"
}

configure_unattended_upgrades() {
  step "Configuring unattended security upgrades"
  local os_id
  os_id=$(detect_os_id)
  local apt_conf_dir="${ROOT_PREFIX}/etc/apt/apt.conf.d"
  local local_conf="${apt_conf_dir}/52unattended-upgrades-local"
  local auto_conf="${apt_conf_dir}/20auto-upgrades"

  run_sudo mkdir -p "$apt_conf_dir"
  if [ "$os_id" = "ubuntu" ] || [ "$os_id" = "pop" ] || [ "$os_id" = "linuxmint" ] || [ "$os_id" = "zorin" ]; then
    write_file_sudo "$local_conf" <<'EOF'
Unattended-Upgrade::Allowed-Origins {
  "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
EOF
  else
    write_file_sudo "$local_conf" <<'EOF'
Unattended-Upgrade::Origins-Pattern {
  "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Automatic-Reboot "false";
EOF
  fi

  write_file_sudo "$auto_conf" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

  if [ "$dry_run" -eq 1 ]; then
    run_sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  elif has_systemd; then
    run_sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  else
    echo "systemd not detected, skipping apt-daily timer enablement."
  fi
}

configure_ufw() {
  step "Configuring UFW"
  if [ "$skip_ufw" -eq 1 ]; then
    echo "Skipping UFW (--skip-ufw specified)."
    return 0
  fi

  if [ "${#ssh_allow_list[@]}" -gt 0 ]; then
    local entry
    for entry in "${ssh_allow_list[@]}"; do
      run_sudo ufw allow from "$entry" to any port 22 proto tcp
    done
  else
    run_sudo ufw allow 22/tcp
  fi

  run_sudo ufw default deny incoming
  run_sudo ufw default allow outgoing
  run_sudo ufw --force enable
}

reload_sshd_service() {
  if [ "$dry_run" -eq 1 ]; then
    run_sudo systemctl reload ssh
    return 0
  fi
  if ! has_systemd; then
    echo "systemd not detected, validated SSH config but skipping sshd reload."
    return 0
  fi
  local ssh_units sshd_units
  ssh_units=$(systemctl list-unit-files ssh.service 2>/dev/null || true)
  sshd_units=$(systemctl list-unit-files sshd.service 2>/dev/null || true)
  if grep -q '^ssh\.service' <<<"$ssh_units"; then
    run_sudo systemctl reload ssh
  elif grep -q '^sshd\.service' <<<"$sshd_units"; then
    run_sudo systemctl reload sshd
  else
    run_sudo systemctl reload ssh
  fi
}

harden_ssh_config() {
  step "Hardening SSH configuration"
  local conf_dir="${ROOT_PREFIX}/etc/ssh/sshd_config.d"
  local conf="${conf_dir}/99-hardening.conf"
  local had_prev=0
  local backup=""

  if [ "$dry_run" -eq 0 ] && ! command -v sshd >/dev/null 2>&1; then
    echo "debian/system_setup.sh: error: sshd not found; refusing to write hardening config without sshd -t validation." >&2
    exit 1
  fi

  if [ "$dry_run" -eq 0 ] && [ -f "$conf" ]; then
    had_prev=1
    backup=$(mktemp)
    cp -p "$conf" "$backup"
  fi

  run_sudo mkdir -p "$conf_dir"
  write_file_sudo "$conf" <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

  if [ "$dry_run" -eq 1 ]; then
    run_sudo sshd -t
    reload_sshd_service
    return 0
  fi

  if ! run_sudo sshd -t; then
    if [ "$had_prev" -eq 1 ] && [ -n "$backup" ]; then
      run_sudo cp -p "$backup" "$conf"
      rm -f "$backup"
    else
      run_sudo rm -f "$conf"
    fi
    echo "debian/system_setup.sh: error: sshd -t failed; reverted 99-hardening.conf and refused to reload sshd." >&2
    exit 1
  fi

  [ -z "$backup" ] || rm -f "$backup"
  reload_sshd_service
}

audit_ssh_password_auth() {
  step "Auditing SSH password authentication"
  if [ "$dry_run" -eq 1 ]; then
    run_sudo sshd -T
    echo "would warn if effective passwordauthentication is yes (including cloud-init overrides such as 50-cloud-init.conf)."
    return 0
  fi

  if ! command -v sshd >/dev/null 2>&1; then
    echo "sshd not installed, skipping SSH auth audit."
    return 0
  fi

  local effective
  if ! effective=$(
    if [ "$(id -u)" -eq 0 ]; then
      sshd -T 2>/dev/null
    else
      sudo sshd -T 2>/dev/null
    fi
  ); then
    echo "WARNING: could not read effective sshd -T output; verify PasswordAuthentication manually." >&2
    return 0
  fi

  if grep -iqE '^passwordauthentication[[:space:]]+yes$' <<<"$effective"; then
    echo "WARNING: effective sshd config allows PasswordAuthentication yes." >&2
    if [ "$harden_ssh" -eq 1 ]; then
      echo "WARNING: an earlier drop-in (such as /etc/ssh/sshd_config.d/50-cloud-init.conf) wins under OpenSSH first-match-wins rules." >&2
    else
      echo "WARNING: check drop-ins such as /etc/ssh/sshd_config.d/50-cloud-init.conf, or re-run with --harden-ssh." >&2
    fi
  else
    echo "SSH audit ok: PasswordAuthentication is disabled in effective sshd config."
  fi
}

main() {
  install_packages
  install_gh
  install_bun
  configure_unattended_upgrades
  configure_ufw
  if [ "$harden_ssh" -eq 1 ]; then
    harden_ssh_config
  fi
  audit_ssh_password_auth
  step "Done"
}

main
