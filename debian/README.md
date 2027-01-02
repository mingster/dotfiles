# Debian and Ubuntu headless fleet setup

`debian/system_setup.sh` sets up a headless Debian 12/13 or Ubuntu 22/24 host for the agent team. It installs only the command line and runtime tools a fleet node needs. Desktop, X11, browser, font, icon, theme, wallpaper, media, VNC, RTMP, and personal app packages are excluded.

## Installed scope

`debian/system_setup.sh` runs `apt-get update` and `DEBIAN_FRONTEND=noninteractive apt-get install -y` for these packages:

`git`, `curl`, `ca-certificates`, `gnupg`, `jq`, `ripgrep`, `fd-find`, `zsh`, `tmux`, `stow`, `rsync`, `openssh-client`, `python3`, `python3-venv`, `unzip`, `shellcheck`, `ufw`, `unattended-upgrades`, `apt-listchanges`.

If `gh` is not already installed, the script adds the official GitHub CLI apt repository with a signed keyring under `/etc/apt/keyrings/githubcli-archive-keyring.gpg` (never `apt-key`) and installs `gh`.

The script also:

* Configures `zsh` as a valid shell in `/etc/shells` and switches the default shell when needed.
* Links `.config/tmux` to `~/.config/tmux` when present.
* Bootstraps `asdf`, Node.js, and `bun` via `script/install_asdf.sh` and `script/install_node.sh`, installing `bun` if still missing.
* Avoids Ubuntu only commands such as `ubuntu-advantage-tools` or PPAs so pure Debian 12/13 runs cleanly.

Agent skills and agent CLIs are installed separately by `install.sh`.

## Unattended security upgrades

The script installs `unattended-upgrades` and `apt-listchanges`, then writes two APT configuration files:

* `/etc/apt/apt.conf.d/20auto-upgrades` enables periodic package list updates and unattended upgrades.
* `/etc/apt/apt.conf.d/52unattended-upgrades-local` clears default origins, limits upgrades to Debian and Ubuntu security origins only, and sets `Unattended-Upgrade::Automatic-Reboot "false"`.

When systemd is active (`/run/systemd/system` exists and `systemctl` is available), it enables and starts `apt-daily.timer` and `apt-daily-upgrade.timer`. It skips enabling timers under `--dry-run` or when systemd is absent.

## Firewall (UFW)

UFW rules always allow SSH before setting `default deny incoming` and enabling the firewall. The script does not open ports `80`, `443`, `1935`, or `5900`, and it does not skip UFW inside KVM virtual machines. When systemd is active, it also runs `systemctl enable ufw` so rules persist across reboot.

Re-running `sh install.sh` on an existing KVM Debian or Ubuntu node now enables UFW with only SSH allowed. Previous versions skipped UFW on KVM, so open required service ports explicitly, or run `debian/system_setup.sh --skip-ufw`.

* Default (no `--ssh-allow`): preserves existing scoped `ALLOW` rules and any `LIMIT` rules for `22/tcp`, `22`, or `OpenSSH` reported by `ufw status` instead of adding broad `allow 22/tcp`. If no such SSH rule exists, runs `ufw allow 22/tcp`.
* Scoped allowlist: pass `--ssh-allow <ip,...>` with comma separated IPv4 or IPv6 addresses or CIDRs (repeat the flag to accumulate entries). Each entry gets `ufw allow from <ip> to any port 22 proto tcp` first, then broad `22/tcp`, `22`, and `OpenSSH` allow and limit rules are deleted.
* Opt out: pass `--skip-ufw` to skip all UFW commands.

Invalid `--ssh-allow` entries, combining `--skip-ufw` with `--ssh-allow`, and unknown flags exit with status 2 before modifying packages, APT config, UFW, or SSH config.

## SSH password authentication audit and hardening

The script resolves `sshd` with `/usr/sbin:/sbin` on `PATH`, inspects effective `sshd -T` output (catching cloud-init drop-ins such as `50-cloud-init.conf`), and prints a warning to stderr when `passwordauthentication yes` is active.

Pass `--harden-ssh` to write `/etc/ssh/sshd_config.d/00-hardening.conf`:

```text
PasswordAuthentication no
KbdInteractiveAuthentication no
```

Before writing `00-hardening.conf`, `--harden-ssh` checks that the signing in user has at least one usable public key in `~/.ssh/authorized_keys` (resolving `SUDO_USER` when run via `sudo`, and validating keys with `ssh-keygen -l -f -` when available). If no usable key is found, the script stops with an error and writes nothing, preventing a lockout on password only hosts.

Because OpenSSH uses first match wins, `00-hardening.conf` overrides later drop-ins such as `50-cloud-init.conf`. Before reloading `ssh` (falling back to `sshd` if needed), the script validates the config with `sshd -t`. If `sshd -t` fails, it restores the prior file (or removes the new file), refuses to reload, and exits non zero. After reloading, it re-checks effective `sshd -T` output and fails if `PasswordAuthentication` or `KbdInteractiveAuthentication` is still `yes`.

## Usage

```bash
# Preview actions without changing the host
bash debian/system_setup.sh --dry-run

# Default setup (called by install.sh)
bash debian/system_setup.sh

# Scoped SSH allowlist and password auth hardening
bash debian/system_setup.sh --ssh-allow 10.0.0.0/24,2001:db8::/32 --harden-ssh

# Skip UFW configuration
bash debian/system_setup.sh --skip-ufw
```

## Removed scripts

Obsolete desktop, personal, and Raspberry Pi scripts (`dev_setup.sh`, `aleph_setup.sh`, `install_mega.sh`, `launch.sh`, `pi-os-upgrade.sh`, `index.theme`, and `wallpaper/`) were removed. `debian/system_setup.sh` is the sole script in `debian/`.
