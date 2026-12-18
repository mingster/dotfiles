#!/usr/bin/env bash
# Idempotent: safe to re-run. Always points ~/dotfiles at this repo and refreshes home symlinks,
# then delegates to the platform system_setup.sh. Individual installs inside system_setup are
# guarded so already-installed software is skipped.
# Use pwd -P so DOTFILES_ROOT is the real filesystem path (avoids symlink loops when ~/dotfiles
# or the repo path repeats the same link chain).
DOTFILES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# --server or DOTFILES_MAC_SERVER=1: a headless or agent Mac. macOS runs mac/install_mac_server.sh
# instead of mac/system_setup.sh, and the desktop app setups (Claude Desktop, Obsidian, VS Code, Zed) are skipped.
server=0
[ "${DOTFILES_MAC_SERVER:-}" = "1" ] && server=1
for arg in "$@"; do
  case "$arg" in
    --server) server=1 ;;
    *)
      echo "install: unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

# A linked worktree (agent or review copy) must never repoint the account's real home at itself.
# Same test home rule as setup-agent-skills.sh, checked before the first write to HOME (#797).
# shellcheck disable=SC1091
. "$DOTFILES_ROOT/script/lib/dotfiles-source.sh"
if ! test_home && main_checkout=$(worktree_main "$DOTFILES_ROOT"); then
  echo "install: error: $DOTFILES_ROOT is a linked worktree; run it from the main checkout $main_checkout, or set HOME to a temp dir." >&2
  exit 1
fi

if [ -e "$HOME/dotfiles" ] && [ ! -L "$HOME/dotfiles" ]; then
  echo "install: error: $HOME/dotfiles exists and is not a symlink. Remove or rename it, then re-run." >&2
  exit 1
fi

ln -sfn "$DOTFILES_ROOT" "$HOME/dotfiles"
echo "install: $HOME/dotfiles -> $DOTFILES_ROOT"

echo 'create / refresh symlinks...'

ln -sfn "$DOTFILES_ROOT/.csvignore" "$HOME/.csvignore"
ln -sfn "$DOTFILES_ROOT/.editorconfig" "$HOME/.editorconfig"
ln -sfn "$DOTFILES_ROOT/.gitattributes" "$HOME/.gitattributes"

architecture=$(uname -m)
if [ "$architecture" == "arm64" ]; then
  cp -f "$DOTFILES_ROOT/.gitconfig" "$HOME/.gitconfig"

elif [ "$architecture" == "x86_64" ]; then
  if [ -f "$DOTFILES_ROOT/.gitconfig-x64" ]; then
    cp -f "$DOTFILES_ROOT/.gitconfig-x64" "$HOME/.gitconfig"
  else
    cp -f "$DOTFILES_ROOT/.gitconfig" "$HOME/.gitconfig"
  fi

else
    echo "Unknown architecture: $architecture"
fi

ln -sfn "$DOTFILES_ROOT/.gitflow_export" "$HOME/.gitflow_export"
ln -sfn "$DOTFILES_ROOT/.gitignore" "$HOME/.gitignore"
ln -sfn "$DOTFILES_ROOT/.gitignore_global" "$HOME/.gitignore_global"
ln -sfn "$DOTFILES_ROOT/.hgignore_global" "$HOME/.hgignore_global"
ln -sfn "$DOTFILES_ROOT/.nanorc" "$HOME/.nanorc"
ln -sfn "$DOTFILES_ROOT/.vimrc" "$HOME/.vimrc"
ln -sfn "$DOTFILES_ROOT/.vim" "$HOME/.vim"
ln -sfn "$DOTFILES_ROOT/.zshenv" "$HOME/.zshenv"
ln -sfn "$DOTFILES_ROOT/.zprofile" "$HOME/.zprofile"
ln -sfn "$DOTFILES_ROOT/.zshrc" "$HOME/.zshrc"
ln -sfn "$DOTFILES_ROOT/.zlogin" "$HOME/.zlogin"
rm -f "$HOME/.p10k.zsh"
mkdir -p "$HOME/.config"
ln -sfn "$DOTFILES_ROOT/.config/starship.toml" "$HOME/.config/starship.toml"

git config --global core.excludesfile "$DOTFILES_ROOT/.gitignore_global"
git config --global core.attributesfile "$DOTFILES_ROOT/.gitattributes"
# Hooks in .githooks: commit-msg checks names, pre-push refuses agent pushes to main (#1687).
git -C "$DOTFILES_ROOT" config core.hooksPath .githooks

# Skills are wired even when software installation is skipped.
DOTFILES="$DOTFILES_ROOT" bash "$DOTFILES_ROOT/script/setup-agent-skills.sh" || exit 1

# Platform-specific full system setup (Homebrew stack, distro packages, etc.).
# Each install inside system_setup.sh is guarded; already-installed items are skipped.
# Set DOTFILES_SKIP_SYSTEM_SETUP=1 to skip entirely (CI, unsupported distro, etc.).

if [ "${DOTFILES_SKIP_SYSTEM_SETUP:-}" = "1" ]; then
  echo "dotfiles: DOTFILES_SKIP_SYSTEM_SETUP=1 — skipping system_setup scripts."
  [ "${DOTFILES_SKIP_SETUP_CHECK:-}" = "1" ] && exit 0
  bash "$DOTFILES_ROOT/script/setup-check.sh"
  exit $?
fi

case "$OSTYPE" in
  darwin*)
    if [ "$server" -eq 1 ]; then
      echo "dotfiles: macOS server, running mac/install_mac_server.sh"
      bash "$DOTFILES_ROOT/mac/install_mac_server.sh"
    else
      echo "dotfiles: macOS — running mac/system_setup.sh"
      bash "$DOTFILES_ROOT/mac/system_setup.sh"
    fi
    ;;
  linux-gnu* | linux-musl*)
    if [ ! -r /etc/os-release ]; then
      echo "dotfiles: Linux but /etc/os-release not readable; skipping system_setup." >&2
      bash "$DOTFILES_ROOT/script/setup-check.sh"
      exit $?
    fi
    # shellcheck source=/dev/null
    . /etc/os-release
    case "${ID:-}" in
      arch)
        echo "dotfiles: Arch Linux — running arch/system_setup.sh"
        bash "$DOTFILES_ROOT/arch/system_setup.sh"
        ;;
      debian | ubuntu | linuxmint | pop | zorin)
        echo "dotfiles: ${ID} — running debian/system_setup.sh"
        bash "$DOTFILES_ROOT/debian/system_setup.sh"
        ;;
      *)
        if echo "${ID_LIKE:-}" | grep -q 'arch'; then
          echo "dotfiles: Arch-like ($ID) — running arch/system_setup.sh"
          bash "$DOTFILES_ROOT/arch/system_setup.sh"
        elif echo "${ID_LIKE:-}" | grep -q 'debian'; then
          echo "dotfiles: Debian-like ($ID) — running debian/system_setup.sh"
          bash "$DOTFILES_ROOT/debian/system_setup.sh"
        else
          echo "dotfiles: unsupported Linux distro ID=${ID:-unknown} ID_LIKE=${ID_LIKE:-none}" >&2
          echo "dotfiles: symlinks above are installed; add ID mapping in install.sh if needed." >&2
        fi
        ;;
    esac
    ;;
  msys* | cygwin*)
    echo "dotfiles: Windows ($OSTYPE) — no system_setup; symlinks above may not apply."
    ;;
  *)
    echo "dotfiles: unknown OSTYPE=$OSTYPE — no system_setup."
    ;;
esac

# Platform setup above supplies asdf/Node. Skip mode returned before any installs.
bash "$DOTFILES_ROOT/script/install-agent-clis.sh" || exit 1

# AI tooling and editor config (install app first if needed, then configure)
bash "$DOTFILES_ROOT/script/setup-claude-code.sh"
[ "$server" -eq 1 ] || bash "$DOTFILES_ROOT/script/setup-claude-desktop.sh"
bash "$DOTFILES_ROOT/script/setup-cursor.sh"
bash "$DOTFILES_ROOT/script/setup-orca.sh"
[ "$server" -eq 1 ] || bash "$DOTFILES_ROOT/script/setup-obsidian.sh"
[ "$server" -eq 1 ] || bash "$DOTFILES_ROOT/script/setup-vscode.sh"
bash "$DOTFILES_ROOT/script/setup-antigravity.sh"
[ "$server" -eq 1 ] || bash "$DOTFILES_ROOT/script/setup-zed.sh"
bash "$DOTFILES_ROOT/script/setup-grok.sh"

case "$OSTYPE" in
  darwin*)
    echo ""
    echo "dotfiles: run mac/osx.sh to apply macOS system defaults:"
    echo "  bash $DOTFILES_ROOT/mac/osx.sh"
    ;;
esac

# DOTFILES_SKIP_SETUP_CHECK=1 skips the host readiness check (tests run in a bare temp HOME).
if [ "${DOTFILES_SKIP_SETUP_CHECK:-}" != "1" ]; then
  bash "$DOTFILES_ROOT/script/check-agent-startup.sh" || exit 1
  bash "$DOTFILES_ROOT/script/setup-check.sh"
fi
