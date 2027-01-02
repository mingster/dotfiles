#!/usr/bin/env python3
"""Machine sensors, cooperative mkdir slots, and opt-in workload calibration.

Python is already required by head-checks. flock serializes only allocation and
reclamation, never workloads, so multi-slot claims are atomic on macOS and Linux.
HEAVY_GATE_READER is an executable: sample prints load and free-memory percent;
hardware prints total cores, performance cores, and memory bytes; model prints
the hardware model. Overrides are for synthetic tests, never real calibration.
Gated commands have a 1200-second (20-minute) wall clock limit, excluding slot
wait time. HEAVY_GATE_TIMEOUT_SECONDS overrides it; 0 or "none" disables it.
Timeouts terminate the process group, force-kill after a 3-second grace, release
slots only after proving no live group members, and exit 124.
HEAVY_GATE_CLASS=long marks a long job (full regression, build). A long job is
admitted only while the slots in use, itself included, stay at or under slots
minus 1, so one slot stays free for other heavy jobs. Its weight is capped at
slots minus 1. With a single slot there is nothing to reserve.
``--measure`` runs type checks without taking a slot: it logs wall time, the
1-minute load average and free-memory percent to ``~/.orca/logs/heavy-gate-measure.log``.
Heavy jobs (Playwright and production builds) still wait on slots, load and memory.
New slots carry an unknown group ledger initialized before atomic publication.
Running authorization requires an owner-held kernel lock, closed before any
filesystem revocation or cleanup signal. Failed rename holds capacity but cannot
restore stale-token admission. Publication failure cannot restore authorization.
Live or unverifiable groups keep
the full claim occupied after exit; a completed child's status (0 or nonzero) is
preserved, while a still-running child's signalling error still raises. Nested
tokens cannot use quarantined or dead owners. Dead-owner reclaim only inspects,
never signals: complete inspection proving empty/zombie-only groups releases slots.
The command is released only after its group is published, so a gate that dies
before publication never ran it: its slot (marked prelaunch) is reclaimed once
the owner is gone. After release, a dead owner is reclaimed only when inspection
proves every recorded group empty or zombie-only; a leftover ``running`` marker
from a killed owner does not block that reclaim. Any other hold (live group,
malformed ledger, missing ``groups-ready``, or both ``running`` and ``quarantine``
from interrupted cleanup) keeps capacity, is named in the wait notice, and requires
operator
inspection. There is no manual release. A failed inspection alone is bounded (below).
Reused PGIDs during reclaim may prolong a hold but never authorize killing there.
Signals require a positively inspected live group and an unreaped direct-child
leader, verified with waitid(WNOWAIT) before each signal when available, else ps
of that pid (ppid ours, pgid equals pid, not zombie). Reaped or unverifiable
leaders never authorize killpg. When the command itself exited and was reaped,
processes it left in its group are stopped one by one by pid and start time
(TERM, then KILL), never killpg, and the slot is freed once none is left; a live
pid equal to the pgid means the group was reused and is gone. Nested gates share
the tracked ancestor group; a leftover running heavy-gate is a live nested job, so
its survivors keep capacity. A dead owner's slot whose groups cannot be inspected
is held for HEAVY_GATE_UNINSPECTABLE_HOLD_SECONDS (default 600), then released
with a stderr line; a group proven live is never released by that bound.
Legacy slots without kernel authority cannot nest, but retain dead-PID reclaim.
Timeout and admission limits are unchanged.
A job may declare the memory it expects to use, in MiB: --memory-mb N or
HEAVY_GATE_MEMORY_MB (the flag wins). The amount is written as a memory file in
the job's first slot, so it is counted across processes and released with the
slot, including when the owner dies and the slot is reclaimed. A job is admitted
only while the declared memory of the jobs holding slots, itself included, stays
within the host total. A job that declares more than the host total cannot ever
fit, so it runs alone among jobs that declare memory: it waits until no declared
job holds memory, then starts, and says so on stderr. Jobs that declare nothing
count for nothing and never wait on memory, so an oversize job can still overlap
them. The one exception: an undeclared job whose command runs playwright (a
browser plus its dev server) declares 8192 MiB by default, whether it is called
directly, through bunx or npx, or inside bash -c. A declared value wins. The
free-memory floor and every other check are unchanged.
A job that cannot get its slots publishes a waiter record. Once a waiter of weight
W has waited HEAVY_GATE_MAX_WAIT_SECONDS (default 300), jobs lighter than W stop
taking slots until it has run, so a weight 2 job cannot be starved by a stream of
weight 1 jobs. Until then lighter jobs run as usual. Only waits for slots count,
never waits on the load or memory sensors. Waiter records of dead owners are ignored.
A gate started by a worker records itself (jobs/<token>) before any slot wait, and ``release --dispatch ID
--terminal HANDLE`` stops that worker's queued and running gates. Release checks pid plus process start time right
before every signal and never signals a process group. See docs/heavy-gate.md (#2476).
One full test suite per host (#2505): ``bun run test`` or ``bun test`` with no file argument (a -t filter counts),
also inside ``bash -c`` and under ``--measure``, waits for full-suite.lock (after slot admission) under the heavy-gate folder before it runs. This lock is
the one flock held for a whole workload. The command inherits it, so it stays held while the suite runs even when
the gate timed out or died first; the kernel drops it when the gate and the suite have exited, so a dead owner never
blocks. The pid written in the file only names the holding gate in the wait notice. A gate nested under the holder does
not take it again: HEAVY_GATE_FULL_SUITE_FD names an inherited fd open on full-suite.lock (it survives a killed gate),
or HEAVY_GATE_FULL_SUITE_HOLDER is a live pid. A targeted file run never waits on it.
Bounded bun test parallelism (#3285): when wrapping ``bun test`` or ``bun run test`` (directly or inside
``sh -c``/``bash -c``), ``heavy-gate.py`` caps or injects ``--parallel=3`` when the host is normal and
``--parallel=1`` when heavy (1-minute load per core >= 0.7, free memory < 35%, or active heavy-gate
contention), without raising an explicit lower ``--parallel=1`` or ``--parallel=2`` flag.
Disabled Xcode parallel testing (#3286): when wrapping ``xcodebuild`` with a ``test`` or
``test-without-building`` action (directly or inside ``sh -c``/``bash -c``), ``heavy-gate.py`` injects
``-parallel-testing-enabled NO`` if absent and clamps any non-``NO`` ``-parallel-testing-enabled`` value
to ``NO``, leaving non-test ``xcodebuild`` commands (such as ``build`` and ``archive``) unchanged.
"""
import argparse
import calendar
import contextlib
import datetime
import fcntl
import hashlib
import json
import math
import os
import platform
from pathlib import Path
import re
import shutil
import shlex
import signal
import socket
import subprocess
import sys
import time
import uuid


def config_path():
    return Path.home() / '.config/heavy-gate/slots.conf'


def fingerprint():
    fake = override_read('hardware')
    if fake is not None:
        total, _, memory = map(int, fake)
        model = subprocess.check_output([os.environ['HEAVY_GATE_READER'], 'model'], text=True).strip()
    elif sys.platform == 'darwin':
        model = subprocess.check_output(['sysctl', '-n', 'hw.model'], text=True).strip()
        total, memory = sysctl('hw.ncpu'), sysctl('hw.memsize')
    else:
        model_path = Path('/sys/class/dmi/id/product_name')
        model = model_path.read_text().strip() if model_path.exists() else platform.machine()
        total, _, memory = hardware()
    # Nearest GiB, still in bytes: Linux reports a few KB more or less across reboots (miniu
    # 15.04 GiB), which must not invalidate slots.conf, while a real RAM change still does.
    # macOS memsize is already whole GiB, so its fingerprints are unchanged (#2403).
    gib = 1024 ** 3
    fields = {'hw.model': model, 'hw.ncpu': total, 'hw.memsize': round(memory / gib) * gib}
    digest = hashlib.sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest()
    return digest, fields


def config():
    defaults = {'slots': 2, 'load_max': 12.0}
    path = config_path()
    try:
        lines = path.read_text().splitlines()
        recorded = next((line.removeprefix('# fingerprint=') for line in lines
                         if line.startswith('# fingerprint=')), None)
        if recorded != fingerprint()[0]:
            print('heavy-gate: hardware fingerprint changed or missing; ask Elon to recalibrate; '
                  'using slots=2 load_max=12', file=sys.stderr)
            return defaults
        values = {}
        for line in lines:
            key, sep, value = line.partition('=')
            if sep and key in defaults:
                values[key] = int(value) if key == 'slots' else float(value)
        if values.keys() != defaults.keys():
            raise ValueError('both slots and load_max are required')
        if values['slots'] < 1 or not math.isfinite(values['load_max']) or values['load_max'] <= 0:
            raise ValueError('slots and load_max must be positive and finite')
    except (OSError, ValueError) as exc:
        print(f'heavy-gate: warning: cannot use {path}: {exc}; '
              'using slots=2 load_max=12', file=sys.stderr)
        return defaults
    return values


def print_slots(_args):
    """Print this host's slot count for worker-placement.py. Read only: no file changes and no slot is taken (#2941)."""
    print(config()['slots'])
    return 0


def override_read(kind):
    reader = os.environ.get('HEAVY_GATE_READER')
    if reader:
        return [float(v) for v in subprocess.check_output([reader, kind], text=True).split()]
    return None


def sysctl(name):
    return int(subprocess.check_output(['sysctl', '-n', name], text=True, stderr=subprocess.DEVNULL))


def hardware():
    fake = override_read('hardware')
    if fake is not None:
        total, performance, memory = map(int, fake)
    elif sys.platform == 'darwin':
        total = sysctl('hw.ncpu')
        try:
            performance = sysctl('hw.perflevel0.physicalcpu')
        except subprocess.CalledProcessError:
            performance = sysctl('hw.physicalcpu')
        memory = sysctl('hw.memsize')
    else:
        total = performance = os.cpu_count() or 1
        memory = os.sysconf('SC_PHYS_PAGES') * os.sysconf('SC_PAGE_SIZE')
    if min(total, performance, memory) <= 0:
        raise ValueError('invalid hardware readings')
    return total, performance, memory


def sample():
    fake = override_read('sample')
    if fake is not None:
        load, free = fake
    else:
        load = os.getloadavg()[0]
        if sys.platform == 'darwin':
            stats = subprocess.check_output(['vm_stat'], text=True)
            page_size = int(re.search(r'page size of (\d+) bytes', stats)[1])
            pages = sum(int(re.search(r'^' + label + r':\s+(\d+)', stats, re.M)[1])
                        for label in ('Pages free', 'Pages inactive', 'Pages speculative'))
            free = 100 * pages * page_size / sysctl('hw.memsize')
        else:
            stats = dict(re.findall(r'^(\w+):\s+(\d+)', Path('/proc/meminfo').read_text(), re.M))
            free = 100 * int(stats['MemAvailable']) / int(stats['MemTotal'])
    if not math.isfinite(load) or load < 0 or not math.isfinite(free) or not 0 <= free <= 100:
        raise ValueError('invalid load or free-memory reading')
    return load, free


def alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def group_members(pgid):
    """A complete, successful snapshot; malformed output is not absence."""
    result = subprocess.run(['ps', '-axo', 'pgid=,pid=,ppid=,uid=,stat=,comm='],
                            check=True, capture_output=True, text=True, timeout=3)
    members = []
    for line in result.stdout.splitlines():
        fields = line.split(maxsplit=5)
        # macOS reports uid -2 for some system daemons (nobody), so uid may be signed.
        if len(fields) != 6 or not all(field.lstrip('-').isdecimal() for field in fields[:4]):
            raise ValueError('malformed process inspection')
        if int(fields[0]) == pgid:
            members.append((fields[4], line))
    return members


def verify_unreaped_leader(proc):
    if proc.returncode is not None:
        raise ChildProcessError('child already reaped; generation unknown')
    waitid = getattr(os, 'waitid', None)
    if waitid is not None:
        waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
        return
    result = subprocess.run(['ps', '-p', str(proc.pid), '-o', 'pgid=,pid=,ppid=,stat='],
                            capture_output=True, text=True, timeout=3)
    result.check_returncode()
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if len(lines) != 1:
        raise ValueError('malformed process inspection')
    fields = lines[0].split()
    if len(fields) != 4 or not all(field.lstrip('-').isdecimal() for field in fields[:3]):
        raise ValueError('malformed process inspection')
    pgid, pid, ppid = map(int, fields[:3])
    stat = fields[3]
    if pid != proc.pid or pgid != proc.pid or ppid != os.getpid():
        raise ChildProcessError('leader generation unknown')
    if stat.startswith('Z'):
        raise ChildProcessError('leader already reaped; generation unknown')


def recorded_groups_empty(path, members=None):
    """True when groups-ready is published and every recorded group is empty or zombie-only."""
    inspect = group_members if members is None else members
    if not (path / 'groups-ready').is_file():
        return False
    groups = json.loads((path / 'groups').read_text())
    if not isinstance(groups, list) or any(type(pgid) is not int or pgid <= 0 for pgid in groups):
        return False
    failed = None
    for pgid in groups:
        try:
            members = inspect(pgid)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            failed = exc
            continue
        if any(not state.startswith('Z') for state, _ in members):
            return False  # a group proven live holds, whatever another group's inspection did
    if failed is not None:
        raise Uninspectable(failed) from failed
    return True


class Uninspectable(subprocess.SubprocessError):
    """The process listing failed, so a recorded group is neither proven live nor proven empty."""


def dead_owner_state(path, members=None):
    """'free', 'held' or 'uninspectable' for a slot whose owner is gone. Inspect only, never signals."""
    try:
        if (path / 'quarantine').exists() and (path / 'running').exists():
            return 'held'
        return 'free' if recorded_groups_empty(path, members) else 'held'
    except Uninspectable:
        return 'uninspectable'
    except (OSError, ValueError, subprocess.SubprocessError):
        return 'held'


def dead_owner_reclaimable(path, members=None):
    """Inspect-only reclaim when the owner is gone."""
    return dead_owner_state(path, members) == 'free'


def uninspectable_hold_seconds():
    "HEAVY_GATE_UNINSPECTABLE_HOLD_SECONDS: how long an uninspectable dead-owner slot stays held, 600 when unset or invalid."
    try:
        seconds = float(os.environ.get('HEAVY_GATE_UNINSPECTABLE_HOLD_SECONDS', '600'))
    except ValueError:
        return 600.0
    return seconds if math.isfinite(seconds) and seconds >= 0 else 600.0


def uninspectable_hold_expired(path):
    """True once inspection of this slot has kept failing for the bound, so the slot never leaks forever.

    The marker holds the first and the latest failed check; a latest check older than the bound means
    the failures were not continuous, so the clock restarts."""
    marker, now, bound = path / 'uninspectable-since', time.time(), uninspectable_hold_seconds()
    try:
        since, last = map(float, marker.read_text().split())
    except (OSError, ValueError):
        since = last = now
    if bound and now - last > bound:
        since = now
    marker.write_text(f'{since!r} {now!r}')
    return since < now and now - since >= bound


def groups_empty(path, members=None):
    try:
        # Normal release still requires cleanup to have dropped the running marker.
        if (path / 'running').exists():
            return False
        return recorded_groups_empty(path, members)
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def stuck_slot_names(root, members=None):
    """Slot directory names held with a dead owner and no reclaim proof."""
    names = []
    for path in Path(root).glob('slot-*'):
        if not path.is_dir():
            continue
        try:
            pid = int((path / 'pid').read_text())
        except (FileNotFoundError, ValueError):
            pid = 0
        if alive(pid) or (path / 'prelaunch').exists() or not (path / 'groups').exists():
            continue
        if dead_owner_reclaimable(path, members=members):
            continue
        names.append(path.name)
    return names


class Slots:
    def __init__(self, count):
        self.count = count
        self.root = heavy_root()
        self.root.mkdir(parents=True, exist_ok=True)
        self.token = uuid.uuid4().hex
        self.owned = []
        self.groups = set()
        self.authorizations = []
        self.stuck = []
        self.simulator_busy = False
        self.waiting = self.root / 'waiting'
        self.bound = max_wait()

    def wait_record(self, weight):
        """Publish (once) that this job is blocked on slots; keeps its first time."""
        record = self.waiting / self.token
        if not record.exists():
            self.waiting.mkdir(exist_ok=True)
            temporary = self.waiting / f'.{self.token}.tmp'
            temporary.write_text(json.dumps({'pid': os.getpid(), 'weight': weight,
                                             'since': time.time()}))
            temporary.replace(record)

    def stop_waiting(self):
        (self.waiting / self.token).unlink(missing_ok=True)

    def starved_heavier(self, weight):
        """True when a live, bounded-out waiter needs more slots than this job."""
        for record in self.waiting.glob('*'):
            if record.name.startswith('.') or record.name == self.token:
                continue
            try:
                info = json.loads(record.read_text())
                if not alive(info['pid']):
                    record.unlink(missing_ok=True)
                elif info['weight'] > weight and time.time() - info['since'] >= self.bound:
                    return True
            except (OSError, ValueError, KeyError, TypeError):
                continue
        return False

    @contextlib.contextmanager
    def allocation(self):
        with (self.root / '.allocator').open('a') as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            yield

    def reclaim(self):
        self.stuck = []
        for path in self.root.glob('slot-*'):
            if not path.is_dir():
                continue
            try:
                pid = int((path / 'pid').read_text())
            except (FileNotFoundError, ValueError):
                pid = 0
            if not alive(pid):
                # prelaunch: the workload is released only after its group is
                # published, so a dead owner here never ran anything.
                if not (path / 'prelaunch').exists() and (path / 'groups').exists():
                    state = dead_owner_state(path)
                    if state == 'uninspectable' and uninspectable_hold_expired(path):
                        print(f'heavy-gate: released {path.name}: its owner is gone and its process groups could not '
                              f'be inspected for {uninspectable_hold_seconds():g}s', file=sys.stderr, flush=True)
                    elif state != 'free':
                        if state == 'held':
                            (path / 'uninspectable-since').unlink(missing_ok=True)
                        self.stuck.append(path.name)
                        continue
                shutil.rmtree(path)

    def declared(self, paths):
        """MiB declared by the given slots; a slot without a record declares nothing."""
        total = 0
        for path in paths:
            with contextlib.suppress(OSError, ValueError):
                total += int((path / 'memory').read_text())
        return total

    def claim(self, weight, exclusive=False, reserve=0, long_job=False,
              memory=0, host_memory=0, simulator=''):
        with self.allocation():
            self.reclaim()
            self.simulator_busy = False
            if self.starved_heavier(weight):
                return False
            occupied = list(self.root.glob('slot-*'))
            if any((p / 'exclusive').exists() for p in occupied) or (exclusive and occupied):
                return False
            # Two simulator runs overlap only when each has its own clone (#1970).
            if simulator:
                running = []
                for path in occupied:
                    with contextlib.suppress(OSError):
                        running.append((path / 'simulator').read_text())
                if running and (simulator != 'clone' or any(kind != 'clone' for kind in running)):
                    self.simulator_busy = True
                    return False
            # Count even slots above a lowered configuration or a caller override.
            if len(occupied) + weight > self.count - reserve:
                return False
            # Declared memory counts like a slot; an oversize job can only run alone.
            if memory:
                held = self.declared(occupied)
                if held and held + memory > host_memory:
                    return False
            available = [self.root / f'slot-{i}' for i in range(1, self.count + 1)
                         if not (self.root / f'slot-{i}').exists()]
            for index, path in enumerate(available[:weight]):
                # Initialize the durable unknown barrier while still invisible to
                # reclaim. A failed initialization can never look like a legacy slot.
                staging = self.root / f'.claim-{self.token}-{path.name}'
                staging.mkdir()
                try:
                    (staging / 'groups').touch()
                    (staging / 'running').touch()
                    (staging / 'prelaunch').touch()
                    authorization = (staging / 'authorization').open('a')
                    fcntl.flock(authorization, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    self.authorizations.append(authorization)
                    (staging / 'pid').write_text(str(os.getpid()))
                    (staging / 'token').write_text(self.token)
                    if exclusive:
                        (staging / 'exclusive').touch()
                    if long_job:
                        (staging / 'long').touch()
                    if simulator and index == 0:
                        (staging / 'simulator').write_text(simulator)
                    if memory and index == 0:
                        (staging / 'memory').write_text(str(memory))
                    staging.rename(path)
                    self.owned.append(path)
                finally:
                    if staging.exists():
                        shutil.rmtree(staging)
            return True

    def record_groups(self, processes, absent=()):
        """Publish cleanup ownership; failure leaves the pre-existing unknown hold."""
        with self.allocation():
            # Retain earlier contexts even if their disk publication failed.
            self.groups.update(proc.pid for proc in processes)
            self.groups.difference_update(absent)
            for path in self.owned:
                if (path / 'groups-ready').exists():
                    self.groups.update(json.loads((path / 'groups').read_text()))
                self.groups.difference_update(absent)
                (path / 'groups-ready').unlink(missing_ok=True)
                (path / 'groups').write_text(json.dumps(sorted(self.groups)))
                (path / 'groups-ready').touch()

    def launched(self):
        with self.allocation():
            for path in self.owned:
                (path / 'prelaunch').unlink(missing_ok=True)

    def revoke(self):
        # Kernel-held authority disappears even if all subsequent filesystem
        # operations fail. Admission never treats a disk marker alone as authority.
        for stream in self.authorizations:
            stream.close()
        self.authorizations.clear()

    def release(self):
        self.revoke()
        with cleanup_signals(), self.allocation():
            for path in self.owned:
                if path.exists() and (not (path / 'token').exists() or (path / 'token').read_text() == self.token):
                    if groups_empty(path):
                        shutil.rmtree(path)
            self.owned.clear()


class Interrupted(BaseException):
    def __init__(self, signum):
        self.signum = signum


def interrupted(signum, _frame):
    raise Interrupted(signum)


@contextlib.contextmanager
def cleanup_signals():
    handlers = {sig: signal.signal(sig, signal.SIG_IGN)
                for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    try:
        yield
    finally:
        for sig, handler in handlers.items():
            signal.signal(sig, handler)


@contextlib.contextmanager
def children(slots=None, nested=False):
    processes = []
    if nested:
        # Nested jobs share the ancestor's registered process group. They cannot
        # create an independent session or signal their siblings during cleanup.
        yield processes
        return
    owned = slots.owned if slots is not None else ()
    for path in owned:
        (path / 'running').touch()
        (path / 'quarantine').unlink(missing_ok=True)

    def stop_group(proc, sig):
        if proc.returncode is not None and sig != signal.SIGTERM:
            return  # a reaped command's leftovers are handled once, in the TERM pass (#2821)
        members = []
        try:
            members = group_members(proc.pid)
            if not any(not state.startswith('Z') for state, _ in members):
                return
            if proc.returncode is not None:
                # The command exited and was reaped; live members are its leftovers (#2821).
                reason = stop_leftovers(proc.pid)
                if reason is None:
                    publish(absent=(proc.pid,))
                    return
                raise ChildProcessError(reason)
            # An unreaped direct child reserves its PID, even if it exits between
            # this check and killpg. Never reap it until the final signal is sent.
            # A saved/reaped PID or an inspection error provides no such authority.
            verify_unreaped_leader(proc)
        except (OSError, ValueError, AttributeError, subprocess.SubprocessError) as exc:
            print(f'heavy-gate: signal withheld pgid={proc.pid}; inspection failed or generation unknown; capacity held: {exc}',
                  file=sys.stderr, flush=True)
            for _, line in members:
                print(line, file=sys.stderr, flush=True)
            return
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            publish(absent=(proc.pid,))

    def publish(absent=()):
        if not owned:
            return
        try:
            slots.record_groups(processes, absent)
        except (OSError, ValueError) as exc:
            print(f'heavy-gate: group publication failed; capacity held: {exc}',
                  file=sys.stderr, flush=True)

    try:
        yield processes
    finally:
        # Keep capacity claimed through all process-group cleanup attempts.
        with cleanup_signals():
            # Revoke kernel authority first. Failed filesystem quarantine then
            # surfaces without signalling. groups_empty release still needs a
            # dropped running marker for a live owner; dead_owner_reclaimable
            # reclaims once the owner is gone unless both running and quarantine
            # markers remain.
            if slots is not None:
                slots.revoke()
            for path in owned:
                (path / 'running').rename(path / 'quarantine')
            publish()
            for proc in processes:
                stop_group(proc, signal.SIGTERM)
            for proc in processes:
                # Leave the leader unreaped throughout the grace period. This is
                # what pins the process-group generation through the final signal.
                if proc.returncode is None:
                    deadline = time.monotonic() + 3
                    while time.monotonic() < deadline:
                        try:
                            if not any(not state.startswith('Z') for state, _ in group_members(proc.pid)):
                                break
                        except (OSError, ValueError, subprocess.SubprocessError):
                            break
                        time.sleep(0.05)
                stop_group(proc, signal.SIGKILL)
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    print(f'heavy-gate: child pgid={proc.pid} remains live; capacity held',
                          file=sys.stderr, flush=True)


# Holds the workload until the gate has published its process group. If the gate
# dies first the pipe closes and this exits without running anything.
LAUNCHER = '''import os, sys
fd = int(sys.argv[1])
go = os.read(fd, 1)
os.close(fd)
if go != b"1":
    os._exit(125)
try:
    os.execvp(sys.argv[2], sys.argv[2:])
except OSError as exc:
    sys.stderr.write("heavy-gate: cannot run %s: %s\\n" % (sys.argv[2], exc))
    os._exit(127)
'''


def spawn(slots, processes, argv, keep_fds=(), **kwargs):
    """Start argv in its own group, released only after the group is recorded. keep_fds stay open in the command."""
    read, write = os.pipe()
    try:
        proc = subprocess.Popen([sys.executable, '-I', '-S', '-c', LAUNCHER, str(read), *argv],
                                start_new_session=True, pass_fds=(read, *keep_fds), **kwargs)
    except BaseException:
        os.close(write)
        raise
    finally:
        os.close(read)
    processes.append(proc)
    try:
        if slots is not None:
            slots.record_groups(processes)
            slots.launched()
        try:
            os.write(write, b'1')
        except BrokenPipeError:
            pass  # launcher already gone: the command never ran; wait() reports it
    except BaseException:
        # Unpublished, so the command must not run: closing the pipe stops the
        # launcher, which is reaped here and never needs a cleanup signal.
        os.close(write)
        processes.remove(proc)
        with contextlib.suppress(subprocess.TimeoutExpired):
            proc.wait(timeout=3)
        raise
    os.close(write)
    return proc


def poll_interval():
    value = float(os.environ.get('HEAVY_GATE_POLL_SECONDS', '1'))
    if not math.isfinite(value) or value <= 0:
        raise ValueError('poll interval must be positive')
    return value


def command_timeout():
    value = os.environ.get('HEAVY_GATE_TIMEOUT_SECONDS', '1200')
    if value == 'none':
        return None
    seconds = float(value)
    if not math.isfinite(seconds) or seconds < 0:
        raise ValueError('HEAVY_GATE_TIMEOUT_SECONDS must be nonnegative and finite, or "none"')
    return seconds or None


def holds_slot():
    """Require live owner, running markers and a currently held kernel lock."""
    token = os.environ.get('HEAVY_GATE_TOKEN')
    if not token:
        return False
    root = Path.home() / '.cache/heavy-gate'
    for path in root.glob('slot-*'):
        try:
            if ((path / 'token').read_text() == token
                    and (not (path / 'groups').exists()
                         or ((path / 'running').is_file()
                             and not (path / 'quarantine').exists()))
                    and alive(int((path / 'pid').read_text()))):
                with (path / 'authorization').open('r') as stream:
                    try:
                        fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    except BlockingIOError:
                        return True
        except (OSError, ValueError):
            continue
    return False


def max_wait():
    try:
        value = float(os.environ.get('HEAVY_GATE_MAX_WAIT_SECONDS', '300'))
    except ValueError:
        value = -1
    if not math.isfinite(value) or value < 0:
        raise ValueError('HEAVY_GATE_MAX_WAIT_SECONDS must be nonnegative and finite')
    return value


WAIT_CAP_STATUS = 75  # EX_TEMPFAIL: never admitted, the command did not run


def max_admission_wait(args):
    """Seconds a job may wait for admission before giving up; None means no cap."""
    raw = getattr(args, 'max_wait', None)
    if raw is None:
        raw = (os.environ.get('HEAVY_GATE_WAIT_CAP_SECONDS') or '').strip() or None
    if raw is None:
        return None
    try:
        value = float(raw)
    except ValueError:
        value = -1.0
    if not math.isfinite(value) or value < 0:
        raise ValueError('wait cap must be a nonnegative number of seconds')
    return value


def heavy_gate_wait_log_path():
    override = (os.environ.get('HEAVY_GATE_WAIT_LOG') or '').strip()
    if override:
        return Path(override)
    return Path.home() / '.orca' / 'logs' / 'heavy-gate-wait.log'


HEAVY_GATE_WAIT_LOG_DEFAULT_MAX_LINES = 2000
HEAVY_GATE_WAIT_LOG_DEFAULT_MAX_AGE_SECONDS = 7 * 24 * 3600


def wait_log_max_lines():
    value = (os.environ.get('HEAVY_GATE_WAIT_LOG_MAX_LINES') or '').strip()
    if value:
        try:
            lines = int(value)
            if lines > 0:
                return lines
        except ValueError:
            pass
    return HEAVY_GATE_WAIT_LOG_DEFAULT_MAX_LINES


def wait_log_max_age_seconds():
    value = (os.environ.get('HEAVY_GATE_WAIT_LOG_MAX_AGE_SECONDS') or '').strip()
    if value:
        try:
            seconds = float(value)
            if math.isfinite(seconds) and seconds > 0:
                return seconds
        except ValueError:
            pass
    return HEAVY_GATE_WAIT_LOG_DEFAULT_MAX_AGE_SECONDS


def wait_log_line_age_seconds(token, now):
    """Seconds since a log timestamp token, or None when unparsable."""
    for fmt in ('%Y-%m-%dT%H:%M:%S%z', '%Y-%m-%dT%H:%M:%SZ'):
        try:
            stamp = datetime.datetime.strptime(token, fmt)
        except ValueError:
            continue
        if stamp.tzinfo is not None:
            return now - stamp.timestamp()
        return now - calendar.timegm(stamp.timetuple())
    return None


@contextlib.contextmanager
def heavy_gate_wait_log_lock(path):
    """Serialize append and trim on the wait log across processes."""
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_name(f'.{path.name}.lock')
    with lock_path.open('a') as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        yield


def read_heavy_gate_wait_log_lines(path):
    try:
        text = path.read_bytes().decode('utf-8', errors='replace')
    except OSError:
        return None
    return [line for line in text.splitlines() if line.strip()]


def trim_heavy_gate_wait_log(path):
    """Drop aged lines and keep a tail so the wait log cannot grow without limit."""
    max_lines = wait_log_max_lines()
    max_age = wait_log_max_age_seconds()
    lines = read_heavy_gate_wait_log_lines(path)
    if not lines:
        return
    now = time.time()
    kept = []
    for line in lines:
        token = line.split(None, 1)[0]
        age = wait_log_line_age_seconds(token, now)
        if age is None or age <= max_age:
            kept.append(line)
    if len(kept) > max_lines:
        kept = kept[-max_lines:]
    if kept == lines:
        return
    temporary = path.with_name(f'.{path.name}.trim-{os.getpid()}.tmp')
    try:
        temporary.write_text('\n'.join(kept) + ('\n' if kept else ''), encoding='utf-8')
        temporary.replace(path)
    except OSError:
        with contextlib.suppress(OSError):
            temporary.unlink(missing_ok=True)


def heavy_gate_host():
    override = (os.environ.get('HEAVY_GATE_HOST') or '').strip()
    if override:
        return override
    try:
        return socket.gethostname()
    except OSError:
        return 'unknown'


def heavy_gate_measure_log_path():
    override = (os.environ.get('HEAVY_GATE_MEASURE_LOG') or '').strip()
    if override:
        return Path(override)
    return Path.home() / '.orca' / 'logs' / 'heavy-gate-measure.log'


def log_heavy_gate_measure(duration, load, free):
    try:
        path = heavy_gate_measure_log_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        line = (f'{stamp} host={heavy_gate_host()} duration_s={duration:.3f} '
                f'load_1m={load:.2f} free_pct={free:.1f}\n')
        with heavy_gate_wait_log_lock(path):
            with path.open('a', encoding='utf-8') as stream:
                stream.write(line)
    except (OSError, ValueError, UnicodeError):
        pass


def log_heavy_gate_wait(seconds):
    if not math.isfinite(seconds) or seconds < 0:
        return
    path = heavy_gate_wait_log_path()
    try:
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        line = f'{stamp} host={heavy_gate_host()} wait_s={seconds:.3f}\n'
        with heavy_gate_wait_log_lock(path):
            with path.open('a', encoding='utf-8') as stream:
                stream.write(line)
            trim_heavy_gate_wait_log(path)
    except (OSError, ValueError, UnicodeError):
        pass


def job_class():
    value = os.environ.get('HEAVY_GATE_CLASS', '')
    if value not in ('', 'long'):
        raise ValueError('HEAVY_GATE_CLASS must be "long" or unset')
    return value


PLAYWRIGHT_DEFAULT_MIB = 8192


def declared_memory(args):
    """MiB the job declares. The flag wins over the environment. A job that
    declares nothing and runs playwright gets a default; any other gets 0."""
    flag = getattr(args, 'memory_mb', None)
    value = flag if flag is not None else os.environ.get('HEAVY_GATE_MEMORY_MB', '')
    if value == '':
        command = ' '.join(getattr(args, 'command', None) or [])
        return PLAYWRIGHT_DEFAULT_MIB if re.search(r'playwright', command) else 0
    try:
        memory = int(value)
    except ValueError:
        memory = 0
    if memory < 1:
        raise ValueError('declared memory must be a positive whole number of MiB (--memory-mb or HEAVY_GATE_MEMORY_MB)')
    return memory


def measure_gate(args, job):
    if not args.command or args.command[0] != '--' or len(args.command) < 2:
        raise ValueError('usage: heavy-gate.sh --measure -- <cmd...>')
    config()
    timeout = command_timeout()
    load, free = sample()
    begin = time.monotonic()
    try:
        if refuse_released(job):
            return RELEASED_STATUS
        command = cap_bun_test_command(
            args.command[1:], exclude_token=os.environ.get('HEAVY_GATE_TOKEN') or None, announce=True)
        command = cap_xcodebuild_test_command(command, announce=True)
        with children() as processes:
            proc = spawn(None, processes, command, keep_fds=suite_lock_fds(args))
            try:
                status = proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                rendered = shlex.join(command).replace('\n', r'\n').replace('\r', r'\r')
                print(f'heavy-gate: timed out after {timeout:g}s: {rendered}',
                      file=sys.stderr, flush=True)
                return 124
            print(f'heavy-gate: child exited with status {status}', file=sys.stderr, flush=True)
        return status if status >= 0 else 128 - status
    finally:
        with cleanup_signals():
            log_heavy_gate_measure(time.monotonic() - begin, load, free)


# A simulator or emulator run takes the one device slot: an iOS test run, a simctl boot or an Android emulator (#2068).
SIMULATOR_COMMAND = re.compile(
    r'build-and-test\.sh|\bxcodebuild\b.*\s(?:test|test-without-building)(?:\s|$)|\bsimctl\s+boot\b'
    r'|(?:^|[\s/])emulator(?:\s|$)|(?:^|\s)-avd\s')


def simulator_kind(command):
    """'' for no iOS simulator run, 'clone' when HEAVY_GATE_SIMULATOR_CLONE=1 says the run boots its own
    per-worktree clone, else 'shared' (it uses the one booted simulator)."""
    if not SIMULATOR_COMMAND.search(' '.join(command)):
        return ''
    return 'clone' if os.environ.get('HEAVY_GATE_SIMULATOR_CLONE') == '1' else 'shared'


LIGHT_ONLY_EXIT = 3
HEAVY_COMMAND = re.compile(
    r'playwright|regression|xcodebuild|build-and-test\.sh|\bbun run build\b|\bnext build\b|head-checks-tsc'
    r'|\bsimctl\s+boot\b|(?:^|[\s/])(?:emulator|avdmanager)(?:\s|$)|(?:^|\s)-avd\s'
    r'|(?:^|[\s/])tsc(?:\.js)?(?:\s|$)|(?:^|[\s/])(?:createdb|dropdb|psql|pg_dump|pg_restore)(?:\s|$)')

# Flags whose value is prose text (not an executed command), so their values must not trigger HEAVY_COMMAND.
_GH_TEXT_FLAGS = frozenset({
    '-b', '--body', '-t', '--title', '--subject', '--comment',
    '--description', '-f', '-F', '--field', '--raw-field', '--body-file',
})


def _gh_command_check_text(command):
    """Return a command string with text-flag values stripped for gh commands (#2408).

    Flags like --body and --title carry prose, not commands. Joining their values
    into the check text causes false-positive HEAVY_COMMAND matches, so we strip
    those values before the check while keeping the full command for the error message."""
    if not command or os.path.basename(command[0]) != 'gh':
        return ' '.join(command)
    tokens = []
    skip_next = False
    for token in command:
        if skip_next:
            skip_next = False
            continue
        if token in _GH_TEXT_FLAGS:
            tokens.append(token)
            skip_next = True
        elif '=' in token and token.split('=', 1)[0] in _GH_TEXT_FLAGS:
            tokens.append(token.split('=', 1)[0])
        else:
            tokens.append(token)
    return ' '.join(tokens)


def light_only_refusal(command):
    """One refusal line when this host is in the fleet config's light_only_hosts and the command is heavy
    (Playwright, regression, xcodebuild, build-and-test.sh, a build, a full tsc or a database step), else '' (#1965)."""
    path = os.environ.get('FLEET_WATCH_CONFIG') or os.path.expanduser('~/.config/fleet-watch/config.json')
    try:
        hosts = json.loads(Path(path).read_text()).get('light_only_hosts')
    except (OSError, ValueError, AttributeError):
        return ''
    host = heavy_gate_host().split('.')[0].lower()
    if not isinstance(hosts, list) or host not in {str(h).lower() for h in hosts}:
        return ''
    text = ' '.join(command)
    if not HEAVY_COMMAND.search(_gh_command_check_text(command)):
        return ''
    return (f'heavy-gate: refused: {host} is a light-only host and takes no heavy step ({text}); '
            'push and let a heavy host run it')


JOB_COMMAND_MAX = 120
RELEASED_STATUS = 76
MARKER_MAX_AGE = 24 * 3600
GONE, UNKNOWN = 'gone', 'unknown'  # never equal to a process start time


def heavy_root():
    """Where slots, job records and release markers live. HEAVY_GATE_STATE_DIR moves it (tests that call fleet-watch release code)."""
    return Path(os.environ.get('HEAVY_GATE_STATE_DIR') or Path.home() / '.cache/heavy-gate')


def run_ps(*args):
    "Output of ps, or None when it failed or printed nothing."
    try:
        done = subprocess.run(['ps', *args], capture_output=True, text=True, timeout=10,
                              env=dict(os.environ, LC_ALL='C'))
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout if done.returncode == 0 and done.stdout.strip() else None


def identity(pid):
    "The start time of pid, GONE, or UNKNOWN. A failed ps is never read as gone."
    out = run_ps('-p', str(pid), '-o', 'stat=,lstart=')
    if out:
        state, *start = out.split()
        return GONE if state.startswith('Z') else ' '.join(start)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return GONE
    except OSError:
        pass
    return UNKNOWN


def signal_if_same(pid, lstart, sig):
    "The only signal release sends: to pid, when it still has that start time. Returns sent, gone or unknown."
    if pid == os.getpid():
        return GONE
    current = identity(pid)
    if current != lstart:
        return UNKNOWN if current == UNKNOWN else GONE
    try:
        os.kill(pid, sig)
    except ProcessLookupError:
        return GONE
    except OSError:
        return UNKNOWN
    return 'sent'


def descendants(pid, lstart):
    "{(pid, start time)} of everything below the gate, or None when ps failed."
    out = run_ps('-A', '-o', 'pid=,ppid=,lstart=')
    if out is None:
        return None
    children_of, starts = {}, {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) > 2 and parts[0].isdigit() and parts[1].isdigit():
            child = int(parts[0])
            starts[child] = ' '.join(parts[2:])
            children_of.setdefault(int(parts[1]), []).append(child)
    if starts.get(pid) != lstart:  # the pid is no longer the gate: what hangs below it is not ours
        return set()
    seen, todo = set(), [pid]
    while todo:
        for child in children_of.get(todo.pop(), []):
            if child not in seen and child != os.getpid():
                seen.add(child)
                todo.append(child)
    return {(child, starts[child]) for child in seen}


def stop_leftovers(pgid):
    """Stop what a finished, reaped command left running in its group. None when the group is proven gone, else why not.

    While a group has a member its id is never handed out as a new pid, so the members are this run's
    descendants, and a live process whose pid is pgid is a later process in a reused group: the old
    group is gone and nothing is signalled. A nested heavy-gate among them is a live heavy job that
    keeps the capacity, so nothing is signalled then either. Otherwise each member is signalled by pid
    and start time, never killpg: TERM, a 3-second grace, then KILL. Members that fork while being
    stopped get up to three rounds."""
    for _ in range(3):
        live = []
        for state, line in group_members(pgid):
            pid = int(line.split()[1])
            if state.startswith('Z'):
                continue
            if pid == pgid:
                return None
            start = identity(pid)
            if start == UNKNOWN:
                return f'cannot read the start time of leftover pid {pid}'
            if start != GONE:
                live.append((pid, start))
        if not live:
            return None
        commands = run_ps('-p', ','.join(str(pid) for pid, _ in live), '-o', 'command=')
        if commands is None:
            return 'cannot read the commands of the leftover processes'
        if re.search(r'heavy-gate\.(py|sh)\b', commands):
            return 'a nested heavy-gate is still running'
        print(f'heavy-gate: the command left pgid={pgid} running; stopping pids '
              + ' '.join(str(pid) for pid, _ in live), file=sys.stderr, flush=True)
        for pid, start in live:
            signal_if_same(pid, start, signal.SIGTERM)
        left = wait_gone(live, 3)
        for pid, start in left:
            signal_if_same(pid, start, signal.SIGKILL)
        left = wait_gone(left, 2)
        if left:
            return 'still running after KILL: pids ' + ' '.join(str(pid) for pid, _ in left)
    return 'still forking new processes after three rounds'


def marker_path(root, key):
    # reversible, so two ids never share a marker; a name never starts with '.', which cleanup skips as temporary
    name = ''.join(chr(b) if re.match(r'[A-Za-z0-9_-]', chr(b)) else f'%{b:02x}' for b in key.encode())
    return root / 'released' / name


def write_atomic(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f'.{path.name}.{os.getpid()}.tmp')
    temporary.write_text(text)
    temporary.replace(path)


class Job:
    "The record of one gate that a worker started, so release can find it."

    def __init__(self, root, owner, started):
        self.root, self.started = root, started
        self.token = uuid.uuid4().hex
        self.keys = [key for key in (owner['dispatch'], owner['terminal']) if key]
        self.path = root / 'jobs' / self.token

    def released(self):
        "True when a release for one of this gate's keys ran at or after it started, or that cannot be ruled out."
        for key in self.keys:
            try:
                if float(marker_path(self.root, key).read_text()) >= self.started:
                    return True
            except FileNotFoundError:
                continue
            except (OSError, ValueError):
                return True
        return False


def register_job(started, command):
    "Write the job record. None when the gate has no identity; OSError when release could not find this job."
    owner = {'dispatch': os.environ.get('HEAVY_GATE_DISPATCH_ID') or os.environ.get('ORCA_DISPATCH_ID') or '',
             'terminal': os.environ.get('ORCA_TERMINAL_HANDLE') or ''}
    if not (owner['dispatch'] or owner['terminal']):
        return None
    job = Job(heavy_root(), owner, started)
    released = job.root / 'released'
    released.mkdir(parents=True, exist_ok=True)
    if not os.access(released, os.W_OK | os.X_OK):
        raise OSError(f'release marker folder {released} is not writable')
    start = identity(os.getpid())
    if start in (GONE, UNKNOWN):
        raise OSError('cannot read its own process start time')
    write_atomic(job.path, json.dumps(dict(owner, pid=os.getpid(), pstart=start, token=job.token, started=started,
                                           command=' '.join(command)[:JOB_COMMAND_MAX])))
    return job


def unregister_job(job):
    "Remove the record. Never raises."
    if job is None:
        return
    with contextlib.suppress(Exception):
        job.path.unlink(missing_ok=True)


def refuse_released(job):
    if job is not None and job.released():
        print('heavy-gate: the worker that started this job was released; not running it', file=sys.stderr, flush=True)
        return True
    return False


def release_grace():
    "Seconds to wait after TERM: 0 to 60, and 8 when unset or not a finite number."
    try:
        seconds = float(os.environ.get('HEAVY_GATE_RELEASE_GRACE_SECONDS', '8'))
    except ValueError:
        return 8.0
    return min(max(seconds, 0.0), 60.0) if math.isfinite(seconds) else 8.0


def wait_gone(processes, seconds):
    "Poll until every (pid, start time) is gone or the time is up. Returns those not proven gone."
    deadline = time.monotonic() + seconds
    while True:
        left = [(pid, start) for pid, start in processes if identity(pid) in (start, UNKNOWN)]
        if not left or time.monotonic() >= deadline:
            return left
        time.sleep(0.1)


def stop_job(record, info):
    "Stop one recorded gate and what it started. False when something could not be proven stopped or checked."
    pid, pstart, short = info['pid'], info['pstart'], info['token'][:8]
    name = f"heavy-gate job {short} ({info.get('command') or 'no command'})"
    current = identity(pid)
    if current == UNKNOWN:
        print(f'could not stop heavy-gate job {short} (cannot read its process start time)', flush=True)
        return False
    if current != pstart:  # the gate is gone, or the pid is another process now: signal nothing
        record.unlink(missing_ok=True)
        return True
    tree = descendants(pid, pstart)  # before TERM: a child is reparented once the gate dies
    checked = tree is not None
    tree = tree or set()
    skipped = signal_if_same(pid, pstart, signal.SIGTERM) == UNKNOWN
    if wait_gone([(pid, pstart)], release_grace()):
        later = descendants(pid, pstart)
        checked = checked and later is not None
        tree |= later or set()
    targets = [(pid, pstart), *sorted(tree)]
    for target, start in targets:
        skipped = (signal_if_same(target, start, signal.SIGKILL) == UNKNOWN) or skipped
    left = wait_gone(targets, 2)
    if not checked:
        print(f'could not check the child processes of heavy-gate job {short}', flush=True)
    if skipped or left:
        why = 'cannot read its process start time' if skipped else 'still running after KILL'
        print(f'could not stop {name} ({why})', flush=True)
        return False
    print(f'stopped {name}', flush=True)
    record.unlink(missing_ok=True)
    return checked


def write_release_markers(root, keys, now):
    "Mark each key released at now, and delete markers older than 24 hours."
    for key in keys:
        write_atomic(marker_path(root, key), repr(now))
    for old in (root / 'released').glob('*'):
        if old.name.startswith('.'):
            continue
        with contextlib.suppress(OSError, ValueError):
            if now - float(old.read_text()) > MARKER_MAX_AGE:
                old.unlink(missing_ok=True)


def release(args):
    "Stop the gates of one worker. Marker first, then the scan, so a late registration sees the marker."
    dispatch, terminal = (args.dispatch or '').strip(), (args.terminal or '').strip()
    keys = [key for key in (dispatch, terminal) if key]
    if not keys:
        raise ValueError('release needs --dispatch or --terminal')
    root = heavy_root()
    status = 0
    try:
        write_release_markers(root, keys, time.time())
    except OSError as exc:
        print('could not stop heavy-gate jobs that register later: the release marker was not written '
              f'({exc})', flush=True)
        status = 1
    jobs = root / 'jobs'
    try:
        names = sorted(os.listdir(jobs))  # listdir, not glob: glob hides a folder it cannot read
    except FileNotFoundError:
        names = []
    except OSError as exc:
        print(f'could not stop heavy-gate jobs: cannot list the job records: {exc}', flush=True)
        return 1
    for record in (jobs / name for name in names if not name.startswith('.')):
        try:
            info = json.loads(record.read_text())
            info['pid'], info['token'] = int(info['pid']), str(info['token'])
            info['pstart'] = ' '.join(str(info['pstart']).split())
            if info['pid'] <= 1 or not info['pstart']:
                raise ValueError('no process identity')
            if not ((dispatch and info.get('dispatch') == dispatch) or
                    (terminal and info.get('terminal') == terminal)):
                continue
            if not stop_job(record, info):
                status = 1
        except FileNotFoundError:
            continue  # the gate ended
        except (OSError, ValueError, KeyError, TypeError) as exc:
            print(f'could not stop heavy-gate job {record.name[:8]} ({type(exc).__name__}: {exc})', flush=True)
            status = 1
    return status


FULL_SUITE_HOLDER = 'HEAVY_GATE_FULL_SUITE_HOLDER'
FULL_SUITE_FD = 'HEAVY_GATE_FULL_SUITE_FD'
SHELL_SEPARATORS = {'&&', '||', ';', '|', '&'}
BUN_TEST_VALUE_FLAGS = {'-t', '--test-name-pattern', '--timeout', '--rerun-each', '--preload', '--reporter',
                        '--reporter-outfile', '--coverage-reporter', '--coverage-dir', '--max-concurrency', '--seed'}


SHELLS = {'sh', 'bash', 'zsh', 'dash', 'ksh'}
SHELL_VALUE_OPTIONS = {'--rcfile', '--init-file'}
# env options whose value is the next word; -S splits its value into the words env runs.
ENV_VALUE_OPTIONS = {'-u', '--unset', '-C', '--chdir', '-P'}
ENV_SPLIT_OPTIONS = {'-S', '--split-string'}


def _expand_env_split(words, split_idx):
    """Expand `env -S <text> [args...]` at split_idx into `['env', *split_words, *args]`, else None on bad quoting."""
    try:
        return ['env', *shlex.split(words[split_idx + 1]), *words[split_idx + 2:]]
    except ValueError:
        return None


def shell_script(command):
    """The script of a `sh -c <script>` command (after optional wrappers and KEY=VAL words), else None."""
    words = command
    while True:
        idx = _shell_script_index(words)
        if idx is not None:
            return words[idx]
        split_idx = _env_split_option_index(words)
        if split_idx is None:
            return None
        words = _expand_env_split(words, split_idx)
        if words is None:
            return None


def full_suite(command):
    """True when the command runs `bun run test` or `bun test` with no file argument (a -t name filter counts).

    argv words are taken as they are; only the script of a shell `-c` command is split into words."""
    script = shell_script(command)
    if script is None:
        return bun_full_suite(list(command))
    try:
        return any(bun_full_suite(segment) for segment in script_segments(script))
    except ValueError:
        return any(bun_full_suite(fallback_words(part))
                   for part in re.split(r'[\n;&|()]', strip_comments(strip_heredoc_bodies(script))))


REDIRECTION = re.compile(r'\d*(?:>>?|<|>&)(.*)')


def fallback_words(part):
    """Words of one segment when shlex cannot read the script: redirections and their targets dropped."""
    words, skip = [], False
    for word in part.split():
        if skip:
            skip = False
            continue
        m = REDIRECTION.fullmatch(word)
        if m:
            skip = not m.group(1)
            continue
        words.append(word)
    return words


def strip_comments(script):
    """The script with each unquoted `#` comment removed up to, not including, its newline.

    shlex drops the newline that ends a comment, which merged the next line into the commented command."""
    out, i, quote, word_start = [], 0, None, True
    while i < len(script):
        c = script[i]
        if quote == "'":
            quote = None if c == "'" else quote
        elif quote is None and script.startswith("$'", i):
            quote = "$'"
            out.append("$'")
            i += 2
            continue
        elif c == '\\':
            out.append(script[i:i + 2])
            i += 2
            word_start = False
            continue
        elif quote == "$'":
            quote = None if c == "'" else quote
        elif quote == '"':
            quote = None if c == '"' else quote
        elif c in '\'"':
            quote = c
        elif c == '#' and word_start:
            end = script.find('\n', i)
            i = len(script) if end < 0 else end
            continue
        word_start = quote is None and c in ' \t\r\n;&|()'
        out.append(c)
        i += 1
    return ''.join(out)


def strip_heredoc_bodies(script):
    """The script with each heredoc body and its closing delimiter line removed; `<<<` here-strings stay.

    Several heredocs opened on one line read their bodies in order; `<<-` strips leading tabs before the match."""
    # quote: None, "'", '"' or "$'". frames: one [quote outside, open parens] per $( ). arithmetic: parens open in (( )).
    lines, out, pending, quote, frames, arithmetic = script.split('\n'), [], [], None, [], 0
    for line in lines:
        if pending:
            strip_tabs, delimiter = pending[0]
            if (line.lstrip('\t') if strip_tabs else line) == delimiter:
                pending.pop(0)
            continue
        out.append(line)
        i, word_start = 0, True
        while i < len(line):
            c = line[i]
            if arithmetic:  # `<<` inside (( )) or $(( )) is a shift
                arithmetic += {'(': 1, ')': -1}.get(c, 0)
            elif quote == "'":
                quote = None if c == "'" else quote
            elif c == '\\':
                i += 2
                word_start = False
                continue
            elif quote == "$'":
                quote = None if c == "'" else quote
            elif line.startswith('$((', i) or (quote is None and line.startswith('((', i)):
                arithmetic = 2
                i += 3 if c == '$' else 2
                continue
            elif line.startswith('$(', i):
                frames.append([quote, 0])
                quote = None
                i += 2
                word_start = True
                continue
            elif quote == '"':
                quote = None if c == '"' else quote
            elif line.startswith("$'", i):
                quote = "$'"
                i += 2
                continue
            elif c in '\'"':
                quote = c
            elif c == '#' and word_start:
                break
            elif c == '(' and frames:
                frames[-1][1] += 1
            elif c == ')' and frames:
                if frames[-1][1]:
                    frames[-1][1] -= 1
                else:
                    quote = frames.pop()[0]
            elif line.startswith('<<<', i):
                i += 3
                word_start = True
                continue
            elif line.startswith('<<', i):
                i += 2
                strip_tabs = line.startswith('-', i)
                i += strip_tabs
                while i < len(line) and line[i] in ' \t':
                    i += 1
                delimiter, word_quote = [], None
                while i < len(line) and (word_quote or line[i] not in ' \t;&|()<>'):
                    d = line[i]
                    if word_quote:
                        word_quote = None if d == word_quote else word_quote
                        if word_quote:
                            delimiter.append(d)
                    elif d in '\'"':
                        word_quote = d
                    elif d == '\\':
                        delimiter.append(line[i + 1:i + 2])
                        i += 1
                    else:
                        delimiter.append(d)
                    i += 1
                if delimiter:
                    pending.append((strip_tabs, ''.join(delimiter)))
                word_start = True
                continue
            word_start = quote is None and c in ' \t\r;&|()'
            i += 1
    return '\n'.join(out)


def script_segments(script):
    """The simple commands of a shell script, split at newlines and at ; & | && || ( ), redirections and heredoc bodies dropped."""
    lexer = shlex.shlex(strip_comments(strip_heredoc_bodies(script)), posix=True, punctuation_chars=';&|()<>\n')
    lexer.commenters = ''
    lexer.whitespace = ' \t\r'
    lexer.whitespace_split = True
    segments, segment, skip = [], [], False
    for token in lexer:
        if skip:
            skip = False
        elif token and all(c in ';&|()<>\n' for c in token):
            if '<' in token or '>' in token:
                if segment and segment[-1].isdigit():
                    segment.pop()
                skip = True
            else:
                segments.append(segment)
                segment = []
        else:
            segment.append(token)
    segments.append(segment)
    return segments


BUN_VALUE_OPTIONS = {'--cwd', '--config', '-c', '--env-file'}


def skip_options_index(words, start=0):
    """Index of the first word at or after start past leading bun options such as --cwd web or --silent."""
    i = start
    while i < len(words) and words[i].startswith('-'):
        i += 2 if words[i] in BUN_VALUE_OPTIONS else 1
    return i


def skip_options(words):
    """words after leading bun options such as --cwd web or --silent."""
    return words[skip_options_index(words):]


ASSIGNMENT = re.compile(r'[A-Za-z_][A-Za-z0-9_]*=.*')
TIMEOUT_VALUE_OPTIONS = {'-s', '--signal', '-k', '--kill-after'}
TIMEOUT_WRAPPERS = {'timeout', 'gtimeout'}
# Wrappers that run the next word as the command: their options, and the options among them that take a value.
WRAPPERS = {'env': ENV_VALUE_OPTIONS, 'command': set(), 'exec': set(), 'nohup': set(), 'time': set(),
            'nice': {'-n', '--adjustment'}, 'timeout': TIMEOUT_VALUE_OPTIONS, 'gtimeout': TIMEOUT_VALUE_OPTIONS}


# Shell reserved words that may come before the command of a simple command.
RESERVED_PREFIXES = {'if', 'then', 'else', 'elif', 'do', 'while', 'until', '{', '!'}


def _unwrap_command(words, *, allow_reserved=True):
    """Return (cmd_index, env_split_index) past leading VAR=val words and transparent wrappers.

    When `env -S`/`--split-string` is reached before a non-wrapper command, returns (None, split_opt_index)
    when followed by its value, else (None, None)."""
    i = 0
    while i < len(words):
        word = words[i]
        if ASSIGNMENT.fullmatch(word):
            i += 1
            continue
        if allow_reserved and word in RESERVED_PREFIXES:
            i += 1
            continue
        name = os.path.basename(word)
        if name not in WRAPPERS:
            return i, None
        i += 1
        while i < len(words) and (words[i].startswith('-') or (name == 'env' and ASSIGNMENT.fullmatch(words[i]))):
            option = words[i]
            if option == '--':
                i += 1
                break
            if name == 'env' and option in ENV_SPLIT_OPTIONS:
                return None, (i if i + 1 < len(words) else None)
            i += 2 if option in WRAPPERS[name] else 1
        if name in TIMEOUT_WRAPPERS and i < len(words):
            i += 1  # skip timeout/gtimeout's positional duration argument
    return None, None


def command_word(words):
    """Index of the word a simple command runs, past leading VAR=val words and transparent wrappers, else None."""
    return _unwrap_command(words)[0]


def bun_full_suite(words):
    i, split_idx = _unwrap_command(words)
    while split_idx is not None:
        words = _expand_env_split(words, split_idx)
        if words is None:
            return False
        i, split_idx = _unwrap_command(words)
    if i is None or '=' in words[i] or os.path.basename(words[i]) != 'bun':
        return False
    rest = skip_options(words[i + 1:])
    if rest[:1] == ['run']:
        rest = skip_options(rest[1:])
    if rest[:1] != ['test']:
        return False
    skip = False
    for token in rest[1:]:
        if skip:
            skip = False
        elif token.startswith('-'):
            skip = token in BUN_TEST_VALUE_FLAGS
        else:
            return False
    return True


BUN_TEST_PARALLEL_NORMAL = 3
BUN_TEST_PARALLEL_HEAVY = 1
BUN_TEST_HEAVY_LOAD_PER_CORE = 0.7
BUN_TEST_HEAVY_FREE_MEMORY_PCT = 35.0


def active_heavy_gate_slots(exclude_token=None):
    """Count live heavy-gate slot directories under heavy_root(), optionally excluding one gate's token."""
    root = heavy_root()
    if not root.is_dir():
        return 0
    active = 0
    for path in root.glob('slot-*'):
        if not path.is_dir():
            continue
        try:
            if exclude_token and (path / 'token').is_file() and (path / 'token').read_text().strip() == exclude_token:
                continue
            pid = int((path / 'pid').read_text().strip())
        except (OSError, ValueError):
            continue
        if alive(pid):
            active += 1
    return active


def has_heavy_gate_waiters(exclude_token=None):
    """True when another live job is waiting for heavy-gate slots."""
    waiting = heavy_root() / 'waiting'
    if not waiting.is_dir():
        return False
    for record in waiting.glob('*'):
        if record.name.startswith('.') or (exclude_token and record.name == exclude_token):
            continue
        try:
            info = json.loads(record.read_text())
            if alive(int(info['pid'])):
                return True
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return False


def bun_test_parallel_decision(load_per_core=None, free_memory_pct=None, active_slots=None,
                               *, exclude_token=None, extra_active_slots=0):
    """Return (cap, reason) for `bun test` parallelism from live host sensors: 3 normally, 1 when heavy (#3285)."""
    if extra_active_slots > 0:
        return BUN_TEST_PARALLEL_HEAVY, 'active heavy-gate contention'
    if load_per_core is None or free_memory_pct is None:
        try:
            load, free = sample()
            cores = hardware()[0]
        except (OSError, ValueError, subprocess.SubprocessError):
            return BUN_TEST_PARALLEL_HEAVY, 'sensor error'
        if load_per_core is None:
            load_per_core = load / max(1, cores)
        if free_memory_pct is None:
            free_memory_pct = free
    if active_slots is None:
        active_slots = active_heavy_gate_slots(exclude_token=exclude_token)
        if not active_slots and has_heavy_gate_waiters(exclude_token=exclude_token):
            active_slots = 1
    if not math.isfinite(load_per_core) or not math.isfinite(free_memory_pct):
        return BUN_TEST_PARALLEL_HEAVY, 'sensor error'
    if load_per_core >= BUN_TEST_HEAVY_LOAD_PER_CORE:
        return BUN_TEST_PARALLEL_HEAVY, f'load/core {load_per_core:.2f} >= {BUN_TEST_HEAVY_LOAD_PER_CORE:g}'
    if free_memory_pct < BUN_TEST_HEAVY_FREE_MEMORY_PCT:
        return BUN_TEST_PARALLEL_HEAVY, f'free memory {free_memory_pct:.1f}% < {BUN_TEST_HEAVY_FREE_MEMORY_PCT:g}%'
    if active_slots > 0:
        return BUN_TEST_PARALLEL_HEAVY, 'active heavy-gate contention'
    return BUN_TEST_PARALLEL_NORMAL, 'normal'


def bun_test_parallel_cap(load_per_core=None, free_memory_pct=None, active_slots=None, *, exclude_token=None):
    """Return the safe `bun test` worker cap from live host sensors: 3 normally, 1 when heavy (#3285)."""
    return bun_test_parallel_decision(load_per_core, free_memory_pct, active_slots, exclude_token=exclude_token)[0]


def _env_split_option_index(command):
    """Index of `-S`/`--split-string` on a leading `env` command (past transparent wrappers) when followed by its value, else None."""
    return _unwrap_command(command, allow_reserved=False)[1]


def _shell_script_index(command):
    """Index of the script argument in a `sh -c <script>` command (after optional wrappers and KEY=VAL words), else None."""
    i = _unwrap_command(command, allow_reserved=False)[0]
    if i is None or os.path.basename(command[i]) not in SHELLS:
        return None
    j = i + 1
    while j < len(command):
        option = command[j]
        if option == '--':
            return None
        if option.startswith('--'):
            j += 2 if option in SHELL_VALUE_OPTIONS else 1
            continue
        if option[:1] not in ('-', '+'):
            return None
        if 'c' in option[1:]:
            return j + 1 if j + 1 < len(command) else None
        j += 2 if 'o' in option[1:] else 1
    return None


def _bun_test_arg_start(words):
    """Index where `bun test` flags begin in a simple command running `bun test` or `bun run test`, else None."""
    i = command_word(words)
    if i is None or '=' in words[i] or os.path.basename(words[i]) != 'bun':
        return None
    j = skip_options_index(words, i + 1)
    is_run = False
    if j < len(words) and words[j] == 'run':
        is_run = True
        j = skip_options_index(words, j + 1)
    if j >= len(words) or words[j] != 'test':
        return None
    start = j + 1
    if is_run and start < len(words) and words[start] == '--':
        start += 1
    return start


def _plan_bun_test_parallel(words, cap, *, in_shell=False):
    """Return (insert_index, replacements, saw_parallel) for a bun test command, else None."""
    start = _bun_test_arg_start(words)
    if start is None:
        return None
    replacements = {}
    saw_parallel = False
    skip_value = False
    for idx in range(start, len(words)):
        token = words[idx]
        if skip_value:
            skip_value = False
            continue
        if token == '--':
            break
        if token in BUN_TEST_VALUE_FLAGS:
            skip_value = True
            continue
        if token == '--parallel':
            saw_parallel = True
            replacements[idx] = f'--parallel={cap}'
        elif token.startswith('--parallel='):
            saw_parallel = True
            raw = token.split('=', 1)[1]
            if raw.isdigit() and int(raw) >= 1:
                clamped = min(int(raw), cap)
                if clamped != int(raw):
                    replacements[idx] = f'--parallel={clamped}'
            elif in_shell and ('$' in raw or '`' in raw):
                replacements[idx] = f'--parallel={cap}'
    return start, replacements, saw_parallel


def _skip_dollar_paren(script, i):
    """Advance past $(...) or $((...)) starting at i (heredoc- and comment-aware). Returns end index or None."""
    n = len(script)
    if script.startswith('$((', i):
        depth, i = 2, i + 3
        while i < n and depth > 0:
            if script[i] == '(':
                depth += 1
            elif script[i] == ')':
                depth -= 1
            i += 1
        return i if depth == 0 else None
    depth, quote, pending_heredocs, word_start, i = 1, None, [], True, i + 2
    while i < n and depth > 0:
        c = script[i]
        if quote == "'":
            if c == "'":
                quote = None
            word_start = False
        elif quote == "$'":
            if c == '\\':
                i += 2
                continue
            if c == "'":
                quote = None
            word_start = False
        elif quote == '"':
            if c == '\\':
                i += 2
                continue
            if c == '"':
                quote = None
            elif script.startswith('$(', i):
                end = _skip_dollar_paren(script, i)
                if end is None:
                    return None
                i = end
                continue
            word_start = False
        elif c == '\\':
            i += 2
            word_start = False
            continue
        elif c == '\n':
            i += 1
            while pending_heredocs and i < n:
                strip_tabs, delimiter = pending_heredocs[0]
                nl = script.find('\n', i)
                line = script[i:] if nl < 0 else script[i:nl]
                i = n if nl < 0 else nl + 1
                if (line.lstrip('\t') if strip_tabs else line) == delimiter:
                    pending_heredocs.pop(0)
            word_start = True
            continue
        elif c == '#' and word_start:
            nl = script.find('\n', i)
            i = n if nl < 0 else nl
            continue
        elif script.startswith('$(', i):
            end = _skip_dollar_paren(script, i)
            if end is None:
                return None
            i = end
            word_start = False
            continue
        elif script.startswith('<<<', i):
            i += 3
            word_start = True
            continue
        elif script.startswith('<<', i):
            i += 2
            strip_tabs = script.startswith('-', i)
            i += int(strip_tabs)
            while i < n and script[i] in ' \t':
                i += 1
            parsed = _read_shell_word(script, i)
            if parsed is None:
                return None
            delim, i = parsed
            if delim:
                pending_heredocs.append((strip_tabs, delim))
            word_start = True
            continue
        elif script.startswith("$'", i):
            quote = "$'"
            i += 2
            word_start = False
            continue
        elif c in '\'"':
            quote = c
            word_start = False
        elif c == '(':
            depth += 1
            word_start = True
        elif c == ')':
            depth -= 1
            word_start = True
        else:
            word_start = c in ' \t\r;&|'
        i += 1
    return i if depth == 0 and quote is None else None


def _read_shell_word(script, i, substitutions=None):
    """Read one shell word starting at i. Returns (unquoted_text, end_index) or None on unclosed quote."""
    n = len(script)
    buf = []
    while i < n and script[i] not in ' \t\r\n;&|()<>':
        c = script[i]
        if c == '\\':
            if i + 1 < n and script[i + 1] == '\n':
                i += 2
                continue
            if i + 1 < n:
                buf.append(script[i + 1])
                i += 2
                continue
            return None
        if script.startswith("$'", i):
            i += 2
            while i < n and script[i] != "'":
                if script[i] == '\\' and i + 1 < n:
                    buf.append(script[i + 1])
                    i += 2
                else:
                    buf.append(script[i])
                    i += 1
            if i >= n:
                return None
            i += 1
            continue
        if c == "'":
            i += 1
            while i < n and script[i] != "'":
                buf.append(script[i])
                i += 1
            if i >= n:
                return None
            i += 1
            continue
        if c == '"':
            i += 1
            while i < n and script[i] != '"':
                if script[i] == '\\' and i + 1 < n:
                    buf.append(script[i + 1])
                    i += 2
                elif script.startswith('$(', i):
                    is_arith = script.startswith('$((', i)
                    end = _skip_dollar_paren(script, i)
                    if end is None:
                        return None
                    if substitutions is not None and not is_arith:
                        substitutions.append((i + 2, end - 1))
                    buf.append(script[i:end])
                    i = end
                else:
                    buf.append(script[i])
                    i += 1
            if i >= n:
                return None
            i += 1
            continue
        if script.startswith('$(', i):
            is_arith = script.startswith('$((', i)
            end = _skip_dollar_paren(script, i)
            if end is None:
                return None
            if substitutions is not None and not is_arith:
                substitutions.append((i + 2, end - 1))
            buf.append(script[i:end])
            i = end
            continue
        if c == '`':
            start_tick = i
            i += 1
            while i < n and script[i] != '`':
                if script[i] == '\\' and i + 1 < n:
                    i += 2
                else:
                    i += 1
            if i >= n:
                return None
            i += 1
            if substitutions is not None:
                substitutions.append((start_tick + 1, i - 1))
            buf.append(script[start_tick:i])
            continue
        buf.append(c)
        i += 1
    return ''.join(buf), i


def _shell_segments_with_spans(script):
    """Return (segments, substitutions) for script, or None when unparseable.

    segments is a list of simple commands, each a list of (word, start, end); substitutions is a list of
    (inner_start, inner_end) spans for `$(...)` and backtick command substitutions."""
    n, i = len(script), 0
    segments, segment, substitutions, pending_heredocs, skip_target = [], [], [], [], False
    while i < n:
        c = script[i]
        if c in ' \t\r':
            i += 1
            continue
        if script[i:i + 2] == '\\\n':
            i += 2
            continue
        if c == '\n':
            if segment:
                segments.append(segment)
                segment = []
            skip_target = False
            i += 1
            while pending_heredocs and i < n:
                strip_tabs, delimiter = pending_heredocs[0]
                nl = script.find('\n', i)
                line = script[i:] if nl < 0 else script[i:nl]
                i = n if nl < 0 else nl + 1
                if (line.lstrip('\t') if strip_tabs else line) == delimiter:
                    pending_heredocs.pop(0)
            continue
        if c == '#':
            nl = script.find('\n', i)
            i = n if nl < 0 else nl
            continue
        if not segment and script.startswith('((', i):
            depth, i = 2, i + 2
            while i < n and depth > 0:
                if script[i] == '(':
                    depth += 1
                elif script[i] == ')':
                    depth -= 1
                i += 1
            if depth != 0:
                return None
            continue
        if script.startswith('&>>', i) or script.startswith('&>', i):
            i += 3 if script.startswith('&>>', i) else 2
            if i < n and script[i] not in ' \t\r\n;&|()<>':
                parsed = _read_shell_word(script, i, substitutions)
                if parsed is None:
                    return None
                _, i = parsed
            else:
                skip_target = True
            continue
        if c in ';&|()':
            if segment:
                segments.append(segment)
                segment = []
            skip_target = False
            i += 2 if script[i:i + 2] in ('&&', '||', ';;', '|&') else 1
            continue
        if c in '<>':
            if script.startswith('<<<', i):
                i += 3
                skip_target = True
            elif script.startswith('<<', i):
                i += 2
                strip_tabs = script.startswith('-', i)
                i += int(strip_tabs)
                while i < n and script[i] in ' \t':
                    i += 1
                parsed = _read_shell_word(script, i)
                if parsed is None:
                    return None
                delim, i = parsed
                if delim:
                    pending_heredocs.append((strip_tabs, delim))
            else:
                i += 2 if script[i:i + 2] in ('>>', '>&', '<&', '<>', '>|') else 1
                if i < n and script[i] not in ' \t\r\n;&|()<>':
                    parsed = _read_shell_word(script, i, substitutions)
                    if parsed is None:
                        return None
                    _, i = parsed
                else:
                    skip_target = True
            continue
        start = i
        parsed = _read_shell_word(script, i, substitutions)
        if parsed is None:
            return None
        word, end = parsed
        i = end
        if not word and not script[start:end].replace('\\\n', ''):
            continue
        # A bare numeric fd immediately preceding < or > belongs to the redirection, not the command.
        if not skip_target and script[start:end].isdigit() and i < n and script[i] in '<>':
            continue
        if skip_target:
            skip_target = False
            continue
        segment.append((word, start, end))
    if segment:
        segments.append(segment)
    return segments, substitutions


def _collect_shell_targets(script, predicate, offset=0):
    """Return (targets, unparseable) for segments matching predicate, recursing into `$(...)`/backticks."""
    parsed = _shell_segments_with_spans(script)
    if parsed is None:
        return [], True
    segments, substitutions = parsed
    targets = []
    unparseable = False
    for seg in segments:
        if predicate([w for w, _, _ in seg]):
            targets.append([(w, s + offset, e + offset) for w, s, e in seg])
    for sub_start, sub_end in substitutions:
        sub_targets, sub_bad = _collect_shell_targets(script[sub_start:sub_end], predicate, offset + sub_start)
        targets.extend(sub_targets)
        unparseable = unparseable or sub_bad
    return targets, unparseable


def _apply_shell_edits(script, edits):
    """Apply (start, end, replacement) spans to script, dropping nested edits inside wider replacements."""
    kept = []
    for s, e, replacement in sorted(edits, key=lambda item: (item[0], -(item[1] - item[0]))):
        if kept and s >= kept[-1][0] and e <= kept[-1][1] and kept[-1][0] < kept[-1][1]:
            continue
        kept.append((s, e, replacement))
    for s, e, replacement in sorted(kept, reverse=True):
        script = script[:s] + replacement + script[e:]
    return script


def cap_bun_test_command(command, cap=None, *, exclude_token=None, extra_active_slots=0, announce=False):
    """Return command with `--parallel` clamped or injected for `bun test` / `bun run test`, else unchanged (#3285)."""
    words = list(command)
    env_split_idx = _env_split_option_index(words)
    if env_split_idx is not None:
        try:
            split_words = shlex.split(words[env_split_idx + 1])
        except ValueError:
            return words
        trailing = words[env_split_idx + 2:]
        combined = split_words + trailing
        rewritten = cap_bun_test_command(
            combined, cap=cap, exclude_token=exclude_token, extra_active_slots=extra_active_slots, announce=announce)
        if rewritten == combined:
            return words
        head_len = len(rewritten) - len(trailing)
        return [*words[:env_split_idx + 1], shlex.join(rewritten[:head_len]), *rewritten[head_len:]]

    def resolve_cap():
        if cap is not None:
            return cap, None
        return bun_test_parallel_decision(exclude_token=exclude_token, extra_active_slots=extra_active_slots)

    def maybe_announce(chosen, reason):
        if announce and reason is not None:
            print(f'heavy-gate: bun test --parallel={chosen} ({reason})', file=sys.stderr, flush=True)

    script_idx = _shell_script_index(words)
    if script_idx is None:
        if _bun_test_arg_start(words) is None:
            return words
        chosen, reason = resolve_cap()
        plan = _plan_bun_test_parallel(words, chosen)
        if plan is None:
            return words
        insert_index, replacements, saw_parallel = plan
        changed = bool(replacements) or not saw_parallel
        for idx, value in replacements.items():
            words[idx] = value
        if not saw_parallel:
            words.insert(insert_index, f'--parallel={chosen}')
        if changed:
            maybe_announce(chosen, reason)
        return words
    script = words[script_idx]
    targets, unparseable = _collect_shell_targets(script, lambda seg: _bun_test_arg_start(seg) is not None)
    if unparseable and re.search(r'\bbun\b', script) and re.search(r'\btest\b', script):
        print('heavy-gate: warning: could not parse shell script to cap bun test parallelism',
              file=sys.stderr, flush=True)
    if not targets:
        return words
    chosen, reason = resolve_cap()
    edits = []
    for seg in targets:
        plan = _plan_bun_test_parallel([w for w, _, _ in seg], chosen, in_shell=True)
        if plan is None:
            continue
        insert_index, replacements, saw_parallel = plan
        for idx, value in replacements.items():
            _, s, e = seg[idx]
            edits.append((s, e, value))
        if not saw_parallel:
            anchor_end = seg[insert_index - 1][2]
            edits.append((anchor_end, anchor_end, f' --parallel={chosen}'))
    if not edits:
        return words
    words[script_idx] = _apply_shell_edits(script, edits)
    maybe_announce(chosen, reason)
    return words


XCRUN_VALUE_OPTIONS = {'-sdk', '--sdk', '-toolchain', '--toolchain'}
XCRUN_QUERY_OPTIONS = {
    '-f', '-find', '--find', '--show-sdk-path', '--show-sdk-version', '--show-sdk-build-version',
    '--show-sdk-platform-path', '--show-sdk-platform-version', '--show-sdk-platform-build-version',
    '--show-toolchain-path', '-h', '-help', '--help', '-version', '--version',
}
XCODEBUILD_TEST_ACTIONS = {'test', 'test-without-building'}
XCODEBUILD_VALUE_FLAGS = {
    '-downloadPlatform', '-project', '-target', '-workspace', '-scheme', '-configuration',
    '-xcconfig', '-arch', '-sdk', '-toolchain', '-destination', '-destination-timeout',
    '-jobs', '-maximum-concurrent-test-device-destinations',
    '-maximum-concurrent-test-simulator-destinations',
    '-parallel-testing-enabled', '-parallel-testing-worker-count',
    '-maximum-parallel-testing-workers', '-find-executable', '-find-library',
    '-enableAddressSanitizer', '-enableThreadSanitizer', '-enableUndefinedBehaviorSanitizer',
    '-resultBundlePath', '-resultStreamPath', '-resultBundleVersion',
    '-clonedSourcePackagesDirPath', '-derivedDataPath', '-archivePath',
    '-exportOptionsPlist', '-enableCodeCoverage', '-exportPath',
    '-localizationPath', '-exportLanguage', '-defaultLanguage',
    '-xctestrun', '-testProductsPath', '-enablePerformanceTestsDiagnostics',
    '-testPlan', '-only-testing', '-skip-testing', '-test-timeouts-enabled',
    '-default-test-execution-time-allowance', '-maximum-test-execution-time-allowance',
    '-test-iterations', '-test-repetition-relaunch-enabled',
    '-only-test-configuration', '-skip-test-configuration', '-collect-test-diagnostics',
    '-testLanguage', '-testRegion', '-test-enumeration-style', '-test-enumeration-format',
    '-test-enumeration-output-path', '-packageCachePath', '-defaultPackageRegistryURL',
    '-packageDependencySCMToRegistryTransformation', '-packageFingerprintPolicy',
    '-packageSigningEntityPolicy', '-authenticationKeyPath', '-authenticationKeyID',
    '-authenticationKeyIssuerID', '-scmProvider',
    '-framework', '-library', '-headers', '-output', '-debug-symbols',
}


def _xcodebuild_command_index(words):
    """Index of `xcodebuild` in a simple command (past env/wrappers and non-query `xcrun`), else None."""
    i = command_word(words)
    if i is None or '=' in words[i]:
        return None
    name = os.path.basename(words[i])
    if name == 'xcrun':
        i += 1
        while i < len(words) and words[i].startswith('-'):
            option = words[i]
            if option == '--':
                i += 1
                break
            if option in XCRUN_QUERY_OPTIONS:
                return None
            i += 2 if option in XCRUN_VALUE_OPTIONS else 1
        if i >= len(words) or '=' in words[i]:
            return None
        name = os.path.basename(words[i])
    return i if name == 'xcodebuild' else None


def _plan_xcodebuild_parallel(words):
    """Return (insert_index, replacements, append_no_at, saw_flag) for an xcodebuild test command, else None."""
    xcode_idx = _xcodebuild_command_index(words)
    if xcode_idx is None:
        return None
    has_test_action = False
    saw_flag = False
    replacements = {}
    append_no_at = None
    idx = xcode_idx + 1
    while idx < len(words):
        token = words[idx]
        if token == '-parallel-testing-enabled':
            saw_flag = True
            if idx + 1 < len(words):
                if words[idx + 1] != 'NO':
                    replacements[idx + 1] = 'NO'
                idx += 2
                continue
            append_no_at = idx
            idx += 1
            continue
        if token.startswith('-parallel-testing-enabled='):
            saw_flag = True
            if token.split('=', 1)[1] != 'NO':
                replacements[idx] = '-parallel-testing-enabled=NO'
            idx += 1
            continue
        if token in XCODEBUILD_VALUE_FLAGS:
            idx += 2
            continue
        if not token.startswith('-') and '=' not in token and token in XCODEBUILD_TEST_ACTIONS:
            has_test_action = True
        idx += 1
    if not has_test_action:
        return None
    return xcode_idx + 1, replacements, append_no_at, saw_flag


def cap_xcodebuild_test_command(command, *, announce=False):
    """Enforce `-parallel-testing-enabled NO` on `xcodebuild` `test` / `test-without-building`, else unchanged (#3286)."""
    words = list(command)
    env_split_idx = _env_split_option_index(words)
    if env_split_idx is not None:
        try:
            split_words = shlex.split(words[env_split_idx + 1])
        except ValueError:
            return words
        trailing = words[env_split_idx + 2:]
        combined = split_words + trailing
        rewritten = cap_xcodebuild_test_command(combined, announce=announce)
        if rewritten == combined:
            return words
        head_len = len(rewritten) - len(trailing)
        return [*words[:env_split_idx + 1], shlex.join(rewritten[:head_len]), *rewritten[head_len:]]

    def maybe_announce():
        if announce:
            print('heavy-gate: xcodebuild -parallel-testing-enabled NO', file=sys.stderr, flush=True)

    script_idx = _shell_script_index(words)
    if script_idx is None:
        plan = _plan_xcodebuild_parallel(words)
        if plan is None:
            return words
        insert_index, replacements, append_no_at, saw_flag = plan
        changed = bool(replacements) or append_no_at is not None or not saw_flag
        for idx, value in replacements.items():
            words[idx] = value
        if append_no_at is not None:
            words.insert(append_no_at + 1, 'NO')
        elif not saw_flag:
            words[insert_index:insert_index] = ['-parallel-testing-enabled', 'NO']
        if changed:
            maybe_announce()
        return words

    script = words[script_idx]
    targets, unparseable = _collect_shell_targets(script, lambda seg: _plan_xcodebuild_parallel(seg) is not None)
    if unparseable and re.search(r'\bxcodebuild\b', script) and re.search(r'\btest(?:-without-building)?\b', script):
        print('heavy-gate: warning: could not parse shell script to enforce xcodebuild -parallel-testing-enabled NO',
              file=sys.stderr, flush=True)
    if not targets:
        return words
    edits = []
    for seg in targets:
        plan = _plan_xcodebuild_parallel([w for w, _, _ in seg])
        if plan is None:
            continue
        insert_index, replacements, append_no_at, saw_flag = plan
        for idx, value in replacements.items():
            _, s, e = seg[idx]
            edits.append((s, e, value))
        if append_no_at is not None:
            anchor_end = seg[append_no_at][2]
            edits.append((anchor_end, anchor_end, ' NO'))
        elif not saw_flag:
            anchor_end = seg[insert_index - 1][2]
            edits.append((anchor_end, anchor_end, ' -parallel-testing-enabled NO'))
    if not edits:
        return words
    words[script_idx] = _apply_shell_edits(script, edits)
    maybe_announce()
    return words


def take_suite_lock_if_needed(args, job, cap):
    """0 once a full suite command holds the host's full suite lock (args.suite_lock), or when it needs none.

    Called only after slot admission, so a gate never holds this lock while it waits for a slot: a slot holder
    that runs a nested full suite cannot deadlock with a lock holder waiting for its slot. cap is what is left of
    the one admission wait cap."""
    if not full_suite((args.command or [])[1:]) or under_full_suite_holder(heavy_root()/'full-suite.lock'):
        return 0
    lock, status = take_full_suite_lock(job, cap)
    if lock is not None:
        args.suite_lock = lock
    return status


def take_full_suite_lock(job, cap):
    """(lock stream, 0) once this gate holds the host's full suite lock, else (None, exit status)."""
    path = heavy_root()/'full-suite.lock'
    path.parent.mkdir(parents=True, exist_ok=True)
    stream = open(path, 'a+')
    begin = time.monotonic()
    last_notice = -math.inf
    while True:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            pass
        if refuse_released(job):
            stream.close()
            return None, RELEASED_STATUS
        now = time.monotonic()
        if now - last_notice >= 60:
            stream.seek(0)
            holder = stream.read().strip() or 'unknown'
            print(f'heavy-gate: waiting for the full test suite lock: pid {holder} runs one on this host '
                  '(one full suite per host)', file=sys.stderr, flush=True)
            last_notice = now
        if cap is not None and now - begin >= cap:
            log_heavy_gate_wait(now - begin)
            print(f'heavy-gate: wait cap of {cap:g}s reached, not admitted: another full test suite runs',
                  file=sys.stderr, flush=True)
            stream.close()
            return None, WAIT_CAP_STATUS
        time.sleep(poll_interval())
    if last_notice > -math.inf:
        waited = time.monotonic() - begin
        log_heavy_gate_wait(waited)
        print(f'heavy-gate: waited {waited:.0f}s for the full test suite lock', file=sys.stderr, flush=True)
    stream.seek(0)
    stream.truncate()
    stream.write(f'{os.getpid()}\n')
    stream.flush()
    os.environ[FULL_SUITE_HOLDER] = str(os.getpid())
    os.environ[FULL_SUITE_FD] = str(stream.fileno())
    return stream, 0


def suite_lock_fds(args):
    """The full suite lock is passed to the command, so it stays held while the suite runs even after the gate exits.
    An inherited lock fd is passed on too, so a gate nested deeper still finds it."""
    lock = getattr(args, 'suite_lock', None)
    if lock is not None:
        return (lock.fileno(),)
    fd = inherited_suite_fd(heavy_root()/'full-suite.lock')
    return (fd,) if fd is not None else ()


def inherited_suite_fd(lock_path):
    """The HEAVY_GATE_FULL_SUITE_FD fd when this process inherited it open on lock_path, else None."""
    try:
        fd = int(os.environ.get(FULL_SUITE_FD, ''))
        held, lock = os.fstat(fd), os.stat(lock_path)
    except (OSError, ValueError):
        return None
    return fd if (held.st_dev, held.st_ino) == (lock.st_dev, lock.st_ino) else None


def under_full_suite_holder(lock_path):
    """True when an ancestor gate holds the full suite lock: this process inherited its open lock fd, which outlives
    a killed gate, or the holder pid is still alive."""
    if inherited_suite_fd(lock_path) is not None:
        return True
    holder = os.environ.get(FULL_SUITE_HOLDER, '')
    return holder.isdigit() and alive(int(holder))


def gate(args):
    started = time.time()
    refusal = light_only_refusal((args.command or [])[1:])
    if refusal:
        print(refusal, file=sys.stderr, flush=True)
        return LIGHT_ONLY_EXIT
    try:
        job = register_job(started, (args.command or [])[1:])
    except OSError as exc:
        print(f'heavy-gate: cannot record this job for release, not running it: {exc}', file=sys.stderr, flush=True)
        return 1
    try:
        if refuse_released(job):
            return RELEASED_STATUS
        if getattr(args, 'measure', False):
            status = take_suite_lock_if_needed(args, job, max_admission_wait(args))
            return status if status else measure_gate(args, job)
        return run_gate(args, job)
    finally:
        if getattr(args, 'suite_lock', None) is not None:
            args.suite_lock.close()
        unregister_job(job)


def run_gate(args, job):
    timeout = command_timeout()
    wait_cap = max_admission_wait(args)
    memory = declared_memory(args)
    host_memory = hardware()[2] // (1024 * 1024) if memory else 0
    if memory > host_memory > 0:
        print(f'heavy-gate: declared memory {memory} MiB exceeds host memory {host_memory} MiB; '
              'it will run alone among jobs that declare memory', file=sys.stderr, flush=True)
    settings = config()
    count = settings['slots']
    if count < 1 or args.weight < 1:
        raise ValueError('weight must be positive')
    # A weight above this host's slots takes every slot, so a 1-slot host still runs a weight 2 job (#2812).
    args.weight = min(args.weight, count)
    if not args.command or args.command[0] != '--' or len(args.command) < 2:
        raise ValueError('usage: heavy-gate.sh [--weight N] -- <cmd...>')
    long_job = job_class() == 'long' and count > 1
    weight = min(args.weight, count - 1) if long_job else args.weight
    slots = Slots(count)
    simulator = simulator_kind(args.command[1:])
    last_notice = -math.inf
    nested = holds_slot()
    wait_begin = None
    try:
        while not nested:
            load, free = sample()
            hot = load > settings['load_max']
            reason = (f'free memory {free:.1f}% is below 20%' if free < 20
                      else f'load {load:.2f} exceeds {settings["load_max"]:g}' if hot
                      else '')
            if not reason:
                if slots.claim(weight, reserve=int(long_job), long_job=long_job,
                               memory=memory, host_memory=host_memory, simulator=simulator):
                    break
                slots.wait_record(weight)
                reason = (f'waiting for {weight} of {count - 1} slots (one is kept for short jobs)'
                          if long_job else f'waiting for {weight} of {count} slots')
                if slots.simulator_busy:
                    reason = ('waiting for the iOS simulator slot (also taken by an Android emulator): another run holds it, and two run together '
                              'only when both set HEAVY_GATE_SIMULATOR_CLONE=1')
                if memory and not slots.simulator_busy:
                    reason += f' and {memory} MiB of {host_memory} MiB declared memory'
                if slots.stuck:
                    reason += ('; held with the owner gone and no proof its processes exited: '
                               + ', '.join(slots.stuck))
            if reason.startswith(('free memory', 'load ')):
                slots.stop_waiting()
            now = time.monotonic()
            if now - last_notice >= 60:
                print(f'heavy-gate: {reason}', file=sys.stderr, flush=True)
                last_notice = now
            if wait_begin is None:
                wait_begin = now
            if wait_cap is not None and now - wait_begin >= wait_cap:
                log_heavy_gate_wait(now - wait_begin)
                print(f'heavy-gate: wait cap of {wait_cap:g}s reached, not admitted: {reason}',
                      file=sys.stderr, flush=True)
                return WAIT_CAP_STATUS
            time.sleep(poll_interval())
        waited = 0.0
        if wait_begin is not None:
            waited = time.monotonic() - wait_begin
            log_heavy_gate_wait(waited)
            print(f'heavy-gate: waited {waited:.0f}s for admission', file=sys.stderr, flush=True)
        status = take_suite_lock_if_needed(args, job, None if wait_cap is None else max(wait_cap - waited, 0))
        if status:
            return status
        if refuse_released(job):
            return RELEASED_STATUS
        own_token = (os.environ.get('HEAVY_GATE_TOKEN') or None) if nested else slots.token
        command = cap_bun_test_command(
            args.command[1:], exclude_token=own_token, extra_active_slots=len(slots.stuck), announce=True)
        command = cap_xcodebuild_test_command(command, announce=True)
        with children(slots, nested=nested) as processes:
            env = dict(os.environ)
            if not nested:
                env['HEAVY_GATE_TOKEN'] = slots.token
            if nested:
                proc = subprocess.Popen(command, env=env, pass_fds=suite_lock_fds(args))
                processes.append(proc)
            else:
                proc = spawn(slots, processes, command, keep_fds=suite_lock_fds(args), env=env)
            try:
                status = proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                rendered = shlex.join(command).replace('\n', r'\n').replace('\r', r'\r')
                print(f'heavy-gate: timed out after {timeout:g}s: {rendered}',
                      file=sys.stderr, flush=True)
                return 124
            print(f'heavy-gate: child exited with status {status}', file=sys.stderr, flush=True)
        return status if status >= 0 else 128 - status
    finally:
        slots.stop_waiting()
        slots.release()


def choose_slots(readings):
    """Round wall time is elapsed time until all N copies have finished."""
    baseline = readings[0]['wall_seconds']
    eligible = [r['copies'] for r in readings
                if r['wall_seconds'] < 1.5 * baseline and r['peak_memory_percent'] < 80]
    if not eligible:
        raise ValueError('no safe calibration round; existing configuration retained')
    return max(eligible)


def probe(args):
    total, performance, memory = hardware()
    print(f'cores_total={total}\ncores_performance={performance}\nmemory_bytes={memory}', flush=True)
    if args.calibrate is None:
        if args.force:
            raise ValueError('--force requires --calibrate')
        return 0
    if config_path().exists() and not args.force:
        raise ValueError('calibration refused: configuration exists; use --force to replace it')
    if not args.calibrate:
        local = Path.home() / '.config/heavy-gate/calibration.conf'
        if local.exists():
            args.calibrate = next((line.partition('=')[2] for line in local.read_text().splitlines()
                                   if line.startswith('command=')), '')
        if not args.calibrate:
            raise ValueError('provide --calibrate "<cmd>" or command= in ~/.config/heavy-gate/calibration.conf')
    settings = config()
    load, _ = sample()
    if load > settings['load_max']:
        raise ValueError(f'calibration refused: load {load:.2f} exceeds {settings["load_max"]:g}')
    slots = Slots(settings['slots'])
    try:
        if not slots.claim(settings['slots'], exclusive=True):
            raise ValueError('calibration refused: heavy jobs are running')
        start = time.monotonic()
        with children(slots) as processes:
            proc = spawn(slots, processes, ['bash', '-c', args.calibrate])
            if proc.wait() != 0:
                raise ValueError('calibration command failed; existing configuration retained')
        print(f'warmup wall_seconds={time.monotonic() - start}', flush=True)
        readings = []
        for copies in (1, 2, 3):
            peak_load, free = sample()
            peak_memory = 100 - free
            start = time.monotonic()
            with children(slots) as processes:
                for _ in range(copies):
                    spawn(slots, processes, ['bash', '-c', args.calibrate])
                while True:
                    load, free = sample()
                    peak_load = max(peak_load, load)
                    peak_memory = max(peak_memory, 100 - free)
                    if all(p.poll() is not None for p in processes):
                        break
                    time.sleep(poll_interval())
                elapsed = time.monotonic() - start
                if any(p.returncode != 0 for p in processes):
                    raise ValueError('calibration command failed; existing configuration retained')
            reading = dict(copies=copies, wall_seconds=elapsed, peak_load=peak_load,
                           peak_memory_percent=peak_memory,
                           peak_memory_bytes=round(memory * peak_memory / 100))
            readings.append(reading)
            print('round ' + ' '.join(f'{k}={v}' for k, v in reading.items()), flush=True)
        selected = choose_slots(readings)
        limit = max(1, math.floor(1.2 * total + 0.5))
        digest, fields = fingerprint()
        path = config_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_name(f'.slots-{os.getpid()}.tmp')
        try:
            with temporary.open('w') as stream:
                stream.write(f'slots={selected}\nload_max={limit}\n')
                stream.write(f'# date={datetime.datetime.now(datetime.timezone.utc).isoformat()}\n')
                stream.write(f'# fingerprint={digest}\n')
                stream.write('# hardware=' + json.dumps(fields, sort_keys=True) + '\n')
                stream.write(f'# cores_total={total} cores_performance={performance} memory_bytes={memory}\n')
                for reading in readings:
                    stream.write('# ' + ' '.join(f'{k}={v}' for k, v in reading.items()) + '\n')
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)
        print(f'wrote {path}: slots={selected} load_max={limit}')
    finally:
        slots.release()
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='mode', required=True)
    run = commands.add_parser('gate', description=(
        'Run a command with a 1200-second (20-minute) wall clock limit after slot '
        'admission. HEAVY_GATE_TIMEOUT_SECONDS overrides the limit; 0 or "none" '
        'disables it. Timeout stops the process group (TERM, then KILL after a '
        '3-second grace), releases slots, and exits 124.'))
    run.add_argument('--weight', type=int, default=1)
    run.add_argument('--memory-mb', metavar='MIB', help='memory the job expects to use, counted while it runs')
    run.add_argument('--max-wait', metavar='SECONDS',
                     help='give up after this many seconds without admission and exit 75 '
                          '(HEAVY_GATE_WAIT_CAP_SECONDS is the default; the command never ran)')
    run.add_argument('--measure', action='store_true',
                     help='run without a slot; log duration, load and free memory')
    run.add_argument('command', nargs=argparse.REMAINDER)
    stop = commands.add_parser('release', description='Stop the queued or running gates of one worker and what they started.')
    stop.add_argument('--dispatch', default='', help='the worker dispatch id the gates were started under')
    stop.add_argument('--terminal', default='', help='the worker terminal handle the gates were started under')
    commands.add_parser('slots', description='Print how many slots this host has (slots.conf, else 2). Read only.')
    inspect = commands.add_parser('probe')
    inspect.add_argument('--calibrate', nargs='?', const='', metavar='CMD')
    inspect.add_argument('--force', action='store_true')
    args = parser.parse_args()
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    try:
        return {'gate': gate, 'release': release, 'slots': print_slots, 'probe': probe}[args.mode](args)
    except Interrupted as exc:
        return 128 + exc.signum
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f'heavy-gate: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
