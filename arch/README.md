# Arch Linux headless fleet setup

`arch/system_setup.sh` sets up a headless Arch Linux host for the agent team. It installs only the command line and runtime tools a fleet node needs. Desktop, X11, browser, Bluetooth, font, and IDE packages are excluded.

## Installed scope

`arch/system_setup.sh` installs these packages with `pacman -S --noconfirm --needed`:

`git`, `base-devel`, `openssh`, `rsync`, `curl`, `ca-certificates`, `unzip`, `jq`, `ripgrep`, `fd`, `github-cli`, `zsh`, `tmux`, `stow`, `python`, `shellcheck`, `ufw`, `cronie`, `lsof`, `postgresql`.

Arch Linux has no client only PostgreSQL package, so `postgresql` provides `psql` and `createdb`. The script leaves `postgresql.service` disabled unless enabled separately.

The script also:

* Configures `zsh` as a valid shell in `/etc/shells` and switches the default shell when needed.
* Copies executable helpers from `arch/bin/` into `~/.local/bin/`.
* Links `.config/tmux` to `~/.config/tmux` when present.
* Bootstraps `asdf`, Node.js, and `bun` via `script/install_asdf.sh` and `script/install_node.sh`.
* Enables `sshd` and `cronie`.

Agent skills and agent CLIs are installed separately by `install.sh`.

## Firewall (UFW)

UFW rules always allow SSH before setting `default deny incoming` and enabling the firewall. The script does not open ports `80`, `443`, `1935`, or `5900`, and it does not skip UFW inside KVM virtual machines. It also runs `systemctl enable ufw` so rules persist across reboot.

Re-running `sh install.sh` on an existing KVM Arch node now enables UFW with only SSH allowed. Previous versions skipped UFW on KVM, so open required service ports (such as PostgreSQL `5432` or web ports) explicitly, or run `arch/system_setup.sh --skip-ufw`.

* Default (no `--ssh-allow`): preserves existing scoped `ALLOW` rules and any `LIMIT` rules for `22/tcp`, `22`, or `OpenSSH` reported by `ufw status` instead of adding broad `allow 22/tcp`. If no such SSH rule exists, runs `ufw allow 22/tcp`.
* Scoped allowlist: pass `--ssh-allow <ip,...>` with comma separated IPv4 or IPv6 addresses or CIDRs (repeat the flag to accumulate entries). Each entry gets `ufw allow from <ip> to any port 22 proto tcp` first, then broad `22/tcp`, `22`, and `OpenSSH` allow and limit rules are deleted.
* Opt out: pass `--skip-ufw` to skip all UFW commands.

Invalid `--ssh-allow` entries, combining `--skip-ufw` with `--ssh-allow`, and unknown flags exit with status 2 before modifying packages, UFW, or SSH config.

## SSH password authentication audit and hardening

The script resolves `sshd` with `/usr/sbin:/sbin` on `PATH`, inspects effective `sshd -T` output, and prints a warning to stderr when `passwordauthentication yes` is active.

Pass `--harden-ssh` to write `/etc/ssh/sshd_config.d/00-hardening.conf`:

```text
PasswordAuthentication no
KbdInteractiveAuthentication no
```

Before writing `00-hardening.conf`, `--harden-ssh` checks that the signing in user has at least one usable public key in `~/.ssh/authorized_keys` (resolving `SUDO_USER` when run via `sudo`, and validating keys with `ssh-keygen -l -f -` when available). If no usable key is found, the script stops with an error and writes nothing, preventing a lockout on password only hosts.

Because OpenSSH uses first match wins, `00-hardening.conf` overrides later drop-ins such as `50-cloud-init.conf`. Before reloading `sshd`, the script validates the config with `sshd -t`. If `sshd -t` fails, it restores the prior file (or removes the new file), refuses to reload `sshd`, and exits non zero. After reloading, it re-checks effective `sshd -T` output and fails if `PasswordAuthentication` or `KbdInteractiveAuthentication` is still `yes`.

## Usage

```bash
# Preview actions without changing the host
bash arch/system_setup.sh --dry-run

# Default setup (called by install.sh)
bash arch/system_setup.sh

# Scoped SSH allowlist and password auth hardening
bash arch/system_setup.sh --ssh-allow 10.0.0.0/24,2001:db8::/32 --harden-ssh

# Skip UFW configuration
bash arch/system_setup.sh --skip-ufw
```

## Kept scripts

`arch/install_PostgreSQL.sh` and `arch/bin/` remain in place for Arch fleet database and backup nodes. Desktop and unused database scripts were removed.
