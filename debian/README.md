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
| `--harden-ssh` | Write `/etc/ssh/sshd_config.d/99-hardening.conf` with `PasswordAuthentication no` and `KbdInteractiveAuthentication no`, validate with `sshd -t`, and reload SSH only when validation passes. |
| `--skip-ufw` | Skip UFW rules and enablement. |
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

* `/etc/apt/apt.conf.d/52unattended-upgrades-local`: security only origins (`Debian-Security` on Debian, `${distro_id}:${distro_codename}-security` on Ubuntu) and `Unattended-Upgrade::Automatic-Reboot "false"`.
* `/etc/apt/apt.conf.d/20auto-upgrades`: enables daily package list updates and unattended upgrades.

When systemd is running, it enables `apt-daily.timer` and `apt-daily-upgrade.timer`. Under `--dry-run` or without systemd, it skips enabling timers cleanly.

## Safe UFW ordering

UFW is configured on both physical hosts and KVM virtual machines unless `--skip-ufw` is passed.

Rules are applied in this order to avoid SSH lockout:

1. Allow SSH on `22/tcp` (or scoped `ufw allow from <ip> to any port 22 proto tcp` for each entry in `--ssh-allow`).
2. `ufw default deny incoming`
3. `ufw default allow outgoing`
4. `ufw --force enable`

No VNC (`5900`) or RTMP (`1935`) rules are added.

## SSH password authentication audit and hardening

The script inspects effective `sshd -T` output, so overrides in drop-in files (such as `/etc/ssh/sshd_config.d/50-cloud-init.conf`) are caught. If `passwordauthentication yes` is active, it prints a warning.

With `--harden-ssh`, it writes `/etc/ssh/sshd_config.d/99-hardening.conf` and validates the config with `sshd -t`. If `sshd -t` fails, it reverts `99-hardening.conf`, refuses to reload SSH, and exits with an error.

Note: OpenSSH uses first match wins across `sshd_config.d/*.conf`. If an earlier file like `50-cloud-init.conf` sets `PasswordAuthentication yes`, it overrides `99-hardening.conf`. The post-write `sshd -T` audit flags that case so you can remove or edit the earlier file explicitly.
