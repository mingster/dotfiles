# Coordinator operations

Start remote workers through `bash script/start-remote-worker.sh` (or `bash script/worker-startup.sh`)
with the same arguments as `orca orchestration worker-start`, including `--agent claude|antigravity|grok`.
Placement is automatic. Pass `--force-host chrome-dev|line-desktop|host-file` when a task needs a specific
host; the fleet config maps the reason to the host. `--on <environment>` is only a test or debug override
(the coordinator host is judged by its workload budget, 5 small jobs or 1 heavy job; `--force-host REASON` lifts the 5 small job limit but never the heavy rule). The helper first checks `script/usage-gate.py` for the
target provider and model (exiting 3 if refused), then probes the required CLI on the execution
environment's login-shell PATH in an Orca terminal and refreshes `~/dotfiles` and the `~/.orca/presets.json`
symlink (`script/setup-orca.sh`) on that host before dispatch. A missing CLI, failed probe, or
unconfirmed exit refuses dispatch and names the required CLI. Install missing tools on that
environment with `script/install-agent-clis.sh` (usage: `install-agent-clis.sh [-h|--help]`, any other argument exits 2 before installing); sign-in remains a user action. `script/usage-gate-hook.py`
blocks direct `orca orchestration worker-start --on` invocations so remote starts always pass
this preflight. The legacy worker helper below includes the same usage gate and preset refresh.

`script/worker-startup.sh` provides a single entry point for daily host readiness (`--host-check`)
and worker dispatch (`--run <id> --spec <file> --title "#<issue>|<role>" --agent <name> --model <id>`).
Before starting a worker, it verifies or repairs the target host's `~/dotfiles` checkout, Orca preset
link, repository checkout, Node pin (`.tool-versions` via `asdf`) and Bun pin (`package.json`),
checks `usage-gate.py`, and delegates to `start-cursor-worker.sh` or `start-remote-worker.sh`.
It refuses a `--title` that is not `#<issue>|<role>` (a verifier uses its PR number), sets that title on the board card and the terminal, and refuses a fullstack-dev brief whose issue a merged PR already closed unless `--allow-delivered REASON` is given. It refuses (exit 2) a start whose issue already has a live worker of the same role class in the run (`--allow-overlap REASON` overrides a hand start, never a fleet-watch one), and a builder start whose issue's last closed, unmerged PR had two Review FAILs unless `ready-for-agent` was added again after the close (#1839). It adds `Refs #<issue>` from the title when the brief has none or its first `Refs` line names another issue (a verifier start, whose title holds a PR number, adds it only when the brief names no issue at all; #3430), skips the Node and Bun install for a brief with a `Setup: none` line (also with `--on <host>`), and still runs the `worktree-setup.sh --git-only` fetch and `origin/main` fast-forward on the new worktree, local or remote, before the worker starts (a failed git-only step fails the start; on a remote host the step prints a `GIT_ONLY_RC=<n>` line that the start reads from the terminal, because a remote `terminal wait --for exit` times out on the interactive shell and reports exit code 0), and takes `ready-for-agent` off the issue of a worker it starts. A worker that vanishes at startup is started once more. An antigravity worker stuck on the sign-in screen about 60 seconds after start is stopped and the same brief restarts on claude sonnet. Under `WORKER_STARTUP_AGY_SIGNIN=exit` (fleet watch issue starts only) the same screen marks the host, stops and releases the dispatch on the remote host and then here, puts the issue labels back, removes the worktree the start created and exits 10 with a last line `agy-signin: host=<h> notify` or `known`; fleet watch holds that exit and starts the issue on claude on its next pass (#1832). `script/lib/dotfiles-fresh.sh` fast-forwards a clean, behind `~/dotfiles` first (one warning line when it is dirty, diverged or offline), the same way `ship.sh` and `head-checks.sh` do at start.

The standard bootstrap runs `script/install-agent-clis.sh` after platform setup
supplies Node/npm. Each of `claude`, `agy` and `grok` is handled on its own: one whose `--version` fails (`agy` through the `bin/agy` wrapper, without the SSH variables) is installed and checked again, a failed installer does not stop the others, and the script exits 1 naming every CLI that still fails. It removes vendor additions to tracked
shell rc files while preserving prior local changes, and lists outside rc files
the installers touched. Vendor CLIs under `arch/bin` are ignored to protect
existing Linux bin-directory symlinks. New setups already copy helper scripts.

`script/setup-check.sh` reports each provider CLI and sign-in file presence
without reading credentials. It checks the `claude`, `grok` and `agy` CLIs. Antigravity
uses the system keyring, so its sign-in file status is unavailable; see its
[official authentication description](https://github.com/google-antigravity/antigravity-cli#authentication).
File presence does not establish valid sign-in, and absent files can coexist
with keyring or API-key authentication. User sign-in checks remain separate.

Start a legacy worker through `script/start-cursor-worker.sh` so the exact worktree is trusted before the worker starts.

For a remote legacy worker, pass `--on <environment>` with a saved Orca environment and absolute repository paths on that environment. The brief file remains local to the coordinator.

```sh
script/start-cursor-worker.sh --on <environment> \
  --run <run-id> --spec <brief-file> --title <task-title> \
  --name <worktree-name> --repo <remote-repository-path> \
  --base-branch origin/main --model <model-id> --from <terminal-handle>
```

The helper creates the worktree through `orca worktree create --environment`, then runs Python 3 in an Orca terminal on the same environment. The command writes `.workspace-trusted` under the remote user HOME for the returned absolute worktree path. A successful terminal exit is required before `worker-start --on` receives that existing worktree. No SSH command is used.

Python 3 must be available locally and remotely. If the trust command fails or its exit cannot be confirmed within 60 seconds, dispatch stops and the terminal remains available for inspection. The helper closes the trust terminal after a confirmed successful exit.

For an existing remote worktree, replace the creation flags with `--worktree-path <absolute-remote-path>`. If the base branch is omitted during remote creation, Orca uses the remote repository default branch. Without `--on`, local creation, trust and spawn follow the existing behavior.

## Fleet and load distribution

The team coordinates work across a fleet of Macs paired in Orca ADE (`orca environment list`). One host is the active coordinator (`agent-state/coordinator.conf`); the remaining hosts share PR owner, verifier, browser, release and heavy-check workloads.

### Host specialization and routing order

Host names, 1-minute load ceilings and roles live in the private fleet-watch config (`host_caps`, `host_load_ceilings`, `worker_placement.order` and `worker_placement.roles`). `~/.claude/state/fleet-load.sh` is the default load sensor.

**Automatic placement (`script/worker-startup.sh`):** when `--run` has no `--on`, `script/worker-placement.py` reads the sensor and config and considers every host in `host_caps`. It skips hosts tagged `heavy`, `release` or `browser` for ordinary code work, skips hosts with no readable load, skips hosts whose 1-minute load is at or over its ceiling, and skips hosts whose worker count has reached their `host_caps` value. Workers are counted from the Orca inventory the same way fleet-watch admission counts them. A start made in the last `worker_placement.recent_start_seconds` (default 300) counts as one more worker on its host (workers are the inventory count plus these pending starts), so a burst of starts does not pile onto one host before its load rises. `worker-startup.sh` ties each recorded start to the dispatch it created (`worker-placement.py bind --claim <id> --dispatch <id>`), and the start stops counting as soon as the inventory lists that dispatch, live or settled (#1411). The burst guard also scales each host cap by cores (`worker_placement.cores_per_worker`, default 2) and skips a host whose free memory, less `worker_placement.mem_gb_per_worker` (default 4) per pending start (one the inventory does not list yet), is used up; these starts are kept in `worker_placement.recent_file` (default `~/.claude/state/worker-placement-recent.json`). Remaining hosts are ranked by worker share (workers divided by cap) first, then 5-minute load per core, so a quiet host cannot take a second start while another host has a lower worker share. `worker_placement.order` only breaks ties. The local (coordinator) host runs on a workload budget (#2229): up to 5 small jobs (builders, verifiers, docs, PM passes) or exactly 1 heavy job (a job whose issue carries a `Heavy: yes` line, such as an Xcode or iOS simulator build, an Android emulator, a Playwright regression or a full build; the role and the words in the brief never decide it, #2292), never both, and `--force-host` does not lift the heavy rule; a heavy start waits until the host is idle, and no other start lands beside a heavy job. The coordinator session itself does not count. It ranks on the same keys as the others, so an idle local host takes a light start when it is the least used host (#2084). When the inventory cannot be read, placement warns, counts 0 live workers, and still records each pick so a burst spreads. On the local host only, placement also treats the host as full when 1-minute load per core is at or above `0.7` (same bar as coordinator overload), even when load is still under the host ceiling. Remote picks require a `worker_placement.repos.<environment>` entry that maps the caller's repo id or path to that environment's Orca repo selector; hosts without a mapping are skipped. When every remote host is skipped for no repo mapping, the refusal line says `no host has a repo mapping` (it does not blame a missing load reading). Legacy worker placement passes that mapped selector to `start-cursor-worker.sh`. Browser workers are routed only when the brief contains a line `Host role: browser` (not from casual mentions of secrets or checkout). With no fleet config file, placement is skipped and the worker starts locally. It prints one line (`worker-placement: host=<name> load_1m=<value> workers=<n>/<cap>`), sets `--on` for a remote choice, and refuses with one line listing each considered host's load when every candidate is over its ceiling or cap, or each host's worker count when every candidate is at its cap. Explicit `--on` skips placement; the usage gate (#748) still applies to the named host. An explicit remote host (`--on` or a `--force-host` reason) maps the repo through `worker_placement.repos` the same way; a repo id with no mapping is passed as given. Dry check only: `worker-startup.sh --pick-host-only --spec <brief> [--repo <selector>]`. When `--agent claude` is passed and more than one candidate host is eligible, `worker-placement.py` runs `usage-gate.py check --provider claude` in rank order (without `--host` for the local host, with `--host <name>` for remote hosts) and picks the first host the gate allows (#2981). `usage-gate.py` caches both allowed and blocked remote readings under `USAGE_GATE_STATE/hosts/<host>/claude-rate-limits.json`, so a cached blocked reading can hold a host out for up to 15 minutes (`MAX_AGE`). When a host has no fresh cached reading, the gate check may run one SSH call per host tried (up to 30 seconds each, inside the recent starts lock), and the start reuses the saved reading. Hosts returning `blocked` or `unknown` (including timeouts) are skipped; when no candidate passes, placement keeps load order and the start's own gate still refuses. Any exit code other than 0, 3, or 4 prints one warning and places by load only. Four more rules apply to every placement and are written out in [Fleet watch](fleet-watch.md): `work_order.max_workers` is the fleet ceiling (a start at that many live workers is refused, one verifier over it excepted), `light_only_hosts` never take a heavy start (#1965), one `usable(agent, host)` check in `script/agy-signin.py` keeps antigravity off a host signed out of agy (#1966), and a Claude built PR gets a Grok verifier when a `grok_hosts` slot is free, else Antigravity (ADR 0003).

**Manual reference order** (must match `worker_placement.order` in the live config):

1. **Primary code host (also hosts the coordinator):** takes code, test and review only when no other host has room, while 1-minute load < 12.
2. **First overflow host:** next choice while 1-minute load < 8.
3. **Second overflow host:** next choice while 1-minute load < 12.
4. **Browser host:** used when the kickoff includes `Host role: browser` (not for ordinary code that merely mentions secrets or checkouts in prose).
5. **Release-manager host:** runs only on a host named in the project's `docs/agents/deploy-facts.md`. An iOS TestFlight or App Store release starts only on a host listed in `ios_release_hosts` (the hosts that hold the signing certificate). A start forced onto another host is refused, and `--force-host` does not lift it (#2851, [Fleet host setup](fleet-host-setup.md)).
6. **Database and heavy host:** runs the dev database and the `head-checks.sh` steps that need Postgres, via `script/remote-heavy.sh`; never runs interactive agent workers or Playwright. Playwright and regression runs go to fleet hosts against the dev database. `head-checks.sh` may also run on the least loaded host that has the repository and `~/dotfiles`.

`script/check-fleet-host.sh` allows any non negative `displaysleep` on a Mac with a built in display: a laptop (`pmset -g batt` shows an internal battery, or `FLEET_CHECK_IS_LAPTOP=1`) or an iMac (read from the model, or `FLEET_CHECK_HAS_BUILTIN_DISPLAY=1`). A headless desktop keeps `displaysleep` 0. Only a laptop skips `autorestart` 1. `sleep` 0 and `disksleep` 0 stay required on every Mac.

`script/fleet-toolchain-check.sh` does not fail a missing `E2E_SHARD` for a host whose `host_caps` is 0 in `agent-state/fleet-config.json`. A host with a regression `runtime.conf` and a cap that is not 0 still fails that check.

### Worker admission and load balancing

- **Admission rule (user 2026-11-04):** admit a new worker on a host when `(1-minute load / CPU cores) < 0.7` and `free memory >= 4 GB`, within the host's worker cap (`host_caps`); placement also skips a host on memory percent and swap limits (see `script/worker-placement.py`).
- **Load band target:** host caps are a ceiling, never a target. Fill an idle host up to its cap before any host with queued work waits, and keep each active host between `0.4` and `0.7` load per core.
- **Counted slots:** count PR owners, verifiers, child dispatches and finished committers still holding a pending-push slot.
- **Heavy job gate (`script/heavy-gate.sh` and `script/heavy-gate.py`):** Playwright and production builds wait on slots (weight 2, at most 2 per host unless calibrated). Full `tsc` uses `--measure` with no slot. Unit tests and lint do not use the gate. Load and free memory rules unchanged; `HEAVY_GATE_CLASS=long` leaves 1 slot free.
- **Claude reading across hosts (`script/usage-gate.py publish --host <host>`):** the coordinator copies the Claude seven day reading to `~/.claude/state/usage-gate/claude-rate-limits.json` on each named host, so remote hooks enforce the same Claude ceiling (`script/usage-gate.config.json`). Claude is the only provider copied; the Antigravity readings stay on the host that took them. A reading flagged `account_mismatch` (its weekly reset differs by over an hour from another host on the same Claude organization) is never published. When a host cannot be read, the gate uses the freshest reading of a host on the same organization (#2843).

## Walk and Audit dispatch

The coordinator starts each `muggle` by hand in a scratch folder on its own host or, with `--on <host>`, on the host that runs the simulator: one per platform for a Walk, two on different model families for an Audit. The start command and the blind brief rules are in `templates/agent-team/docs/agents/elon-dispatch.md`, Walk and Audit dispatch. The order of the tests, and what stops a release, is the flowchart in [Pipeline gates](pipeline-gates.md#testing-process-gate-walk-audit).

* A walk needs no label. An issue that asks for one may carry `role:muggle` with `ready-for-agent`: fleet-watch never starts it, and its digest and `elon-tick.sh` (W4) name it for you (#3045). When started through `worker-startup.sh`, `claim_issue` moves a `ready-for-agent` or `needs-triage` issue to `status:進行中` via `script/issue_state.py` for every role, including `muggle` (#3334; skipped for `Type: rework` or `Type: verify`, or an issue already in progress or held). With no state label at all, `issue-label-gate.sh` would put the issue back to `needs-triage`.
* `release-manager` sends `Ready for Walk: staging <sha>` after `Smoke passed` on a UI release. Start the Walk then; do not wait for regression.
* Pass each `muggle` report to `qa-sdet`, who confirms the findings, files the fixes and posts `UX-UI-WALK: PASS` or `UX-UI-WALK: HOLD`.
* Reuse the fixed walk slots (`~/.cache/agent-team/walks/slot-1` and `slot-2`, made by `agent-team.sh machine`): `worker-startup.sh` archives earlier walks itself before start. Never run `orca repo add` per walk: each new folder stays in the Orca sidebar as a project.
* For dual-blind audits, stage Muggle #1's raw PNGs for Muggle #2 with `script/muggle-shots-share.sh <walk-1-dir> <walk-2-dir> [--from <host>]`. It copies only full-resolution `screenshots/*.png` (never reports or briefs, never downscaled) into `shared-screenshots/` with a neutral `shared-screenshots/manifest.tsv` (`seq`, `file`, `unit`, `screen`, `width`, `height`, `sha256`), and refuses non-PNG files, malformed or verdict-word filenames, and any target slot holding entries outside `.claude/` and the new walk folder.
* After you validate a muggle report, always run `bash ~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>` (`--environment <host>` for a paired host), and hide any one-off inactive muggle folder with `orca repo hide --repo <id>`. Hiding deletes no files.
* Warnings come to you and the owner. They never hold a release.
* Start `architect-pm` with `--avoid-family <your family>` whenever you grill or plan with it.

## Taking over the coordinator

Do this only when the user says so. Failover is never automatic and nothing schedules it. Roles live in the private agent-state repo, in `coordinator.conf`: one `coordinator <name>` line and ordered `backup <name>` lines, where each name is what `hostname -s` prints on that host.

On the host that is taking over, run:

```sh
bash script/take-over-coordinator.sh --yes            # --dry-run to look first
```

It prints its plan and refuses without `--yes`. The step numbers below are the ones it prints:

* **Step 2, checks.** Fetches the agent-state checkout (`~/agent-state`, or `--state-dir`). It stops before any change when `coordinator.conf` on origin is missing or invalid, when `fleet-watch-elon.json`, `fleet-config.json` or `~/.config/fleet-watch/config.json` is not valid JSON, or when there are unpushed commits or uncommitted changes. Then it fast-forwards.
* **Step 3, roles.** This host must be a `backup` line. If an earlier backup answers ssh it stops and names that host. Run the command there, or pass `--skip-order` to continue anyway.
* **Step 4, fence.** Records the old coordinator's name as pending (see below), sets `coordinator <this host>` in `coordinator.conf`, commits only that file and pushes. A rejected push is retried once after a fresh fetch. The old coordinator takes this host's place in the backup list, so it can hand back later.
* **Step 5, old host over ssh.** Three parts, each tried whatever the others did: stop the sync LaunchAgent, stop every `handoff-runner.sh --loop` process by PID (up to 40 seconds, because the runner only stops between two rounds), and run `install-fleet-automations.sh --dry-run --install` and then `--install`, which turns off the coordinator only Orca automations and switches the LaunchAgents.
* **Step 6, restore.** `sync.sh pull`, keeping this host's own `~/.zshenv.local`. Skipped once a takeover has finished here, because this host's live files are then the newer ones.
* **Step 7, config.** Writes `~/.claude/state/fleet-watch-elon.json` for this host: `local_host`, real paths in `repo_roots`, `worker_placement.repos` with the repo ids of this host and the paired hosts, and an Orca run that lives here (a new one when the recorded run belongs to another host, also when that host is off). Set `babysit.run` and `babysit.from_terminal` follow `issue_scan`, unset ones stay unset. It links `~/.config/fleet-watch/config.json` to that file and updates `fleet-config.json`.
* **Step 8, this host.** Runs the installer here, enables `fleet-watch`, `team-audit-daily` and `team-audit-weekly`, loads the sync LaunchAgent and touches `.sync-ok`.
* **Step 9.** Runs one `sync.sh push` and prints the result.

A stop prints the step, the state and the next command. Whatever was skipped or failed is listed again at the very end under `NOT DONE`, each with the command that finishes it, also when a later step stops the run. Read that list even when the exit code is 0.

| Step 5 result | What happens |
|---------------|--------------|
| Old host does not answer ssh | The fence holds it. The run goes on, exits 0 and stays pending. |
| Sync still loaded | The runner is stopped and the automations are turned off first, then the run stops with exit 5 and stays pending. Unload the sync, then run it again. |
| Runner still running, installer failed, or no Orca on the old host | Warning, the run goes on and stays pending. |
| All three parts worked | No longer pending. |

Pending means the old coordinator's name is in `${XDG_STATE_HOME:-~/.local/state}/agent-team/takeover-decommission-pending`. Running the same command again then repeats step 5 for that host until all three parts have worked. With nothing pending, a re-run makes no ssh call to the old host and keeps this host's config and automation choices.

`--demote-old <host>` repeats step 5 although nothing is pending. It is refused when `<host>` is not the coordinator this host took over from. `--dry-run` changes nothing, here or on the old host.

Left for the user afterwards: pair Orca on the new host and start the coordinator agent there.

### Post-cutover workload config

After moving the coordinator to a new host, update the fleet workload config and clean up the old host (for full host readiness, see [Fleet host setup guide](fleet-host-setup.md)):

1. **Worker placement and light-only list:** remove the old coordinator from `light_only_hosts` and move it first in `worker_placement.order` so it takes regular builds and verifications.
2. **New coordinator headroom:** place the new coordinator last in `worker_placement.order` and reserve headroom in `host_caps` and `host_load_ceilings`.
3. **Fleet pull peers:** update the peer host list in `~/agent-state/fleet-pull.json` so `script/fleet-pull.sh` targets the active peer hosts.
4. **Local ship config:** create the git-ignored `script/ship.local.json` on the new coordinator with `head_checks_remote` and `verdict_from_repos`.
5. **Verify host readiness:** run `bash script/check-fleet-host.sh` on the new coordinator (and peers) to confirm never sleep settings, Spotlight exclusions, core CLIs, and `slots.conf`.

### When the old host comes back

Every `sync.sh push` first fetches origin and reads the `coordinator` line. If this host is not named, it refuses with `coordinator refused: this host is not <name>`, writes `.sync-refused`, alerts the fleet terminals and exits 1, before copying, committing or pushing anything. A failed fetch refuses too. The old host's live files stay as they were and origin is unchanged. The user decides what to keep from them. To stop its handoff runner and turn off its automations, run the takeover command again on the new coordinator.

### Handing back

Run the same command on the other host: `bash script/take-over-coordinator.sh --yes`. The current coordinator is fenced, stopped and switched to backup automations the same way, and the host handing back becomes a backup again.

## Coordinator check

`script/elon-startup.sh` opens with `== 0 coordinator`, before the pull. It only reports and never blocks or changes anything. It fetches the private state repo (`${AGENT_STATE_DIR:-$HOME/agent-state}`, 10 second limit), reads `coordinator` from `origin/main:coordinator.conf`, and runs three checks:

1. This host is the coordinator (`hostname -s`, compared without case).
2. The local state repo is not behind `origin/main`.
3. `.sync-ok` in the state repo is under 30 minutes old (three sync periods). A missing file counts as stale.

Each failure prints a `PROBLEM` line and a `NO DISPATCH: <reason>` line. A missing state repo, a missing `coordinator` line and a failed fetch also print `NO DISPATCH`. When all pass it prints `ok coordinator <name>, state fresh`.

`NO DISPATCH` means start no worker and ask the user. Failover is never automatic: only the user changes the coordinator.

## Board status

Each lifecycle event moves its own card. The table is in [Fleet watch](fleet-watch.md), Board status table. To stop a worker run `~/.claude/skills/orca-team/worker-pane-close.sh --stop [--environment <env>] <dispatch_id>`, which stops, releases and completes the card when no PR is open.

On every `/elon watch` tick run `bash ~/.claude/skills/orca-team/worker-pane-close.sh --sweep-settled <run_id>` beside `elon-tick.sh --run <run_id>` (#3004). On this host and every paired host it releases each finished worker of that Run that still holds its terminal, then hides each muggle folder project nobody is in. It keeps a worker whose branch has an open PR, a desk marked Keep open while its terminal is open, and any terminal another dispatch still uses, in any Run on that host. A host whose Runs or workers it cannot read is left alone. `--release <dispatch_id>` still closes the first two when you mean it. It exits 1 and names what it could not read or close.

Mail to a finished worker that is still open (`orca orchestration send --to dispatch:<id>`) reopens it. `worker-budget.py` lifts the lock set by `worker_done` when Orca's follow-up message arrives, so do not resend `--dispatch-id`. The next `worker_done` locks the worker again. A plain message with no new dispatch id and no Orca follow-up text keeps the lock, but a locked worker can always run `orca orchestration check`, and new mail in its output lifts the lock too (#3029).

The rest of this section is the sweep for cards no event moved.

A card is Done (`workspaceStatus=completed`) when any one holds: its pull request is merged or closed, its linked issue is closed, its worker is released and the worktree has no pull request, or its worker failed or stopped. A worker that is still live stays, unless a pull request or issue rule already applies. An open pull request stays In review when a worker on that worktree was released, even if another worker there failed or stopped. A card whose workers only failed or stopped goes to Done. A worker with a pull request sets `in-review` before `worker_done`. A worker with no pull request sets `completed`.

`script/board-done.py` does the check. Dry run is the default and lists each card it would move and why. `--apply` sets the status. `--fleet` visits this Orca and every paired host with `--environment`. A host that cannot be reached is skipped and tried again on the next round. It is not treated as gone.

The `board-sweep` automation runs it every hour on the coordinator: `script/board-sweep.py` runs `board-done.py --fleet --apply` (at most 240 s), then `board-clean.py --fleet --apply` (at most 300 s), so a slow host in the first step cannot take the second step's time. A `board-clean` round cut off by its budget starts the next one with the cards it has not looked at for longest. A manual `wrap-up.sh --scheduled` round runs both too. Fleet-watch does not run them. `script/ship.sh` still sets `completed` after a merge, on the environment that holds the worktree (`--environment`, or the dispatch record's host). A record that names no remote host sets the card on the local Orca.

Once a `completed` (Done) or `archived` card is 30 minutes old, `script/board-clean.py` removes its worktree, local branch, remote branch, terminals and session on the host named by the dispatch record (`--environment`). Dry run is the default and names every Done card it would clean or keep. A host that cannot be reached is skipped and tried again next round. It is not treated as gone. A card that stays gets a board comment with the reason: unsaved changes, commits that are not on main and not on any remote, an unreleased worker, the coordinator's own worktree, a `lead-*` worktree, an `rm-*` worktree, the main checkout, a protected branch, or an `archive/` branch. After the worker is released, `verify-*`, `qa-*` and `rm-*` branches are deleted even when they have local commits. A failed or stopped card is cleaned under those same guards. An `archived` card (set when fleet-watch stops a stalled worker) uses the same age window, guards and resume order as a `completed` card.

## Tools

| Tool | Role in coordinator and fleet operations |
| --- | --- |
| `script/elon-startup.sh` | Verifies coordinator identity and `.sync-ok` freshness in `agent-state`, runs `fleet-pull.sh`, and reports host health. Takes only `--no-pull`; `-h` and `--help` print the usage, any other argument exits 2 before any host contact. |
| `script/new-coordinator.sh` | Sets up a new Mac as the coordinator from `agent-state` (`--dry-run` first). |
| `script/take-over-coordinator.sh` | Manual coordinator failover and handback using `coordinator.conf` (`--yes`): fence, old host, fleet config, automations. Run it again to finish a pending old host. |
| `script/elon-tick.sh` | One read only coordinator tick: `--run <run_id>` runs the Wake loop checks and every check in `docs/agents/elon-mistakes.md` and prints a numbered ACTION list, or `OK nothing to do`. A `[cleanup]` line names each finished worker still holding a terminal and each empty muggle folder still in the sidebar, with the command that clears it (#3004); `--sweep-plan` prints only that list, for `worker-pane-close.sh --sweep-settled`. With fewer live workers than `work_order.target_workers` it prints `underfill: N live of T target` and the reasons `fleet-watch.py` recorded in its state: `issue_scan_skips` per skipped issue (brief lint with the missing sections, blocked by, blocker unreadable, guard refusal, host cap, usage gate, parked, no route, no checkout, start budget, claimed, open PR) and `issue_scan_stop` when a pass stopped before the issue scan (scan off, inventory failed, usage gate, deadline). It prints only entries under 30 minutes old, says `not examined by fleet-watch yet` for a ready issue with none, adds `idle_seats_mean_grill` when no issue is ready, and prints NOT CHECKED when fleet-watch finished no recent pass (#2260). W5 also prints one line per issue body that fails brief-lint, read from `issue_scan_lint_fix` (written only by `settle_body_lint` in `fleet-watch.py`): `[W5] <repo>#<n> issue body fails brief-lint: missing <parts>; the lint comment is on the issue; start architect-pm to fix the body`. A fresh hold prints instead that the lint comment did not post, that brief-lint did not run, or that the start brief from the newest Acceptance comment fails (#2310). For an open PR with no live owner, M1 reads `gh pr view <n> --json files,isDraft,createdAt` and asks `script/lib/protected-paths.sh` which files are gated. When any file is owner only, or the PR is a draft and any file is protected, it prints `[W4] owner sign-off: <repo>#<n> (<title>) waits for the owner's signature since opened <createdAt>; ask the owner once, citing any recorded owner decision first (owner-decisions.sh)` instead of ORPHAN, because a builder cannot sign. For a non-draft `mingster/dotfiles` PR that is not waiting for that signature, it also reads `headRefOid,comments,statusCheckRollup` and asks `fleet-watch.py` (`pr_verdict_valid_for_head` with no repo root, `pr_checks_all_success` and `review_failed_at_head`) whether it is ready to ship. When both say yes it prints `[W4] owner merge: mingster/dotfiles#<n> ready to merge` instead of ORPHAN. A PR with no checks gets no merge line, and neither does a Verdict with no `verifier=` and `author=`, a Verdict for an older head, one where the verifier is the author, or a `Review: FAIL` at the head (#2330). When that detail cannot be read (gh fails, a field is missing, a file entry has no path, 100 files that may be cut off, a headRefOid that is not 40 hex, a comment with no body, a check entry with no conclusion or state, or a `fleet-watch.py` that does not load) it prints `[M1] NOT CHECKED: PR detail <repo>#<n> (<title>): <error>; do not dispatch a PR owner until it reads`, and the next tick retries. Known limit: a non-draft PR whose only gated files are under `docs/intent/` still prints ORPHAN; ship.sh decides that case from the diff and its refusal names the owner step (#2314). |
| `script/orca-reply.sh` | Replies to a worker's orchestration message and nudges its terminal so an idle session wakes up. |
| `script/settle-orphan-task.sh` | `--run <run_id> --task <task_id> [--dry-run]` settles a dispatched task whose dispatch record is gone on every server. Refuses when any server shows a dispatch. |
| `script/fleet-pull.sh` | Fast-forwards clean `main` checkouts across fleet hosts (for hosts in `agent_hosts`, resets configured repositories to `origin/main` and cleans untracked files while keeping ignored files and fast-forwarding `~/agent-state` only) and runs `secrets-sync.sh`. |
| `script/fleet-watch.py` | 5-minute watchdog checking inbox waiters, host caps, stalled workers, backup freshness, PR checks, `heavy-gate` wait times, `wrap-up` freshness, Claude account health, workers parked with unread mail and `coordinator_watch` (see [Fleet watch](fleet-watch.md)). Only triage and the `architect-pm` start after a FAIL are held when they would end the pass past 140 seconds (`START_FINISH_BY`); all auto ships (#3458), PR rework, non-`P0` issue starts (`P0` issues skip the pass time check), backlog refills, and verifiers check against `PASS_HARD_END` (250 seconds, or 280 seconds for an under-floor first wave) with the 25 second tail instead. A held start logs `<site>_budget=<id>` (or `start_deadline=<pr>` for verifiers) in `~/.orca/logs/fleet-watch.log` and the next pass tries it again. |
| `script/reap-orphan-tests.sh` | Orphan test runners are reaped by reap-orphan-tests; do not kill by hand unless it fails. Fleet-watch and `wrap-up.sh` run it (`--dry-run` lists only). |
| `script/release-worker.sh` | Hand release of one worker: give a dispatch, task or terminal id fragment (`--live` for a live worker). Release means stop plus close: it stops and releases the dispatch on its host and here, closes its terminal on that host and confirms the terminal is gone. It never closes the coordinator's terminal or another live worker's terminal (#1958). |
| `script/agy-signin.py`, `script/agy-signin-host.sh` | `agy-signin.py usable --agent <a> --host <h>` is the one placement check for antigravity (exit 0 when usable). `agy-signin-host.sh <host>` opens an Orca terminal on the host for the owner's agy sign in, probes it and clears the mark (#1966, #1967). |
| `script/sim-stall-list.sh` | Read only list of an `xcodebuild` or `build-and-test.sh` that has sat at 0% CPU for 15 minutes in a live worker's checkout. fleet-watch reports it and kills nothing (#1970). |
| `script/worker-durations.py` | Prints worker run times per role and size, the numbers behind the soft and hard worker time limits (`team.md`, Worker time limits). |
| `script/fleet-workers.py` | Lists active Orca workers across local and remote fleet environments. |
| `script/worker-startup.sh` | Daily `--host-check` and unified worker launcher (aligns `~/dotfiles`, Orca presets, repo `main`, Node and Bun pins, checks `usage-gate.py`, and starts the worker). |
| `script/start-remote-worker.sh` | Checks `usage-gate.py`, probes the remote CLI in an Orca terminal, refreshes `~/dotfiles` and presets, and calls `worker-start --on`. |
| `script/start-cursor-worker.sh` | Creates the worktree, writes `.workspace-trusted` via Python 3, checks `usage-gate.py`, and starts a legacy worker. |
| `script/pr-review.sh` | Cold PR review on the self hosted `Review` runner after GitHub Actions `Checks` pass. Fetches PR metadata once into `pr.json` and caches the diff, infers builder family from the `Builder:` line (including CRLF bodies) when explicit labels or trailers are absent, picks `reviewer_strong` directly across families (`antigravity/claude-opus-5-5-high` for Gemini builders when direct Claude is unavailable) for Strong or any protected/auth/schema/migration path regardless of size label, routes docs only, tier 0, and non protected `size:S` PRs under 100 changed lines to `reviewer_light`, highlights small Round 2+ `incr.patch` diffs (under 50 changed lines and 32 KB or less) inline with prior FAIL findings, and uses sparse changed file checkout for small safe diffs with full tarball fallback. Set `PR_REVIEW_FULL_CHECKOUT=1` to force a full tarball. |
| `script/post-verdict.sh` | Posts the canonical `Verdict:` comment and `review` status. It refuses when the PR head no longer equals `--head` (#1386). `--ship` (PASS or PASS+NOTES) runs `ship.sh` right after the Verdict, in the repo's own checkout (#1836). After a dotfiles ship it prints the log path of the background `fleet-pull.sh` sync `ship.sh` starts (`~/.claude/state/fleet-pull-after-ship.log`, or `SHIP_FLEET_PULL_LOG` when set) instead of running its own pull or `fleet-pull.sh`. |
| `script/doc-fact-check.sh` | Lists removed markdown lines that do not appear anywhere under `docs/` or `README.md` at head (exit 1 when any). Coordinators and verifier briefs run it on doc rewrites. |
| `script/ship.sh` | The only merge path. Verifies required checks and matching `git patch-id` Verdict, squash merges, reads back `MERGED`, and sets the board card of every worktree of the issue to Done on the host that holds it. After a dotfiles merge it also pulls the latest dotfiles to every fleet host in the background (`fleet-pull.sh`, 5 minute limit, never fails the ship, log in `~/.claude/state/fleet-pull-after-ship.log`, one `duration_s` per run). `worker-startup.sh` logs `duration_s` for each start in `~/.local/state/worker-startup/durations.log`, and `team-audit.sh --report` shows both. Off the coordinator host the report reads that startup log over ssh (host from `TEAM_AUDIT_COORDINATOR_HOST` or `coordinator_host` in `ship.local.json`) and names the host it read, or says it was unreachable. |
| `script/board-done.py` | Moves finished board cards to Done. Dry run by default. `--fleet` reaches every paired host; an unreachable host is skipped until the next round. |
| `script/board-sweep.py` | Hourly `board-sweep` automation: `board-done`, then `board-clean`, each with its own time limit. |
| `script/board-clean.py` | After 30 minutes, for `completed` and `archived` cards under the keep guards, removes the worktree, branches, terminals and session on the dispatch host. Dry run names every card it would clean or keep. A kept card gets a board comment. |
| `script/heavy-gate.sh`, `script/heavy-gate.py`, `script/hw-probe.sh`, `script/remote-heavy.sh` | Per-host heavy job admission, hardware calibration, and remote heavy job execution. |
| `script/usage-gate.py`, `script/usage-gate-hook.py` | Real provider quota check, `--publish` sync to runner hosts, `pick` ranking, and fail-closed `PreToolUse` hook. |
| `script/wrap-up.sh`, `script/worktree-idle.py` | Fleet-wide cleanup of finished worktrees, merged branches, ended terminals/panes and temp files. |
| `script/muggle-shots-share.sh` | Copies only validated full-resolution `screenshots/*.png` from a Muggle #1 walk folder (local or over ssh via `--from <host>`) into a clean Muggle #2 target walk's `shared-screenshots/` with a neutral `manifest.tsv` (`seq`, `file`, `unit`, `screen`, `width`, `height`, `sha256`). Refuses non-PNG files, malformed or verdict-word filenames, and dirty target slots. |

Fleet watch restarts only workers it started (verifiers, rework and scanned issues) and reports every other stalled worker once; the coordinator recovers those with `worker-watch.sh`.

Full tool list across all stages: [Agent team reference](team-reference.md).

## Review rules (issue #760)

1. **No fact lost.** On PRs that rewrite or move docs, run `script/doc-fact-check.sh` against the merge base and explain every flagged line in the Verdict notes.
2. **Verifier differs from PR owner.** The builder puts a `Builder: agent=<agent> model=<model>` line in the PR body. The verifier posts its Verdict through `script/post-verdict.sh` with `--agent` and `--model`, which land on the Verdict line. `script/ship.sh` reads both from those two lines (no Orca lookup) and refuses when the verifier matches the builder on both. When no other provider has quota, review waits instead of reusing the builder model.
3. **Coordinator Verdicts.** `post-verdict.sh` accepts a configured coordinator id (`coordinator_ids` in `script/ship.local.json`) as `verifier=` or `author=`. A worker can still paste `verifier=<coordinator id>` in a PR comment without proving they hold that terminal. Known limit: the gate cannot authenticate a coordinator id in a Verdict, because every comment comes from the same GitHub account.
4. **Verdict carry.** There is no Self-review section to write. `script/ship.sh` carries an older Verdict sha by `git patch-id`, but refuses the carry when a commit it carries over (after that sha, or the whole branch after a rebase) is empty or changes only whitespace, since those leave the patch-id unchanged. Plain-text steps: [self-review-checklist.md](self-review-checklist.md) (Antigravity runs it as-is).
5. **No coordinator Verdict, no duplicate QA pass.** The coordinator never posts a `Verdict:` or `Review:` line on a PR head, because that makes the cold `Review` skip the head. `script/ship.sh` merges a PR that touches more than markdown and `changelog.d/` on a `Verdict: PASS` from a verifier other than the builder; a cold `Review: PASS` alone does not satisfy it (only `Review: FAIL` blocks). A code or script PR gets one verifier (`qa-sdet`) that runs the change as a user would, parent against head (for a script, it runs the changed script in a temp environment). It never re-reads the diff for style and never re-runs the tests `Checks` already ran. A PR of markdown and `changelog.d/` files only lands on a cold `Review: PASS` or a Verdict PASS at the exact head, and so does a tier 0 PR (`script/pr-tier.py`: test files and docs only, 150 changed lines or fewer, no protected path; #1730). A `Review: FAIL` at the merge head refuses the merge until a later `Review: PASS` from the same model, a Countersign, or a Verdict that quotes the FAIL and says why it does not hold covers it (#1770). The PR owner runs `ship.sh` on its own PR; the coordinator does not merge by hand (`templates/agent-team/docs/agents/team.md`, Publication).

Seat report (#1273). Run `python3 script/fleet-watch.py --seats [--json]` (or `python3 script/worker-placement.py seats [--json]`) to see each host as `<host>: <occupied>/<cap> live=<n> retained=<m> retained_workers=<none or dispatchId(title,reason),...>`. Use it before concluding that hosts are full, and release or stop each named retained worker that has no work left.
