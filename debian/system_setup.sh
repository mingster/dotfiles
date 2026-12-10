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

    # ----------------------------------------------------------------------------------------------
    # Applications
    # ----------------------------------------------------------------------------------------------
    echo ""
    echo -e "\033[1;35mInstalling applications...\033[0m"
    echo ""

    # Core: minimal set for the agent team and remote hosts.
    sudo apt install -y git ufw rsync unzip curl wget
    sudo apt install -y jq shellcheck zsh

    # gh CLI (available in apt on Ubuntu 22.04+ / Debian 12+)
    if ! command -v gh >/dev/null 2>&1; then
        sudo apt install -y gh 2>/dev/null || {
            # Fallback: GitHub packages repo for older distros
            curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
                | sudo dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg
            sudo chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
                | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
            sudo apt update
            sudo apt install -y gh
        }
    fi

    # add zsh to system shells
    grep -qxF "$(command -v zsh)" /etc/shells || command -v zsh | sudo tee -a /etc/shells

    case "$SHELL" in
        */zsh) ;;
        *)
            echo 'change default shell to zsh'
            chsh -s "$(command -v zsh)"
            ;;
    esac

    bash "$HOME/dotfiles/script/install_asdf.sh"
    sh "$HOME/dotfiles/script/install_node.sh"

    bash "$HOME/dotfiles/script/setup-agent-skills.sh"

    bash "$HOME/dotfiles/script/install_claude.sh"
    bash "$HOME/dotfiles/script/setup-claude-code.sh"

    bash "$HOME/dotfiles/script/setup-cursor.sh"

    # symlinks
    ln -s -f ~/dotfiles/.config/.inputrc ~/.inputrc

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
        sudo ufw allow 22
        sudo ufw allow 80
        sudo ufw allow 443
        sudo ufw allow 1935
        sudo ufw allow 5900

        sudo ufw allow syncthing
    fi

    gh auth status >/dev/null 2>&1 || gh auth login

    # ----------------------------------------------------------------------------------------------
    # Workstation extras (DOTFILES_FULL=1 only)
    # ----------------------------------------------------------------------------------------------

    if [ "${DOTFILES_FULL:-}" = "1" ]; then
        echo ""
        echo -e "\033[1;35mInstalling workstation extras...\033[0m"
        echo ""

        sudo apt install -y \
            xorg build-essential apt-transport-https software-properties-common \
            make cmake suckless-tools pass lua5.4 \
            network-manager xinput feh arandr scrot \
            syncthing htop alsa-utils pulseaudio libavcodec-extra qpdfview inkscape \
            exfat-fuse libreoffice udiskie mpv xsecurelock psmisc brightnessctl \
            zram-tools

        sudo apt install -y wput postgresql-client
        sudo apt install -y kdiff3 tmux lf kitty fastfetch fzf
        sudo apt install -y chromium-browser

        # starship prompt
        if ! command -v starship >/dev/null 2>&1; then
            curl -sS https://starship.rs/install.sh | sh -s -- -y
        fi

        # micro editor
        sudo apt install -y micro
        micro -plugin install editorconfig
        micro -plugin install fzf

        # lazygit
        if ! command -v lazygit >/dev/null 2>&1; then
            cd /tmp
            LAZYGIT_VERSION=$(curl -fsSL "https://api.github.com/repos/jesseduffield/lazygit/releases/latest" | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/')
            curl -Lo lazygit.tar.gz "https://github.com/jesseduffield/lazygit/releases/download/v${LAZYGIT_VERSION}/lazygit_${LAZYGIT_VERSION}_Linux_x86_64.tar.gz"
            tar xf lazygit.tar.gz lazygit
            sudo install lazygit -D -t /usr/local/bin/
            rm -f lazygit.tar.gz lazygit
        else
            echo "lazygit already installed, skipping."
        fi

        sh "$HOME/dotfiles/script/install_java_dev.sh"
        bash "$HOME/dotfiles/script/install_zed.sh"

        #remove games
        sudo apt purge iagno lightsoff four-in-a-row gnome-robots pegsolitaire gnome-2048 hitori gnome-klotski gnome-mines gnome-mahjongg gnome-sudoku quadrapassel swell-foop gnome-tetravex gnome-taquin aisleriot gnome-chess five-or-more gnome-nibbles tali ; sudo apt autoremove

        ## Github Desktop for Ubuntu
        ## Get the @shiftkey package feed
        wget -qO - https://apt.packages.shiftkey.dev/gpg.key | gpg --dearmor | sudo tee /usr/share/keyrings/shiftkey-packages.gpg > /dev/null
        sudo sh -c 'echo "deb [arch=amd64 signed-by=/usr/share/keyrings/shiftkey-packages.gpg] https://apt.packages.shiftkey.dev/ubuntu/ any main" > /etc/apt/sources.list.d/shiftkey-packages.list'
        ## Install Github Desktop for Ubuntu
        sudo apt update && sudo apt install github-desktop


        # kvm/qemu
        if [[ $(systemd-detect-virt) = *kvm* ]]; then
            echo ""
            echo -e "\033[0;35mInside a virtual machine, skipping KVM/QEMU install...\033[0m"
            echo ""
        else
            echo ""
            echo -e "\033[1;35mInstalling KVM/QEMU...\033[0m"
            echo ""
            sudo apt install -y \
                qemu-kvm libvirt-clients libvirt-daemon-system bridge-utils virtinst \
                libvirt-daemon virt-manager
        fi

        # passmenu
        if ! command -v passmenu &> /dev/null; then
            sudo cp /usr/share/doc/pass/examples/dmenu/passmenu /usr/bin/passmenu
            sudo chmod +x /usr/bin/passmenu
        else
            echo ""
            echo -e "\033[0;35mpassmenu is already installed, skipping...\033[0m"
            echo ""
        fi

        # ----------------------------------------------------------------------------------------------
        # Appearance
        # ----------------------------------------------------------------------------------------------

        echo ""
        echo -e "\033[1;35mInstalling theme, icons, fonts...\033[0m"
        echo ""

        # arc gtk
        sudo apt install -y gtk2-engines-murrine arc-theme

        # papirus icons
        sudo sh -c "echo 'deb http://ppa.launchpad.net/papirus/papirus/ubuntu focal main' > /etc/apt/sources.list.d/papirus-ppa.list"
        sudo apt-key adv --recv-keys --keyserver keyserver.ubuntu.com E58A9D36647CAE7F
        sudo apt update
        sudo apt install papirus-icon-theme libreoffice-style-papirus

        # Hack Nerd font

        sudo apt install -y unzip fonts-recommended fonts-ubuntu fonts-font-awesome fonts-terminus
        mkdir -p ~/.local/share/fonts

        cd /tmp
        fonts=(
        "CascadiaCode"
        "FiraCode"
        "Hack"
        "Inconsolata"
        "JetBrainsMono"
        "Meslo"
        "Mononoki"
        "RobotoMono"
        "SourceCodePro"
        "UbuntuMono"
        )

        for font in "${fonts[@]}"
        do
            wget https://github.com/ryanoasis/nerd-fonts/releases/download/v3.1.1/$font.zip
        	unzip $font.zip -d $HOME/.local/share/fonts/$font/
            rm $font.zip
        done

        fc-cache -f -v

        # phinger cursors
        if [ ! -d "/usr/share/icons/phinger-cursors" ]; then
            wget -cO- https://github.com/phisch/phinger-cursors/releases/latest/download/phinger-cursors-variants.tar.bz2 | sudo tar xfj - -C /usr/share/icons
        else
            echo ""
            echo -e "\033[0;35phinger-cursors is already installed, skipping...\033[0m"
            echo ""
        fi

        # ----------------------------------------------------------------------------------------------
        # Directories, symlinks, and configs
        # ----------------------------------------------------------------------------------------------

        echo ""
        echo -e "\033[1;35mKeyboard delay...\033[0m"
        echo ""
        gsettings set org.gnome.desktop.peripherals.keyboard repeat-interval 25
        gsettings set org.gnome.desktop.peripherals.keyboard delay 200

        echo ""
        echo -e "\033[1;35mSetting up directories and symlinks...\033[0m"
        echo ""

        # create missing directories and files
            ## index.theme
        mkdir -p ~/.icons/default
        rm -rf ~/.icons/default/index.theme && cp ~/dotfiles/install_deb/index.theme ~/.icons/default/

        # workstation symlinks
        ln -s -f ~/dotfiles/.config/mimeapps.list ~/.config/mimeapps.list
        ln -s -f ~/dotfiles/.config/kitty ~/.config/kitty

        ln -s -f ~/dotfiles/config/index.theme ~/.icons/default/index.theme
        sudo ln -s -f ~/dotfiles/config/index.theme /usr/share/icons/default/index.theme

        ln -s -f ~/dotfiles/.config/tmux $HOME/.config/tmux
        ln -s -f ~/dotfiles/.config/lazygit $HOME/.config/lazygit

        # ----------------------------------------------------------------------------------------------
        # Change GRUB background
        # ----------------------------------------------------------------------------------------------

        echo ""
        echo -e "\033[1;35mChanging GRUB background...\033[0m"
        echo ""

        sudo cp ~/dotfiles/install_deb/wallpaper/wallpaper.png /boot/grub
        sudo update-grub


        # ----------------------------------------------------------------------------------------------
        # brosh - install firefox from apt first - https://support.mozilla.org/en-US/kb/install-firefox-linux
        # ----------------------------------------------------------------------------------------------
        wget https://github.com/browsh-org/browsh/releases/download/v1.8.0/browsh_1.8.0_linux_amd64.deb
        sudo apt install ./browsh_1.8.0_linux_amd64.deb
        rm ./browsh_1.8.0_linux_amd64.deb
    fi
}

simple

sudo systemctl disable ubuntu-advantage
sudo apt-get --assume-yes --purge remove ubuntu-advantage-tools ubuntu-pro-client
sudo apt autoremove -y
sudo apt-get update && sudo apt-get upgrade -y

echo ""
echo -e "\033[1;32mEverything is set up, time to reboot!\033[0m"
echo ""
