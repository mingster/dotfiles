#!/usr/bin/env bash
# Install agent team needed software on macOS using Homebrew and asdf.
# Only installs packages required for agent team coordination and workers,
# avoiding extraneous personal or desktop applications.
# Safe to re-run (idempotent).
#
# Usage: mac/install_mac_server.sh [--dry-run] [--skip-casks] [--skip-agent-config] [--skip-tuneups] [--keep-spotlight] [--full-osx-defaults]
set -euo pipefail

DOTFILES="${DOTFILES:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)}"
MAC_SERVER_LOCAL="${MAC_SERVER_LOCAL:-$DOTFILES/mac/install_mac_server.local.conf}"
if [ -f "$MAC_SERVER_LOCAL" ]; then
  # shellcheck source=/dev/null
  . "$MAC_SERVER_LOCAL"
fi
# Optional bash array MAC_SERVER_ASDF_TOOL_VERSIONS: paths to .tool-versions (set in local conf).

dry=0
skip_casks=0
skip_agent_config=0
skip_tuneups=0
disable_spotlight=1
full_osx_defaults=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --skip-casks) skip_casks=1 ;;
    --skip-agent-config) skip_agent_config=1 ;;
    --skip-tuneups) skip_tuneups=1 ;;
    --keep-spotlight | --enable-spotlight) disable_spotlight=0 ;;
    --disable-spotlight) disable_spotlight=1 ;;
    --full-osx-defaults) full_osx_defaults=1 ;;
    -h | --help)
      sed -n '2,8p' "$0" | sed 's/^# *//'
      exit 0
      ;;
    *)
      echo "mac/install_mac_server.sh: unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "mac/install_mac_server.sh: error: macOS (Darwin) required." >&2
  exit 1
fi

step() { printf '\n== %s\n' "$*"; }
run() {
  if [ "$dry" -eq 1 ]; then
    printf 'would run: %s\n' "$*"
  else
    printf '+ %s\n' "$*"
    "$@"
  fi
}
# Like run_sudo, but never prompts (sudo -n) and returns the command's status.
try_sudo() {
  if [ "$dry" -eq 1 ]; then
    printf 'would run: sudo %s\n' "$*"
    return 0
  fi
  printf '+ sudo %s\n' "$*"
  if [ "$(id -u)" -eq 0 ]; then
    "$@" </dev/null
  else
    sudo -n "$@" </dev/null
  fi
}
# enable_daemon <name> <launchd label> <plist>: start a sharing service, or print the System Settings fallback.
enable_daemon() {
  local name=$1 label=$2 plist=$3
  if try_sudo launchctl enable "system/$label"; then
    if [ "$dry" -eq 0 ] && try_sudo launchctl print "system/$label" >/dev/null 2>&1; then
      return 0
    fi
    if try_sudo launchctl bootstrap system "$plist" || try_sudo launchctl load -w "$plist"; then
      return 0
    fi
  fi
  echo "note: macOS refused to turn on $name from the command line. Turn it on in System Settings > General > Sharing > $name (see docs/agents/fleet-host-setup.md)." >&2
}
run_sudo() {
  if [ "$dry" -eq 1 ]; then
    printf 'would run: sudo %s\n' "$*"
  else
    if [ "$(id -u)" -eq 0 ]; then
      "$@"
    elif command -v sudo >/dev/null 2>&1; then
      # -n: never wait on a password prompt; without a sudo ticket the tune-up is skipped.
      sudo -n "$@" 2>/dev/null || echo "note: root tuneup skipped: $*"
    fi
  fi
}

prioritize_ethernet() {
  if ! command -v networksetup >/dev/null 2>&1; then
    return 0
  fi
  local all_services=() wired=() wifi=() s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    s="${s#\* }"
    all_services+=("$s")
    case "$s" in
      *Wi-Fi* | *WiFi* | *AirPort*) wifi+=("$s") ;;
      *) wired+=("$s") ;;
    esac
  done < <(networksetup -listnetworkserviceorder 2>/dev/null | awk -F'\) ' '/^\([0-9]+\)/ { print $2 }')

  if [ "${#wired[@]}" -gt 0 ] && [ "${#wifi[@]}" -gt 0 ]; then
    local new_order=("${wired[@]}" "${wifi[@]}")
    if [ "${all_services[*]}" != "${new_order[*]}" ]; then
      run_sudo networksetup -ordernetworkservices "${new_order[@]}"
    fi
  fi
}

export PATH="$HOME/.local/bin:$HOME/.bun/bin:$PATH"
# No yes or no questions: the Homebrew installer and npx read these.
export NONINTERACTIVE=1 npm_config_yes=true

# agent-team.sh machine wires HOME only from ~/dotfiles, so link it to this checkout first, as install.sh does.
# shellcheck disable=SC1091
. "$DOTFILES/script/lib/dotfiles-source.sh"
if [ "$(cd "$HOME/dotfiles" 2>/dev/null && pwd -P)" != "$DOTFILES" ]; then
  if ! test_home && main_checkout=$(worktree_main "$DOTFILES"); then
    echo "mac/install_mac_server.sh: error: $DOTFILES is a linked worktree; run it from the main checkout $main_checkout." >&2
    exit 1
  fi
  if [ -e "$HOME/dotfiles" ] && [ ! -L "$HOME/dotfiles" ]; then
    echo "mac/install_mac_server.sh: error: $HOME/dotfiles exists and is not a symlink. Remove or rename it, then re-run." >&2
    exit 1
  fi
  run ln -sfn "$DOTFILES" "$HOME/dotfiles"
fi

# Ask for the password once, if a terminal is attached; silent while the sudo ticket is fresh.
# sudo reads the password from the terminal itself, so stdin can go to /dev/null: any other
# program that waits for an answer gets end of input instead of stopping the run.
have_tty=0
[ -t 0 ] && have_tty=1
exec </dev/null
ask_sudo() {
  if [ "$dry" -eq 0 ] && [ "$(id -u)" -ne 0 ] && [ "$have_tty" -eq 1 ] && command -v sudo >/dev/null 2>&1; then
    sudo -n true 2>/dev/null || sudo -v || echo "note: no sudo; root tune-ups will be skipped"
  fi
}
ask_sudo
# Keep the ticket fresh until the script ends.
if [ "$dry" -eq 0 ] && sudo -n true 2>/dev/null; then
  (while sleep 50; do kill -0 "$$" 2>/dev/null && sudo -n true 2>/dev/null || exit 0; done) >/dev/null 2>&1 &
fi

step "Homebrew check"
if ! command -v brew >/dev/null 2>&1; then
  if [ "$dry" -eq 1 ]; then
    echo "would run: NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
  else
    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || exit 1
  fi
fi

# Configure Homebrew shell environment for the current process (the brew on PATH first).
for brew_bin in "$(command -v brew || true)" /opt/homebrew/bin/brew /usr/local/bin/brew; do
  if [ -n "$brew_bin" ] && [ -x "$brew_bin" ]; then
    eval "$("$brew_bin" shellenv)"
    break
  fi
done

# Persist Homebrew, asdf shims and bun if missing, so a non-interactive login shell over
# ssh (zsh -lc) finds them too. A symlinked ~/.zprofile points into the dotfiles repo
# (install.sh links it), so writing there would dirty a tracked file: use ~/.zshenv.local,
# which the tracked .zshenv sources for every zsh.
profile="$HOME/.zprofile"
[ -L "$profile" ] && profile="$HOME/.zshenv.local"
# shellcheck disable=SC2016
if [ "$dry" -eq 1 ]; then
  echo "would run: add the Homebrew, asdf shims and ~/.bun/bin PATH lines to $profile (if missing)"
else
  arch=$(uname -m)
  if [ "$arch" = "arm64" ] && [ -x /opt/homebrew/bin/brew ]; then
    if ! grep -q '/opt/homebrew/bin/brew shellenv' "$profile" 2>/dev/null; then
      echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> "$profile"
    fi
  elif [ "$arch" = "x86_64" ] && [ -x /usr/local/bin/brew ]; then
    if ! grep -q '/usr/local/bin/brew shellenv' "$profile" 2>/dev/null; then
      echo 'eval "$(/usr/local/bin/brew shellenv)"' >> "$profile"
    fi
  fi
  if ! grep -q 'asdf}/shims' "$profile" 2>/dev/null; then
    echo 'export PATH="${ASDF_DATA_DIR:-$HOME/.asdf}/shims:$PATH"' >> "$profile"
  fi
  if ! grep -q '\.bun/bin' "$profile" 2>/dev/null; then
    echo 'export PATH="$HOME/.bun/bin:$PATH"' >> "$profile"
  fi
fi

step "Homebrew formulas (agent team dependencies)"
formulae=(
  coreutils
  curl
  git
  rsync
  wget
  unzip
  gh
  jq
  tmux
  asdf
  starship
  lazygit
  zsh-completions
  libpq
)

for pkg in "${formulae[@]}"; do
  if [ "$dry" -eq 1 ]; then
    echo "would run: brew install $pkg (if missing)"
  else
    brew list "$pkg" >/dev/null 2>&1 || run brew install "$pkg"
  fi
done

# libpq is keg-only: link it so psql and createdb (head-checks, db tests) are on PATH.
if [ "$dry" -eq 1 ]; then
  echo "would run: brew link --force libpq (if psql is missing)"
elif ! command -v psql >/dev/null 2>&1; then
  run brew link --force libpq
fi

# zsh compinit refuses group-writable completion dirs ("insecure directories") and asks
# "[y]" in every new shell, which also eats the first command a non-interactive agent types.
# Homebrew's completion dirs are not on a bare zsh fpath, so add them before the audit.
if [ "$dry" -eq 1 ]; then
  echo "would run: chmod g-w on insecure zsh completion directories (Homebrew share/zsh included)"
else
  # shellcheck disable=SC2016
  insecure="$(zsh -fc 'fpath=("$1"/share/zsh-completions "$1"/share/zsh/site-functions $fpath); autoload -Uz compaudit; compaudit' zsh "$(brew --prefix 2>/dev/null)" 2>/dev/null || true)"
  if [ -n "$insecure" ]; then
    while IFS= read -r d; do
      [ -n "$d" ] && run chmod g-w "$d"
    done <<<"$insecure"
  fi
fi

step "Shell and tool config (starship, lazygit)"
# link_config <source> <target>: link a missing or already linked target; a real file or
# folder there is the user's own, so it stays and the run prints a note.
link_config() {
  if [ -e "$2" ] && [ ! -L "$2" ]; then
    echo "note: $2 exists and is not a link; kept. Move it away and rerun to use $1." >&2
  else
    run ln -sfn "$1" "$2"
  fi
}
run mkdir -p "$HOME/.config" "$HOME/Library/Application Support/lazygit"
# .zshrc runs starship init; link it and .zshenv when this script runs without install.sh.
link_config "$DOTFILES/.zshrc" "$HOME/.zshrc"
link_config "$DOTFILES/.zshenv" "$HOME/.zshenv"
link_config "$DOTFILES/.config/starship.toml" "$HOME/.config/starship.toml"
link_config "$DOTFILES/.config/lazygit" "$HOME/.config/lazygit"
link_config "$DOTFILES/.config/lazygit/config.yml" "$HOME/Library/Application Support/lazygit/config.yml"

if [ "$skip_casks" -eq 0 ]; then
  step "Homebrew casks (Orca, Cursor, Antigravity, Chrome Dev)"
  dev_casks=(
    stablyai/orca/orca
    cursor
    antigravity
    antigravity-ide
    font-hack-nerd-font
    kitty
  )
  for cask in "${dev_casks[@]}"; do
    if [ "$dry" -eq 1 ]; then
      echo "would run: brew install --cask $cask (if missing)"
    else
      brew list --cask "$cask" >/dev/null 2>&1 || run brew install --cask "$cask"
    fi
  done

  # Chrome Dev for CDP browser automation and agent UI testing
  if [ "$dry" -eq 1 ]; then
    echo "would run: brew install --cask google-chrome@dev (if missing)"
  else
    brew list --cask google-chrome@dev >/dev/null 2>&1 || run brew install --cask google-chrome@dev
  fi
fi

step "asdf toolchains (Python and Node.js)"
# Add asdf shims to PATH for this process
export PATH="${ASDF_DATA_DIR:-$HOME/.asdf}/shims:$PATH"
if [ -f "$HOME/.asdf/asdf.sh" ]; then
  # shellcheck source=/dev/null
  . "$HOME/.asdf/asdf.sh"
elif command -v brew >/dev/null 2>&1 && [ -f "$(brew --prefix asdf 2>/dev/null)/libexec/asdf.sh" ]; then
  # shellcheck source=/dev/null
  . "$(brew --prefix asdf)/libexec/asdf.sh"
fi

if [ "$dry" -eq 1 ]; then
  echo "would run: bootstrap-asdf-tools.sh (install pinned python and nodejs from .tool-versions)"
else
  run bash "$DOTFILES/script/bootstrap-asdf-tools.sh" --dotfiles "$DOTFILES"
  if command -v asdf >/dev/null 2>&1; then
    run asdf reshim python 2>/dev/null || true
    run asdf reshim nodejs 2>/dev/null || true
  fi
fi

# Product repos pin their own node. Install the pin where a checkout exists, so
# elon-startup.sh and bun do not find a missing version later.
_asdf_repo_count=0
if [ -n "${MAC_SERVER_ASDF_TOOL_VERSIONS+set}" ]; then
  _asdf_repo_count=${#MAC_SERVER_ASDF_TOOL_VERSIONS[@]}
fi
if [ "$_asdf_repo_count" -eq 0 ]; then
  echo "WARN: MAC_SERVER_ASDF_TOOL_VERSIONS unset or empty; no per-repo asdf install (set MAC_SERVER_ASDF_TOOL_VERSIONS in $MAC_SERVER_LOCAL)" >&2
fi
if [ "$dry" -eq 1 ]; then
  if [ "$_asdf_repo_count" -gt 0 ]; then
    echo "would run: asdf install in each repo with a .tool-versions ($MAC_SERVER_LOCAL)"
  fi
elif command -v asdf >/dev/null 2>&1 && [ "$_asdf_repo_count" -gt 0 ]; then
  for tv in "${MAC_SERVER_ASDF_TOOL_VERSIONS[@]}"; do
    [ -f "$tv" ] || continue
    (cd "$(dirname "$tv")" && run asdf install) || echo "WARN: asdf install failed for $tv" >&2
  done
fi
unset _asdf_repo_count

step "Agent provider CLIs and developer tools"
if ! command -v bun >/dev/null 2>&1; then
  if [ "$dry" -eq 1 ]; then
    echo "would run: install bun via https://bun.sh/install"
  else
    curl -fsSL https://bun.sh/install | bash
    export PATH="$HOME/.bun/bin:$PATH"
  fi
fi

if ! command -v claude >/dev/null 2>&1; then
  if [ "$dry" -eq 1 ]; then
    echo "would run: install Claude Code CLI via script/install_claude.sh"
  else
    run bash "$DOTFILES/script/install_claude.sh"
  fi
fi

if ! command -v agent >/dev/null 2>&1 && ! command -v cursor-agent >/dev/null 2>&1; then
  if [ "$dry" -eq 1 ]; then
    echo "would run: install Cursor agent CLI via https://cursor.com/install"
  else
    curl -fsSL https://cursor.com/install | bash
  fi
fi

if ! command -v agy >/dev/null 2>&1; then
  if [ "$dry" -eq 1 ]; then
    echo "would run: install Antigravity CLI via https://antigravity.google/cli/install.sh"
  else
    curl -fsSL https://antigravity.google/cli/install.sh | bash
  fi
fi

# Install and align all fleet agent CLIs (claude, grok, agy)
if [ "$dry" -eq 1 ]; then
  echo "would run: bash $DOTFILES/script/install-agent-clis.sh"
else
  run bash "$DOTFILES/script/install-agent-clis.sh" || echo "WARN: install-agent-clis.sh reported a CLI issue." >&2
fi

# Playwright browsers for agent UI testing and verification
if [ "$dry" -eq 1 ]; then
  echo "would run: npx --yes playwright install chromium firefox webkit"
else
  if command -v npx >/dev/null 2>&1; then
    run npx --yes playwright install chromium firefox webkit || echo "WARN: Playwright browser install had warnings." >&2
  fi
fi

if [ "$skip_tuneups" -eq 0 ]; then
  step "Mac tune-ups (system defaults and server performance)"
  ask_sudo

  # Server performance mode attempt (requires Recovery Mode on Apple Silicon when SIP is enabled)
  if [ "$dry" -eq 1 ]; then
    echo "would run: sudo nvram boot-args=\"serverperfmode=1 ...\" (safe attempt)"
  else
    existing_boot_args="$(nvram boot-args 2>/dev/null | cut -f 2- || true)"
    if [[ "$existing_boot_args" != *"serverperfmode=1"* ]]; then
      run_sudo nvram boot-args="serverperfmode=1 $existing_boot_args" 2>/dev/null || true
    fi
  fi

  # Power and sleep settings: keep server awake and restart on power recovery
  if command -v pmset >/dev/null 2>&1; then
    run_sudo pmset -a sleep 0 disksleep 0 displaysleep 0
    run_sudo pmset -a womp 1
    run_sudo pmset -a autorestart 1
    run_sudo pmset -a autorestartatconnect 1
    run_sudo pmset -a standby 0
    run_sudo pmset -a hibernatemode 0
    run_sudo pmset -a powernap 0
    run_sudo pmset -a tcpkeepalive 1
    run_sudo pmset -a ttyskeepawake 1
    run_sudo pmset -a lowpowermode 0
    run_sudo pmset -a networkoversleep 0
  fi

  # Disable unattended macOS auto-reboots and logout state restore
  run_sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -int 0
  run_sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -int 0
  run defaults write com.apple.loginwindow TALLogoutSavesState -bool false
  if command -v systemsetup >/dev/null 2>&1; then
    run_sudo systemsetup -setcomputersleep Never 2>/dev/null || true
    run_sudo systemsetup -setdisplaysleep Never 2>/dev/null || true
    run_sudo systemsetup -setharddisksleep Never 2>/dev/null || true
    run_sudo systemsetup -setrestartpowerfailure on 2>/dev/null || true
    run_sudo systemsetup -setrestartfreeze on 2>/dev/null || true
  fi

  # Sharing. Remote Login (ssh): the fleet reaches every host over ssh (fleet-pull, remote-heavy, Orca).
  # Screen Sharing recovers GUI prompts on a headless host. File Sharing (SMB) moves files between hosts.
  # macOS can refuse these (TCC, Full Disk Access): each refusal prints a System Settings hint and the run goes on.
  if [ "$dry" -eq 0 ] && [ "$(id -u)" -ne 0 ] && ! sudo -n true 2>/dev/null; then
    echo "note: no sudo; Remote Login, Screen Sharing and File Sharing skipped. Rerun from a terminal, or turn them on in System Settings > General > Sharing." >&2
  else
    if command -v systemsetup >/dev/null 2>&1; then
      try_sudo systemsetup -f -setremotelogin on || true
    fi
    if command -v launchctl >/dev/null 2>&1; then
      enable_daemon "Remote Login" com.openssh.sshd /System/Library/LaunchDaemons/ssh.plist
      enable_daemon "Screen Sharing" com.apple.screensharing /System/Library/LaunchDaemons/com.apple.screensharing.plist
      enable_daemon "File Sharing" com.apple.smbd /System/Library/LaunchDaemons/com.apple.smbd.plist
    fi
  fi

  # Network order: prioritize wired Ethernet over Wi-Fi
  prioritize_ethernet

  # Developer environment & UI tune-ups
  run defaults write com.apple.LaunchServices LSQuarantine -bool false
  run defaults write com.apple.CrashReporter DialogType none
  run defaults write NSGlobalDomain NSDisableAutomaticTermination -bool true
  run defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true
  run defaults write com.apple.desktopservices DSDontWriteUSBStores -bool true
  run defaults write com.apple.frameworks.diskimages skip-verify -bool true
  run defaults write com.apple.frameworks.diskimages skip-verify-locked -bool true
  run defaults write com.apple.frameworks.diskimages skip-verify-remote -bool true
  run defaults write NSGlobalDomain NSAutomaticQuoteSubstitutionEnabled -bool false
  run defaults write NSGlobalDomain NSAutomaticDashSubstitutionEnabled -bool false
  run defaults write NSGlobalDomain NSAutomaticSpellingCorrectionEnabled -bool false
  run defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false
  run defaults write NSGlobalDomain KeyRepeat -int 2
  run defaults write NSGlobalDomain InitialKeyRepeat -int 15
  run defaults write NSGlobalDomain AppleKeyboardUIMode -int 3
  run defaults write NSGlobalDomain NSDocumentSaveNewDocumentsToCloud -bool false
  run defaults write com.apple.finder AppleShowAllFiles -bool true
  run defaults write NSGlobalDomain AppleShowAllExtensions -bool true
  run defaults write com.apple.finder _FXShowPosixPathInTitle -bool true
  run defaults write com.apple.finder FXEnableExtensionChangeWarning -bool false

  # Prevent Spotlight from indexing high-churn agent workspace and store folders
  if [ "$dry" -eq 1 ]; then
    echo "would run: touch $HOME/orca/workspaces/.metadata_never_index"
    echo "would run: touch $HOME/.node-modules-store/.metadata_never_index"
  else
    mkdir -p "$HOME/orca/workspaces" "$HOME/.node-modules-store"
    touch "$HOME/orca/workspaces/.metadata_never_index" 2>/dev/null || true
    touch "$HOME/.node-modules-store/.metadata_never_index" 2>/dev/null || true
  fi

  # Spotlight indexing: disabled by default on server
  if [ "$disable_spotlight" -eq 1 ]; then
    if [ "$dry" -eq 1 ]; then
      echo "would run: sudo mdutil -i off -a"
    else
      run_sudo mdutil -i off -a
    fi
  fi

  if [ "$dry" -eq 1 ]; then
    echo "would run: chflags nohidden $HOME/Library"
  else
    chflags nohidden "$HOME/Library" 2>/dev/null || true
  fi

  if [ "$full_osx_defaults" -eq 1 ]; then
    step "Running full macOS defaults (mac/osx.sh)"
    run bash "$DOTFILES/mac/osx.sh"
  fi
fi

if [ "$skip_agent_config" -eq 0 ]; then
  step "Agent team machine configuration"
  if [ "$dry" -eq 1 ]; then
    run bash "$DOTFILES/script/agent-team.sh" machine --dry-run
  else
    run bash "$DOTFILES/script/agent-team.sh" machine
  fi
fi

if [ "$dry" -eq 0 ]; then
  step "Readiness verification"
  bash "$DOTFILES/script/setup-check.sh" || true
fi

echo ""
echo "mac/install_mac_server.sh completed successfully."
if [ "$dry" -eq 0 ]; then
  cat <<'NOTE'

Still by hand (sign-ins and macOS GUI permissions cannot be scripted):
  gh auth login
  claude            (sign in once)
  cursor-agent login
  agy               (sign in once)
  grok              (sign in once)
Complete the human GUI checklist in docs/agents/fleet-host-setup.md:
  macOS Privacy & Security (Local Network, Full Disk Access, Developer Tools),
  Sharing (confirm Remote Login, Screen Sharing, File Sharing), Orca pairing, heavy-gate calibration, and
  fleet automations (script/install-fleet-automations.sh --install).
If root tune-ups were skipped above, rerun this script from a terminal so sudo can ask for the password.
Then verify the host:
  bash script/check-fleet-host.sh
  bash script/elon-startup.sh --no-pull
NOTE
fi
