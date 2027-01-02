#!/bin/bash
# Headless Debian 12/13 and Ubuntu 22/24 setup for agent team fleet nodes.
# Installs only the minimal CLI and runtime packages required by fleet hosts,
# configures unattended security updates, configures safe UFW rules (SSH allow
# before default deny and enable), audits SSH password authentication, and
# optionally hardens sshd. Safe to re-run (idempotent).
#
# Usage: debian/system_setup.sh [--ssh-allow <ip,...>] [--harden-ssh] [--skip-ufw] [--dry-run] [-h|--help]
set -euo pipefail

DRY_RUN=0
SKIP_UFW=0
HARDEN_SSH=0
SSH_ALLOW_IPS=()

DOTFILES_ROOT="${DOTFILES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"
SSHD_HARDENING_DIR="${SSHD_HARDENING_DIR:-/etc/ssh/sshd_config.d}"
APT_CONF_DIR="${APT_CONF_DIR:-/etc/apt/apt.conf.d}"
APT_KEYRING_DIR="${APT_KEYRING_DIR:-/etc/apt/keyrings}"
APT_SOURCES_DIR="${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
ETC_SHELLS="${ETC_SHELLS:-/etc/shells}"
SYSTEMD_RUN_DIR="${SYSTEMD_RUN_DIR:-/run/systemd/system}"

catch() {
  local ec=$1 line=$2
  if [ "$ec" != "0" ]; then
    echo "debian/system_setup.sh: failed (exit $ec at line $line)" >&2
  fi
}
trap 'catch $? $LINENO' EXIT

usage() {
  cat <<'EOF'
Usage: debian/system_setup.sh [options]

Headless Debian 12/13 and Ubuntu 22/24 setup for agent team fleet nodes.
With no options, installs minimal packages (including gh from the official
GitHub CLI apt repo if missing), configures unattended security upgrades,
configures zsh, links tmux config, bootstraps asdf/node/bun, enables UFW
(allowing SSH first), and audits SSH password authentication.

Options:
  --ssh-allow <ip,...>  Comma-separated IPv4/IPv6 addresses or CIDRs allowed on TCP 22.
                        May be repeated to accumulate entries. Adds scoped rules first,
                        then deletes broad 22/tcp, 22, and OpenSSH allow and limit rules.
                        When omitted, preserves existing scoped or limited 22/tcp rules
                        in ufw status or otherwise allows 22/tcp.
  --harden-ssh          Require a usable SSH public key in the signing-in user's
                        ~/.ssh/authorized_keys, then write
                        /etc/ssh/sshd_config.d/00-hardening.conf disabling
                        PasswordAuthentication and KbdInteractiveAuthentication
                        (first-match-wins, overrides 50-cloud-init.conf), validate
                        with sshd -t, reload sshd only if valid, and re-check sshd -T.
  --skip-ufw            Skip UFW firewall configuration (cannot be combined with --ssh-allow).
  --dry-run             Print planned actions without changing system state.
  -h, --help            Show this help and exit.
EOF
}

is_valid_ipv4() {
  local ip=$1 o
  local -a octets=()
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  read -r -a octets <<< "$ip"
  [ "${#octets[@]}" -eq 4 ] || return 1
  for o in "${octets[@]}"; do
    [[ "$o" == "0" || "$o" != 0* ]] || return 1
    [ "$o" -le 255 ] || return 1
  done
  return 0
}

is_valid_ipv6() {
  local ip=$1 rest left="" right="" total=0 g
  local -a lg=() rg=()
  [ -n "$ip" ] || return 1
  [[ "$ip" == *:* ]] || return 1
  [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
  [[ "$ip" != *:::* ]] || return 1
  rest="${ip#*::}"
  if [ "$rest" != "$ip" ]; then
    [[ "$rest" != *::* ]] || return 1
  fi
  if [[ "$ip" == :* && "$ip" != ::* ]]; then return 1; fi
  if [[ "$ip" == *: && "$ip" != *:: ]]; then return 1; fi
  if [ "$rest" != "$ip" ]; then
    left="${ip%%::*}"
    right="${ip#*::}"
    if [ -n "$left" ]; then
      IFS=: read -r -a lg <<< "$left"
    fi
    if [ -n "$right" ]; then
      IFS=: read -r -a rg <<< "$right"
    fi
    total=$(( ${#lg[@]} + ${#rg[@]} ))
    [ "$total" -lt 8 ] || return 1
  else
    IFS=: read -r -a lg <<< "$ip"
    [ "${#lg[@]}" -eq 8 ] || return 1
  fi
  for g in "${lg[@]+"${lg[@]}"}" "${rg[@]+"${rg[@]}"}"; do
    [[ "$g" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
  done
  return 0
}

validate_ssh_allow_entry() {
  local entry=$1 addr prefix=""
  [ -n "$entry" ] || return 1
  if [[ "$entry" == */* ]]; then
    addr="${entry%%/*}"
    prefix="${entry#*/}"
    [[ "$prefix" != */* ]] || return 1
    [[ "$prefix" =~ ^(0|[1-9][0-9]*)$ ]] || return 1
  else
    addr="$entry"
  fi
  if is_valid_ipv4 "$addr"; then
    if [ -n "$prefix" ]; then
      [ "$prefix" -le 32 ] || return 1
    fi
    return 0
  fi
  if is_valid_ipv6 "$addr"; then
    if [ -n "$prefix" ]; then
      [ "$prefix" -le 128 ] || return 1
    fi
    return 0
  fi
  return 1
}

parse_ssh_allow_list() {
  local raw=$1 entry
  local -a entries=()
  if [ -z "$raw" ]; then
    echo "debian/system_setup.sh: --ssh-allow requires a non-empty comma-separated IP/CIDR list" >&2
    exit 2
  fi
  case "$raw" in
    ,* | *, | *,,*)
      echo "debian/system_setup.sh: invalid --ssh-allow list: '$raw' (empty entry)" >&2
      exit 2
      ;;
  esac
  local IFS=,
  read -r -a entries <<< "$raw"
  for entry in "${entries[@]}"; do
    if ! validate_ssh_allow_entry "$entry"; then
      echo "debian/system_setup.sh: invalid --ssh-allow IP/CIDR: '$entry'" >&2
      exit 2
    fi
    SSH_ALLOW_IPS+=("$entry")
  done
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --ssh-allow)
        if [ $# -lt 2 ]; then
          echo "debian/system_setup.sh: --ssh-allow requires an argument" >&2
          exit 2
        fi
        parse_ssh_allow_list "$2"
        shift 2
        ;;
      --ssh-allow=*)
        parse_ssh_allow_list "${1#--ssh-allow=}"
        shift
        ;;
      --harden-ssh)
        HARDEN_SSH=1
        shift
        ;;
      --skip-ufw)
        SKIP_UFW=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        echo "debian/system_setup.sh: unknown option: $1" >&2
        exit 2
        ;;
    esac
  done
  if [ "$SKIP_UFW" -eq 1 ] && [ "${#SSH_ALLOW_IPS[@]}" -gt 0 ]; then
    echo "debian/system_setup.sh: --skip-ufw cannot be combined with --ssh-allow" >&2
    exit 2
  fi
}

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run: %s\n' "$*"
  else
    printf '+ %s\n' "$*"
    "$@"
  fi
}

run_sudo() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run: sudo %s\n' "$*"
    return 0
  fi
  if [ "$(id -u)" -eq 0 ]; then
    printf '+ %s\n' "$*"
    "$@"
  else
    printf '+ sudo %s\n' "$*"
    sudo "$@"
  fi
}

write_root_file() {
  local dest=$1 content=$2
  if [ "$(id -u)" -eq 0 ]; then
    printf '%s' "$content" | tee "$dest" >/dev/null
  else
    printf '%s' "$content" | sudo tee "$dest" >/dev/null
  fi
}

has_systemd() {
  [ -d "$SYSTEMD_RUN_DIR" ] && command -v systemctl >/dev/null 2>&1
}

PACKAGES=(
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

install_packages() {
  echo "== Installing minimal headless packages"
  run_sudo apt-get update
  run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${PACKAGES[@]}"
}

install_gh_cli() {
  echo "== Ensuring GitHub CLI (gh) is installed"
  local keyring="$APT_KEYRING_DIR/githubcli-archive-keyring.gpg"
  local list_file="$APT_SOURCES_DIR/github-cli.list"
  local dpkg_arch=""
  if command -v gh >/dev/null 2>&1 && [ "$DRY_RUN" -eq 0 ]; then
    echo "debian/system_setup.sh: gh already installed, skipping."
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    if command -v gh >/dev/null 2>&1; then
      echo "gh already installed; would skip GitHub CLI apt repo setup"
      return 0
    fi
    printf 'would run: sudo mkdir -p %s %s\n' "$APT_KEYRING_DIR" "$APT_SOURCES_DIR"
    printf 'would download GitHub CLI keyring to %s\n' "$keyring"
    printf 'would write GitHub CLI apt source to %s\n' "$list_file"
    printf 'would run: sudo apt-get update\n'
    printf 'would run: sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y gh\n'
    return 0
  fi
  dpkg_arch="$(dpkg --print-architecture)"
  run_sudo mkdir -p -m 0755 "$APT_KEYRING_DIR" "$APT_SOURCES_DIR"
  local tmp_key tmp_base="${TMPDIR:-/tmp}"
  tmp_key="$(mktemp "${tmp_base%/}/gh-keyring.XXXXXX")"
  if ! curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o "$tmp_key"; then
    rm -f "$tmp_key"
    echo "debian/system_setup.sh: failed to download GitHub CLI archive keyring" >&2
    return 1
  fi
  run_sudo cp -f "$tmp_key" "$keyring"
  rm -f "$tmp_key"
  run_sudo chmod go+r "$keyring"
  write_root_file "$list_file" "deb [arch=${dpkg_arch} signed-by=${keyring}] https://cli.github.com/packages stable main"$'\n'
  run_sudo apt-get update
  run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y gh
}

configure_unattended_upgrades() {
  echo "== Configuring unattended security upgrades"
  local auto_conf="$APT_CONF_DIR/20auto-upgrades"
  local local_conf="$APT_CONF_DIR/52unattended-upgrades-local"
  local auto_content local_content
  auto_content=$'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n'
  local_content=$'#clear Unattended-Upgrade::Allowed-Origins;\n#clear Unattended-Upgrade::Origins-Pattern;\nUnattended-Upgrade::Origins-Pattern {\n  "origin=Debian,codename=${distro_codename},label=Debian-Security";\n  "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";\n  "origin=Ubuntu,archive=${distro_codename}-security,label=Ubuntu";\n};\nUnattended-Upgrade::Automatic-Reboot "false";\n'

  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run: sudo mkdir -p %s\n' "$APT_CONF_DIR"
    printf 'would write: %s\n' "$auto_conf"
    printf '  APT::Periodic::Update-Package-Lists "1";\n'
    printf '  APT::Periodic::Unattended-Upgrade "1";\n'
    printf 'would write: %s\n' "$local_conf"
    printf '  security-only Origins-Pattern (Debian and Ubuntu)\n'
    printf '  Unattended-Upgrade::Automatic-Reboot "false";\n'
    printf 'would skip enabling apt-daily timers under --dry-run (would run: sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer)\n'
    return 0
  fi

  run_sudo mkdir -p "$APT_CONF_DIR"
  write_root_file "$auto_conf" "$auto_content"
  write_root_file "$local_conf" "$local_content"
  if has_systemd; then
    run_sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  else
    echo "debian/system_setup.sh: systemd not detected; skipping apt-daily timer enable."
  fi
}

setup_zsh() {
  echo "== Configuring zsh"
  local zsh_path
  zsh_path="$(command -v zsh 2>/dev/null || echo /usr/bin/zsh)"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would ensure %s is listed in %s\n' "$zsh_path" "$ETC_SHELLS"
    case "${SHELL:-}" in
      */zsh) printf 'zsh is already default shell\n' ;;
      *) printf 'would run: chsh -s %s\n' "$zsh_path" ;;
    esac
    return 0
  fi
  if [ -r "$ETC_SHELLS" ] && ! grep -qxF "$zsh_path" "$ETC_SHELLS"; then
    if [ "$(id -u)" -eq 0 ]; then
      printf '%s\n' "$zsh_path" | tee -a "$ETC_SHELLS" >/dev/null
    else
      printf '%s\n' "$zsh_path" | sudo tee -a "$ETC_SHELLS" >/dev/null
    fi
  fi
  case "${SHELL:-}" in
    */zsh) ;;
    *)
      if command -v chsh >/dev/null 2>&1; then
        chsh -s "$zsh_path" || echo "debian/system_setup.sh: WARN: chsh failed; set default shell to $zsh_path manually." >&2
      fi
      ;;
  esac
}

setup_dotfiles_links() {
  echo "== Linking tmux config"
  if [ -e "$DOTFILES_ROOT/.config/tmux" ]; then
    run mkdir -p "$HOME/.config"
    run ln -sfn "$DOTFILES_ROOT/.config/tmux" "$HOME/.config/tmux"
  fi
}

bootstrap_runtime() {
  echo "== Bootstrapping asdf, Node.js, and bun"
  # Ensure ~/.local/bin is on PATH so install_node.sh finds asdf installed there.
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) PATH="$HOME/.local/bin:$PATH"; export PATH ;;
  esac
  # Agent skills and agent CLIs are installed separately by install.sh.
  run bash "$DOTFILES_ROOT/script/install_asdf.sh"
  run bash "$DOTFILES_ROOT/script/install_node.sh"
  if [ "$DRY_RUN" -eq 1 ]; then
    if ! command -v bun >/dev/null 2>&1; then
      printf 'would install bun if missing (https://bun.sh/install)\n'
    fi
    return 0
  fi
  if ! command -v bun >/dev/null 2>&1; then
    curl -fsSL https://bun.sh/install | bash
  fi
}

has_scoped_ssh_rule() {
  local status_out=""
  if ! command -v ufw >/dev/null 2>&1; then
    return 1
  fi
  if [ "$(id -u)" -eq 0 ]; then
    status_out="$(ufw status 2>/dev/null || true)"
  else
    status_out="$(sudo ufw status 2>/dev/null || true)"
  fi
  [ -n "$status_out" ] || return 1
  awk '
    {
      if ($0 ~ /^(22(\/tcp)?|OpenSSH)([[:space:]]+\(v6\))?[[:space:]]+LIMIT([[:space:]]+IN)?[[:space:]]+/) {
        sub(/^(22(\/tcp)?|OpenSSH)([[:space:]]+\(v6\))?[[:space:]]+LIMIT([[:space:]]+IN)?[[:space:]]+/, "")
        sub(/[[:space:]]*(#.*)?$/, "")
        if ($0 != "") {
          found = 1
          exit 0
        }
      }
      if ($0 ~ /^(22(\/tcp)?|OpenSSH)([[:space:]]+\(v6\))?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+/) {
        sub(/^(22(\/tcp)?|OpenSSH)([[:space:]]+\(v6\))?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+/, "")
        sub(/[[:space:]]*(#.*)?$/, "")
        if ($0 != "" && $0 != "Anywhere" && $0 != "Anywhere (v6)" && $0 != "0.0.0.0/0" && $0 != "::/0") {
          found = 1
          exit 0
        }
      }
    }
    END { exit(found ? 0 : 1) }
  ' <<<"$status_out"
}

configure_ufw() {
  if [ "$SKIP_UFW" -eq 1 ]; then
    echo "== Skipping UFW setup (--skip-ufw)"
    return 0
  fi
  echo "== Configuring UFW (SSH allow before default deny and enable)"
  local ip
  if [ "${#SSH_ALLOW_IPS[@]}" -gt 0 ]; then
    for ip in "${SSH_ALLOW_IPS[@]}"; do
      run_sudo ufw allow from "$ip" to any port 22 proto tcp
    done
    # Remove broad SSH allow and limit rules only after scoped rules are in place.
    run_sudo ufw delete allow 22/tcp || true
    run_sudo ufw delete allow 22 || true
    run_sudo ufw delete allow OpenSSH || true
    run_sudo ufw delete limit 22/tcp || true
    run_sudo ufw delete limit 22 || true
    run_sudo ufw delete limit OpenSSH || true
  elif [ "$DRY_RUN" -eq 0 ] && has_scoped_ssh_rule; then
    echo "debian/system_setup.sh: preserving existing scoped or limited SSH rules in ufw status."
  else
    run_sudo ufw allow 22/tcp
  fi
  run_sudo ufw default deny incoming
  run_sudo ufw default allow outgoing
  run_sudo ufw --force enable
  if [ "$DRY_RUN" -eq 1 ] || has_systemd; then
    run_sudo systemctl enable ufw
  else
    echo "debian/system_setup.sh: systemd not detected; skipping ufw service enable."
  fi
}

find_sshd() {
  PATH="$PATH:/usr/sbin:/sbin" command -v sshd 2>/dev/null || true
}

read_sshd_effective() {
  local sshd_bin=$1
  if [ "$(id -u)" -eq 0 ]; then
    "$sshd_bin" -T 2>/dev/null || true
  else
    sudo "$sshd_bin" -T 2>/dev/null || true
  fi
}

reload_sshd_service() {
  if ! has_systemd; then
    echo "debian/system_setup.sh: WARN: systemd not detected; reload sshd manually to apply hardening." >&2
    return 0
  fi
  if run_sudo systemctl reload ssh; then
    return 0
  fi
  run_sudo systemctl reload sshd
}

audit_ssh_password_auth() {
  echo "== Auditing SSH password authentication"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run: sudo sshd -T (audit PasswordAuthentication)\n'
    return 0
  fi
  local sshd_bin
  sshd_bin="$(find_sshd)"
  if [ -z "$sshd_bin" ]; then
    echo "debian/system_setup.sh: WARN: sshd not found; skipping SSH password-auth audit." >&2
    return 0
  fi
  local effective=""
  effective="$(read_sshd_effective "$sshd_bin")"
  if [ -z "$effective" ]; then
    echo "debian/system_setup.sh: WARN: could not read effective sshd -T output." >&2
    return 0
  fi
  if grep -iqE '^passwordauthentication[[:space:]]+yes$' <<<"$effective"; then
    if [ "$HARDEN_SSH" -eq 1 ]; then
      echo "debian/system_setup.sh: WARN: effective sshd config currently allows PasswordAuthentication yes; applying --harden-ssh." >&2
    else
      echo "debian/system_setup.sh: WARN: effective sshd config allows PasswordAuthentication yes. Re-run with --harden-ssh to disable password login." >&2
    fi
  else
    echo "debian/system_setup.sh: sshd PasswordAuthentication is not yes."
  fi
}

resolve_authorized_keys_file() {
  local target_home="$HOME"
  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    local sudo_home=""
    if command -v getent >/dev/null 2>&1; then
      sudo_home="$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6 || true)"
    fi
    if [ -z "$sudo_home" ]; then
      sudo_home="$(awk -F: -v u="$SUDO_USER" '$1 == u { print $6; exit }' /etc/passwd 2>/dev/null || true)"
    fi
    if [ -n "$sudo_home" ]; then
      target_home="$sudo_home"
    fi
  fi
  printf '%s/.ssh/authorized_keys\n' "$target_home"
}

has_usable_ssh_key() {
  local keys_file=$1
  [ -f "$keys_file" ] && [ -r "$keys_file" ] && [ -s "$keys_file" ] || return 1
  if command -v ssh-keygen >/dev/null 2>&1; then
    if ssh-keygen -l -f - <"$keys_file" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  awk '
    /^[[:space:]]*(#|$|@)/ { next }
    {
      for (i = 1; i < NF; i++) {
        if ($i ~ /^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)(-cert-v01@openssh\.com)?$/ && length($(i + 1)) >= 16 && $(i + 1) ~ /^[A-Za-z0-9+\/]+=*$/) {
          found = 1
          exit 0
        }
      }
    }
    END { exit(found ? 0 : 1) }
  ' "$keys_file"
}

harden_ssh() {
  if [ "$HARDEN_SSH" -ne 1 ]; then
    return 0
  fi
  local conf="$SSHD_HARDENING_DIR/00-hardening.conf"
  local keys_file
  keys_file="$(resolve_authorized_keys_file)"
  echo "== Hardening SSH ($conf)"
  local content
  content=$'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would check for a usable SSH public key in %s\n' "$keys_file"
    printf 'would run: sudo mkdir -p %s\n' "$SSHD_HARDENING_DIR"
    printf 'would write: %s\n' "$conf"
    printf '  PasswordAuthentication no\n'
    printf '  KbdInteractiveAuthentication no\n'
    printf 'would run: sudo sshd -t\n'
    printf 'would run: sudo systemctl reload ssh\n'
    printf 'would run: sudo sshd -T (verify PasswordAuthentication and KbdInteractiveAuthentication are disabled)\n'
    return 0
  fi
  if ! has_usable_ssh_key "$keys_file"; then
    echo "debian/system_setup.sh: error: no usable SSH public key found in $keys_file; refusing to write $conf and disable password authentication." >&2
    return 1
  fi
  local sshd_bin
  sshd_bin="$(find_sshd)"
  if [ -z "$sshd_bin" ]; then
    echo "debian/system_setup.sh: error: sshd not found; refusing to write $conf without sshd -t validation." >&2
    return 1
  fi
  local had_prev=0 backup="" tmp_base="${TMPDIR:-/tmp}"
  if [ -e "$conf" ]; then
    had_prev=1
    backup="$(mktemp "${tmp_base%/}/sshd-hardening.XXXXXX")"
    run_sudo cp -p "$conf" "$backup"
  fi
  run_sudo mkdir -p "$SSHD_HARDENING_DIR"
  write_root_file "$conf" "$content"
  if ! run_sudo "$sshd_bin" -t; then
    echo "debian/system_setup.sh: error: sshd -t failed; refusing to reload sshd." >&2
    if [ "$had_prev" -eq 1 ]; then
      run_sudo cp -p "$backup" "$conf" || true
      run_sudo rm -f "$backup" || true
    else
      run_sudo rm -f "$conf" || true
    fi
    return 1
  fi
  [ -n "$backup" ] && run_sudo rm -f "$backup"
  reload_sshd_service
  local post_effective=""
  post_effective="$(read_sshd_effective "$sshd_bin")"
  if [ -z "$post_effective" ]; then
    echo "debian/system_setup.sh: WARN: could not re-read effective sshd -T output after hardening." >&2
  elif grep -iqE '^passwordauthentication[[:space:]]+yes$' <<<"$post_effective"; then
    echo "debian/system_setup.sh: error: effective sshd config still allows PasswordAuthentication yes after writing $conf." >&2
    return 1
  elif grep -iqE '^kbdinteractiveauthentication[[:space:]]+yes$' <<<"$post_effective"; then
    echo "debian/system_setup.sh: error: effective sshd config still allows KbdInteractiveAuthentication yes after writing $conf." >&2
    return 1
  else
    echo "debian/system_setup.sh: verified sshd PasswordAuthentication and KbdInteractiveAuthentication are not yes."
  fi
}

main() {
  parse_args "$@"
  echo "System setup for headless Debian/Ubuntu fleet node"
  install_packages
  install_gh_cli
  configure_unattended_upgrades
  setup_zsh
  setup_dotfiles_links
  bootstrap_runtime
  configure_ufw
  audit_ssh_password_auth
  harden_ssh
  echo "Debian headless setup complete."
}

main "$@"
