#!/usr/bin/env bash
# Headless Arch Linux setup for agent team fleet nodes.
# Installs only the minimal CLI and runtime packages required by fleet hosts,
# configures safe UFW rules (SSH allow before default deny and enable),
# audits SSH password authentication, and optionally hardens sshd.
# Safe to re-run (idempotent).
#
# Usage: arch/system_setup.sh [--ssh-allow <ip,...>] [--harden-ssh] [--skip-ufw] [--dry-run] [-h|--help]
set -euo pipefail

DRY_RUN=0
SKIP_UFW=0
HARDEN_SSH=0
SSH_ALLOW_IPS=()

DOTFILES_ROOT="${DOTFILES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"

catch() {
  local ec=$1 line=$2
  if [ "$ec" != "0" ]; then
    echo "arch/system_setup.sh: failed (exit $ec at line $line)" >&2
  fi
}
trap 'catch $? $LINENO' EXIT

usage() {
  cat <<'EOF'
Usage: arch/system_setup.sh [options]

Headless Arch Linux setup for agent team fleet nodes.
With no options, installs minimal packages, configures zsh, copies arch/bin/,
bootstraps asdf/node/bun, enables UFW (allowing SSH first), enables sshd and
cronie, and audits SSH password authentication.

Options:
  --ssh-allow <ip,...>  Comma-separated IPv4/IPv6 addresses or CIDRs allowed on TCP 22.
                        Defaults to allowing 22/tcp from any source when omitted.
  --harden-ssh          Write /etc/ssh/sshd_config.d/99-hardening.conf disabling
                        PasswordAuthentication and KbdInteractiveAuthentication,
                        validate with sshd -t, and reload sshd only if valid.
  --skip-ufw            Skip UFW firewall configuration.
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
  if [ -z "$raw" ]; then
    echo "arch/system_setup.sh: --ssh-allow requires a non-empty comma-separated IP/CIDR list" >&2
    exit 2
  fi
  case "$raw" in
    ,* | *, | *,,*)
      echo "arch/system_setup.sh: invalid --ssh-allow list: '$raw' (empty entry)" >&2
      exit 2
      ;;
  esac
  local IFS=,
  read -r -a SSH_ALLOW_IPS <<< "$raw"
  for entry in "${SSH_ALLOW_IPS[@]}"; do
    if ! validate_ssh_allow_entry "$entry"; then
      echo "arch/system_setup.sh: invalid --ssh-allow IP/CIDR: '$entry'" >&2
      exit 2
    fi
  done
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --ssh-allow)
        if [ $# -lt 2 ]; then
          echo "arch/system_setup.sh: --ssh-allow requires an argument" >&2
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
        echo "arch/system_setup.sh: unknown option: $1" >&2
        exit 2
        ;;
    esac
  done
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

PACKAGES=(
  git
  base-devel
  openssh
  rsync
  curl
  ca-certificates
  unzip
  jq
  ripgrep
  fd
  github-cli
  zsh
  tmux
  stow
  python
  shellcheck
  ufw
  cronie
  lsof
  postgresql
)

install_packages() {
  echo "== Installing minimal headless packages"
  # Arch has no client-only package: postgresql ships psql and createdb.
  # Leave postgresql.service disabled unless enabled separately.
  run_sudo pacman -S --noconfirm --needed "${PACKAGES[@]}"
}

setup_zsh() {
  echo "== Configuring zsh"
  local zsh_path
  zsh_path="$(command -v zsh 2>/dev/null || echo /usr/bin/zsh)"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would ensure %s is listed in /etc/shells\n' "$zsh_path"
    case "${SHELL:-}" in
      */zsh) printf 'zsh is already default shell\n' ;;
      *) printf 'would run: chsh -s %s\n' "$zsh_path" ;;
    esac
    return 0
  fi
  if [ -r /etc/shells ] && ! grep -qxF "$zsh_path" /etc/shells; then
    if [ "$(id -u)" -eq 0 ]; then
      printf '%s\n' "$zsh_path" | tee -a /etc/shells >/dev/null
    else
      printf '%s\n' "$zsh_path" | sudo tee -a /etc/shells >/dev/null
    fi
  fi
  case "${SHELL:-}" in
    */zsh) ;;
    *)
      if command -v chsh >/dev/null 2>&1; then
        chsh -s "$zsh_path" || echo "arch/system_setup.sh: WARN: chsh failed; set default shell to $zsh_path manually." >&2
      fi
      ;;
  esac
}

install_local_bin() {
  echo "== Installing arch/bin helpers to ~/.local/bin"
  local src_dir="$DOTFILES_ROOT/arch/bin"
  local dst_dir="$HOME/.local/bin"
  local f
  if [ ! -d "$src_dir" ]; then
    return 0
  fi
  run mkdir -p "$dst_dir"
  for f in "$src_dir"/*; do
    [ -f "$f" ] || continue
    run cp -f "$f" "$dst_dir/"
    run chmod +x "$dst_dir/$(basename "$f")"
  done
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
  # script/install_node.sh installs Node.js via asdf and bun if missing.
  # Agent skills and CLIs are handled separately by install.sh.
  run bash "$DOTFILES_ROOT/script/install_asdf.sh"
  run bash "$DOTFILES_ROOT/script/install_node.sh"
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
  else
    run_sudo ufw allow 22/tcp
  fi
  run_sudo ufw default deny incoming
  run_sudo ufw default allow outgoing
  run_sudo ufw --force enable
}

enable_services() {
  echo "== Enabling sshd and cronie (postgresql.service stays disabled)"
  if [ "$DRY_RUN" -eq 1 ] || command -v systemctl >/dev/null 2>&1; then
    run_sudo systemctl enable --now sshd
    run_sudo systemctl enable --now cronie
  fi
}

audit_ssh_password_auth() {
  echo "== Auditing SSH password authentication"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run: sudo sshd -T (audit PasswordAuthentication)\n'
    return 0
  fi
  if ! command -v sshd >/dev/null 2>&1; then
    echo "arch/system_setup.sh: WARN: sshd not found; skipping SSH password-auth audit." >&2
    return 0
  fi
  local effective=""
  if [ "$(id -u)" -eq 0 ]; then
    effective="$(sshd -T 2>/dev/null || true)"
  else
    effective="$(sudo sshd -T 2>/dev/null || true)"
  fi
  if [ -z "$effective" ]; then
    echo "arch/system_setup.sh: WARN: could not read effective sshd -T output." >&2
    return 0
  fi
  if grep -iqE '^passwordauthentication[[:space:]]+yes$' <<<"$effective"; then
    if [ "$HARDEN_SSH" -eq 1 ]; then
      echo "arch/system_setup.sh: WARN: effective sshd config currently allows PasswordAuthentication yes; applying --harden-ssh." >&2
    else
      echo "arch/system_setup.sh: WARN: effective sshd config allows PasswordAuthentication yes. Re-run with --harden-ssh to disable password login." >&2
    fi
  else
    echo "arch/system_setup.sh: sshd PasswordAuthentication is not yes."
  fi
}

harden_ssh() {
  if [ "$HARDEN_SSH" -ne 1 ]; then
    return 0
  fi
  echo "== Hardening SSH (/etc/ssh/sshd_config.d/99-hardening.conf)"
  local conf="/etc/ssh/sshd_config.d/99-hardening.conf"
  local content
  content=$'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run: sudo mkdir -p /etc/ssh/sshd_config.d\n'
    printf 'would write: %s\n' "$conf"
    printf '  PasswordAuthentication no\n'
    printf '  KbdInteractiveAuthentication no\n'
    printf 'would run: sudo sshd -t\n'
    printf 'would run: sudo systemctl reload sshd\n'
    return 0
  fi
  local had_prev=0 backup=""
  if [ -e "$conf" ]; then
    had_prev=1
    backup="$(mktemp)"
    run_sudo cp -p "$conf" "$backup"
  fi
  run_sudo mkdir -p /etc/ssh/sshd_config.d
  if [ "$(id -u)" -eq 0 ]; then
    printf '%s' "$content" | tee "$conf" >/dev/null
  else
    printf '%s' "$content" | sudo tee "$conf" >/dev/null
  fi
  if ! run_sudo sshd -t; then
    echo "arch/system_setup.sh: error: sshd -t failed; refusing to reload sshd." >&2
    if [ "$had_prev" -eq 1 ]; then
      run_sudo cp -p "$backup" "$conf" || true
      run_sudo rm -f "$backup" || true
    else
      run_sudo rm -f "$conf" || true
    fi
    return 1
  fi
  [ -n "$backup" ] && run_sudo rm -f "$backup"
  run_sudo systemctl reload sshd
}

main() {
  parse_args "$@"
  echo "System setup for headless Arch Linux fleet node"
  install_packages
  setup_zsh
  install_local_bin
  setup_dotfiles_links
  bootstrap_runtime
  configure_ufw
  enable_services
  audit_ssh_password_auth
  harden_ssh
  echo "Arch headless setup complete."
}

main "$@"
