# Debian and Ubuntu headless setup

`debian/system_setup.sh` sets up a headless Debian 12/13 or Ubuntu 22/24 server for the agent team and fleet scripts only.

It installs no desktop, X11, GUI, font, icon, theme, wallpaper, VNC, RTMP, or personal applications. Older desktop, personal, and Raspberry Pi scripts were removed from this folder.

## Usage

Run with no arguments (the default when called from `install.sh`):

```bash
bash debian/system_setup.sh
```

Preview every action without changing the host:

```bash
bash debian/system_setup.sh --dry-run
```

## Options

| Flag | Purpose |
| --- | --- |
| `--ssh-allow <ip,...>` | Allow SSH port 22/tcp only from the given comma-separated IP or CIDR entries. Rejects empty or invalid values with exit code 2 before modifying the host. |
| `--harden-ssh` | Write `/etc/ssh/sshd_config.d/00-hardening.conf` with `PasswordAuthentication no` and `KbdInteractiveAuthentication no`, validate with `sshd -t`, and reload SSH only when validation passes. |
| `--skip-ufw` | Skip UFW rules and enablement. Cannot be combined with `--ssh-allow`. |
| `--dry-run` | Print planned commands and file contents without changing the host. |
| `-h`, `--help` | Print usage and exit. |

Unknown flags also exit with code 2 before any system change runs.

## Installed packages

The script runs `apt-get update` and `DEBIAN_FRONTEND=noninteractive apt-get install -y` for these headless packages:

`git`, `curl`, `ca-certificates`, `gnupg`, `jq`, `ripgrep`, `fd-find`, `zsh`, `tmux`, `stow`, `rsync`, `openssh-client`, `python3`, `python3-venv`, `unzip`, `shellcheck`, `ufw`, `unattended-upgrades`, `apt-listchanges`.

If `gh` is missing, it configures the official GitHub CLI apt repository using `/etc/apt/keyrings/githubcli-archive-keyring.gpg` and installs `gh`.

If `bun` is missing, it runs the official installer from `https://bun.sh/install`.

Ubuntu only helpers are not used, so pure Debian 12 and 13 hosts run without errors.

## Unattended security upgrades

The script writes two drop-ins:

* `/etc/apt/apt.conf.d/52unattended-upgrades-local`: clears stock `Unattended-Upgrade::Origins-Pattern` (and `Unattended-Upgrade::Allowed-Origins` on Ubuntu) with `#clear`, sets security only origins (`Debian-Security` on Debian, `${distro_id}:${distro_codename}-security` on Ubuntu), and sets `Unattended-Upgrade::Automatic-Reboot "false"`.
* `/etc/apt/apt.conf.d/20auto-upgrades`: enables daily package list updates and unattended upgrades.

When systemd is running, it enables `apt-daily.timer` and `apt-daily-upgrade.timer`. Under `--dry-run` or without systemd, it skips enabling timers cleanly.

## Safe UFW ordering

UFW is configured on both physical hosts and KVM virtual machines unless `--skip-ufw` is passed.

Rules are applied in this order to avoid SSH lockout:

1. Add SSH allow rules on `22/tcp` (for `--ssh-allow`, add every scoped `ufw allow from <ip> to any port 22 proto tcp` rule first, then delete any broad `22/tcp`, `22`, and `OpenSSH` allow rules). When `--ssh-allow` is omitted on a host that already has scoped `22/tcp` allow rules, keep those scoped rules instead of re-adding broad `ufw allow 22/tcp`.
2. `ufw default deny incoming`
3. `ufw default allow outgoing`
4. `ufw --force enable`

No VNC (`5900`) or RTMP (`1935`) rules are added. Combining `--skip-ufw` with `--ssh-allow` exits with code 2 before changing the host.

## SSH password authentication audit and hardening

The script resolves `sshd` with `/usr/sbin` and `/sbin` added to `PATH`, so non-root Debian users still run the audit and validation. It inspects effective `sshd -T` output, so overrides in drop-in files (such as `/etc/ssh/sshd_config.d/50-cloud-init.conf`) are caught. If `passwordauthentication yes` is active, it prints a warning.

With `--harden-ssh`, it writes `/etc/ssh/sshd_config.d/00-hardening.conf` so OpenSSH first match wins overrides later drop-ins such as `50-cloud-init.conf`, then validates the config with `sshd -t`. If `sshd -t` fails, it restores any previous `00-hardening.conf` with root ownership (or deletes a newly created file), refuses to reload SSH, and exits with an error.

On socket-activated SSH hosts such as Ubuntu 24.04 where `systemctl reload ssh` returns non-zero when idle, reload falls back to `systemctl reload sshd` and then `systemctl try-reload-or-restart ssh.socket ssh`.
