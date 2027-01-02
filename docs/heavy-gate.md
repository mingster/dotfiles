# Heavy gate

**Heavy jobs** are Playwright (any playwright test or e2e run) and a production
build (`bun run build`, `next build`). They run through `heavy-gate.sh
--weight 2` and wait on host slots, 1 minute load and free memory.

**Measure mode** (`--measure`) is for full project type checks during a one week
owner trial. It never waits for a slot; it logs wall time, 1 minute load and
free memory percent per run to `~/.orca/logs/heavy-gate-measure.log`.

Unit tests, lint and review scripts are not heavy and do not use the gate.
`head-checks.sh` wraps Playwright, build and `test:regression` steps at weight 2
and type check steps at weight 1 (other repos only; the dotfiles repo's own
checks wrap nothing). A type check killed with exit 137 is retried once, then
reported as INFRA, so no rework starts. Type checks that an agent runs by hand
still use measure mode.

Each `head-checks.sh` step runs in its own process group. A cancelled run
(TERM, INT, or the runner's INT then TERM) sends TERM to that group, waits up
to 5 seconds, then sends KILL, so the gate's own cleanup (TERM, 3 seconds,
KILL, release the slot) finishes first. A second signal during that cleanup is
ignored. A small watcher stops the group when head-checks itself is killed,
with the same 5 second grace before KILL, so the gate still releases its slot.
It also covers a KILL of head-checks that lands during that 5 second grace.
A step process that starts its own session or process group (the gate's
command does) is stopped by its own parent, not by head-checks.

**Wait cap.** `heavy-gate.sh --max-wait SECONDS` (or `HEAVY_GATE_WAIT_CAP_SECONDS`)
gives up on admission after that many seconds, for any reason (load, memory or
slots), prints `heavy-gate: wait cap of Ns reached, not admitted: <reason>` and
exits 75. The command never ran. An admitted job prints
`heavy-gate: waited Ns for admission` first. `remote-heavy.sh --max-wait`
passes the cap to the remote gate. `head-checks.sh` gives a database step
(`# db`) 600 seconds (`HEAD_CHECKS_DB_GATE_WAIT_SECONDS`); past that it posts
`Checks: INFRA` with `Result: host busy` and the gate reason, so rerun Checks.
The receipt shows `Remote wait: Ns` for each database step, so the audit can
separate wait time from run time.

`remote-heavy.sh` sends the command over stdin, not on the `ssh` command line,
because Linux allows one argument at most 128 KiB (#2841). A command of 100 KB or
more also runs from a file on the remote host, so the gate cannot read its text
(declare `--memory-mb` for such a job). One argument inside the command, such as
a single `bash -c` script, is still held to 128 KiB by a Linux host.

**Placement reads the same number (#2941).** `heavy-gate.py slots` prints this
host's `slots` value from `slots.conf` (2 when the file is missing or the
hardware fingerprint differs). It changes nothing and takes no slot.
`worker-placement.py` counts the live heavy weight claims on a host and refuses
one more with `heavy_slots(<running>/<slots>)` when none is free. The pick then
tries the next host, and the start is deferred when none fits. `--on` follows the
same rule, and `--force-host REASON` lifts it like a load limit. The number is
read only for a heavy weight job on a host that already has a heavy claim, over
ssh for a remote host. A host that gives no usable answer counts as 2, with one
stderr line naming it. So a dispatch leaves out `--on` unless the task needs a
named host: with `--on` a full host refuses instead of passing the job on.

**Shared checkout lock.** `remote-heavy.sh` runs one job at a time in a `--dir`,
whichever host sent it (#2881). The shell on the remote host takes `<dir>.lock`
before the checkout and removes it when the command ends. The lock holds that
shell's `pid` and the `caller` host, and a lock whose pid is dead is taken over.
The wait uses the `--max-wait` cap (1800 seconds without one). Past it the job
prints `remote-heavy: wait cap of Ns reached, not admitted:` with the holder and
exits 75, which `head-checks.sh` posts as `Checks: INFRA`. A `--fetch` copy runs
after the lock is released.

**Remote setup failure.** When `remote-heavy.sh` fails before the remote command
starts (for example a dropped ssh connection or a bundle fetch whose base commit
is missing on the remote checkout), it prints `remote-heavy: remote setup failed`
and exits 255. `head-checks.sh` posts that as `Checks: INFRA` with
`Result: host fault`, saying the database step did not run and is not a verdict
on the code (#3641). A remote command that itself exits 255 without that line
stays a `Checks: FAIL`.

**Browser port lock.** Projects serve browser tests on `127.0.0.1:3001`, so
`head-checks.sh` runs one browser step at a time per host, across check slots and
repos (#2881). A step counts when its checks line names `playwright`,
`test:regression` or `select-affected-specs`. The lock is
`~/.cache/head-checks/browser-port-3001.lock`. The run also waits while another
process listens on the port. After 1200 seconds
(`HEAD_CHECKS_BROWSER_WAIT_SECONDS`) it posts `Checks: INFRA` naming the holder.
The receipt shows `Browser port wait: Ns`. The step gets the locked port as
`PLAYWRIGHT_BASE_URL` and `PORT`; `HEAD_CHECKS_BROWSER_PORT` changes it. The step
also gets `HEAD_CHECKS_BROWSER_PORT` itself, only when the caller set it.

**Self port steps.** A project whose browser step picks and locks its own free
port ends that line in `.agents/head-checks.conf` with `# self-port` (#2929), for
example `bash bin/browser-checks.sh playwright {files} # self-port`. A step that
is also a database step ends with `# self-port # db`, in that order.
`head-checks.sh` then takes no port lock and does not wait for port 3001, so the
receipt has no `Browser port wait` line. The step gets `PLAYWRIGHT_BASE_URL` and
`PORT` only when the caller set `HEAD_CHECKS_BROWSER_PORT`, and it must handle a
busy port itself. A line without the marker keeps the lock and the wait.

Slot waits still log `stamp host=H wait_s=S` lines to
`~/.orca/logs/heavy-gate-wait.log` for `fleet-watch.py` and team audit metrics.

## Cleanup and retained capacity

The gate keeps every claimed slot until complete process inspection proves its
registered groups contain no live members. Failed or malformed inspection retains
capacity. A failed quarantine rename during live cleanup withholds signals and
keeps capacity until the owning gate exits. Once the owner is gone, a slot
reclaims when its recorded groups are proved empty or zombie only, unless both
`running` and `quarantine` markers remain from interrupted cleanup. A completed
command's exit status is preserved; diagnostics describe any retained group.

Cleanup signals require a live group snapshot and an unreaped direct-child
leader verified using `waitid(WNOWAIT)` before each signal. The unreaped leader
reserves the numeric PID through signalling. Cleanup never signals a saved PGID
after its leader has been reaped, or when identity or inspection is unknown.
Platforms without this inspection primitive withhold signals and retain capacity.

Nested gate commands stay in their ancestor's registered process group rather
than creating independent sessions. A nested command surviving its parent keeps
that group's capacity occupied. Commands that deliberately escape the group with
their own session-management code are outside this cooperative gate's contract.
Nested timeout returns 124; the ancestor owns group cleanup and capacity.

Nested admission requires an owner-held kernel lock as well as the token and
running markers. Cleanup closes this lock before attempting filesystem
quarantine. A failed rename cannot leave the old token authorized. Older slots
without kernel authorization cannot authorize nesting; wait for those jobs to
finish before mixing helper versions in a nested invocation.

## Releasing a worker (#2476)

A worker must not leave a heavy job behind. `heavy-gate.py` owns the job records,
the release marker and every signal release sends. Run it on the worker's host:

```bash
heavy-gate.py release [--dispatch ID] [--terminal HANDLE]
```

At least one id is required. A job matches on either one.

**Job record.** A gate started by a worker writes `~/.cache/heavy-gate/jobs/<token>`
before any slot wait. It holds `dispatch` (`HEAVY_GATE_DISPATCH_ID`, else
`ORCA_DISPATCH_ID`), `terminal` (`ORCA_TERMINAL_HANDLE`), `pid`, `pstart` (the
gate's `ps -o lstart=`), `token`, `started` and `command`. A gate with neither id
writes nothing. `--measure` runs are recorded too. A gate with an id exits 1
without running its command when `released/` is not writable, its own start time
cannot be read, or the record cannot be written. The record is removed when the
gate ends.

**Release marker.** Release first writes `released/<id>` with the release time,
then scans `jobs/`. A gate checks its markers after writing its record and again
before it starts its command. A marker at or after the gate's start time means
exit 76 without running it. A marker that cannot be read counts too. A later
dispatch in the same terminal starts after the marker and runs. Markers older than
24 hours are deleted. The marker file name is the id with unsafe bytes written as `%xx`. If the marker cannot be written, release still stops the
jobs it finds, says so and exits 1.

**Stopping a job.** Each signal is sent only when the pid still has the recorded
start time, checked right before it. Release never signals a process group.

1. Check the gate. Gone or another process: delete the record, send nothing.
2. List its descendants with their start times.
3. TERM the gate. The gate then cleans up its own process group.
4. Wait up to `HEAVY_GATE_RELEASE_GRACE_SECONDS` (default 8, at most 60).
5. List the descendants again if the gate is still alive.
6. KILL the gate, then each listed descendant.
7. When all are gone, print `stopped heavy-gate job ...` and delete the record.
   Otherwise print `could not stop heavy-gate job ...` and keep it.

When `ps` fails, it is never read as "gone". At a check, that signal is skipped and
the record is kept. At the descendant list, the gate is still stopped and the
output says the child processes were not checked.

**Exit codes.** `release` exits 0 when everything it matched is stopped or already
gone, and 1 when a job, its children or the marker could not be handled. A gate
exits 76 when its worker was released and 1 when it cannot record itself.

**Simulators.** `release` shuts down none. The worker teardown owns that (#2068).

**Residual limits.** macOS has no pidfd, so a check followed by `kill` is not one
step. A wrong hit needs the process to exit, the pid space to wrap and a new
process to take the pid within milliseconds. `lstart` has 1 second resolution, so
a pid reused within the same second would match. A child that was reparented
before the first list is missed.

## Gate death before publication

The command is started behind a small launcher that waits until the gate has
published the command's process group. Only then is the command released. A slot
carries a `prelaunch` marker until that point. If the gate dies first, the
command never ran, so once the owner pid is gone the slot is reclaimed
automatically. A slot without `prelaunch` follows the rules above: once the owner
is gone it reclaims when its recorded groups are proved empty or zombie only,
unless both `running` and `quarantine` markers are present. A lone `running`
marker after the owner exits does not block that reclaim. A slot with no such
proof stays held, and the wait notice names it.

## Inspect-only recovery

Inspect the retained slot files under `~/.cache/heavy-gate/slot-*`: `pid`,
`groups`, `groups-ready`, `running`, and `quarantine`. Record their contents and
capture a complete `ps -axo pgid=,pid=,ppid=,uid=,stat=,comm=` snapshot for review.
Do not infer process identity from a numeric PID or PGID, a stale token, or a
missing process row in an unsuccessful inspection.

Recovery is inspection only: do not signal recorded numbers, delete slot files,
or fabricate a ready ledger. Once the owner exits, normal admission can reclaim
a published ledger after successful inspection proves all registered groups
empty or zombie only, including when only a `quarantine` marker remains.
Inspection must succeed and `groups-ready` must be present. Slots held because
groups are still live, the ledger is malformed, `groups-ready` is missing, or
both `running` and `quarantine` are present remain for operator review; this
document grants no manual capacity release authority.

## Fair turns for larger jobs

A job that cannot get its slots publishes a waiter record under
`~/.cache/heavy-gate/waiting/`. Once a waiter has waited
`HEAVY_GATE_MAX_WAIT_SECONDS` (default 300), jobs that need fewer slots than it
stop taking slots until it has run.

Before that bound passes, lighter jobs run as usual. Only waits for slots count,
not waits on the load or free memory checks. Records of dead owners are ignored.
The slot limit is never exceeded, since every claim still goes through the same
atomic check.

**Database host install.** `remote-heavy.sh` stamps the lockfile hash plus the
hash of `prisma/schema.prisma` (both under `--sub`). When either changed, or
`node_modules` is missing, it runs `bun install --frozen-lockfile` and then
`bunx prisma generate`, so a schema only change never runs against a stale
client. `head-checks.sh` passes `--sub` from a `# app-dir: <dir>` line in the
checks file (default `.`). A failed step also lists its failing test names
(`Failing tests:`) after the 20 line tail in the receipt.
