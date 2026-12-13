# Fleet host setup guide

This guide lists every configuration item needed for a macOS or Linux fleet computer (worker or coordinator), split into what dotfiles automates and what a person must complete in the GUI or by hand.

## Quick overview: automated vs manual

| Area | Automated command | Human step required |
| --- | --- | --- |
| Dotfiles, shell, editor links | `sh install.sh` | None |
| macOS never sleep, power, unattended updates, Spotlight exclusions, core CLIs | `bash mac/install_mac_server.sh` | Enter `sudo` password once in a terminal |
| Agent CLI install and version alignment | `bash script/install-agent-clis.sh` (called by `mac/install_mac_server.sh`) | Sign in to each CLI once |
| Heavy job gate calibration (`~/.config/heavy-gate/slots.conf`) | `bash script/hw-probe.sh --calibrate "<workload cmd>"` (runs `script/heavy-gate.py probe --calibrate`) | Run during a quiet window |
| Android SDK and AVD (Android hosts only) | `bash ~/dotfiles/script/setup-android-sdk.sh` (plus `--create-avd <name>`, `--check`) | None (CLI only, no Android Studio) |
| Fleet automations (Orca schedules or Linux systemd timer) | `bash script/install-fleet-automations.sh --install` | Verify with `--status` after Orca is signed in |
| Read only host readiness check | `bash script/check-fleet-host.sh` (optional `--probe-tcp <host>:<port>`) | Fix any `FAIL` item reported |
| macOS TCC permissions (Local Network, Full Disk Access, Developer Tools, Accessibility, Screen Recording) | None (no CLI on macOS) | Toggle in System Settings |
| Sharing (Remote Login full disk access, Screen Sharing) | Remote Login toggled by `systemsetup`, full disk flag and Screen Sharing have no safe headless CLI | Confirm in System Settings |
| FileVault, auto login, Lock Screen, Software Update UI | Defaults written by `mac/install_mac_server.sh` | Verify in System Settings for headless hosts |
| Accounts, SSH keys, Orca pairing, Keychain secret | None | Complete interactively once per host |

## Step 1: run the automated setup

On macOS:

```bash
sh install.sh
bash mac/install_mac_server.sh --dry-run
bash mac/install_mac_server.sh
```

`mac/install_mac_server.sh` is idempotent. It installs Homebrew packages, asdf Python and Node.js, agent CLIs via `script/install-agent-clis.sh`, and applies server power settings (`sleep 0`, `disksleep 0`, `displaysleep 0`, `womp 1`, `autorestart 1`, `autorestartatconnect 1`, `standby 0`, `hibernatemode 0`, `powernap 0`, `tcpkeepalive 1`, `ttyskeepawake 1`, `lowpowermode 0`, `networkoversleep 0`), disables unattended macOS auto reboots (`AutomaticDownload` and `AutomaticallyInstallMacOSUpdates` set to `0`) and logout window restore (`TALLogoutSavesState false`), enables Remote Login, and creates `.metadata_never_index` in `~/orca/workspaces` and `~/.node-modules-store`.

Calibrate heavy job slots when the machine is idle, then install fleet automations:

```bash
bash script/hw-probe.sh --calibrate "<local workload command>"
bash script/install-fleet-automations.sh --install
bash script/install-fleet-automations.sh --status
```

## Step 2: macOS System Settings (no CLI)

When a file picker opens in System Settings, press `Cmd+Shift+.` to show hidden dot folders, or press `Cmd+Shift+G` and paste the full path (for example `~/.bun/bin/bun`, `/usr/libexec/sshd-keygen-wrapper`, or `~/.asdf/shims/node`).

### Privacy & Security

1. **Local Network** (`System Settings > Privacy & Security > Local Network`): enable **Orca**, `bun` (`~/.bun/bin/bun`), `node`, `python3`, the agent CLIs (`claude`, `agy`, `grok`, `copilot`), and **Google Chrome Dev** (and any local database or Prisma engine binary that reaches a LAN database). After an Orca app update, toggle Orca off and back on if LAN connections stall.
2. **Full Disk Access** (`System Settings > Privacy & Security > Full Disk Access`): enable `sshd-keygen-wrapper` (`/usr/libexec/sshd-keygen-wrapper`), **Orca**, and your terminal app (for example **Kitty** or **Terminal**).
3. **Developer Tools** (`System Settings > Privacy & Security > Developer Tools`): enable **Orca** and your terminal app so unsigned local test binaries run without Gatekeeper delays.
4. **Accessibility and Screen Recording** (`System Settings > Privacy & Security > Accessibility` and `Screen Recording`): enable **Orca** and your terminal app on hosts that run UI automation or capture screenshots.

### General > Sharing

1. **Remote Login** (`System Settings > General > Sharing > Remote Login`, click the info `i` button): confirm Remote Login is on, the fleet user is allowed, and **Allow full disk access for remote users** is enabled.
2. **Screen Sharing** (`System Settings > General > Sharing > Screen Sharing`): enable on headless hosts so you can recover GUI prompts or sign in without attaching a display.

### Lock Screen, Software Update, and FileVault tradeoffs

1. **Lock Screen** (`System Settings > Lock Screen`): confirm the display and computer never put the system to sleep when plugged in, and screen saver does not block remote sessions.
2. **Software Update** (`System Settings > General > Software Update`, click the info `i` button): confirm **Install macOS updates** and **Download new updates when available** are off so the host never reboots unattended during a run.
3. **FileVault vs auto login on headless servers**: with FileVault enabled, a power outage reboot stops at the pre boot unlock screen until someone unlocks the disk locally (or via `fdesetup authrestart` before a planned reboot). If the host sits in a physically secured location and must recover unattended after power loss, weigh keeping FileVault off with automatic login enabled against your physical security needs.

## Step 3: account sign-ins, SSH, Orca, and Keychain

Run each sign in interactively once on the host:

```bash
gh auth login
claude
agy
grok
copilot
cursor-agent login
```

Complete the host wiring:

1. **SSH key exchange**: generate or install the host SSH key, add the coordinator public key to `~/.ssh/authorized_keys`, and test `ssh <user>@<host> true` from the coordinator.
2. **Orca pairing and repo registration**: open Orca, sign in, pair the host with the coordinator Orca server, and register each project repository so `orca repo list` shows them.
3. **Keychain approval secret**: store the owner approval secret in the host login Keychain (never in a committed file or dotfiles repo) as required by your team security setup.

## Step 4: role specific additions

### iOS host

1. Open Xcode once or run `sudo xcodebuild -license accept` and `xcodebuild -runFirstLaunch`.
2. Download the required iOS Simulator runtimes in Xcode (`Settings > Components`) or via `xcodebuild -downloadPlatform iOS`, and verify `xcrun simctl list devices`.

### Android host

Android host setup is fully CLI automated via `script/setup-android-sdk.sh` (no Android Studio):

```bash
bash ~/dotfiles/script/setup-android-sdk.sh
bash ~/dotfiles/script/setup-android-sdk.sh --create-avd <avd-name>
bash ~/dotfiles/script/setup-android-sdk.sh --check
```

Confirm `emulator -list-avds` lists your AVD.

### Browser host

A host takes browser walks and verifiers only after its browser is proven. On the host (or over ssh from the coordinator):

```bash
bash ~/dotfiles/script/check-browser-host.sh <url>
```

It opens the URL headless in a 390x844 window with Google Chrome Dev, then Google Chrome (`--browser <path>` picks another), and prints `PW_CHROME_PATH=<path>` and `ok <screenshot>`. A failure exits 1 and names the reason. Look at the screenshot: an unreachable URL still produces a picture of the browser's error page. It proves the browser runs, not the phone layout: Chrome Dev 161 on macOS lays a headless window out at 500px wide, so the picture is cropped to 390. Do a phone viewport walk with `agent-browser`, or with the project's own Playwright suite and `PW_CHROME_PATH`.

When it passes, add the host to `browser_hosts` in the live fleet config and set `PW_CHROME_PATH` in the host's shell environment to the printed path.

niteking (macOS 13, where Playwright's bundled Chromium is missing) passes with Chrome Dev.

### Regression shard host

1. Create the host shard runtime config (`runtime.conf` in the local config directory expected by your regression runner) with the shard capacity and browser limits for that machine.

### Coordinator host

1. Run `bash script/new-coordinator.sh --dry-run` first, then `bash script/new-coordinator.sh` (reads the host and repo list from your private state repository).
2. Confirm the local coordinator config files are in place and populated outside git: `fleet-config.json`, `fleet-watch-elon.json`, `fleet-pull.json`, and `ship.local.json`.

### Linux host notes

1. Run `sh install.sh` to install the Arch or Debian base packages and link dotfiles.
2. Mask systemd sleep targets so the machine never suspends:

```bash
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
```

3. Enable the SSH server (`sshd`), run `bash script/hw-probe.sh --calibrate "<local workload command>"`, and run `bash script/install-fleet-automations.sh --install` (on Linux without Orca, this installs the `dotfiles-prune-merged.timer` systemd user timer).

## Step 5: verify host readiness

Run the read only fleet host check:

```bash
bash script/check-fleet-host.sh
```

To verify LAN reachability to a coordinator or database port, pass one or more `--probe-tcp` flags:

```bash
bash script/check-fleet-host.sh --probe-tcp <lan-host>:<port>
```

The script exits `0` when all checks pass and non zero if any required setting, Spotlight exclusion, CLI, `slots.conf`, Orca daemon check, or TCP probe fails. For software storage and cleanup policies on fleet hosts, see [Fleet software installs](fleet-install.md).

### Orca daemon check

`FAIL orca-daemon` means one of three things:

1. `orca_probe_error`: the processes, launchd jobs or release file could not be read, so nothing is known about the host. Fix what the line names. A missing `launchctl` on macOS is one such error.
2. `orca_daemon_mismatch`: an old `orca-terminal-host` is still running, and programs under it can lose local network access. Quitting and reopening Orca does not clear it. When no agent or terminal is in use, quit Orca, run `kill <pid>` with the PID shown, then reopen Orca.
3. `orca_stale_launchd`: a leftover launchd job. Run `bash script/fleet-toolchain-check.sh --prune-orca-stale`.

Every item is either live (kept), dead (reported and pruned) or unknown (nothing deleted). Details: [Orca daemon hygiene](fleet-install.md#orca-daemon-hygiene).
