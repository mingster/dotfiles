# Fleet software installs

Read this before changing how a host installs or cleans node, bun, npm or Playwright: `script/lib/node-modules-store.sh`,
the install step of `script/worktree-setup.sh`, `script/worker-startup.sh`, `script/remote-heavy.sh`,
`script/prune-node-versions.sh`, `script/prune-xcode-daily.sh`, `script/weekly-cache-clean.sh`, `script/prune-merged-branches.sh`,
`script/install-agent-clis.sh`, `script/fleet-toolchain-check.sh` or `script/lib/orca-daemon.sh`, or before
cleaning a host's store. Read "LAN access on macOS" before changing `script/check-local-network.sh` or
`script/setup-db-tunnel.sh`, or when a worker gets `no route to host` for a LAN address. For full machine setup (never sleep settings, macOS GUI permissions, sign-ins, and `script/check-fleet-host.sh`), see [Fleet host setup guide](fleet-host-setup.md).

## Where software goes

One rule per tool, the same on every host (#2215 decision 1A):

| Tool | Where | Never |
|------|-------|-------|
| node | asdf only, at the version in the project `.tool-versions` | brew, nvm, a system package |
| bun | `~/.bun` only | brew |
| Host D (the one host that keeps a system node) | its system node stays; asdf comes first on PATH | removing that system node |

An agent that needs a tool installs it this way and never another.

## Drift report and alerts

`bash script/fleet-toolchain-check.sh --drift` (the wrap-up fleet round passes it) prints, per host and only when the
host has drift data, beside the tool version lines (#2221):

- `node versions outside the keep set`: asdf node versions that `prune-node-versions.sh --keep-set` would not keep.
  The keep set is read from the dotfiles checkout, its worktrees, `~/.tool-versions` and the first worktree of each
  Orca workspace repo.
- `first node on PATH is not from asdf`: shown only when asdf has a node installed, so host D (no asdf node) stays quiet.
- `bun is installed by brew`.
- `~/.bun/bin is not on the PATH of a non-login shell`: the managed bun is installed but a non-login shell does not reach it.

The check covers the host that runs it, even when the fleet config leaves that host out. `--apply` removes Homebrew bun
(`brew uninstall bun`, never `--force`) only when `~/.bun/bin/bun --version` runs. A missing or broken managed bun keeps
brew bun and fails the run. The managed PATH order (`~/.bun/bin`, then the asdf shims, ahead of `/usr/bin`) comes from
`.zshenv`, `.zprofile`, `.config/bash/bashrc_additions` and `.config/environment.d/10-toolchain-path.conf`. The system
package manager node stays installed; asdf's node only shadows it on PATH.
- `node_modules <total>G (store <size>G, <n> entries no worktree uses), free disk <free>G`: the total is the store plus
  real `node_modules` folders. A store clone (it carries the `.node-modules-store-key` stamp) or a link into the store
  counts once, as its entry.

The report only reads. It deletes nothing on any host; the owner acts on what it names.

An issue is opened per host and condition when `node_modules` is over 40 GB (`FLEET_NM_LIMIT_GB`) or free disk is under
50 GB (`FLEET_FREE_MIN_GB`):

- `toolchain: node_modules over 40 GB on <host>`
- `toolchain: free disk under 50 GB on <host>`

The issue goes only to the private repo in `FLEET_ISSUE_REPO` (default `WRAP_UP_ISSUE_REPO`), never to this public
repo. With no repo set, or a repo that is not private, the run prints one log line and opens nothing. An open issue with
the same title stops a duplicate. Alerts never change the exit code.

The size scan reads every file of the store and of real folders, so it takes minutes on a host over 40 GB.
`toolchain-probe.sh` does it only when `FLEET_DRIFT=1`, which `fleet-toolchain-check.sh` sets only with `--drift`;
`session-sync.sh` and `elon-startup.sh` run without it, because any output at startup counts as a problem.

## Orca daemon hygiene

Orca keeps its terminal daemons running after the app quits. After an upgrade the old `orca-terminal-host` can stay alive,
and programs started under it lose access to the local network. Old launchd jobs, `daemon-v*` files and version folders
also pile up (#2430). All reading, pruning and stopping lives in `script/lib/orca-daemon.sh`.

One rule governs it:

| What we know about an item | What happens |
| --- | --- |
| Live (a valid reading shows something using it) | It is kept |
| Dead (a valid reading proves nothing uses it) | It is reported, and deleted when pruning |
| Unknown (a reading failed, is missing or is incomplete) | A named failure, nothing on that host is deleted, non zero exit |

A reading is the full process list, plus `launchctl list` on macOS, or `~/.orca-remote/orcad-active.json` on Linux.

### What the check reports

`bash script/fleet-toolchain-check.sh` prints these per host and nothing for a clean host:

| Line | Meaning |
| --- | --- |
| `orca_probe_error <what failed>` | The host could not be read. The check fails |
| `orca_daemon_mismatch <pty host folder> <Orca Agents folder or none> <pid>` | An old terminal host is still running. See the manual steps below |
| `orca_stale_launchd <label>` | An unloaded launchd job for a version nothing runs |
| `orca_stale_daemon_file <name>` | A `daemon-v<N>.*` file for a version nothing runs |
| `orca_unused_terminal_host <folder>` | A macOS version folder no process uses, unchanged for over an hour |
| `orca_unused_orcad <folder>` | A Linux release no process uses that is neither `active` nor `previous` |

`bash script/check-fleet-host.sh` reads only. It fails on a probe error, a mismatch or a stale launchd job.

### Pruning

`bash script/fleet-toolchain-check.sh --prune-orca-stale` deletes exactly what the report names, on every host. `--apply`
does the same as its last step. An item is printed as pruned only after a fresh reading shows it gone. The first failure
stops pruning on that host.

On macOS nothing counts as stale unless an `Orca Agents` daemon is running, so the prune says it was skipped. That is
normal right after an upgrade, before the new daemon starts. The next run cleans up.

### Idle upgrades on macOS

`--apply` upgrades Orca only when no agent is running and every Orca terminal sits at a bare shell prompt. Anything else
running in a terminal skips the upgrade and is named. On an idle host it quits Orca, sends SIGTERM to the old daemons,
and replaces the app only after a fresh reading shows them gone. If one survives, the old Orca is reopened and the
upgrade is reported as failed with the PID. Nothing is ever sent SIGKILL.

### Manual steps for a mismatch

Quitting and reopening Orca does not clear an old terminal host, and `--apply` does nothing when no upgrade is due.
When no agent or terminal is in use on that host:

1. Quit Orca.
2. Run `kill <pid>` with the PID from the report. This ends every terminal that daemon holds.
3. Reopen Orca.

If a daemon ignores that signal, look at it before doing anything stronger.

## Weekly cache cleanup

`script/weekly-cache-clean.sh`, called by `wrap-up.sh --daily` (#2215 decision 5A). Each part (npm, playwright, bun,
caches, yay, xcode, simulators, tmp, worktrees) acts when its own stamp (`weekly-cache-clean-<part>.stamp` in the agent-team state
folder) is 7 or more days old, so a missed day runs next time. Free space under `WRAP_UP_LOW_DISK_GB` (default 100)
makes every part due after 1 day (24 hours) instead of 7, so a low disk is cleaned daily but never on every round (owner decision). The node-modules-store prune runs on every daily round, and once more at the start of it (see "Cleaning up" below). On macOS the caches part
also removes Library/Caches entries untouched for 30 days, unless a process uses them or they are links.
The daily round log gets one line: ran (with the space freed), not due, partial (with what was skipped) or failed.
The full listing is in the daily detail log.
The cleanup takes minutes, so an apply round starts it apart from the round with its own limit of 1800 seconds
(`WRAP_UP_WEEKLY_CLEAN_LIMIT`). Its line can reach the log after the round line, and a failure does not count
toward the round's failure streak. The automation wrapper skips that line when it picks the run's result, so the result
stays the round line (with LOW_DISK or the failure reason). A cleanup cut off at its limit keeps what it printed in the detail log.

| Part | Removes | Skipped while |
|------|---------|---------------|
| npm | `npm cache clean --force`, then `~/.npm/_npx` (entries in use stay) | an npm install runs, or an npm or npx process younger than 10 minutes |
| Playwright | browser revision folders no main checkout needs | a Playwright command, test worker or cached browser runs |

The worktrees part (#3053) removes merged worktrees of every repo in Orca. It runs `wrap-up.sh --sweep-only` once, from
the first repo in `orca repo list` that has `.agents/head-checks.conf`. That mode runs only the host wide sweep, so every
repo, that first one too, gets the rules in "Finished worktree removal" below. It closes no other terminal and cleans no
branch, cache or browser. A preview passes `--dry-run`. It is skipped, and retried the next day, while another wrap-up run holds the
lock. A host with no Orca CLI or no such repo has nothing to do.

An older `npm exec` or `npx` process is a server (an MCP server, for example) and does not block. An `_npx` entry
stays when a process runs from it, or a running `npm exec` or `npx` asked for one of its packages.

Playwright keeps the revisions listed by the Playwright installed in each main checkout from `orca repo list`.
A checkout that depends on Playwright but has not installed it is ignored and named in the detail log. Nothing is
removed when the list cannot be read or no main checkout has it installed. `ffmpeg`, MCP browser profiles and links
are never touched. An ignored checkout, a worktree on a newer Playwright, or a tool outside the main checkouts gets
its browser back with `playwright install`.

A host with no Orca CLI reads the main checkouts from the `prune-repo <path>` lines of `coordinator.conf` instead. When
none of them has Playwright installed, no browser is removed and the run still counts as complete.

macOS simulators (#2584) are classified by name. A simulator whose name is a stock device type from
`xcrun simctl list devicetypes -j` is stock, and any other name is a worker's. A Shutdown worker simulator idle for 3 or
more days is deleted. A Shutdown stock simulator idle for 14 or more days is erased (`simctl erase`, the device stays).
Idle time is `lastBootedAt`, or the device folder's modification time when simctl has no boot time. A booted simulator,
or one with no known idle time, is never touched. Unparseable `simctl` JSON touches nothing and fails the run.

The stamp updates only when both parts ran, so a skipped part is retried the next day.

The bun cache is not part of this step. The daily round already handles it.

Preview (the default), which removes nothing and ignores the stamps: `bash script/weekly-cache-clean.sh`.
Only `--apply` removes.

Delete guard: a removal is allowed only for `_npx` or something inside it, or for a stale browser folder the scan chose.
A path with a `..` segment or a link on the way down is refused, and a cache folder that is itself a link is reported and
skipped, not cleaned.

## Branch prune on a host with no Orca

On Linux with no Orca, `install-fleet-automations.sh --install` adds the systemd user timer
`dotfiles-prune-merged.timer` (daily). It runs `script/prune-merged-branches.sh --apply`: in each `prune-repo` checkout
it drops records of worktrees whose folder is gone, then deletes local branches that no worktree has checked out and
whose tip is in `origin/main` or is the head of a merged PR. It removes no worktree folder and no origin branch. Each
delete is written first to `~/agent-state/branch-prune/<date>.log`. Preview with no argument. Log:
`~/.orca/logs/prune-merged-branches.log`.

## Disk timers on Linux

On Linux with no Orca, `install-fleet-automations.sh --install` manages these user timers from the `systemd/` folder:

- `dotfiles-weekly-cache-clean.timer` triggers daily and runs `script/weekly-cache-clean.sh --apply`, whose own stamps
  keep each part weekly.
- `dotfiles-linux-daily-disk-round.timer` (daily) runs `script/linux-daily-disk-round.sh --apply`: it rotates and prunes
  `~/.orca/logs`, prunes the node-modules-store, removes `~/.bun-*` copies untouched for 7 days (only when
  `~/.bun/bin/bun --version` works), vacuums the user journal to 500M and prints a `LOW_DISK` line under 100 GB free.

- `dotfiles-wrap-up.timer` (10:00 and 22:00 Asia/Taipei) runs `script/wrap-up.sh --daily`. It is installed only where
  a headless Orca has put a CLI at `~/.orca/cli/bin/orca`, so the round can ask Orca which worktrees are in use. Run
  the installer from a plain shell. One where `orca` is on `PATH` sets up Orca automations instead of these timers.
  Log: `~/.orca/logs/wrap-up-daily.log`.

A hand installed unit that runs the same script is replaced. Any other unit with the same name is refused and left.
`--status` reports each timer. Preview the round by running its script with no argument.

## Agent CLI versions

`script/install-agent-clis.sh` installs a missing `claude`, `agy` or `grok`, then aligns versions to
`AGENT_CLI_<TOOL>_VERSION`, else to the coordinator's version in `~/agent-state/fleet-floor.json` (written by
`fleet-toolchain-check.sh` on the coordinator). The coordinator itself is moved only by the environment variables.

- `claude` and `grok` move to the target. One that does not is named on stderr, and the exit code stays 0 so `install.sh` goes on.
- `agy` is only reported, never updated (#2323, a new binary loses the sign-in).

`script/setup-agent-skills.sh` looks for `orca` on `PATH`, then at `~/.orca/cli/bin/orca`, then inside the macOS app bundle that `app_path Orca.app` (`script/lib/app-path.sh`) finds, at `Contents/Resources/bin/orca` (`ORCA_FALLBACK_BINS`, colon separated, replaces that last lookup).

## Disk audit

When the low disk alert (`LOW_DISK`, or the `toolchain: free disk under 50 GB on <host>` issue) fires, or the owner asks,
run `/fleet-disk-audit` (`.agents/skills/fleet-disk-audit/SKILL.md`). It is read only. It reports free space on `/`, the
node_modules store, Xcode DerivedData, CoreSimulator devices and runtimes, `Library/Caches`, the Linux `yay` cache and the
count of Time Machine local snapshots.

The weekly cleanup above covers only the npm cache and Playwright browsers. Everything else in the audit is the owner's
call. For snapshots the audit prints `tmutil thinlocalsnapshots / 100000000000 4` and the owner runs it by hand. The
skill never deletes, and it lists the protected paths (`~/bin2`, `~/backup`, `~/MEGA`, `~/.Trash`, `~/Downloads`,
`Claude/vm_bundles`, `Cursor/User`, active worktrees) that need explicit owner confirmation.

## LAN access on macOS

macOS 15 and later ask for a Local Network permission per app. `node`, `bun` and `python3` started in a terminal use the
permission of the terminal app. After that app updates, macOS can show the switch as on and still refuse LAN addresses with
`EHOSTUNREACH` (`no route to host`). Apple's own `/usr/bin/ssh` and `/usr/bin/nc` keep working (#3051). There are two safeguards.
Both read the fleet pull config (`script/fleet-pull.config.example.json` is the template).

### Database tunnel (`script/setup-db-tunnel.sh`)

A LaunchAgent on each Mac runs `/usr/bin/ssh` and forwards `127.0.0.1:<local_port>` to the database port on the database
host. Apps then connect to loopback only, which the permission does not cover.

1. Check that `ssh <ssh-host-name> true` works with a key and no prompt.
2. Set `db_tunnel` in the fleet pull config, or pass `--host`, `--local-port` and `--remote-port`:

   ```json
   "db_tunnel": {"host": "ssh-host-name", "local_port": 15432, "remote_port": 5432}
   ```

3. Preview with `bash ~/dotfiles/script/setup-db-tunnel.sh --dry-run`, then run it without `--dry-run`. A second run changes
   nothing.
4. In the project's `.env.local`, change the database host and port to `127.0.0.1:<local_port>`. The script prints the line and
   never edits the file:

   ```text
   DATABASE_URL=<scheme>://<user>:<password>@127.0.0.1:<local_port>/<database>
   ```

Pick a local port that nothing on the Mac uses. A Mac that runs its own Postgres already holds 5432, and ssh then exits
(`ExitOnForwardFailure=yes`) and launchd starts it again, over and over. The tunnel listens on `127.0.0.1` only, and the script
refuses any other bind address. The database must accept connections from `127.0.0.1` on its own host.

Check it with `launchctl print gui/$(id -u)/<label>` (the default label is `local.db-tunnel.<host>.<local_port>`). Remove it with
`launchctl bootout gui/$(id -u)/<label>`, then delete `~/Library/LaunchAgents/<label>.plist`.

### Permission check (`script/check-local-network.sh`)

List LAN services that are always up in `lan_endpoints`:

```json
"lan_endpoints": ["db.example:5432"]
```

With no list, nothing is checked. Entries are `host:port` with a name or an IPv4 address. The script connects with a `python3`
from outside `/usr/bin` and a 1 second timeout. Only `EHOSTUNREACH` twice, with `nc` getting through in between, counts as the
permission fault. It then exits 20 and prints:

```text
local-network-tcc: host=<h> needs System Settings -> Privacy & Security -> Local Network toggle
```

To fix it on that Mac, turn the switch for the terminal app off and on again in that settings page. If the check still fails,
quit and reopen the app.

`--host <name>` runs the check in a new Orca terminal on that host and closes it afterwards. A check over ssh would not run under
the Orca app and would miss the fault. The host needs this script in `~/dotfiles`. An endpoint that is down, or a host that does
not answer, exits 1 and never holds a host out.

- `script/worker-startup.sh` checks the host that placement picked. On the fault it logs the line, leaves that host out and picks
  again, and with no host left it exits 4. A host named with `--on` gets the line as a warning and still starts.
- `script/fleet-watch.py` checks one host per pass, each at most every 30 minutes, and puts the line in the digest once. A clean
  check re-arms it.

## Node versions

The daily wrap-up (`script/wrap-up.sh --daily`) calls `script/prune-node-versions.sh`, which removes asdf node versions that no project needs (#2215 decision 2A).

The keep set is the union of:

- every pinned `nodejs` version in `.tool-versions` of each repo wrap-up visits, each live worktree of those repos, and `~/.tool-versions`;
- the highest installed version below each pin (the previous pin);
- any version a running process uses (found by its path under `installs/nodejs/<version>/`).

Every other installed version is removed with `asdf uninstall nodejs <version>`. The daily round log lists each version as `node: keep ...`, `node: uninstalled ...` or `node: [dry-run] would uninstall ...`. A removed version comes back with `asdf install nodejs <version>`.

Safe by design:

- No asdf on PATH, or no pin found in any project: the step prints `skipped` and wrap-up does not fail.
- Only asdf versions are touched. A system or brew node is never removed.
- `--dry-run` lists what would go. `--keep-set` prints the kept versions, for the toolchain report.

## Daily Xcode and simulator prune

The daily wrap-up (`script/wrap-up.sh --daily`) calls `script/prune-xcode-daily.sh` on macOS hosts when `xcrun simctl` is available (#3302). It is a no-op on Linux or when `xcodebuild`, `simctl`, or `xctest` is running.

- **DerivedData**: removes subdirectories under `XCODE_DERIVED_DATA_DIR` (default `~/Library/Developer/Xcode/DerivedData`, skipping symlinks) with no modified files in the last `XCODE_DERIVED_DATA_IDLE_HOURS` hours (default 24). If total size still exceeds `XCODE_DERIVED_DATA_CAP_GB` GB (default 10), it prunes oldest subdirectories quiet for at least 2 hours until under cap.
- **Bloated Shutdown simulators**: runs `xcrun simctl delete unavailable`, then erases any `Shutdown` simulator whose folder under `CORE_SIM_DEVICES_DIR` (default `~/Library/Developer/CoreSimulator/Devices`) exceeds `SIM_DEVICE_CAP_GB` GB (default 5), regardless of `lastBootedAt`. `Booted` devices and symlinks are never touched.
- **Superseded Simulator runtimes**: groups `Ready` runtimes from `xcrun simctl runtime list -j` by platform, keeps the newest version (numeric version sort, no `sort -V`) and any runtime used by a `Booted` device, and deletes older `Ready` runtimes via `xcrun simctl runtime delete <identifier>`. Sole runtimes, non-deletable runtimes, and malformed JSON leave runtimes untouched.
- `--dry-run` prints planned actions without deleting or erasing anything.

## The shared node_modules store

### What it does

Every worktree of a project used to run its own `bun install`, which cost minutes and gigabytes per worktree. Now each
package folder (the repo root, or one folder down such as `web/`) is installed once per dependency key into a shared
store entry, and each worktree's `node_modules` is a copy on write clone of that entry.

| Part | Value |
|------|-------|
| Store root | `NODE_MODULES_STORE`, default `~/.node-modules-store` (one per host) |
| Entry | `<store>/<project>/<key>/`, with the packages in `<key>/node_modules` |
| Project | repo name, plus the package folder (`myrepo-web`) |
| Key | hash of `bun.lock` (or `bun.lockb`) plus the hash of `prisma/schema.prisma` when present |
| Worktree copy | `<package folder>/node_modules`, a clone of the entry with a `.node-modules-store-key` stamp (`<project>/<key>`) |

The clone is `cp -c` on macOS and `cp --reflink=always` on Linux: it shares the entry's disk blocks until a file
changes, so it costs seconds and little disk. Where the filesystem cannot clone, the helper says so and makes a full
copy. It is never a hard link, because a write through a hard link would change every worktree.

Why not a symbolic link: Turbopack's `next build` cannot resolve packages through a `node_modules` link that points
outside the project, so every production build failed. A clone is a real folder inside the project.

The entry also holds a copy of the project's files (tracked and untracked, not ignored), so the install and its
postinstall run in a full project.

### When it clones

| Caller | Behaviour |
|--------|-----------|
| `worktree-setup.sh` (new worktree) | clones into each package folder that has no `node_modules`. A real folder stays |
| `worker-startup.sh --host-check` | clones into each fleet repo package folder; when its lockfile changed since the last check, a real folder also moves aside |
| `worker-startup.sh --run` (local) | clones again when the worktree's lockfile or schema moved to a new key |
| `remote-heavy.sh` | the helper text is sent ahead of the remote script; a legacy real folder stays while its `.remote-heavy-lock-sha` stamp still matches |

A clone whose stamp matches the key is left alone. A clone of another key, or a symbolic link from the first version
of the store, is replaced; an old clone moves to `retired/`. A real folder with no stamp is the worker's own and stays
unless the caller saw its lockfile change. A package folder with no bun lockfile is skipped with a note.

After a new clone the project's own `postinstall` runs in the package folder (with a placeholder `DATABASE_URL` when
none is set), so generated code such as the Prisma client sits beside the worktree's sources. A failed postinstall
removes the clone it just made (never the entry), so the next run tries again.

### Build, lock and failure

The first caller for a key takes the lock `<store>/<project>/.lock-<key>` (a folder with the builder's pid). It copies
the project into `<store>/<project>/.tmp-<key>.XXXXXX`, runs `bun install --frozen-lockfile` there, and renames the
folder to `<key>` only when the install succeeded. Other callers wait, then clone. A lock whose pid is dead is taken
over. A failed install prints the last 20 lines, removes its temp folder, clones nothing and exits non zero.

### Read only entries, and adding a package

After the build the entry's package folders are made read only (files keep their mode, because tools such as
`prisma generate` copy files out and must overwrite those copies later). Top level dot folders other than `.bin`
(`.prisma`, `.cache`) stay writable. The worktree's clone is made writable, so `bun add <pkg>` in a worktree works as
usual and changes only that worktree. The next worker startup sees the new lockfile and clones the new key's entry,
moving the changed clone to `retired/`.

### Git

`node_modules` must not show in `git status`. When the project's own ignore rule does not cover it, the helper appends
`/<folder>/node_modules` to the repo's shared `info/exclude`, once.

### Cleaning up

`nm_store_prune` removes key entries no checkout needs, old temp folders, dead locks, and old `retired/` folders. It runs
at the start of every `wrap-up.sh --daily` round, before the Orca and load checks that can end a round early (at most
`WRAP_UP_STORE_PRUNE_LIMIT` seconds, default 60), again in `weekly-cache-clean.sh` at the end of the round, and in the
Linux daily disk round.

- Per project the newest key entry stays, and so does every key a checkout on this host references: the stamp of its
  clone, a legacy link, or the key its lockfile gives now. Checkouts are the worktrees under the workspaces root and
  `~/orca-rh`, the repos under `~/projects`, and every other worktree git lists for those. When one of these roots cannot
  be read, no key entry goes.
- A `retired/` folder goes after `NODE_MODULES_STORE_RETIRED_MINUTES` (default 15). A key entry younger than that stays
  too, because a checkout may still be cloning it.
- An entry that a process has a file or working directory open in stays. When `lsof` fails, all of them stay and the run
  reports it. A host with no `lsof` goes by age alone.

Removing an entry never breaks a checkout, because its `node_modules` is a clone. The next checkout on that lockfile
installs the entry again.

By hand:

- An old clone or real `node_modules` moves to `<store>/retired/<project>-<timestamp>.XXXXXX/node_modules`.
- To remove an entry or a retired folder, make it writable first: `chmod -R u+w <path> && rm -rf <path>`.
- Remove an entry only when no worktree uses it: `find <worktrees> -maxdepth 3 -name .node-modules-store-key -path '*/node_modules/*' -exec cat {} +`.

### Sharing the store with a main checkout

A main checkout under `~/projects/<repo>` whose `node_modules` came from a plain `bun install` holds its own full copy.
Swap it for a clone of the store entry, once per package folder, while nothing runs in that checkout:

```bash
. ~/dotfiles/script/lib/node-modules-store.sh
nm_store_link --relink-real ~/projects/<repo>/web
```

The old folder moves to `retired/`, and the prune deletes it after 15 minutes. Copy out anything you changed inside it by
hand first. From then on a new lockfile gets a new clone the next time `worker-startup.sh --host-check` runs.

## Idle build output, check worktrees and main checkouts

`script/wrap-up-fleet.sh`, called by `wrap-up.sh --daily` (#2435, #2972). Preview with
`WRAP_UP_PROJECTS_ROOT=~/projects bash script/wrap-up-fleet.sh`. Only `--apply` removes. Three steps:

1. Dead review locks. A `_review-pr*.lock` folder in `~/orca/workspaces/<repo>/` goes when it is over 2 hours old and its
   pid is dead or was never written. A lock with a live pid always stays.
2. Build and test output, at the top level or one folder down:

   | Where | Removed |
   |-------|---------|
   | Check worktrees (`~/orca/workspaces/<repo>/_checks`, `_checks-N`) | `.next`, `test-results`, `playwright-report`, `node_modules/.cache` |
   | Main checkouts (`~/projects/<repo>` with a `.agents/head-checks.conf`) | the same, plus `android/.gradle` and `android/app/build` |

3. `web/.next` and `marketing/.next` in the other worktrees, only while no Next server or build runs on the host.

What step 2 never touches:

- A check worktree whose lock is held. The script takes the lock `head-checks.sh` uses and keeps it while it deletes.
- Output in a package folder (`web/`, or the whole checkout for output at the top level) that a process works in or has a
  file open in. While any Next process runs on the host, or the process list cannot be read, the whole checkout must be free.
- A checkout with uncommitted edits to tracked files, output git does not ignore, output with a tracked file in it, and
  links.
- Everything, when `lsof` is missing or fails.

Main checkouts are cleaned only when the caller sets `WRAP_UP_PROJECTS_ROOT`. The daily round sets it to `~/projects`
unless it is already set.

## Finished worktree removal

`script/sweep-finished-worktrees.sh`, called by `wrap-up.sh` on a host wide run (#2220). Read it before changing
which worktrees a host removes.

A worktree other than the main checkout is removed only when all of these hold:

- its branch is not `main`, `master`, `staging` or `production` ("protected branch");
- it is merged or settled. Merged (#3053) means its HEAD is the head commit of a merged PR, or its HEAD is in `origin/main`
  or `origin/master`. Settled means its PR is merged or closed, or it has no PR and an ended dispatch (see Ended workers
  below) names it by path, worktree id or terminal. An open PR always keeps it. No PR, no dispatch record and commits
  outside main keep it too, as "no PR";
- the PR lookup worked (a failed lookup keeps it);
- a settled worktree has no idle wait (#2296). Any other worktree waits 72 hours idle: no git change, no file change
  outside `node_modules`, `.next` and `.git`, no terminal output. A new worktree with no commit yet is also in
  `origin/main`, so this wait is what keeps it;
- `git status --porcelain` is empty, untracked files included;
- it has no commits that are not on the remote, unless it is merged (a squash merge that deletes the remote branch leaves the
  commits on no remote branch, and the merged PR's head commit proves they landed) or it is a verify, rebuild or publish worktree (by branch or folder name)
  whose dispatches all ended more than 72 hours ago, with no open PR and a clean tree. Its local commits are archived first
  (#2590, see the next paragraph);
- no live worker uses it: no unsettled dispatch for its path or its terminal, no agent in its terminals, no process with its
  current folder or an open file inside it, and no coordinator or own terminal there.

The folder name does not matter: a merged and idle `lead-*`, `rm-*`, `verify-*` or `smoke-*` worktree goes like any other
(#3053). One exception stays: the reused `lead-train` workspace under `~/orca-rh`.

The sweep is skipped, keeping everything, when the Orca terminal list or the dispatch list could not be read whole.

Idle terminals in the worktree close first (for a settled worktree that includes a shell with recent output; an agent, a coordinator or own terminal, and a terminal of unknown age still keep it). When a close fails the worktree is kept. Just before the delete the sweep checks
again that the tree is clean, HEAD has not moved and nothing uses it. Removal deletes the `node_modules` link
and never the store entry it points at.

The local branch of a merged worktree is deleted right after the worktree (#3053). It stays when it is protected, is under
`archive/`, has moved, or is checked out in another worktree. The branch of a worktree that was only settled (a closed PR,
or an ended dispatch with pushed commits outside main) also stays. The sweep never deletes a branch on origin.

A plain, `--scheduled` or `--daily` run first walks the worktrees of each repo it cleans, by that walk's own rules, and then
runs the sweep. The walk writes the same log line before it removes a merged worktree, and deletes the branch of a squash
merged one with the same step. It leaves the branch when the open PR list could not be read whole.

A verifier worktree with local-only commits is archived before its removal (#2590): `git format-patch` writes one patch per
commit under `<wt-archive>/<repo>_<folder>/patches/`, with `status.txt` and `head.txt` beside them, where `<wt-archive>` is
`WRAP_UP_WT_ARCHIVE_ROOT` or `~/.claude/state/wt-archive`. The sweep counts the patches against the commits and removes the
worktree only when they match. Its dispatch end time is `dispatch.completedAt` from `worker-show --full`; a missing time keeps it.

Each removal first appends one line to `worktree-removals.log` in the agent-team state folder, then deletes. A log write
that fails keeps the worktree. Fields are tab separated: time, path, branch, head sha, PR number, PR state. With no PR the
last two are `none` and `ENDED` (an ended dispatch settled it) or `none` and `IN_MAIN` (its HEAD is in main). To bring a
deleted branch back, run `git branch <branch> <head sha>` in the repo.

```text
2026-12-01T03:00:00+0000	<worktrees>/<repo>/<name>	<branch>	<sha>	123	MERGED
```

`wrap-up.sh --dry-run` prints `Remove finished worktree <path> (PR <n> <state>[, dispatch settled])`, or `(dispatch settled)` or `(in origin/main)` when there is no PR, or `Kept finished worktree <path> (<reason>)`
for each worktree, a `Delete local branch <branch> (merged, with worktree <path>)` line when the branch goes too, then one `finished worktrees:` line with the count per reason. It deletes nothing and writes no log.

The sweep runs in every host wide mode: `--scheduled`, `--daily`, a plain run, and `--fleet` (each fleet host on its own
Orca). `--finish-worker` does its own release and removal, then runs `wrap-up.sh --worktrees-only --apply --repo <repo>`
for its repo (`--dry-run` under `DRY_RUN=1`). A failure there prints a warning and never fails the finish;
`WRAP_UP_FINISH_NO_SWEEP=1` skips it.

The weekly cache cleanup runs the same sweep once a week (see "Weekly cache cleanup" above), in case a daily round ran out of
time before it.

A worktree with commits added after its PR merged shows as "commits not on the remote" and is kept. Check it by hand.

### Unregistered leftovers and Orca trash

The same host wide pass also cleans two leftover cases left behind by interrupted store clones (#2363):

- **Unregistered leftovers.** A directory strictly inside `<workspaces root>/<repo>/` (never a main checkout, never outside
  the workspaces root, and never through a symlink) whose `git rev-parse` fails and that `git worktree list --porcelain`
  does not list is checked for remaining files. When its only contents are a top level `.git` file, `node_modules` links
  and `.node_modules.store-tmp.*` folders (and no live worker or process holds it), the sweep writes one line to
  `worktree-removals.log` first (`(unregistered)` / `UNREGISTERED`), unlinks `node_modules` links, makes the directory
  writable with `chmod -R u+w`, removes it, and drops its Orca record. If it holds any other file it is kept and printed
  as `Kept finished worktree <path> (unregistered, has files)`.
- **Orca trash.** A `.orca-trash-*` directory directly under `<workspaces root>/<repo>/` whose newest file is older than
  1 hour (and not held by a running process) is made writable with `chmod -R u+w` and removed; a newer one is kept.

Both cases refuse any main checkout, any path outside `<workspaces root>`, and any symlink escaping it, and never use
`sudo`. Under `--dry-run` they print `Remove ...` and change nothing. If a removal still fails after `chmod -R u+w`,
the sweep prints one warning line with the exact path and continues to the next item without changing the exit status.

### Ended workers and release (wrap-up)

One jq definition, `jq_dispatch_ended_def` in `wrap-up.sh`, decides whether a worker has ended. Every wrap-up step and the
finished worktree sweep use it. A worker has ended when its status is succeeded, completed, failed, cancelled, released or
stopped, or its stage or terminal state is `released`, or its liveness is `exited` or `settled`. Liveness is read from
`.liveness`, `.projection.liveness` or `.projection.liveness.verdict`. A `sleep` worker has not ended (it may wait for an
ask reply), but wrap-up still plans its release.

A dispatch of an unpaired peer (worker-show fails with `remote_runtime_unavailable`, `peer_changed` or an unknown environment)
pins its worktree only until this host has seen it unpaired for 7 days (#2590). Orca cannot show its age here, so the first
sighting is written to `wrap-up-unpaired-seen` in the state folder on `--apply` (a dry run writes nothing). After 7 days the
dispatch is left out of the active list and the sweep's dispatch list, and its worktree follows the normal rules.

### Worktree walk cursor (wrap-up, #2590)

When a scheduled round runs out of `WRAP_UP_SCHEDULED_WORKTREE_BUDGET`, the worktree the budget stopped on is saved to
`wrap-up-worktree-cursor.<repo path with / as _>` in the state folder (on `--apply` only). The next round walks the main
checkout first, then the others from that worktree, and wraps to the top. A saved path that no longer exists starts from
the top. A walk that finishes clears the file.

A release counts only when the `worker-release` reply is JSON with `ok: true`, whatever the exit code. Any other reply is a
failed release: a warning, a failed item, and no count in `workers released=`.
