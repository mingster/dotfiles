# Fleet host setup guide

This guide lists every configuration item needed for a macOS or Linux fleet computer (worker or coordinator), split into what dotfiles automates and what a person must complete in the GUI or by hand.

## Newcomer order

Do the steps in this order on a new Mac. Each one needs the one before it.

0. [Command Line Tools](#step-0-command-line-tools-brand-new-mac): `xcode-select --install`, before any `git clone`.
1. [Clone and run the server installer](#step-1-clone-dotfiles-and-run-the-automated-setup): clone to `~/GitHub/dotfiles`, then `bash mac/install_mac_server.sh`.
2. [Sign ins and Orca pairing](#step-2-sign-ins-orca-pairing-and-keychain): `gh`, `claude`, `agy`, `grok`, `cursor-agent`, then pair Orca with the coordinator.
3. [macOS System Settings](#step-3-macos-system-settings-no-cli): privacy toggles and the Sharing checks a script cannot click.
4. [Wire the host](#step-4-wire-the-host-after-pairing): SSH keys, repo clones and `orca repo add`, heavy gate calibration, fleet automations, per host config, `check-fleet-host.sh`, and the first live worker test.

## Quick overview: automated vs manual

| Area | Automated command | Human step required |
| --- | --- | --- |
| `~/dotfiles` link and agent team wiring (`agent-team.sh machine`) | `bash mac/install_mac_server.sh`, or `sh install.sh --server` (never plain `sh install.sh`, the desktop installer) | None |
| macOS never sleep, power, unattended updates, Spotlight exclusions, core CLIs | `bash mac/install_mac_server.sh` | Enter `sudo` password once at the start (no yes or no prompts after it) |
| Agent CLI install and version alignment | `bash script/install-agent-clis.sh` (called by `mac/install_mac_server.sh`) | Sign in to each CLI once |
| Heavy job gate calibration (`~/.config/heavy-gate/slots.conf`) | `bash script/hw-probe.sh --calibrate "<workload cmd>"` (runs `script/heavy-gate.py probe --calibrate`) | Run during a quiet window |
| Android SDK and AVD (Android hosts only) | `bash ~/dotfiles/script/setup-android-sdk.sh` (plus `--create-avd <name>`, `--check`) | None (CLI only, no Android Studio) |
| Fleet automations (Orca schedules or Linux systemd timer) | `bash script/install-fleet-automations.sh --install` | Verify with `--status` after Orca is signed in |
| Read only host readiness check | `bash script/check-fleet-host.sh` (optional `--probe-tcp <host>:<port>`) | Fix any `FAIL` item reported |
| Read only health check of every fleet host (JSON and Markdown reports) | `bash script/fleet-health-check.sh` (run on the coordinator, `--help` lists the options) | Fix any P0 or P1 alert reported |
| Copy recent UI mockup directories in `fileServer/sales/` to every peer host | `bash script/sync-fleet-mockups.sh` (run on the coordinator, `--dry-run` first, `--help` lists the options). `script/fleet-pull.sh` runs it there when no non-git manifest exists | None |
| macOS TCC permissions (Local Network, Full Disk Access, Developer Tools, Accessibility, Screen Recording) | None (no CLI on macOS) | Toggle in System Settings |
| Sharing (Remote Login, Screen Sharing, File Sharing) | `mac/install_mac_server.sh` turns all three on (`systemsetup -f` and `launchctl`) and prints a System Settings hint for any macOS refuses | Remote Login full disk access flag, plus any service the script could not turn on |
| FileVault, auto login, Lock Screen, Software Update UI | Defaults written by `mac/install_mac_server.sh` | Verify in System Settings for headless hosts |
| Accounts, SSH keys (`ssh-keygen`, `ssh-copy-id`), Orca pairing, Keychain secret | None | Complete interactively once per host (see [Step 4a](#step-4a-ssh-access-and-key-copy)) |
| Repo clones and `orca repo add` registration | None | Clone each repo, then register it per host |
| Per-host config (`ship.local.json`, fleet pull, fleet watch, `ios_hosts`, `ios_release_hosts`, `host_caps`) | None | Fill in the private config files outside git |
| End-to-end onboarding check (`worker-placement.py seats`, `worker-startup.sh --host-check`, one live dispatch) | `bash script/check-fleet-host.sh` covers the local part | Run the coordinator side and one live worker test |

## Step 0: Command Line Tools (brand new Mac)

On a new Mac, `git` fails until the Command Line Tools are installed, so install them before the clone:

```bash
xcode-select --install   # click Install in the dialog and wait for it to finish
git --version            # prints a version once the tools are in place
```

## Step 1: clone dotfiles and run the automated setup

Clone to `~/GitHub/dotfiles`, then run the server installer from there:

```bash
mkdir -p ~/GitHub && cd ~/GitHub
git clone https://github.com/mingster/dotfiles.git && cd dotfiles
bash mac/install_mac_server.sh --dry-run
bash mac/install_mac_server.sh
```

Do not run plain `sh install.sh` on a fleet computer. It is the desktop installer: it runs `mac/system_setup.sh`, which runs `softwareupdate -ia`, an interactive `gh auth login` and the desktop apps in `mac/install_my_software.sh`. `mac/install_mac_server.sh` does the fleet part of it on its own (the `~/dotfiles` link and `agent-team.sh machine`). `sh install.sh --server` (or `DOTFILES_MAC_SERVER=1 sh install.sh`) runs `mac/install_mac_server.sh` in place of `mac/system_setup.sh`, then the Claude Code, Cursor, Orca, Antigravity and Grok setups, and skips the desktop apps (Claude Desktop, Obsidian, VS Code, Zed). `mac/system_setup.sh --server` hands over to `mac/install_mac_server.sh` the same way.

Do not clone to `~/dotfiles`: `mac/install_mac_server.sh` makes `~/dotfiles` a link to the clone and stops with an error if `~/dotfiles` is a real folder.

`mac/install_mac_server.sh` is idempotent. It installs Homebrew packages, asdf Python and Node.js, agent CLIs via `script/install-agent-clis.sh`, and applies server power settings (`sleep 0`, `disksleep 0`, `displaysleep 0`, `womp 1`, `autorestart 1`, `autorestartatconnect 1`, `standby 0`, `hibernatemode 0`, `powernap 0`, `tcpkeepalive 1`, `ttyskeepawake 1`, `lowpowermode 0`, `networkoversleep 0`), disables unattended macOS auto reboots (`AutomaticDownload` and `AutomaticallyInstallMacOSUpdates` set to `0`) and logout window restore (`TALLogoutSavesState false`), turns on Remote Login, Screen Sharing and File Sharing (see [General > Sharing](#general--sharing)), and creates `.metadata_never_index` in `~/orca/workspaces` and `~/.node-modules-store`.

It never stops for a yes or no question. It asks for the `sudo` password once at the start (when a terminal is attached) and keeps it fresh until the end, then points its input at `/dev/null`, so any later program that waits for an answer gets end of input instead. It sets `NONINTERACTIVE=1` (Homebrew) and `npm_config_yes=true` (`npx`). It also removes group write from Homebrew's zsh completion folders, which otherwise make every new zsh ask `Ignore insecure directories and continue [y]`. Without a terminal, root steps are skipped with a note, so run it from a terminal on the host.

It adds the Homebrew, asdf shims and `~/.bun/bin` PATH lines to `~/.zprofile` when missing (to `~/.zshenv.local` when `~/.zprofile` is a symlink into the dotfiles repo, so the tracked file stays clean), so `ssh <host> zsh -lc ...` finds `bun` and the other tools. It installs `lazygit` and links its config (`~/.config/lazygit` and `~/Library/Application Support/lazygit/config.yml`) and `~/.config/starship.toml` from the repo. When `~/.zshrc` or `~/.zshenv` is missing it links the repo copy, so the starship prompt works without `install.sh`. A real file already in one of these places is kept, with a note. It links `~/dotfiles` to the checkout it runs from (as `install.sh` does), because `agent-team.sh machine` refuses any other source. It stops with an error when `~/dotfiles` is a real folder, or when it runs from a linked worktree.

## Step 2: sign ins, Orca pairing, and Keychain

Run each sign in interactively once on the host:

```bash
gh auth login
claude
agy
grok
cursor-agent login
```

1. **Orca pairing**: open Orca, sign in, and pair the host with the coordinator Orca server.
2. **Keychain approval secret**: store the owner approval secret in the host login Keychain (never in a committed file or dotfiles repo) as required by your team security setup.

## Step 3: macOS System Settings (no CLI)

When a file picker opens in System Settings, press `Cmd+Shift+.` to show hidden dot folders, or press `Cmd+Shift+G` and paste the full path (for example `~/.bun/bin/bun`, `/usr/libexec/sshd-keygen-wrapper`, or `~/.asdf/shims/node`).

### Privacy & Security

1. **Local Network** (`System Settings > Privacy & Security > Local Network`): enable **Orca**, `bun` (`~/.bun/bin/bun`), `node`, `python3`, the agent CLIs (`claude`, `agy`, `grok`), and **Google Chrome Dev** (and any local database or Prisma engine binary that reaches a LAN database). After an Orca app update, toggle Orca off and back on if LAN connections stall.
2. **Full Disk Access** (`System Settings > Privacy & Security > Full Disk Access`): enable `sshd-keygen-wrapper` (`/usr/libexec/sshd-keygen-wrapper`), **Orca**, and your terminal app (for example **Kitty** or **Terminal**).
3. **Developer Tools** (`System Settings > Privacy & Security > Developer Tools`): enable **Orca** and your terminal app so unsigned local test binaries run without Gatekeeper delays.
4. **Accessibility and Screen Recording** (`System Settings > Privacy & Security > Accessibility` and `Screen Recording`): enable **Orca** and your terminal app on hosts that run UI automation or capture screenshots.

### General > Sharing

`mac/install_mac_server.sh` turns these on with no clicks:

| Service | Commands the script runs (as root) |
| --- | --- |
| Remote Login (ssh) | `systemsetup -f -setremotelogin on`, then `launchctl enable system/com.openssh.sshd` and `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist` when sshd is not loaded |
| Screen Sharing | `launchctl enable system/com.apple.screensharing` and `launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist` |
| File Sharing (SMB) | `launchctl enable system/com.apple.smbd` and `launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.smbd.plist` |

When `bootstrap` fails it tries `launchctl load -w`. macOS can still refuse (privacy protection, a missing Full Disk Access grant for the terminal, or device management). Then the script prints `note: macOS refused to turn on <service> ...` and carries on. `--dry-run` lists every command without running it.

Check each item in System Settings after the script, and turn on by hand whatever it named:

1. **Remote Login** (`System Settings > General > Sharing > Remote Login`, click the info `i` button): confirm Remote Login is on, the fleet user is allowed, and **Allow full disk access for remote users** is enabled. That last toggle has no command line switch, so it is always a click.
2. **Screen Sharing** (`System Settings > General > Sharing > Screen Sharing`): confirm it is on, so you can recover GUI prompts or sign in on a headless host without attaching a display. Test it from another Mac with Finder `Go > Connect to Server` and `vnc://<host>`.
3. **File Sharing** (`System Settings > General > Sharing > File Sharing`): confirm it is on and click the info `i` button to pick the shared folders and users. Test it with `smb://<host>` from another Mac.

### Lock Screen, Software Update, and FileVault tradeoffs

1. **Lock Screen** (`System Settings > Lock Screen`): confirm the display and computer never put the system to sleep when plugged in, and screen saver does not block remote sessions.
2. **Software Update** (`System Settings > General > Software Update`, click the info `i` button): confirm **Install macOS updates** and **Download new updates when available** are off so the host never reboots unattended during a run.
3. **FileVault vs auto login on headless servers**: with FileVault enabled, a power outage reboot stops at the pre boot unlock screen until someone unlocks the disk locally (or via `fdesetup authrestart` before a planned reboot). If the host sits in a physically secured location and must recover unattended after power loss, weigh keeping FileVault off with automatic login enabled against your physical security needs.

## Step 4: wire the host (after pairing)

Work through 4a to 4f in order. 4f proves the host is ready for workers.

## Step 4a: SSH access and key copy

Fleet scripts (`fleet-pull`, `worker-placement`, remote dispatch) reach hosts over ssh with no password, in both directions. Remote Login must be on first (Step 1 or [General > Sharing](#general--sharing)). In the commands below `<user>` is the account name and `<new-host>` the new host's name or LAN address.

1. **Make a key on the new host** (skip when `~/.ssh/id_ed25519` already exists). Press Enter for the default file; a passphrase is optional, but a key with one needs `ssh-add --apple-use-keychain` so scripts can use it:

```bash
ssh-keygen -t ed25519 -C "<user>@<new-host>" -f ~/.ssh/id_ed25519
```

2. **Copy keys both ways** with `ssh-copy-id`. Each command asks for the target's login password once, then appends the key to the target's `~/.ssh/authorized_keys`:

```bash
# On the coordinator (and every fleet peer that reaches the new host):
ssh-copy-id -i ~/.ssh/id_ed25519.pub <user>@<new-host>
# On the new host, once for the coordinator and once for each peer it must reach:
ssh-copy-id -i ~/.ssh/id_ed25519.pub <user>@<coordinator>
```

3. **Add a host alias** to `~/.ssh/config` on each side, so scripts can use the short name. Use the same short name the fleet configs list:

```text
Host <new-host>
  HostName <new-host>.local
  User <user>
  IdentityFile ~/.ssh/id_ed25519
  ServerAliveInterval 30
```

4. **Check it works with no password**. Each command must print the other host's name without asking anything:

```bash
ssh <new-host> hostname        # from the coordinator
ssh <coordinator> hostname     # from the new host
```

5. **Add the key to GitHub** so the host can clone and push over ssh. After `gh auth login`, run `gh ssh-key add ~/.ssh/id_ed25519.pub --title "<new-host>"` (if it is refused for a missing scope, run `gh auth refresh -s admin:public_key` first), then check with `ssh -T git@github.com`.

6. **SSH connectivity test**: connect to each target once by hand, compare the host key fingerprint with a trusted source, and accept it. A staging or production host gets a key only when this host needs to reach it. Then run the test below. It never prompts, so a missing key or an unknown host key fails instead of hanging:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=5 <user>@<host> true; echo "exit $?"
```

| Run from | Target | Needed when |
| --- | --- | --- |
| Coordinator and every fleet peer that reaches this host | The new host | Always |
| New host | The coordinator and every fleet peer it must reach | Always |
| New host | Every staging host | This host deploys to staging or checks it over SSH |
| New host | Every production host | This host deploys to production or checks it over SSH |

Exit 0 passes. Exit 255 means SSH itself failed (host unreachable, key refused, or host key not accepted), so fix it before you continue. If this host does not need a staging or production host, write down that the test was skipped and why. The test runs only `true`, so it changes nothing on the target.

Keep these rules:

- A dev `.env` must never point at a production database. Use the dev or local database URL on every host.
- Never print or commit secrets (keys, tokens, `.env` values). Store them in the host Keychain or the host environment. The publish gate refuses secret env files, and you should not paste values into a terminal log, a PR, or a doc.

## Step 4b: clone the repos and register them in Orca

Clone each active project repository the host will work on. Use the same paths the fleet pull config lists under `repos`. Register each clone on the host, then confirm with `orca repo list`:

```bash
orca repo add --path <clone-path> --kind git --json
orca repo list
```

## Step 4c: heavy gate calibration and fleet automations

Calibrate heavy job slots when the machine is idle, then install fleet automations (Orca must be signed in):

```bash
bash script/hw-probe.sh --calibrate "<local workload command>"
bash script/install-fleet-automations.sh --install
bash script/install-fleet-automations.sh --status
```

## Step 4d: local per-host config files

These files hold private host names and settings. They live outside git. Copy the matching `*.example.json` from `script/` when one exists, then fill in your hosts. The exception is `ship.local.json`: it is merged over the tracked `script/ship.config.example.json`, so write only the keys you set. Never commit your private values.

| File | Where | Keys to set |
| --- | --- | --- |
| `ship.local.json` | Git-ignored `script/ship.local.json` on the coordinator, and on any host that runs `script/live-check-server.sh` (that host needs only `live_check_server`) | See the key table below |
| Fleet pull config (`script/fleet-pull.config.example.json` is the template) | Coordinator | `hosts`, `agent_hosts`, `grok_hosts`, `repos` |
| Fleet watch config (`~/.claude/state/fleet-watch-elon.json`) | Coordinator | `ios_hosts` (hosts that run the iOS simulator), `ios_release_hosts` (hosts that can sign an iOS release), `light_only_hosts`, `android_hosts`, `host_caps` (the seat cap per host: the number of workers it can run at once) |
| `usage-gate.config.json` | Repo (not per host) | Provider ceilings. Do not edit per host. |

Keys in `ship.local.json`:

| Key | What it does |
| --- | --- |
| `verdict_from_repos` | List of `owner/repo` names that may merge generated team file copies with `ship.sh --verdict-from`. `template-sync-pr.sh` also uses it to pick projects. A normal `ship.sh` merge does not need it. |
| `coordinator_ids` | Coordinator ids that `post-verdict.sh` accepts as the verifier or author of a Verdict |
| `coordinator_host` | Short host name (`hostname -s`) of the coordinator. A merge refusal on another host names it, and `team-audit.sh` reads it. |
| `head_checks_remote` | Object with `host`, `repo_dir`, `dir` and optional `repo`: where `head-checks.sh` runs database steps when the local host has no Postgres |
| `live_check_server` | Object keyed by `owner/repo`, repo name or `default`. Set `dir` and `start_cmd` in each entry. The optional keys are listed at the top of `script/live-check-server.sh`. |
| `go_live_date` | Date (`YYYY-MM-DD`) when the waiver for owner only paths ends |

`lead-merge.local.json` is retired. `ship.sh` replaced `lead-merge.sh`, and the settings moved to `ship.local.json`. If an older checklist names `lead-merge.local.json`, put `verdict_from_repos` and `live_check_server` in `ship.local.json` instead. The `ui_path_patterns` key was retired with the old screenshot check. No current script reads it, so do not add it.

Rules for these keys:

- `ios_hosts` lists only hosts with Xcode. A non-iOS host stays out of `ios_hosts`. With no `ios_hosts` key the simulator starts are held, so an empty or missing key is the safe default.
- `ios_release_hosts` (optional) lists only hosts whose login Keychain holds the Apple Distribution certificate. A TestFlight or App Store release starts only on a listed host. `--on`, `--local-only` or `--worktree-path` on any other host is refused before a worktree or agent starts, and `--force-host` does not lift it. With no key (or an empty list), placement prefers `ios_hosts` for a release and refuses nothing. When `browser_hosts` is set, a signing host must be in that list too, because every `release-manager` start needs a browser host.
- A brief counts as an iOS release when it has a `Host role: ios-release` line, or when a `release-manager` brief (or one with no `Worker role:` line) names `ios-publish.ts`, `ios-testflight.sh`, `ios-consumer-testflight.sh` or an `xcodebuild` archive. A builder or verifier brief that only names those scripts is placed as usual.
- `host_caps` sets the seat cap for the new host. Set it after the host passes the readiness check in Step 4f. Check the result with `worker-placement.py seats`.
- `live_check_server` needs an entry for each repo (or a `default`) whose `qa-sdet` verifier uses a browser. When the coordinator's `ship.local.json` exists without one, placement refuses that start.

## Step 4e: role specific additions

### iOS host

1. Run `sudo xcodebuild -license accept` and `sudo xcodebuild -runFirstLaunch` once, or open Xcode once and finish its first launch setup. Check with `xcodebuild -checkFirstLaunchStatus` (exit 0 means done). Until it returns 0, `simctl` lists no simulators, and the heavy gate skips it.
2. Add the host to `ios_hosts` in the fleet watch config. Do this only for a host that passed step 1. A non-iOS host stays out of `ios_hosts`.
3. Download the required iOS Simulator runtimes in Xcode (`Settings > Components`) or via `xcodebuild -downloadPlatform iOS`, and verify `xcrun simctl list devices`.
4. For a host that signs releases, install the Apple Distribution certificate with its private key, check that `security find-identity -v -p codesigning` lists an `Apple Distribution` identity, then add the host to `ios_release_hosts`.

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

A host on an older macOS release where Playwright's bundled Chromium is missing passes with Chrome Dev.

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

## Step 4f: verify host readiness and run the first live test

### 4f-1. Host check (on the new host)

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

### 4f-2. Host startup check (on the new host)

```bash
bash script/worker-startup.sh --host-check
```

The new host needs its own copy of the fleet pull config for this check: `~/agent-state/fleet-pull.json`, or `script/fleet-pull.config.json` in the dotfiles checkout. Without one the check exits 1 and names the missing file.

This pulls the repos in the fleet pull config, then aligns the pinned Node.js and Bun versions and the `node_modules` links. Any non zero exit means it stopped early. A failed check exits 1, and the `worker-startup:` line names it.

Exit 0 alone is not enough. A repo that is missing, not on `main`, or has uncommitted changes prints a `skip` line, and the check still exits 0. For onboarding, make those fail too:

```bash
WORKER_STARTUP_STRICT_PULL=1 bash script/worker-startup.sh --host-check
```

This must exit 0 before the host takes a worker.

### 4f-3. Seat check (on the coordinator)

```bash
python3 script/worker-placement.py seats
```

The new host must appear with its `host_caps` cap and no retained workers. If it is missing, check its entry in the fleet watch config. Hosts that are full or hold retained workers are listed by name. Release a retained worker that has no work left before you conclude a host is full.

### 4f-4. One live worker dispatch (from the coordinator)

Start one worker on the new host with a short, read only brief that asks the worker to print its host name and stop. Use an `--agent` the host has signed in to:

```bash
script/start-remote-worker.sh --on <orca-environment> --agent <agent> --worktree <selector> \
  --run <run-id> --spec "<brief text>" --task-title "<title>" --from <coordinator-terminal> --json
```

Wait for `worker_done`, check the result, then stop and release the worker. Run `python3 script/worker-placement.py seats` again to confirm the seat is free.

Any non zero exit is a finding to fix before the host is in service. Read the error text together with the code, because one code can have several causes. The two start scripts use different codes.

`script/start-remote-worker.sh` (the command above):

| Exit | Meaning |
| --- | --- |
| 1 | The check on the new host failed before the start: no existing worktree there, the terminal could not open, the agent CLI is missing, or a repo there is not on `main`, has uncommitted changes, or cannot be pulled |
| 2 | Wrong arguments. |
| 3 | The usage gate refused any other agent, or does not know the agent name. The gate's own code 4 (usage unknown) also arrives here as 3. |
| 4 | `antigravity` on a host marked as signed out of `agy`. This is not a usage gate code. |
| Other | Once the checks pass, a failed Orca start returns Orca's own exit code, which can also be one of the numbers above |

`script/worker-startup.sh --run` (the normal way to start workers once the host is in service):

| Exit | Meaning |
| --- | --- |
| 1 | A setup, brief or routing check failed |
| 2 | Wrong arguments or title form, or a start rule refused it (for example a duplicate start, a held startup lock, or the worker limit) |
| 3 | The usage gate refused the agent, or no builder provider is available |
| 4 | Placement refused the host (for example no eligible host, or a host over its load limit), or an `antigravity` verifier would run on a host signed out of `agy`. Other `antigravity` starts switch to Claude instead. |
| 10 | The `agy` sign in screen appeared after the start. Only with `WORKER_STARTUP_AGY_SIGNIN=exit`, which fleet watch sets for issue starts. |
| Other | A failed start passes on the code of `start-remote-worker.sh` or Orca, which can also be one of the numbers above |
