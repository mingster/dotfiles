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
| Repo clones and `orca repo add` registration | None | Clone each repo, then register it per host |
| Per-host config (`ship.local.json`, fleet pull, fleet watch, `ios_hosts`, `host_caps`) | None | Fill in the private config files outside git |
| End-to-end onboarding check (`worker-placement.py seats`, `worker-startup.sh --host-check`, one live dispatch) | `bash script/check-fleet-host.sh` covers the local part | Run the coordinator side and one live worker test |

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

1. **Clone the repos**: clone `dotfiles` to `~/dotfiles` (`install.sh` expects it there), then clone each active project repository the host will work on. Use the same paths the fleet pull config lists under `repos`.
2. **Orca pairing and repo registration**: open Orca, sign in, and pair the host with the coordinator Orca server. Register each clone on the host, then confirm with `orca repo list`:

```bash
orca repo add --path <clone-path> --kind git --json
orca repo list
```

3. **SSH key distribution**: generate or install the host SSH key, then add the public keys of the peers that reach this host (the coordinator and any fleet peers) to `~/.ssh/authorized_keys`. Add the host's public key to the peers and hosts it must reach. A staging or production host gets a key only when this host needs to reach it.
4. **SSH connectivity test**: connect to each target once by hand, compare the host key fingerprint with a trusted source, and accept it. Then run the test below. It never prompts, so a missing key or an unknown host key fails instead of hanging:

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

5. **Keychain approval secret**: store the owner approval secret in the host login Keychain (never in a committed file or dotfiles repo) as required by your team security setup.

## Step 4: local per-host config files

These files hold private host names and settings. They live outside git. Copy the matching `*.example.json` from `script/` when one exists, then fill in your hosts. The exception is `ship.local.json`: it is merged over the tracked `script/ship.config.example.json`, so write only the keys you set. Never commit your private values.

| File | Where | Keys to set |
| --- | --- | --- |
| `ship.local.json` | Git-ignored `script/ship.local.json` on the coordinator, and on any host that runs `script/live-check-server.sh` (that host needs only `live_check_server`) | See the key table below |
| Fleet pull config (`script/fleet-pull.config.example.json` is the template) | Coordinator | `hosts`, `agent_hosts`, `grok_hosts`, `copilot_hosts` (hosts that may run a Copilot reviewer), `repos` |
| Fleet watch config (`~/.claude/state/fleet-watch-elon.json`) | Coordinator | `ios_hosts` (hosts that run the iOS simulator), `light_only_hosts`, `android_hosts`, `host_caps` (the seat cap per host: the number of workers it can run at once) |
| `usage-gate.config.json` | Repo (not per host) | Provider ceilings and the Copilot model list. Do not edit per host. |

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
- `copilot_hosts` lists only hosts that the owner has approved for Copilot reviews. A host not in the list is refused.
- `host_caps` sets the seat cap for the new host. Set it after the host passes the readiness check in Step 6. Check the result with `worker-placement.py seats`.
- `live_check_server` needs an entry for each repo (or a `default`) whose `qa-sdet` verifier uses a browser. When the coordinator's `ship.local.json` exists without one, placement refuses that start.

## Step 5: role specific additions

### iOS host

1. Run `sudo xcodebuild -license accept` and `sudo xcodebuild -runFirstLaunch` once, or open Xcode once and finish its first launch setup. Check with `xcodebuild -checkFirstLaunchStatus` (exit 0 means done). Until it returns 0, `simctl` lists no simulators, and the heavy gate skips it.
2. Add the host to `ios_hosts` in the fleet watch config. Do this only for a host that passed step 1. A non-iOS host stays out of `ios_hosts`.
3. Download the required iOS Simulator runtimes in Xcode (`Settings > Components`) or via `xcodebuild -downloadPlatform iOS`, and verify `xcrun simctl list devices`.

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

## Step 6: verify host readiness and end-to-end onboarding

### 6a. Host check (on the new host)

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

### 6b. Host startup check (on the new host)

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

### 6c. Seat check (on the coordinator)

```bash
python3 script/worker-placement.py seats
```

The new host must appear with its `host_caps` cap and no retained workers. If it is missing, check its entry in the fleet watch config. Hosts that are full or hold retained workers are listed by name. Release a retained worker that has no work left before you conclude a host is full.

### 6d. One live worker dispatch (from the coordinator)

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
| 2 | Wrong arguments. Also every usage gate refusal for `copilot` (for example a builder title, no title, or a host not in `copilot_hosts`). |
| 3 | The usage gate refused any other agent, or does not know the agent name. The gate's own code 4 (usage unknown) also arrives here as 3. |
| 4 | `antigravity` on a host marked as signed out of `agy`. This is not a usage gate code. |
| Other | Once the checks pass, a failed Orca start returns Orca's own exit code, which can also be one of the numbers above |

`script/worker-startup.sh --run` (the normal way to start workers once the host is in service):

| Exit | Meaning |
| --- | --- |
| 1 | A setup, brief or routing check failed |
| 2 | Wrong arguments or title form, or a start rule refused it (for example a duplicate start, a held startup lock, or the worker limit) |
| 3 | The usage gate refused the agent, `copilot` included, or no builder provider is available |
| 4 | Placement refused the host (for example no eligible host, or a host over its load limit), or an `antigravity` verifier would run on a host signed out of `agy`. Other `antigravity` starts switch to Claude instead. |
| 10 | The `agy` sign in screen appeared after the start. Only with `WORKER_STARTUP_AGY_SIGNIN=exit`, which fleet watch sets for issue starts. |
| Other | A failed start passes on the code of `start-remote-worker.sh` or Orca, which can also be one of the numbers above |
