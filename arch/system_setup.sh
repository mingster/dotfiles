#!/bin/bash

set -e
trap 'catch $? $LINENO' EXIT

catch() {
    if [ "$1" != "0" ]; then
        echo ""
        echo -e "\033[1;31mInstallation failed!\033[0m"
        echo -e "\033[1;31mError $1 occurred on $2\033[0m"
        echo ""
    fi
}

simple() {

    echo ""
    echo -e "\033[1;35mSystem Setup for arch\033[0m"
    echo ""

    # https://wiki.archlinux.org/title/Display_Power_Management_Signaling
    # xset needs a running X server and DISPLAY (skip SSH, headless, Wayland-only).
    if [ -n "${DISPLAY:-}" ] && command -v xset >/dev/null 2>&1; then
        xset s 180 180 2>/dev/null || true
    else
        echo "Skipping xset (no DISPLAY or not under X11)."
    fi

    echo ""
    echo -e "\033[1;35mInstalling applications...\033[0m"
    echo ""

    echo ""
    echo -e "\033[1;35mAgent-team core dependencies\033[0m"
    echo ""
    # Core: minimal set for the agent team and remote hosts.
    sudo pacman -S --noconfirm --needed openssh rsync wget curl unzip ufw cron
    sudo pacman -S --noconfirm --needed git github-cli jq shellcheck zsh

    echo ""
    echo -e "\033[1;35m zsh shell \033[0m"
    echo ""
    if ! grep -qxF "$(command -v zsh)" /etc/shells; then
        command -v zsh | sudo tee -a /etc/shells
    fi

    # ----------------------------------------------------------------------------------------------
    # Permissions
    # ----------------------------------------------------------------------------------------------

    echo ""
    echo -e "\033[1;35mMaking sure configs and scripts are executable...\033[0m"
    echo ""

    chmod +x $HOME/dotfiles/arch/*.sh
    chmod +x $HOME/dotfiles/script/*.sh

    # create missing directories and files
    if [ ! -d ${HOME}/.local/bin ]; then
        mkdir -p ${HOME}/.local/bin
        cp $HOME/dotfiles/arch/bin/* ${HOME}/.local/bin/
        chmod +x ${HOME}/.local/bin/*
    fi

    # ----------------------------------------------------------------------------------------------
    # Directories, symlinks, and configs
    # ----------------------------------------------------------------------------------------------

    echo ""
    echo -e "\033[1;35mSetting up directories and symlinks...\033[0m"
    echo ""

    # symlinks
    ln -sfn "$HOME/dotfiles/.config/.inputrc" "$HOME/.inputrc"

    bash "$HOME/dotfiles/script/install_asdf.sh"
    sh "$HOME/dotfiles/script/install_node.sh"

    case "$SHELL" in
        */zsh) ;;
        *)
            echo 'change default shell to zsh'
            chsh -s "$(command -v zsh)"
            ;;
    esac

    bash "$HOME/dotfiles/script/setup-agent-skills.sh"

    bash "$HOME/dotfiles/script/install_claude.sh"

    bash "$HOME/dotfiles/script/setup-claude-code.sh"
    # Claude Desktop on Linux uses ~/.config/Claude/ (if installed via AppImage/Flatpak).
    # The mac-specific setup script handles macOS ~/Library path; on Arch we just ensure
    # ~/.agents and ~/.claude are wired (already done above via setup-claude-code.sh).

    bash "$HOME/dotfiles/script/setup-cursor.sh"

    # ----------------------------------------------------------------------------------------------
    # Configure ufw
    # ----------------------------------------------------------------------------------------------

    # inside a VM?
    if [[ $(systemd-detect-virt) = *kvm* ]]; then
        echo ""
        echo -e "\033[0;35mInside a virtual machine, skipping UFW setup...\033[0m"
        echo ""
    else
        echo ""
        echo -e "\033[1;35mConfiguring UFW...\033[0m"
        echo ""
        sudo ufw default deny incoming
        sudo ufw default allow outgoing
        sudo ufw enable
        sudo ufw allow 22/tcp
        sudo ufw allow 80
        sudo ufw allow 443
        sudo ufw allow 1935
        sudo ufw allow 5900

        #sudo ufw allow syncthing
    fi

    sudo systemctl start sshd
    sudo systemctl enable sshd

    gh auth status >/dev/null 2>&1 || gh auth login

    # ----------------------------------------------------------------------------------------------
    # Workstation extras (DOTFILES_FULL=1 only)
    # ----------------------------------------------------------------------------------------------

    if [ "${DOTFILES_FULL:-0}" = "1" ]; then
        echo ""
        echo -e "\033[1;35mInstalling workstation extras...\033[0m"
        echo ""

        echo ""
        echo -e "\033[1;35myay\033[0m"
        echo ""
        if ! command -v yay >/dev/null 2>&1; then
            sudo pacman -S --needed git base-devel && git clone https://aur.archlinux.org/yay.git && cd yay && makepkg -si
            yay -Y --gendb
            if [ -d ./yay ]; then
                rm -rf yay
            fi
        else
            echo "yay already installed, skipping."
        fi

        sudo pacman -S --noconfirm --needed kdiff3 starship tmux lf kitty fastfetch fzf net-tools postgresql
        sudo pacman -S --noconfirm --needed chromium firefox

        echo ""
        echo -e "\033[1;35m nano editor \033[0m"
        echo ""
        sudo pacman -S --noconfirm --needed nano-syntax-highlighting
        if [ ! -d ${HOME}/GitHub ]; then
            mkdir -p ${HOME}/GitHub
        fi

        [ -d "$HOME/GitHub/nanorc" ] || git clone https://github.com/scopatz/nanorc.git "$HOME/GitHub/nanorc"

        echo ""
        echo -e "\033[1;35m micro editor \033[0m"
        echo ""
        sudo pacman -S --noconfirm --needed micro
        micro -plugin install editorconfig
        micro -plugin install fzf

        # lazygit
        if ! command -v lazygit >/dev/null 2>&1; then
            LG_VERSION=$(curl -fsSL https://api.github.com/repos/jesseduffield/lazygit/releases/latest | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/')
            cd /tmp &&
                wget "https://github.com/jesseduffield/lazygit/releases/download/v${LG_VERSION}/lazygit_${LG_VERSION}_Linux_x86_64.tar.gz" &&
                tar xfv "lazygit_${LG_VERSION}_Linux_x86_64.tar.gz" &&
                sudo cp lazygit /usr/bin/ &&
                rm -f "lazygit_${LG_VERSION}_Linux_x86_64.tar.gz"
        else
            echo "lazygit already installed, skipping."
        fi

        # fonts
        mkdir -p $HOME/.local/share/fonts

        if [ ! -d "$HOME/.local/share/fonts/Hack" ]; then
            cd /tmp
            wget "https://github.com/ryanoasis/nerd-fonts/releases/download/v3.3.0/Hack.zip"
            unzip "Hack.zip" -d "$HOME/.local/share/fonts/Hack/"
            rm "Hack.zip"
            fc-cache -f -v
        else
            echo "Hack Nerd Font already installed, skipping."
        fi

        ln -sfn "$HOME/dotfiles/.config/kitty" "$HOME/.config/kitty"
        ln -sfn "$HOME/dotfiles/.config/tmux" "$HOME/.config/tmux"
        ln -sfn "$HOME/dotfiles/.config/lazygit" "$HOME/.config/lazygit"

        sh "$HOME/dotfiles/script/install_java_dev.sh"

        bash "$HOME/dotfiles/script/install_zed.sh"

        echo 'bluetooth'
        # https://www.jeremymorgan.com/tutorials/linux/how-to-bluetooth-arch-linux/
        sudo pacman -S --noconfirm --needed bluez bluez-utils blueman

        # vscode
        yay -S --noconfirm --needed code
        bash "$HOME/dotfiles/script/setup-vscode.sh"

        ## update the system
        sudo pacman -S --noconfirm --needed ca-certificates
        sudo pacman -Syu

        # cursor
        yay -S --noconfirm --needed cursor-bin

        bash "$HOME/dotfiles/script/install_aws_cli.sh"
        bash "$HOME/dotfiles/script/install_gcloud.sh"

        if [ -f "$HOME/dotfiles/arch/install_misc_software.sh" ]; then
            bash "$HOME/dotfiles/arch/install_misc_software.sh"
        fi
    fi

}

simple

echo ""
echo -e "\033[1;32mEverything is set up, time to reboot!\033[0m"
echo ""
