#!/usr/bin/env python3
"""One bounded watchdog pass; schedule every five minutes outside the coordinator.

The private config keeps repo_roots (checkout paths), host_caps, and the per-host
paths backup.stamp, heavy_gate.hosts and wrap_up.hosts. A backup host may also set
coordinator_watch. The Run id and coordinator terminal come from Orca each pass
(run-list --full, then run-show --full); a `mail-watch bot wakes:` Run is never chosen. Each repo owner/name comes from the origin
remote of a repo_roots path. Issue scan is on when that Run exists. Fleet watch
restarts only a verifier, rework worker, or scanned issue it started. A failed
restart is parked once. A stall it did not start is reported once and not stopped.
A pass that finds no coordinator Run logs `no coordinator run`,
leaves notices queued, and exits 0. When a Run whose coordinator terminal is gone still has live workers, it alerts
once per Run and exits 1 (#2997).
The same pass dispatches one verifier when head-checks succeeded and the head has no Verdict, and no other Run of the
coordinator terminal has a live verifier on that PR (#2359),
once per head (babysit.per_pass_cap, default 2). Fix workers and shipping runs stay in issue_scan.
--babysit-dry-run lists those actions and starts nothing. --state FILE persists missing-waiter timers and alerts.
Counts every active Dispatch, including descendants. Restarts a stalled worker only when this pass started it.
"""
import argparse
import base64
import calendar
import collections
import contextlib
import copy
import datetime
import fnmatch
import functools
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
try:
    from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
except ImportError:  # pragma: no cover
    ZoneInfo = None
    ZoneInfoNotFoundError = Exception

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
import worker_count  # noqa: E402  one count rule shared with fleet-workers.py (#1942)

def _load_receipt_state():
    path = Path(__file__).resolve().parent / 'receipt-state.py'
    spec = importlib.util.spec_from_file_location('receipt_state', path)
    if spec is None or spec.loader is None:
        raise ImportError('receipt-state.py missing beside fleet-watch.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


rs = _load_receipt_state()

_SIBLINGS = {}


def _sibling(name, filename):
    module = _SIBLINGS.get(name)
    if module is not None:
        return module
    path = Path(__file__).resolve().parent / filename
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError('%s missing beside fleet-watch.py' % filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    _SIBLINGS[name] = module
    return module


def _with_preamble(text, role, repo=None):
    brief_role = 'fullstack-dev' if role in (None, '', 'builder') else role
    return _sibling('worker_preamble', 'worker-preamble.py').prepend(text, brief_role, repo=repo)


def _missing_kickoff_error():
    return _sibling('worker_preamble', 'worker-preamble.py').MissingKickoffFileError


def _guard_missing_kickoff(title_of):
    """Catch MissingKickoffFileError on a start builder, log kickoff_missing=<title>, and return None (#3184)."""
    def decorate(fn):
        @functools.wraps(fn)
        def wrapped(*args, **kwargs):
            try:
                return fn(*args, **kwargs)
            except _missing_kickoff_error() as error:
                title = title_of(*args, **kwargs)
                log_fleet_watch('kickoff_missing=%s: %s' % (title, one_line_reason(str(error))))
                return None
        return wrapped
    return decorate


class Urgent(str):
    """A notice that skips the digest wait. alerts() returns this type, so routing never reads the text."""


class Relisted(str):
    """A digest line that replaces the queued line with the same ``key`` (an open handoff's age changes each pass, #2242)."""
    key = None

    def __new__(cls, text, key):
        obj = str.__new__(cls, text)
        obj.key = key
        return obj


class Verdict(str):
    """A Verdict notice. ``author`` is the author dispatch named on the Verdict line, or None."""
    author = None


class OrcaReadError(Exception):
    """Orca inventory could not be read or parsed."""


class TerminalNotFound(OrcaReadError):
    """Orca reports this terminal handle does not exist (lead pane gone)."""


SEND_ERRORS = (
    subprocess.CalledProcessError,
    subprocess.TimeoutExpired,
    RuntimeError,
    OSError,
    ValueError,
    KeyError,
    OrcaReadError,
)
NOTICE_MAX_AGE_SECONDS = 24 * 60 * 60
STALL_RESTART_ATTEMPTS = 1  # a failed restart is parked; it is not tried again
DIGEST_SECONDS = 600
ORCA_SKIP_NOTICE = 'Orca could not be read; skipping worker inbox alerts this run'
FAULT_REPO = 'mingster/agent-state'
NO_COORDINATOR_RUN = 'no coordinator run'


def _json_object_from_orca_process(proc):
    """If stdout or stderr is a JSON object, return it; else None."""
    for part in (proc.stdout, proc.stderr):
        if not part or not str(part).strip():
            continue
        try:
            data = json.loads(part.strip())
        except json.JSONDecodeError:
            continue
        if isinstance(data, dict):
            return data
    return None


_TERMINAL_SHOW_GONE_CODES = frozenset(('terminal_handle_stale', 'terminal_not_found'))


def _terminal_error_code(value):
    """Orca error code: top-level string, or nested error.code / error when dict."""
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        for key in ('code', 'message', 'error'):
            v = value.get(key)
            if isinstance(v, str) and v:
                return v
    return None


def _orca_failed_reply_error_code(receipt):
    """Orca JSON reply with ok=false: stable error code string, or None."""
    if not isinstance(receipt, dict) or receipt.get('ok') is not False:
        return None
    code = _terminal_error_code(receipt.get('error'))
    if code:
        return code
    for key in ('code', 'errors', 'reason'):
        code = _terminal_error_code(receipt.get(key))
        if code:
            return code
    return None


def orchestration_failure_log_code(exc):
    """Log segment for a failed orchestration rpc: Orca error code if present, else exception type name."""
    code = getattr(exc, 'orca_error_code', None)
    if isinstance(code, str) and code:
        return code
    chain = exc.__cause__ if exc.__cause__ is not None else exc
    if isinstance(chain, subprocess.CalledProcessError):
        for part in (chain.stdout, chain.stderr):
            if not part or not str(part).strip():
                continue
            try:
                data = json.loads(part.strip())
            except json.JSONDecodeError:
                continue
            if isinstance(data, dict):
                parsed = _orca_failed_reply_error_code(data)
                if parsed:
                    return parsed
    return type(exc).__name__


def _receipt_denies_terminal_show(args_tuple, receipt):
    """True when terminal show failed for a missing or stale handle (exact Orca error codes)."""
    if len(args_tuple) < 2 or args_tuple[0] != 'terminal' or args_tuple[1] != 'show':
        return False
    if not isinstance(receipt, dict):
        return False
    if receipt.get('ok') is not False:
        return False
    err = receipt.get('error')
    code = _terminal_error_code(err)
    if code in _TERMINAL_SHOW_GONE_CODES:
        return True
    if isinstance(err, list):
        for item in err:
            if _terminal_error_code(item) in _TERMINAL_SHOW_GONE_CODES:
                return True
    for key in ('errors', 'code', 'message', 'reason'):
        if _terminal_error_code(receipt.get(key)) in _TERMINAL_SHOW_GONE_CODES:
            return True
    return False


def rpc(*args):
    is_direct_script = bool(args) and (args[0] == 'bash' or str(args[0]).endswith('worker-startup.sh'))
    if is_direct_script:
        cmd = list(args)
        timeout = 180
    else:
        command = shlex.split(os.environ.get('ORCA_CLI_COMMAND', 'orca'))
        cmd = command + list(args) + ['--json']
        timeout = 15
    try:
        output = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout, check=False
        )
    except (subprocess.TimeoutExpired, OSError) as e:
        raise OrcaReadError('orca CLI failed') from e

    if output.returncode != 0:
        receipt = _json_object_from_orca_process(output)
        if isinstance(receipt, dict) and _receipt_denies_terminal_show(args, receipt):
            raise TerminalNotFound('terminal_not_found') from subprocess.CalledProcessError(
                output.returncode, cmd, output.stdout, output.stderr
            )
        code = _orca_failed_reply_error_code(receipt) if isinstance(receipt, dict) else None
        err = OrcaReadError(code or 'orca CLI failed')
        err.orca_error_code = code
        raise err from subprocess.CalledProcessError(
            output.returncode, cmd, output.stdout, output.stderr
        )

    try:
        receipt = json.loads(output.stdout)
    except json.JSONDecodeError as e:
        receipt = _json_object_from_orca_process(output)
        if not isinstance(receipt, dict):
            raise OrcaReadError('invalid JSON from orca') from e
    if not isinstance(receipt, dict):
        raise OrcaReadError('orca body is not a JSON object')
    if receipt.get('ok') is False:
        if _receipt_denies_terminal_show(args, receipt):
            raise TerminalNotFound('terminal_not_found')
        code = _orca_failed_reply_error_code(receipt)
        err = OrcaReadError(code or 'Orca refused inventory')
        err.orca_error_code = code
        raise err
    if 'result' not in receipt:
        raise OrcaReadError('missing result in orca reply')
    return receipt['result']


def deduplicate_workers(workers):
    """Deduplicate observations across pages and retries by dispatch and resource identity."""
    by_dispatch = {}
    for w in workers:
        did = w.get('dispatchId')
        if did:
            if did not in by_dispatch:
                by_dispatch[did] = w
            else:
                existing = by_dispatch[did]
                by_dispatch[did] = {**existing, **w}
        else:
            by_dispatch[id(w)] = w

    def worker_priority(w):
        status = worker_inventory_status(w)
        if status in ('running', 'dispatched', 'active', 'pending'):
            return 3
        if status == 'completed':
            return 2
        return 1

    sorted_workers = sorted(by_dispatch.values(), key=worker_priority, reverse=True)
    deduped = []
    seen_resources = set()

    for w in sorted_workers:
        resource = w.get('resource') or {}
        wt = w.get('worktreeId') or resource.get('worktreeId') or ((w.get('projection') or {}).get('workspace') or {}).get('id')
        term = w.get('agentTerminalHandle') or resource.get('terminalHandle') or w.get('terminal')
        host = projection_host_id(w)

        res_keys = []
        if wt:
            res_keys.append(('worktree', host, wt))
        if term:
            res_keys.append(('terminal', host, term))

        if res_keys and any(k in seen_resources for k in res_keys):
            continue
        for k in res_keys:
            seen_resources.add(k)
        deduped.append(w)
    return deduped


def worker_inventory_status(worker):
    """Dispatch status for admit/classify: nested dispatchStatus, else map flat Orca state."""
    w = worker or {}
    status = w.get('dispatchStatus') or w.get('status')
    if status:
        return status
    state = w.get('state')
    if state in ('succeeded', 'completed'):
        return 'completed'
    if state == 'released':
        return 'released'
    if state == 'release_unknown':
        return 'release_unknown'
    if state in ('running', 'ready', 'accepted', 'active', 'pending'):
        return 'running'
    if state == 'failed':
        return 'failed'
    return state


def worker_terminal_released(worker):
    """True when Orca has released the worker terminal (flat and nested rows)."""
    w = worker or {}
    evidence = w.get('evidence') or {}
    projection = w.get('projection') or {}
    status = worker_inventory_status(w)
    if status == 'released':
        return True
    if w.get('released') is True or evidence.get('released') is True or projection.get('released') is True:
        return True
    if evidence.get('release') in (True, 'confirmed'):
        return True
    resource = w.get('resource') or {}
    if 'released' in (resource.get('releaseState'), resource.get('ownershipState')):
        return True
    # A finished dispatch whose resource Orca no longer has holds no terminal, even when it reports "retained" (#1273).
    if (status == 'completed' or worker_settled_kind(w) is not None) \
            and (projection.get('resource') or {}).get('state') == 'absent' \
            and resource.get('retainedReason') != 'unpushed':
        return True
    # Orca drops the resource and terminal of a dispatch it already released (worker-release says already_released).
    if (status == 'completed' and 'resource' in w and not resource
            and not w.get('agentTerminalHandle') and not w.get('terminalState')):
        return True
    return w.get('terminalState') == 'released' or w.get('stage') == 'released'


def worker_freed_by_terminal_exit(worker):
    """Worker-list row with exited liveness and a released terminal does not retain a slot.

    Full rows place liveness under projection.liveness.verdict; flat rows may set top-level liveness.
    """
    w = worker or {}
    return worker_liveness_verdict(w) == 'exited' and w.get('terminalState') == 'released'


_SETTLED_KINDS = ('succeeded', 'stopped', 'failed')
_SETTLED_DISPATCH_STATUSES = ('completed', 'succeeded', 'failed', 'cancelled', 'stopped')
_ARG_BOUNDARY = set(' \t/:=\'",;')


def worker_settled_kind(worker):
    """succeeded, stopped, or failed. completed alone is not settled."""
    w = worker or {}
    proj = w.get('projection') or {}
    stage = proj.get('stage')
    stage_worker = stage.get('worker') if isinstance(stage, dict) else None
    for value in (w.get('workerState'), w.get('state'), w.get('outcome'), proj.get('outcome'), stage_worker):
        if value in _SETTLED_KINDS:
            return value
    return None


def mail_worker(notify, worker, text, allow_settled=False):
    """Send text to a worker terminal unless its dispatch is released, or settled when allow_settled is off.

    Mail to such a worker is never read and comes back to the coordinator as an escalation (#1089).
    Refused mail logs one line. True when sent.
    """
    reason = ''
    if worker_terminal_released(worker):
        reason = 'released'
    elif not allow_settled:
        reason = worker_settled_kind(worker) or ''
    if reason:
        line = 'fleet-watch: mail skipped for %s, dispatch %s' % (worker.get('dispatchId') or worker.get('dispatch_id') or '?', reason)
        print(line, file=sys.stderr)
        log_fleet_watch(line)
        return False
    notify(worker_terminal_handle(worker), text)
    return True


def release_unknown_row(worker):
    """True when the terminal no longer resolves, or release itself came back release_unknown."""
    w = worker or {}
    if w.get('terminalState') == 'release_unknown':
        return True
    evidence = w.get('evidence') or {}
    return bool(
        worker_inventory_status(w) == 'release_unknown' or
        w.get('releaseStatus') == 'release_unknown' or
        evidence.get('release') == 'release_unknown' or
        w.get('released') == 'release_unknown'
    )


def safe_workspace_path(path):
    """Absolute workspace path worth comparing to a process. Short paths match too much."""
    if not isinstance(path, str):
        return ''
    path = path.rstrip('/')
    if len(path) < 2 or not path.startswith('/') or path.startswith('//'):
        return ''
    if len([part for part in path.split('/') if part]) < 3:
        return ''
    return path


def worker_on_local_machine(worker, config, env_names):
    """True when this process can see that worker's host. A remote row stays occupying."""
    raw = projection_host_id(worker)
    if _is_local_coordinator_host(raw, config):
        return True
    return _is_local_coordinator_host(host_cap_name(raw, config or {}, env_names or {}), config)


def command_names_path(command, path):
    """True when path is one argument, or the prefix of an argument, not a sibling prefix."""
    if not command or not path:
        return False
    start = 0
    while True:
        found = command.find(path, start)
        if found < 0:
            return False
        end = found + len(path)
        before = command[found - 1] if found else ''
        after = command[end] if end < len(command) else ''
        before_ok = found == 0 or before in _ARG_BOUNDARY
        after_ok = end == len(command) or after in _ARG_BOUNDARY
        if before_ok and after_ok:
            return True
        start = found + 1


def cwd_is_workspace(cwd, path):
    if not isinstance(cwd, str) or not path:
        return False
    if cwd.endswith(' (deleted)'):
        cwd = cwd[:-len(' (deleted)')]
    if len(cwd) > 1:
        cwd = cwd.rstrip('/')
    return cwd == path or cwd.startswith(path + '/')


def place_keys(path):
    """Recorded path and its real path. macOS reports /var cwd values under /private/var."""
    if not path:
        return []
    keys = [path]
    try:
        real = os.path.realpath(path)
    except OSError:
        real = ''
    if real and real not in keys:
        keys.append(real)
    return keys


def process_uses_workspace(path, commands, cwds):
    places = place_keys(path)
    for cwd in cwds:
        raw = cwd[:-len(' (deleted)')] if isinstance(cwd, str) and cwd.endswith(' (deleted)') else cwd
        for key in place_keys(raw):
            for place in places:
                if cwd_is_workspace(key, place):
                    return True
    for place in places:
        for command in commands:
            if command_names_path(command, place):
                return True
    return False


def worktree_disposition(path, run=None):
    """removed, clean, dirty, or unknown. unknown keeps the seat."""
    if not safe_workspace_path(path):
        return 'unknown'
    try:
        if not os.path.exists(path):
            return 'removed'
        if not os.path.isdir(path):
            return 'unknown'
    except OSError:
        return 'unknown'
    run = run or subprocess.run
    try:
        proc = run(
            ['git', '-C', path, '-c', 'status.showUntrackedFiles=all', 'status', '--porcelain', '--untracked-files=all'],
            capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return 'unknown'
    if getattr(proc, 'returncode', 1) != 0:
        return 'unknown'
    if (getattr(proc, 'stdout', '') or '').strip() == '':
        return 'clean'
    return 'dirty'


class GoneProof:
    """One process and worktree snapshot. failed means the process list could not be read."""

    def __init__(self, commands=(), cwds=(), dispositions=None, failed=False):
        self.commands = commands
        self.cwds = cwds
        self.dispositions = dispositions or {}
        self.failed = failed

    def clears(self, path):
        if self.failed or not path:
            return False
        if process_uses_workspace(path, self.commands, self.cwds):
            return False
        return self.dispositions.get(path) in ('removed', 'clean')


def lsof_cwds(text):
    cwds = []
    want = False
    for line in (text or '').splitlines():
        if line.startswith('f'):
            want = line[1:] == 'cwd'
            continue
        if want and line.startswith('n'):
            cwds.append(line[1:])
            want = False
            continue
        if line.startswith('p'):
            want = False
    return cwds


def proc_cwds(root='/proc'):
    """Working directories of this uid, or None when /proc cannot be listed."""
    try:
        uid = os.getuid()
        names = os.listdir(root)
    except OSError:
        return None
    cwds = []
    for name in names:
        if not name.isdigit():
            continue
        pid_path = os.path.join(root, name)
        try:
            if os.stat(pid_path).st_uid != uid:
                continue
            dest = os.readlink(os.path.join(pid_path, 'cwd'))
        except OSError:
            continue
        if dest:
            cwds.append(dest)
    return cwds


def read_process_snapshot(run=None):
    """(commands, cwds) or None. An empty cwd list cannot prove that no process is using a workspace."""
    run = run or subprocess.run
    try:
        ps = run(['ps', '-axww', '-o', 'command='], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if getattr(ps, 'returncode', 1) != 0:
        return None
    commands = tuple((ps.stdout or '').splitlines())
    cwds = None
    if sys.platform != 'darwin' and os.path.isdir('/proc'):
        cwds = proc_cwds('/proc')
    if not cwds:
        try:
            listed = run(['lsof', '-n', '-P', '-d', 'cwd', '-Fn'], capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.TimeoutExpired):
            return None
        if getattr(listed, 'returncode', 1) not in (0, 1):
            return None
        cwds = lsof_cwds(listed.stdout or '')
    if not cwds:
        return None
    return commands, tuple(cwds)


def build_gone_proof(workers, config, env_names, run=None):
    """Snapshot processes once, then read only the local settled release_unknown worktrees."""
    paths = []
    for worker in workers or []:
        if not isinstance(worker, dict) or worker_settled_kind(worker) is None:
            continue
        if not release_unknown_row(worker) or not worker_on_local_machine(worker, config, env_names):
            continue
        path = safe_workspace_path(worker_checkout_path(worker))
        if path:
            paths.append(path)
    if not paths:
        return GoneProof()
    snapshot = read_process_snapshot(run)
    if snapshot is None:
        return GoneProof(failed=True)
    commands, cwds = snapshot
    dispositions = {path: worktree_disposition(path, run) for path in dict.fromkeys(paths)}
    return GoneProof(commands, cwds, dispositions, False)


def worker_proven_gone(worker, proof, config, env_names):
    """True only when every proof check passed. A missing proof keeps the seat."""
    if proof is None or proof.failed:
        return False
    if worker_settled_kind(worker) is None or not release_unknown_row(worker):
        return False
    if not worker_on_local_machine(worker, config, env_names):
        return False
    path = safe_workspace_path(worker_checkout_path(worker))
    if not path:
        return False
    return proof.clears(path)


def _resource_holds_seat(resource):
    if not isinstance(resource, dict):
        return False
    if resource.get('retainedReason') == 'unpushed':
        return True
    if resource.get('ownershipState') == 'owned':
        return True
    return resource.get('releaseState') in ('pending', 'retained')


def _unpushed_resource(worker):
    """Orca itself says the retained resource holds unpushed commits."""
    w = worker or {}
    for resource in (w.get('resource'), (w.get('projection') or {}).get('resource')):
        if isinstance(resource, dict) and resource.get('retainedReason') == 'unpushed':
            return True
    return False


def worktree_has_unpushed_commits(path):
    """True when HEAD has commits on no remote. Unknown keeps the seat."""
    try:
        proc = subprocess.run(
            ['git', '-C', path, 'rev-list', '--count', 'HEAD', '--not', '--remotes'],
            capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return True
    if getattr(proc, 'returncode', 1) != 0:
        return True
    try:
        return int((proc.stdout or '0').strip() or '0') > 0
    except ValueError:
        return True


def worker_exit_still_holds_seat(worker):
    """An exited worker keeps a seat only while Orca owns a resource or the visible worktree has unpushed commits.

    worker-release can return ok with processAction none when the execution host is missing.
    The list row stays terminalState retained and projection.resource state absent. That is not a seat.
    """
    w = worker or {}
    projection = w.get('projection') or {}
    if _resource_holds_seat(w.get('resource')) or _resource_holds_seat(projection.get('resource')):
        return True
    path = safe_workspace_path(worker_checkout_path(w))
    if not path or not os.path.isdir(path):
        return False
    return worktree_has_unpushed_commits(path)


def worker_retained_resource_live(worker):
    """A retained row holds a seat only while its resource is live: a running terminal,
    or a worktree on disk with unpushed commits or dirty files. Gone, or clean and pushed, is not a seat."""
    if worker_liveness_verdict(worker) == 'live':
        return True
    path = worker_checkout_path(worker)
    if not path or not os.path.exists(path):
        return False
    if not os.path.isdir(path):
        return True
    return worktree_has_unpushed_commits(path) or worktree_disposition(path) != 'clean'


def classify_worker(worker, proof=None, config=None, env_names=None):
    """Classifies a worker and determines if it occupies a host slot with evidence.
    Returns: (occupies: bool, classification: dict, has_release_unknown: bool)
    """
    status = worker_inventory_status(worker)
    projection = worker.get('projection') or {}
    host = projection_host_id(worker)
    role = projection.get('role') or worker.get('role') or 'builder'
    is_child = bool(worker.get('parentDispatchId') or role == 'child')
    is_qa = role in ('qa', 'qa-sdet', 'reviewer')
    evidence_dict = worker.get('evidence') or {}

    release_unknown = bool(
        status == 'release_unknown' or
        worker.get('releaseStatus') == 'release_unknown' or
        evidence_dict.get('release') == 'release_unknown' or
        worker.get('released') == 'release_unknown'
    )

    pushed = bool(
        worker.get('pushed') is True or
        evidence_dict.get('pushed') is True or
        projection.get('pushed') is True or
        worker.get('pushConfirmed') is True or
        evidence_dict.get('push') in (True, 'confirmed')
    )

    released = worker_terminal_released(worker) and not release_unknown

    dispatch_id = worker.get('dispatchId')

    if worker_proven_gone(worker, proof, config, env_names):
        info = {
            'dispatchId': dispatch_id,
            'host': host,
            'category': 'freed',
            'role': role,
            'evidence': {
                'status': status,
                'pushed': pushed,
                'released': False,
                'release_unknown': True,
                'proven_gone': True,
            },
        }
        return False, info, False

    if release_unknown:
        info = {
            'dispatchId': dispatch_id,
            'host': host,
            'category': 'retained',
            'role': role,
            'evidence': {'status': status, 'pushed': pushed, 'released': False, 'release_unknown': True}
        }
        return True, info, True

    if worker_freed_by_terminal_exit(worker):
        info = {
            'dispatchId': dispatch_id,
            'host': host,
            'category': 'freed',
            'role': role,
            'evidence': {
                'status': status,
                'pushed': pushed,
                'released': True,
                'liveness': 'exited',
                'terminalState': 'released',
            }
        }
        return False, info, False

    if worker_liveness_verdict(worker) == 'exited':
        holds_seat = worker_exit_still_holds_seat(worker)
        if holds_seat and status in _SETTLED_DISPATCH_STATUSES and not _unpushed_resource(worker):
            # A settled, exited worker holds a seat only for unpushed work, released or not (#1411).
            path = safe_workspace_path(worker_checkout_path(worker))
            holds_seat = bool(path and os.path.isdir(path) and worktree_has_unpushed_commits(path))
        if holds_seat and status in ('dispatched', 'running', 'pending', 'active'):
            info = {
                'dispatchId': dispatch_id,
                'host': host,
                'category': 'retained',
                'role': role,
                'evidence': {
                    'status': status,
                    'pushed': pushed,
                    'released': False,
                    'liveness': 'exited',
                },
            }
            return True, info, False
        if not holds_seat:
            info = {
                'dispatchId': dispatch_id,
                'host': host,
                'category': 'freed',
                'role': role,
                'evidence': {
                    'status': status,
                    'pushed': pushed,
                    'released': False,
                    'liveness': 'exited',
                },
            }
            return False, info, False

    if status in ('dispatched', 'running', 'pending', 'active'):
        category = 'live_child' if is_child else ('live_qa' if is_qa else 'live_builder')
        info = {
            'dispatchId': dispatch_id,
            'host': host,
            'category': 'live',
            'role': 'child' if is_child else ('qa' if is_qa else 'builder'),
            'live_type': category,
            'evidence': {'status': status, 'role': role, 'live': True}
        }
        return True, info, False

    if status == 'completed' and worker_is_settled_remote(worker):
        info = {
            'dispatchId': dispatch_id,
            'host': host,
            'category': 'freed',
            'role': role,
            'evidence': {'status': status, 'pushed': pushed, 'released': False, 'settled_remote': True}
        }
        return False, info, False

    if status == 'completed':
        # A released terminal frees the seat; a worker that pushed nothing (verifier, auditor) has nothing to keep.
        if released:
            info = {
                'dispatchId': dispatch_id,
                'host': host,
                'category': 'freed',
                'role': role,
                'evidence': {'status': status, 'pushed': pushed, 'released': True}
            }
            return False, info, False
        elif (
            not release_unknown_row(worker)
            and not _unpushed_resource(worker)
            and worker_on_local_machine(worker, config, env_names)
            and not worker_retained_resource_live(worker)
        ):
            # Settled local row whose retained resource is not live and nothing unpushed: only a row, not a seat (#1155).
            info = {
                'dispatchId': dispatch_id,
                'host': host,
                'category': 'freed',
                'role': role,
                'evidence': {'status': status, 'pushed': pushed, 'released': False, 'no_seat_evidence': True}
            }
            return False, info, False
        else:
            info = {
                'dispatchId': dispatch_id,
                'host': host,
                'category': 'retained',
                'role': role or 'author',
                'evidence': {'status': status, 'pushed': pushed, 'released': released}
            }
            return True, info, False

    if status == 'released':
        info = {
            'dispatchId': dispatch_id,
            'host': host,
            'category': 'freed',
            'role': role,
            'evidence': {'status': status, 'pushed': pushed, 'released': True}
        }
        return False, info, False

    info = {
        'dispatchId': dispatch_id,
        'host': host,
        'category': 'inactive',
        'role': role,
        'evidence': {'status': status}
    }
    return False, info, False


def list_pages(*command):
    """Yield every page of an orca list command. A page that cannot prove it is the last, or a repeated cursor, raises.

    Current Orca puts nextCursor at the top level and omits it on the last page. Older Orca nested it under page
    with hasMore.
    """
    cursor, seen = None, set()
    while True:
        result = rpc(*command, *(['--cursor', cursor] if cursor else []))
        if not isinstance(result, dict):
            raise OrcaReadError('list page is not an object')
        sub = command[1] if len(command) > 1 else None
        if sub == 'run-list':
            if 'runs' not in result or not isinstance(result['runs'], list):
                raise OrcaReadError('malformed run-list page')
        elif sub == 'worker-list':
            if 'workers' not in result or not isinstance(result['workers'], list):
                raise OrcaReadError('malformed worker-list page')
        yield result
        if 'page' in result:
            page = result['page']
            if not isinstance(page, dict) or 'hasMore' not in page:
                raise OrcaReadError('bad page')
            if page['hasMore'] not in (True, False):
                raise OrcaReadError('bad page')
            cursor = page.get('nextCursor') if page['hasMore'] else None
            if cursor is None and page['hasMore']:
                raise OrcaReadError('bad cursor')
        else:
            cursor = result.get('nextCursor')
        if cursor is None:
            return
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            raise OrcaReadError('bad cursor')
        seen.add(cursor)


def read_full_inbox_bodies():
    """Message id to full body, from one inbox --full read (the concise view cuts bodies at 200 characters)."""
    inbox = rpc('orchestration', 'inbox', '--limit', '5000', '--full')
    if not isinstance(inbox, dict) or not isinstance(inbox.get('messages'), list):
        raise OrcaReadError('malformed full inbox reply')
    return {m.get('id'): str(m.get('body') or '') for m in inbox['messages'] if isinstance(m, dict)}


def read_orca_inventory(config):
    """Read inbox, workers, lead terminals, and pgrep in one pass; validate JSON shapes. Raises OrcaReadError."""
    inbox = rpc('orchestration', 'inbox', '--limit', str(INBOX_LIMIT))
    if not isinstance(inbox, dict) or 'messages' not in inbox or not isinstance(inbox['messages'], list):
        raise OrcaReadError('malformed inbox reply')
    for m in inbox['messages']:
        if not isinstance(m, dict):
            raise OrcaReadError('malformed inbox message element')
    workers = fetch_workers(config)
    for w in workers:
        if not isinstance(w, dict):
            raise OrcaReadError('malformed worker element')
        did = w.get('dispatchId')
        if did is None or (isinstance(did, str) and not did.strip()):
            raise OrcaReadError('worker missing dispatchId')
    alive = {}
    for run in config['runs']:
        try:
            proc = subprocess.run(
                ['pgrep', '-f', run['waiter_pattern']], capture_output=True, timeout=5
            )
        except (subprocess.SubprocessError, OSError) as e:
            raise OrcaReadError('pgrep failed') from e
        alive[run['id']] = proc.returncode == 0
    leads = {}
    for lead in config.get('leads', []):
        handle = lead['terminal']
        try:
            rpc('terminal', 'show', '--terminal', handle)
        except TerminalNotFound:
            leads[handle] = False
            continue
        leads[handle] = True
    return {'messages': inbox['messages'], 'workers': workers, 'alive': alive, 'leads': leads}


def worker_run_id(w):
    """Orca run id from a worker-list row when present (several JSON shapes)."""
    w = w or {}
    for key in ('runId', 'run_id'):
        v = w.get(key)
        if isinstance(v, str) and v.strip():
            return v.strip()
    proj = w.get('projection') or {}
    for key in ('runId', 'run_id', 'run'):
        v = proj.get(key)
        if isinstance(v, str) and v.strip():
            return v.strip()
    resource = w.get('resource') or {}
    for key in ('runId', 'run_id'):
        v = resource.get(key)
        if isinstance(v, str) and v.strip():
            return v.strip()
    scope = w.get('scope') or {}
    v = scope.get('run')
    if isinstance(v, str) and v.strip():
        return v.strip()
    return ''


def default_list_run_id(config):
    """When exactly one run is configured, use it as fallback for rows with no run id (legacy state)."""
    runs = config.get('runs') or []
    if len(runs) == 1:
        rid = runs[0].get('id', '')
        return rid.strip() if isinstance(rid, str) else ''
    return ''


def run_id_for_stall_restart(w, persisted=''):
    """Resolved run id for worker-start: row fields, list pass tag, then persisted fallback."""
    r = worker_run_id(w)
    if r:
        return r
    if isinstance(w, dict):
        tag = w.get('_fleet_watch_list_run')
        if isinstance(tag, str) and tag.strip():
            return tag.strip()
    if isinstance(persisted, str) and persisted.strip():
        return persisted.strip()
    return ''


def task_rows(run_id):
    """Map task id to its task-list --full row for a Run; empty when the task list cannot be read (worker rows then
    carry no title or spec)."""
    try:
        result = rpc('orchestration', 'task-list', '--run', run_id, '--full')
    except Exception:
        return {}
    tasks = result.get('tasks') if isinstance(result, dict) else None
    return {t['id']: t for t in tasks or [] if isinstance(t, dict) and t.get('id')}


def fetch_workers(config):
    """Retrieve and deduplicate workers across runs and pagination.

    worker-list without --run shows only the caller's Run, so without configured runs read every Run.
    Rows that omit run id get _fleet_watch_list_run set from the list pass for stall restarts.
    """
    run_ids = [run['id'] for run in config.get('runs', [])]
    if not run_ids:
        run_ids = [run['id'] for page in list_pages('orchestration', 'run-list') for run in page['runs']]
    workers = []
    for run_id in run_ids:
        workers += run_workers(run_id)
    return deduplicate_workers(workers)


def run_workers(run_id):
    """One Run's worker rows, each joined to its task title and spec."""
    tasks = task_rows(run_id)
    workers = []
    for result in list_pages('orchestration', 'worker-list', '--run', run_id, '--include-remote', '--full'):
        for w in result.get('workers', []):
            task = tasks.get(worker_task_id(w)) if isinstance(w, dict) else None
            title = (task.get('title') or task.get('task_title') or task.get('display_name')) if task else None
            if title:
                w['_task_title'] = title
            if task and isinstance(task.get('spec'), str):
                w['_task_spec'] = task['spec']
            if isinstance(w, dict) and not worker_run_id(w):
                w['_fleet_watch_list_run'] = run_id
            workers.append(w)
    return workers


def sibling_run_workers(config):
    """Worker rows of the other Runs bound to the pass coordinator's terminal (#2359).

    Only the verifier start gate reads them. They never join config['runs'], so counts, digests, stall restarts and
    releases stay on the coordinator Run. Raises when the Run list or a worker list cannot be read."""
    runs = config.get('runs') or []
    own = {run.get('id') for run in runs if isinstance(run, dict)}
    terminals = {run.get('terminal') for run in runs if isinstance(run, dict) and run.get('terminal')}
    if not terminals:
        return []
    workers = []
    for page in list_pages('orchestration', 'run-list', '--full'):
        for run in page.get('runs') or []:
            if isinstance(run, dict) and run.get('id') not in own and run.get('coordinator_handle') in terminals:
                workers += run_workers(run['id'])
    return workers


COORDINATOR_MAX_LOAD_PER_CORE = 0.7
COORDINATOR_MIN_FREE_GB = 4.0


def coordinator_load_per_core():
    """1-minute load average per CPU core on this host (or FLEET_WATCH_TEST_LOAD_PER_CORE override)."""
    override = os.environ.get('FLEET_WATCH_TEST_LOAD_PER_CORE')
    if override is not None and str(override).strip() != '':
        try:
            return float(str(override).strip())
        except ValueError:
            pass
    try:
        load1 = float(os.getloadavg()[0])
        cores = max(1, int(os.cpu_count() or 1))
        return load1 / cores
    except (OSError, ValueError, TypeError, AttributeError):
        return None


def _parse_vm_stat_free_gb(stats):
    if not isinstance(stats, str) or 'Pages free' not in stats:
        return None
    page_match = re.search(r'page size of (\d+) bytes', stats)
    page_size = int(page_match.group(1)) if page_match else 4096
    pages = 0
    matched = False
    for label in ('Pages free', 'Pages inactive', 'Pages speculative'):
        m = re.search(r'^' + label + r':\s+(\d+)', stats, re.M)
        if m:
            pages += int(m.group(1))
            matched = True
    if not matched:
        return None
    return (pages * page_size) / (1024.0 ** 3)


def _parse_meminfo_free_gb(text):
    if not isinstance(text, str):
        return None
    stats = dict(re.findall(r'^(\w+):\s+(\d+)', text, re.M))
    if 'MemAvailable' in stats:
        return int(stats['MemAvailable']) / (1024.0 * 1024.0)
    if 'MemFree' in stats:
        avail_kb = int(stats['MemFree']) + int(stats.get('Buffers', 0)) + int(stats.get('Cached', 0))
        return avail_kb / (1024.0 * 1024.0)
    return None


def coordinator_free_gb(vm_stat_runner=None, meminfo_path='/proc/meminfo'):
    """Free/available memory in GiB via vm_stat (macOS) or /proc/meminfo (Linux), with FLEET_WATCH_TEST_FREE_GB override."""
    override = os.environ.get('FLEET_WATCH_TEST_FREE_GB')
    if override is not None and str(override).strip() != '':
        try:
            return float(str(override).strip())
        except ValueError:
            pass
    if sys.platform == 'darwin':
        try:
            if vm_stat_runner is not None:
                stats = vm_stat_runner()
            elif getattr(subprocess.check_output, '__module__', '') != 'subprocess':
                stats = subprocess.check_output(['vm_stat'], text=True, timeout=5)
            else:
                with subprocess.Popen(
                    ['vm_stat'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
                ) as proc:
                    stats, _ = proc.communicate(timeout=5)
            return _parse_vm_stat_free_gb(stats)
        except Exception:
            return None
    try:
        path = Path(meminfo_path)
        if path.exists():
            return _parse_meminfo_free_gb(path.read_text())
    except Exception:
        pass
    return None


def _is_local_coordinator_host(host, config):
    local_host = (config or {}).get('local_host')
    if host in ('local', None, ''):
        return True
    if isinstance(local_host, str) and local_host.strip() and host == local_host.strip():
        return True
    return False


def _environment_names(call):
    try:
        result = call('environment', 'list')
    except Exception:
        return {}
    envs = result.get('environments') if isinstance(result, dict) else None
    names = {}
    for env in envs or []:
        if not isinstance(env, dict):
            continue
        eid, name = env.get('id'), env.get('name')
        if isinstance(eid, str) and eid and isinstance(name, str) and name.strip():
            names[eid] = name.strip()
    return names


def environment_name_by_id(rpc_call=None):
    """Map an Orca environment id to its name. Empty when the list cannot be read.

    A pass reads the list once. A caller that passes rpc_call always reads again.
    """
    global _ENV_NAMES_CACHE
    cache_on = rpc_call is None and _PASS is not None and _ENV_PASS_ID == id(_PASS)
    if cache_on and _ENV_NAMES_CACHE is not None:
        return _ENV_NAMES_CACHE
    names = _environment_names(rpc if rpc_call is None else rpc_call)
    if cache_on:
        _ENV_NAMES_CACHE = names
    return names


def host_cap_name(raw, config, env_names):
    """host_caps key for a worker-list host id.

    Full rows use an environment id. host_caps is keyed by the environment name.
    """
    if not isinstance(raw, str) or not raw or raw == 'local':
        return 'local'
    config = config or {}
    caps = config.get('host_caps') or {}
    local_host = config.get('local_host')
    if raw in caps or raw == local_host:
        return raw
    mapped = (env_names or {}).get(raw)
    if not isinstance(mapped, str) or not mapped:
        return raw
    if mapped in caps or mapped == local_host:
        return mapped
    folded = {}
    for key in list(caps) + ([local_host] if isinstance(local_host, str) else []):
        if isinstance(key, str):
            folded.setdefault(key.lower(), key)
    return folded.get(mapped.lower(), mapped)


def _hosts_need_env_map(workers, config):
    config = config or {}
    known = set(config.get('host_caps') or {})
    known.update({'local', ''})
    local_host = config.get('local_host')
    if isinstance(local_host, str) and local_host.strip():
        known.add(local_host.strip())
    for worker in workers or []:
        if not isinstance(worker, dict):
            continue
        host_id = projection_host_id(worker)
        if host_id not in known:
            return True
    return False


def _resolve_env_names(workers, config, env_names):
    if env_names is not None:
        return env_names
    if not _hosts_need_env_map(workers, config):
        return {}
    return environment_name_by_id()


def _host_maps_repo(config, host, repo):
    """False when worker_placement.repos exists and this host has no entry for repo.

    No table means the caller still asks Orca. The local host is always mapped.
    A table keyed by the local Orca repo id matches that id as well as owner/name
    and path:<root>.
    """
    placement = _sibling('worker_placement', 'worker-placement.py')
    if not placement.repos_for_env(config or {}):
        return True
    local = (config or {}).get('local_host')
    local = local.strip() if isinstance(local, str) and local.strip() else None
    selectors = [repo]
    root = _issue_scan_repo_root(config, repo)
    if root:
        selectors.append('path:' + root)
    if any(placement.host_has_repo_mapping(config, host, local, sel) for sel in selectors):
        return True
    local_id = default_local_repo_id(repo)
    if not isinstance(local_id, str) or not local_id.strip():
        return False
    return placement.host_has_repo_mapping(config, host, local, 'id:' + local_id.strip())


def _overflow_host_ok(config, host, repo, lookup):
    """True when this host may take overflow for repo. No repo means no filter."""
    if not repo:
        return True
    placement = _sibling('worker_placement', 'worker-placement.py')
    if placement.repos_for_env(config or {}):
        return _host_maps_repo(config, host, repo)
    owner = repo
    if repo.startswith('path:'):
        owner = github_repo_from_origin(repo[5:]) or ''
    elif repo.startswith('id:'):
        owner = ''
    if not owner or '/' not in owner:
        return False
    if lookup is None:
        lookup = default_repo_id_lookup
    try:
        return bool(lookup(host, owner))
    except Exception:
        return False


def _first_admitted_overflow_host(host, config, workers, env_names=None, repo=None, repo_lookup=None):
    local_host = (config or {}).get('local_host')
    local_names = {'local', host}
    if isinstance(local_host, str) and local_host.strip():
        local_names.add(local_host.strip())
    for candidate in ((config or {}).get('host_caps') or {}):
        if candidate in local_names:
            continue
        if not _overflow_host_ok(config, candidate, repo, repo_lookup):
            continue
        remote_receipt = admit(candidate, config, workers=workers, env_names=env_names if env_names is not None else {})
        if remote_receipt.get('admitted'):
            return candidate
    return None


def admit(host, config, workers=None, env_names=None, repo=None, repo_lookup=None, released_ids=None):
    """Evaluate host admission under its configured cap.
    Returns an admission receipt dict. Missing/failed remote inventory and release_unknown never authorize a start.
    """
    config = config or {}
    host_caps = config.get('host_caps') or {}
    local_host = config.get('local_host')
    is_local = _is_local_coordinator_host(host, config)
    if host in host_caps:
        cap = host_caps[host]
    elif is_local and isinstance(local_host, str) and local_host in host_caps:
        cap = host_caps[local_host]
    else:
        cap = host_caps.get('local', 4) if is_local else host_caps.get(host, 4)

    load_per_core = coordinator_load_per_core() if is_local else None
    free_gb = coordinator_free_gb() if is_local else None
    load_breached = is_local and load_per_core is not None and load_per_core >= COORDINATOR_MAX_LOAD_PER_CORE
    mem_breached = is_local and free_gb is not None and free_gb < COORDINATOR_MIN_FREE_GB

    if workers is None:
        test_override = (
            os.environ.get('FLEET_WATCH_TEST_LOAD_PER_CORE') is not None
            or os.environ.get('FLEET_WATCH_TEST_FREE_GB') is not None
            or os.environ.get('USAGE_GATE_ORCA') == 'false'
        )
        rpc_mocked = getattr(rpc, '__module__', '') != __name__ or 'ORCA_CLI_COMMAND' in os.environ
        if is_local and test_override and not rpc_mocked:
            workers = []
        else:
            try:
                workers = fetch_workers(config)
            except Exception as e:
                if load_breached or mem_breached or (is_local and test_override):
                    workers = []
                else:
                    return {
                        'ok': False,
                        'admitted': False,
                        'host': host,
                        'cap': cap,
                        'occupied': None,
                        'live_count': 0,
                        'retained_count': 0,
                        'resources': [],
                        'overflow_host': None,
                        'reason': 'missing or failed remote inventory: %s' % str(e),
                        'receipt': {
                            'host': host,
                            'admitted': False,
                            'status': 'rejected',
                            'error': 'missing or failed remote inventory'
                        }
                    }

    deduped = deduplicate_workers(workers)
    for w in deduped:
        if released_ids and isinstance(w, dict) and w.get('dispatchId') in released_ids:
            _mark_worker_released(w)
    env_names = _resolve_env_names(deduped, config, env_names)
    proof = build_gone_proof(deduped, config, env_names)
    host_resources = []
    has_any_release_unknown = False
    live_count = 0
    retained_count = 0
    local_names = {'local', host}
    if is_local and isinstance(local_host, str) and local_host.strip():
        local_names.add(local_host.strip())

    for w in deduped:
        occupies, info, release_unk = classify_worker(w, proof, config, env_names)
        if release_unk:
            has_any_release_unknown = True
        w_host = host_cap_name(info.get('host'), config, env_names)
        info = dict(info)
        info['host'] = w_host
        matches_host = (w_host in local_names) if is_local else (w_host == host)
        if matches_host and occupies:
            host_resources.append(info)
            if info.get('category') == 'live':
                live_count += 1
            else:
                retained_count += 1

    occupied_count = len(host_resources)

    if load_breached or mem_breached:
        overflow_host = _first_admitted_overflow_host(
            host, config, deduped, env_names, repo, repo_lookup)
        breaches = []
        if load_breached:
            breaches.append('coordinator 1m load per core %.2f >= %.2f' % (load_per_core, COORDINATOR_MAX_LOAD_PER_CORE))
        if mem_breached:
            breaches.append('coordinator free memory %.2f GB < %.1f GB' % (free_gb, COORDINATOR_MIN_FREE_GB))
        breach_text = ' and '.join(breaches)
        if overflow_host:
            reason = '%s; overflow to %s: use script/start-remote-worker.sh --on %s' % (
                breach_text, overflow_host, overflow_host
            )
        elif repo:
            reason = '%s; no remote overflow host has this repo (use script/start-remote-worker.sh --on <host>)' % (
                breach_text,
            )
        else:
            reason = '%s; no remote overflow host has free capacity (use script/start-remote-worker.sh --on <host>)' % (
                breach_text,
            )
        return {
            'ok': True,
            'admitted': False,
            'host': host,
            'cap': cap,
            'occupied': occupied_count,
            'live_count': live_count,
            'retained_count': retained_count,
            'resources': host_resources,
            'overflow_host': overflow_host,
            'load_per_core': load_per_core,
            'free_gb': free_gb,
            'reason': reason,
            'receipt': {
                'host': host,
                'admitted': False,
                'status': 'rejected',
                'cap': cap,
                'occupied': occupied_count,
                'live_count': live_count,
                'retained_count': retained_count,
                'overflow_host': overflow_host,
                'error': reason,
            }
        }

    if has_any_release_unknown:
        return {
            'ok': False,
            'admitted': False,
            'host': host,
            'cap': cap,
            'occupied': occupied_count,
            'live_count': live_count,
            'retained_count': retained_count,
            'resources': host_resources,
            'overflow_host': None,
            'reason': 'release_unknown never authorizes another start',
            'receipt': {
                'host': host,
                'admitted': False,
                'status': 'rejected',
                'error': 'release_unknown never authorizes another start'
            }
        }

    gate_names = sorted(local_names) if is_local else [host]
    gate_lock = next(filter(None, (head_checks_gate_lock(name) for name in gate_names)), None)
    admitted = occupied_count < cap and not gate_lock
    if gate_lock:
        refusal = 'head checks hold the heavy gate on %s (%s)' % (host, gate_lock)
    else:
        refusal = 'host cap exceeded: %s %d/%d (live=%d retained=%d)' % (host, occupied_count, cap, live_count, retained_count)
    overflow_host = None if admitted else (
        _first_admitted_overflow_host(host, config, deduped, env_names, repo, repo_lookup) if is_local else None
    )
    return {
        'ok': True,
        'admitted': admitted,
        'host': host,
        'cap': cap,
        'occupied': occupied_count,
        'live_count': live_count,
        'retained_count': retained_count,
        'resources': host_resources,
        'overflow_host': overflow_host,
        'reason': 'admitted' if admitted else refusal,
        'receipt': {
            'host': host,
            'admitted': admitted,
            'status': 'admitted' if admitted else 'rejected',
            'cap': cap,
            'occupied': occupied_count,
            'live_count': live_count,
            'retained_count': retained_count,
            'overflow_host': overflow_host,
        }
    }


def worker_failure_is_quiet(worker):
    """A failed dispatch that is already released or settled is not a new alert.

    A worker someone stopped is not a failure to report: a remote server record has no release fields, only
    workerState stopped with dispatchStatus failed (a signed out antigravity start undoes itself that way, #1832)."""
    if worker_terminal_released(worker) or (worker.get('workerState') or worker.get('state')) == 'stopped':
        return True
    stage = (worker.get('projection') or {}).get('stage')
    detail = stage.get('detail') if isinstance(stage, dict) else ''
    if detail == 'settled' or worker.get('stage') == 'settled':
        return True
    if worker_liveness_verdict(worker) == 'settled':
        return True
    outcome = (worker.get('projection') or {}).get('outcome') or worker.get('outcome')
    return outcome == 'settled'


def alerts(config, state, now, messages, workers, waiter_alive, lead_alive=None):
    notices = []
    counts = {}
    held = {}
    # The first pass only records the failures that already exist.
    baseline = 'failed' not in state
    state.setdefault('failed', [])
    for worker in workers:
        status = worker.get('dispatchStatus')
        dispatch = worker['dispatchId']
        retried = any(w.get('taskId') == worker.get('taskId') and w.get('dispatchStatus') != 'failed' for w in workers) if worker.get('taskId') else False
        if status == 'failed' and not retried and dispatch not in state['failed']:
            if not baseline and not worker_failure_is_quiet(worker):
                notices.append(Urgent('failed dispatch ' + dispatch + '; inspect worker-show and provider capacity'))
            state['failed'].append(dispatch)
            stall_cfg = config.get('worker_stall') or {}
            fixed = stall_cfg.get('label_repo')
            if isinstance(fixed, str) and fixed.strip():
                fixed = fixed.strip()
            elif stall_cfg.get('from_system'):
                fixed = repo_for_worker(worker, config) or ''
            else:
                fixed = ''
            pr_num = worker_pr_number(worker)
            if fixed and pr_num:
                state.setdefault('failed_refs', {})[dispatch] = {'repo': fixed, 'pr': pr_num}

    deduped = deduplicate_workers(workers)
    proof = build_gone_proof(deduped, config, {})
    for worker in deduped:
        occupies, info, _ = classify_worker(worker, proof, config, {})
        if occupies:
            host = info['host']
            counts[host] = counts.get(host, 0) + 1
            kind = 'live' if info.get('category') == 'live' else 'retained'
            held.setdefault(host, {'live': 0, 'retained': 0})[kind] += 1

    for host, cap in config.get('host_caps', {}).items():
        if counts.get(host, 0) > cap:
            split = held.get(host, {})
            notices.append(Urgent('host cap exceeded: %s %d/%d live=%d retained=%d (includes child dispatches)' % (
                host, counts[host], cap, split.get('live', 0), split.get('retained', 0))))
    # A lead pane can vanish (terminal_not_found) while its merges silently stop.
    dead = state.setdefault('dead_leads', [])
    for lead in config.get('leads', []):
        handle = lead['terminal']
        if (lead_alive or {}).get(handle, True):
            if handle in dead:
                dead.remove(handle)
        elif handle not in dead:
            notices.append(Urgent('lead pane gone: %s (%s); restart it or move its PRs to a live lead' % (lead['name'], handle)))
            dead.append(handle)
    for run in config['runs']:
        key = run['id']
        pending = any(m.get('run_id') == key and not m.get('read') for m in messages)
        if waiter_alive[key] or not pending:
            state.pop(key, None)
            continue
        timer = state.setdefault(key, {'since': now, 'alerted': False})
        if now - timer['since'] >= 600 and not timer['alerted']:
            notices.append(Urgent('inbox waiter absent for 10 minutes with unacked deliveries: ' + key))
            timer['alerted'] = True
    return notices


_PR_LIST_FIELDS = (
    'number,state,isDraft,headRefOid,headRefName,baseRefOid,mergeable,mergeStateStatus,'
    'reviewDecision,files,labels,comments,statusCheckRollup,mergeCommit,body,updatedAt,createdAt'
)


def _fetch_pr_list(repo, state, run=None):
    """Recent PRs in one gh call, or None when gh fails."""
    if run is None:
        run = subprocess.run
    command = [
        'gh', 'pr', 'list', '--repo', repo, '--state', state, '--limit', '50',
        '--json', _PR_LIST_FIELDS,
    ]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        return json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def fetch_prs(repo):
    """Recent PRs in every state, for merge and Verdict notices."""
    return _fetch_pr_list(repo, 'all')


def fetch_open_prs(repo):
    """Open PRs, including ones older than the newest closed PRs."""
    return _fetch_pr_list(repo, 'open')


def _is_commit_not_found_422(stdout, stderr):
    """True when `gh api repos/.../commits/SHA/pulls` answered HTTP 422 'No commit found for SHA' (#3241)."""
    text = (stdout or '').strip()
    if text.startswith('{'):
        try:
            body = json.loads(text)
        except ValueError:
            body = None
        if isinstance(body, dict):
            msg = str(body.get('message') or '')
            status = str(body.get('status') or '')
            if 'no commit found for sha' in msg.lower() and (status == '422' or '422' in (stderr or '')):
                return True
    err = (stderr or '').lower()
    return 'no commit found for sha' in err and '422' in err


def fetch_commit_prs(repo, sha, run=None):
    """Pull requests linked to commit `sha` in `repo`, [] when GitHub returns 422 unknown SHA, or None on error (#3241)."""
    if not repo or not isinstance(sha, str) or not _COMMIT_SHA_RE.match(sha.strip()):
        return None
    if run is None:
        run = subprocess.run
    command = ['gh', 'api', 'repos/%s/commits/%s/pulls' % (repo, sha.strip())]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=False)
    except subprocess.CalledProcessError as exc:
        if _is_commit_not_found_422(getattr(exc, 'output', '') or getattr(exc, 'stdout', ''), getattr(exc, 'stderr', '')):
            return []
        return None
    except (subprocess.SubprocessError, OSError):
        return None
    if getattr(output, 'returncode', 1) != 0:
        if _is_commit_not_found_422(getattr(output, 'stdout', ''), getattr(output, 'stderr', '')):
            return []
        return None
    try:
        data = json.loads(getattr(output, 'stdout', '') or '')
    except ValueError:
        return None
    return data if isinstance(data, list) else None


newest_comment_receipt = rs.newest_comment_receipt
_receipt_first_line = rs.receipt_first_line


def newest_checks_kind(comments, head):
    return rs.newest_receipt_kind(comments, 'Checks', head)


def newest_checks_comment(comments, head):
    """Newest Checks receipt comment at head, if any."""
    return newest_comment_receipt(comments, 'Checks', head)


def failing(pr):
    """The newest Checks receipt at this head decides, unless a status check failed after it; otherwise any failed status check."""
    head = pr.get('headRefOid') or ''
    return rs.status_rollup_failure_at_head(pr, head)


_RECEIPT_LINE_RE = re.compile(r'^(?:Verdict|Review): (?:PASS\+NOTES|PASS|FAIL) head=[0-9a-f]{40}\b')


def pr_events(repo, old, prs, now, stuck_seconds):
    """Compare PR data with the last pass. The first pass records and reports nothing."""
    baseline = old is None
    old = old or {}
    merged = list(old.get('merged', []))
    verdicts = list(old.get('verdicts', []))
    stuck = {}
    events = []
    for pr in prs:
        number = pr['number']
        for comment in pr['comments']:
            first = comment['body'].split('\n')[0]
            if (first.startswith('Verdict:') or first.startswith('Review:')) and comment['id'] not in verdicts:
                verdicts.append(comment['id'])
                if not baseline and pr['state'] == 'OPEN' and not _RECEIPT_LINE_RE.match(first):
                    # ship.sh reads only the one line form, so a Verdict in another shape is invisible to it (#1157).
                    events.append(Urgent('malformed %s on %s #%d: first line %r; repost with script/post-verdict.sh' % (
                        first.split(':')[0], repo, number, first[:80])))
                elif not baseline:
                    event = Verdict('%s #%d %s' % (repo, number, first))
                    found = re.search(r'\bauthor=([A-Za-z0-9_-]+)', first)
                    if found:
                        event.author = found.group(1)
                    events.append(event)
        if pr['state'] == 'MERGED' and number not in merged:
            merged.append(number)
            if not baseline:
                events.append('merged %s #%d %s' % (repo, number, (pr.get('mergeCommit') or {}).get('oid')))
        if pr['state'] != 'OPEN' or not failing(pr):
            continue
        timer = old.get('stuck', {}).get(str(number), {})
        if timer.get('head') != pr['headRefOid']:
            timer = {'head': pr['headRefOid'], 'since': now, 'alerted': False}
        timer = dict(timer)
        if now - timer['since'] >= stuck_seconds and not timer['alerted']:
            timer['alerted'] = True
            events.append('stuck %s #%d head %s failing for %d minutes' % (repo, number, pr['headRefOid'], (now - timer['since']) // 60))
        stuck[str(number)] = timer
    return events, {'merged': merged, 'verdicts': verdicts, 'stuck': stuck}


def pr_notices(config, state, now, fetch=None):
    """A repo whose fetch failed keeps its state, so its events arrive on a later pass."""
    if fetch is None:
        fetch = fetch_prs
    watch = config.get('pr_watch')
    if not watch:
        return []
    notices = []
    seen = state.setdefault('pr_watch', {})
    for repo in watch['repos']:
        prs = fetch(repo)
        if prs is None:
            continue
        events, seen[repo] = pr_events(repo, seen.get(repo), prs, now, watch.get('stuck_minutes', 30) * 60)
        notices.extend(events)
    return notices


RUN_WINDOW = 2 * 3600
BACKUP_LIMIT = 30 * 60
BACKUP_STALE_LOG = 10 * 60
HEAVY_GATE_MEDIAN_LIMIT = 2 * 60
HEAVY_GATE_WAIT_MEDIAN_DEFAULT_MAX_AGE_SECONDS = 24 * 3600
WRAP_UP_STALE_LIMIT = 20 * 60
WRAP_UP_STALE_LOG = 10 * 60
STALL_IDLE_LIMIT_DEFAULT = 30 * 60
VERIFIER_REWORK_IDLE_SECONDS = 60 * 60
_AVOID_FAMILIES = {'claude', 'gpt', 'gemini', 'composer', 'grok'}
STALL_RESTART_RECORD_TTL_DEFAULT = 24 * 3600
PASS_FAIL_LIMIT = 4 * 60


def stall_idle_limit_seconds(config):
    """Seconds of terminal silence before stall; config or FLEET_WATCH_STALL_IDLE_SECONDS override default."""
    cfg = (config or {}).get('worker_stall') or {}
    if 'stall_idle_seconds' in cfg:
        try:
            return max(0, int(cfg['stall_idle_seconds']))
        except (TypeError, ValueError):
            pass
    env_raw = os.environ.get('FLEET_WATCH_STALL_IDLE_SECONDS')
    if env_raw is not None and str(env_raw).strip() != '':
        try:
            return max(0, int(env_raw.strip(), 10))
        except ValueError:
            pass
    return STALL_IDLE_LIMIT_DEFAULT


def _remote_server_row(w):
    """True for a remote --include-remote row that carries server metadata and no local terminal/resource."""
    w = w or {}
    server = w.get('server')
    named = isinstance(server, dict) or (isinstance(server, str) and bool(server.strip()))
    # worker-show returns a flat record: server is a string and stage is server_record (#1394).
    return ((named or w.get('stage') == 'server_record')
            and not w.get('projection')
            and not w.get('agentTerminalHandle')
            and not w.get('terminalState')
            and not w.get('resource'))


def projection_host_id(w):
    """Host id from worker-list row: full rows use projection.host object; list view may use host string."""
    w = w or {}
    proj = w.get('projection') or {}
    h = proj.get('host')
    if isinstance(h, dict):
        hid = h.get('id')
        if isinstance(hid, str) and hid:
            return hid
    elif isinstance(h, str) and h:
        return h
    top = w.get('host')
    if isinstance(top, str) and top:
        return top
    if _remote_server_row(w):
        srv = w.get('server') or {}
        if isinstance(srv, str):
            if srv.strip():
                return srv.strip()
            srv = {}
        for key in ('name', 'environmentId', 'id'):
            val = srv.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
    return 'local'

AGENT_STATE_BACKUP_STALE_TITLE = 'agent-state backup has not pushed for 30 minutes'
HEAVY_GATE_MEDIAN_TITLE = 'heavy-gate median wait exceeds 2 minutes on %s'
HEAVY_GATE_STUCK_LIMIT = 10 * 60
HEAVY_GATE_STUCK_TITLE = 'heavy-gate slot %s stuck on %s'

_heavy_gate_module = None


def heavy_gate_module():
    """Load script/heavy-gate.py for slot inspection."""
    global _heavy_gate_module
    if _heavy_gate_module is None:
        path = Path(__file__).resolve().parent / 'heavy-gate.py'
        spec = importlib.util.spec_from_file_location('heavy_gate', path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _heavy_gate_module = mod
    return _heavy_gate_module
WRAP_UP_STALE_TITLE = 'wrap-up last round stale on %s'


def open_fixed_title_issue_exists(repo, title, run=subprocess.run):
    """True if an open issue has the exact title, False if search succeeded with no match, None if search failed."""
    q = '"%s" in:title' % title.replace('\\', '\\\\').replace('"', '\\"')
    try:
        proc = run(
            [
                'gh',
                'issue',
                'list',
                '--repo',
                repo,
                '--state',
                'open',
                '--search',
                q,
                '--json',
                'title',
                '--limit',
                '20',
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if proc.returncode != 0:
            return None
        rows = json.loads(proc.stdout)
        if not isinstance(rows, list):
            return None
        return any(isinstance(row, dict) and row.get('title') == title for row in rows)
    except (subprocess.SubprocessError, OSError, ValueError, TypeError, json.JSONDecodeError):
        return None


def open_backup_issue_exists(repo, title=AGENT_STATE_BACKUP_STALE_TITLE, run=subprocess.run):
    return open_fixed_title_issue_exists(repo, title, run=run)


def heavy_gate_wait_median_max_age_seconds():
    value = (os.environ.get('HEAVY_GATE_WAIT_MEDIAN_MAX_AGE_SECONDS') or '').strip()
    if value:
        try:
            seconds = float(value)
            if math.isfinite(seconds) and seconds > 0:
                return seconds
        except ValueError:
            pass
    return HEAVY_GATE_WAIT_MEDIAN_DEFAULT_MAX_AGE_SECONDS


def wait_log_line_age_seconds(token, now):
    """Seconds since a wait-log timestamp token, or None when unparsable."""
    for fmt in ('%Y-%m-%dT%H:%M:%S%z', '%Y-%m-%dT%H:%M:%SZ'):
        try:
            stamp = datetime.datetime.strptime(token, fmt)
        except ValueError:
            continue
        if stamp.tzinfo is not None:
            return now - stamp.timestamp()
        return now - calendar.timegm(stamp.timetuple())
    return None


def read_heavy_gate_waits(log_path, now=None):
    """Seconds from recent heavy-gate wait log lines, in file order."""
    if now is None:
        now = time.time()
    max_age = heavy_gate_wait_median_max_age_seconds()
    try:
        text = Path(log_path).read_bytes().decode('utf-8', errors='replace')
    except OSError:
        return []
    waits = []
    for line in text.splitlines():
        if not line.strip():
            continue
        token = line.split(None, 1)[0]
        age = wait_log_line_age_seconds(token, now)
        if age is not None and age > max_age:
            continue
        match = re.search(r'\bwait_s=([0-9]+(?:\.[0-9]+)?)', line)
        if not match:
            continue
        try:
            value = float(match.group(1))
        except ValueError:
            continue
        if math.isfinite(value) and value >= 0:
            waits.append(value)
    return waits


def wrap_up_last_line_age_seconds(log_path, now):
    """Age of the last wrap-up-scheduled log line, or None when missing or unparsable."""
    try:
        text = Path(log_path).read_bytes().decode('utf-8', errors='replace')
    except OSError:
        return None
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if not lines:
        return None
    token = lines[-1].split(None, 1)[0]
    for fmt in ('%Y-%m-%dT%H:%M:%S%z', '%Y-%m-%dT%H:%M:%SZ'):
        try:
            stamp = datetime.datetime.strptime(token, fmt)
        except ValueError:
            continue
        if stamp.tzinfo is not None:
            return now - stamp.timestamp()
        return now - calendar.timegm(stamp.timetuple())
    return None


def heavy_gate_stuck_notices(block, state, now, repo, act, issue_exists):
    """Open one issue per held slot after it stays stuck beyond the limit."""
    slot_roots = block.get('slot_roots') or {}
    if not slot_roots or not repo:
        return [], []
    limit = block.get('stuck_limit_seconds', HEAVY_GATE_STUCK_LIMIT)
    mod = heavy_gate_module()
    since = state.setdefault('heavy_gate_stuck_since', {})
    tracked = state.setdefault('heavy_gate_stuck_issues', {})
    notices = []
    log_bits = []
    seen = set()
    for host, root in slot_roots.items():
        try:
            stuck = mod.stuck_slot_names(root)
        except OSError:
            continue
        for slot in stuck:
            key = '%s:%s' % (host, slot)
            seen.add(key)
            log_bits.append('heavy_gate_stuck_%s_%s' % (host, slot))
            first = since.get(key)
            if first is None:
                since[key] = now
                continue
            if now - first < limit:
                continue
            title = HEAVY_GATE_STUCK_TITLE % (slot, host)
            if tracked.get(key):
                continue
            exists = issue_exists(repo, title)
            if exists is None:
                continue
            if exists:
                tracked[key] = True
                continue
            if act(['gh', 'issue', 'create', '--repo', repo, '--title', title,
                    '--body', 'slot %s on host %s held with dead owner; inspect %s/%s'
                    % (slot, host, root, slot)]):
                notices.append('%s, issue not opened' % title)
                continue
            tracked[key] = True
            notices.append(title)
    for key in list(since):
        if key not in seen:
            since.pop(key, None)
            tracked.pop(key, None)
    return notices, log_bits


def heavy_gate_notices(config, state, now, act=None, issue_exists=None):
    """Median wait-log check and held-slot inspection."""
    block = config.get('heavy_gate') or {}
    hosts = block.get('hosts') or {}
    repo = block.get('issue_repo')
    if not repo:
        return [], []
    if act is None:
        act = run_gh
    if issue_exists is None:
        issue_exists = open_fixed_title_issue_exists
    notices = []
    log_bits = []
    if hosts:
        limit = block.get('median_limit_seconds', HEAVY_GATE_MEDIAN_LIMIT)
        tracked = state.setdefault('heavy_gate_issues', {})
        for host, path in hosts.items():
            waits = read_heavy_gate_waits(path, now)
            median = statistics.median(waits) if waits else None
            if median is not None:
                log_bits.append('heavy_gate_median_%s=%.0f' % (host, median))
            if median is None or median <= limit:
                tracked.pop(host, None)
                continue
            log_bits.append('heavy_gate_slow_%s' % host)
            title = HEAVY_GATE_MEDIAN_TITLE % host
            if tracked.get(host):
                continue
            exists = issue_exists(repo, title)
            if exists is None:
                continue
            if exists:
                tracked[host] = True
                continue
            if act(['gh', 'issue', 'create', '--repo', repo, '--title', title,
                    '--body', 'median wait %.0fs on host %s; see %s' % (median, host, path)]):
                notices.append('%s, issue not opened' % title)
                continue
            tracked[host] = True
            notices.append(title)
    stuck_notices, stuck_log = heavy_gate_stuck_notices(block, state, now, repo, act, issue_exists)
    notices.extend(stuck_notices)
    log_bits.extend(stuck_log)
    return notices, log_bits


BOARD_STALE_CHECK_SECONDS = 3600
BOARD_STALE_NOTICES_PER_PASS = 5
_BOARD_WOULD_SET_RE = re.compile(r'^\[dry-run\] would set (?P<path>.+) completed \((?P<why>[^)]*)\) environment=(?P<env>\S+)$')


def board_dry_run_output():
    """Text of `board-done.py --fleet` in its default dry run, or None when it fails."""
    script = Path(__file__).with_name('board-done.py')
    try:
        proc = subprocess.run([sys.executable, str(script), '--fleet'], capture_output=True, text=True, timeout=110, check=False)
    except (subprocess.SubprocessError, OSError):
        return None
    return proc.stdout if proc.returncode == 0 else None


def stale_board_notices(config, state, now, run=None):
    """Report a worktree whose card board-done would move to Done but that still sits there an hour later (#1160).

    Opt in with board_stale_check in the private config. The check runs at most once an hour (board_stale_check_seconds). A card is first seen, then reported once
    when a later check still finds it. At most five are reported per pass.
    """
    if not config.get('board_stale_check'):
        return []
    block = state.setdefault('board_stale', {'checked_at': None, 'seen': {}, 'reported': []})
    interval = config.get('board_stale_check_seconds', BOARD_STALE_CHECK_SECONDS)
    if block['checked_at'] is not None and now - block['checked_at'] < interval:
        return []
    text = (run or board_dry_run_output)()
    if text is None:
        return []
    block['checked_at'] = now
    current = {}
    for line in text.splitlines():
        found = _BOARD_WOULD_SET_RE.match(line.strip())
        if found:
            current['%s\t%s' % (found.group('env'), found.group('path'))] = found.group('why')
    seen = {key: block['seen'].get(key, now) for key in current}
    block['seen'] = seen
    block['reported'] = [key for key in block['reported'] if key in current]
    notices = []
    for key, first in sorted(seen.items(), key=lambda item: item[1]):
        if key in block['reported'] or now - first < interval:
            continue
        if len(notices) == BOARD_STALE_NOTICES_PER_PASS:
            break
        block['reported'].append(key)
        env, path = key.split('\t', 1)
        notices.append('settled worktree still open on the board: %s on %s (%s); wrap-up board-done has not moved it to Done' % (
            path, env, current[key]))
    return notices


FLEET_PULL_LOG_DEFAULT = os.path.expanduser('~/.claude/state/fleet-pull-after-ship.log')


def fleet_pull_after_ship_notices(config, state, now, path=None):
    """Report a fleet-pull that ship.sh ran after a dotfiles merge and that did not update every host (#1173).

    ship.sh appends one block per run: a header 'fleet-pull <utc> pr=<n> sha=<sha> exit=<rc>' then the ok/fail line
    per host (duration_s is optional). Each block is read once (by byte offset); a block with a failed host or a nonzero exit is one notice.
    """
    log = Path(path or os.environ.get('SHIP_FLEET_PULL_LOG') or FLEET_PULL_LOG_DEFAULT)
    try:
        data = log.read_bytes()
    except OSError:
        return []
    block = state.setdefault('fleet_pull_log', {'offset': 0})
    offset = block.get('offset', 0)
    if offset > len(data):
        offset = 0
    block['offset'] = len(data)
    runs = []
    for text in data[offset:].decode('utf-8', 'replace').splitlines():
        header = re.match(r'^fleet-pull \S+ pr=(\S+) sha=(\S+) exit=(\d+)(?: duration_s=(\d+))?$', text)
        if header:
            runs.append({'pr': header.group(1), 'exit': int(header.group(3)), 'duration_s': header.group(4), 'failed': []})
        elif runs and text.startswith('fail '):
            runs[-1]['failed'].append(text[5:].strip())
    notices = []
    for run in runs:
        if run['exit'] == 0 and not run['failed']:
            continue
        why = 'timed out' if run['exit'] == 124 else 'exit %d' % run['exit']
        hosts = '; '.join(run['failed']) if run['failed'] else 'no host line'
        if run['duration_s'] is not None:
            why += ' duration_s=' + run['duration_s']
        notices.append('fleet-pull after the merge of PR %s did not finish clean (%s): %s' % (run['pr'], why, hosts))
    return notices


TEMPLATE_SYNC_STATE_DEFAULT = os.path.expanduser('~/.claude/state/template-sync.json')
TEMPLATE_PIN_LAG = 24 * 3600
TEMPLATE_PATHS = ('templates/agent-team', 'script/agent-team.sh')


def _git_out(cwd, *args):
    try:
        out = subprocess.run(['git', '-C', str(cwd)] + list(args), capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return None
    return (getattr(out, 'stdout', None) or '').strip() if getattr(out, 'returncode', 1) == 0 else None


def template_pin_notices(config, state, now, dotfiles=None, sync_state=None, origin_of=None):
    """Report a project whose .claude/agent-team-pin lags a dotfiles template change by more than 24 h, and a
    pin bump PR template-sync-pr.sh left red or failed (#1247). Each one is reported once per template commit.

    The pin is read from each repo_roots checkout's origin/main; a project without a pin is not on the pinned
    template yet and is skipped. The last template change is the newest dotfiles origin/main commit that touched
    templates/agent-team or script/agent-team.sh.
    """
    dotfiles = dotfiles or os.environ.get('DOTFILES') or str(Path(__file__).resolve().parent.parent)
    origin_of = origin_of or github_repo_from_origin
    seen = state.setdefault('template_pin', {})
    notices = []
    last = _git_out(dotfiles, 'log', '-1', '--format=%H %ct', 'origin/main', '--', *TEMPLATE_PATHS)
    # Without a readable dotfiles history, keep the lag keys so a later pass does not report them again.
    keep = {} if last else {k: v for k, v in seen.items() if k.startswith('lag ')}
    if last:
        change, when = last.split()
        if now - int(when) > TEMPLATE_PIN_LAG:
            for path in iter_repo_root_paths(config.get('repo_roots')):
                pin = _git_out(path, 'show', 'origin/main:.claude/agent-team-pin')
                if not pin:
                    continue
                pin = pin.splitlines()[0].strip()
                if _git_out(dotfiles, 'merge-base', '--is-ancestor', change, pin) is not None:
                    continue
                repo = origin_of(path) or path
                key = 'lag %s %s' % (repo, change)
                keep[key] = seen.get(key, now)
                if key not in seen:
                    notices.append('%s: .claude/agent-team-pin %s lags the dotfiles template change %s by more than 24 h; '
                                   'run script/template-sync-pr.sh or land its bump PR' % (repo, pin[:12], change[:12]))
    try:
        synced = json.loads(Path(sync_state or os.environ.get('TEMPLATE_SYNC_STATE') or TEMPLATE_SYNC_STATE_DEFAULT).read_text())
    except (OSError, ValueError):
        synced = {}
    for repo, entry in sorted(synced.items()) if isinstance(synced, dict) else []:
        if not isinstance(entry, dict) or entry.get('state') not in ('red', 'failed'):
            continue
        key = '%s %s %s' % (entry['state'], repo, entry.get('sha'))
        keep[key] = seen.get(key, now)
        if key not in seen:
            pr = ' PR #%s' % entry['pr'] if entry.get('pr') else ''
            notices.append('%s: template bump%s for dotfiles %s is %s; fix it, then rerun script/template-sync-pr.sh' % (
                repo, pr, str(entry.get('sha'))[:12], entry['state']))
    state['template_pin'] = keep
    return notices


TEMPLATE_SYNC_RETRY = 6 * 3600
TEMPLATE_SYNC_CLEAN_RECHECK = 1800
TEMPLATE_SYNC_LOG_DEFAULT = os.path.expanduser('~/.claude/state/template-sync-reconcile.log')


def _default_template_check(path, dotfiles):
    """True when agent-team.sh check finds drift in the project's origin/main (read-only, project rules only).

    A bump PR merged on GitHub does not move the checkout on disk, so the check runs on a throwaway worktree of origin/main.
    """
    script = os.path.join(dotfiles, 'script', 'agent-team.sh')
    tmp = tempfile.mkdtemp(prefix='template-check-')
    wt = os.path.join(tmp, 'wt')
    try:
        if _git_out(path, 'worktree', 'add', '-q', '--detach', wt, 'origin/main') is None:
            return False
        proc = subprocess.run(['bash', script, 'check', '--project-only', wt], capture_output=True, text=True,
                              timeout=120, env=dict(os.environ, DOTFILES=dotfiles))
        return proc.returncode != 0
    except (OSError, subprocess.SubprocessError):
        return False
    finally:
        _git_out(path, 'worktree', 'remove', '--force', wt)
        shutil.rmtree(tmp, ignore_errors=True)


def _default_template_launch(path, verdict_from, dotfiles):
    """Start template-sync-pr.sh for one project, detached; its output goes to the reconcile log."""
    script = os.path.join(dotfiles, 'script', 'template-sync-pr.sh')
    log = os.environ.get('TEMPLATE_SYNC_RECONCILE_LOG') or TEMPLATE_SYNC_LOG_DEFAULT
    os.makedirs(os.path.dirname(os.path.abspath(log)), exist_ok=True)
    with open(log, 'ab') as fh:
        subprocess.Popen(['bash', script, '--verdict-from', verdict_from, '--project', path],
                         stdout=fh, stderr=fh, stdin=subprocess.DEVNULL, start_new_session=True)


def template_sync_reconcile(config, state, now, dotfiles=None, check=None, launch=None, origin_of=None):
    """Open the bump PR for a project that drifted from the dotfiles template (#1329).

    ship.sh starts template-sync-pr.sh once after a template merge. A failed or skipped run, or a merge outside
    ship.sh, leaves the project drifted for good. Each pass checks every pinned repo_roots checkout with
    agent-team.sh check and, on drift, starts template-sync-pr.sh for that project alone. It reuses the open PR,
    and a project is tried again only after a new template commit on dotfiles origin/main or TEMPLATE_SYNC_RETRY seconds.
    Returns notices for a launch that failed.
    """
    dotfiles = dotfiles or os.environ.get('DOTFILES') or str(Path(__file__).resolve().parent.parent)
    origin_of = origin_of or github_repo_from_origin
    check = check or (lambda path: _default_template_check(path, dotfiles))
    launch = launch or (lambda path, verdict_from: _default_template_launch(path, verdict_from, dotfiles))
    tried = state.setdefault('template_sync_run', {})
    clean = state.setdefault('template_sync_clean', {})
    last = _git_out(dotfiles, 'log', '-1', '--format=%H %s', 'origin/main', '--', *TEMPLATE_PATHS)
    head, _, subject = (last or '').partition(' ')
    found = re.search(r'\(#(\d+)\)\s*$', subject)
    home = origin_of(dotfiles)
    if not (found and head and home):
        return []
    verdict_from = '%s#%s' % (home, found.group(1))
    notices = []
    for path in iter_repo_root_paths(config.get('repo_roots')):
        repo = origin_of(path) or path
        if repo == home or not _git_out(path, 'show', 'origin/main:.claude/agent-team-pin'):
            continue
        entry = tried.get(repo) or {}
        if entry.get('sha') == head and now - entry.get('at', 0) < TEMPLATE_SYNC_RETRY:
            continue
        # A clean check is trusted for TEMPLATE_SYNC_CLEAN_RECHECK seconds at the same template commit (#1820).
        seen_clean = clean.get(repo) or {}
        if seen_clean.get('sha') == head and now - seen_clean.get('at', 0) < TEMPLATE_SYNC_CLEAN_RECHECK:
            continue
        if not check(path):
            tried.pop(repo, None)
            clean[repo] = {'sha': head, 'at': now}
            continue
        clean.pop(repo, None)
        try:
            launch(path, verdict_from)
        except (OSError, subprocess.SubprocessError) as error:
            notices.append('%s: could not start template-sync-pr.sh for the drifted team template: %s' % (repo, error))
            continue
        tried[repo] = {'sha': head, 'at': now}
    return notices


CHANGELOG_FRAGMENT_WARN = 50


def changelog_fragment_notices(config, state, origin_of=None):
    """One notice per repo whose changelog.d holds more than the limit of uncompiled fragments (#1161).

    It repeats only when the count doubles since the last notice; a count back under the limit resets it.
    """
    limit = config.get('changelog_fragment_warn', CHANGELOG_FRAGMENT_WARN)
    tracked = state.setdefault('changelog_fragments', {})
    origin_of = origin_of or github_repo_from_origin
    notices = []
    for path in iter_repo_root_paths(config.get('repo_roots')):
        repo = origin_of(path) or path
        try:
            count = sum(1 for f in Path(path, 'changelog.d').glob('*.md') if f.name.lower() != 'readme.md')
        except OSError:
            continue
        if count <= limit:
            tracked.pop(repo, None)
            continue
        last = tracked.get(repo)
        if last and count < 2 * last:
            continue
        tracked[repo] = count
        notices.append('%s: changelog.d holds %d uncompiled fragments (limit %d); compile them before the next deploy' % (
            repo, count, limit))
    return notices


STALE_WORKTREE_EVERY = 1800


def stale_worktree_notices(config, state=None, now=None, run=None):
    """One notice per stale worktree in each repo_roots checkout on this host (#1188), from check-stale-worktrees.sh.

    The check takes 6 to 9 s per checkout, so with `state` it runs once per STALE_WORKTREE_EVERY seconds (#1820)."""
    if state is not None:
        now = time.time() if now is None else now
        last = state.get('stale_worktree_at')
        if last is not None and now - float(last) < STALE_WORKTREE_EVERY:
            return []
        state['stale_worktree_at'] = now
    run = run or subprocess.run
    script = str(Path(__file__).with_name('check-stale-worktrees.sh'))
    notices = []
    for path in iter_repo_root_paths(config.get('repo_roots')):
        if not os.path.isdir(path):
            continue
        try:
            result = run(['bash', script, path], capture_output=True, text=True, timeout=120)
        except (OSError, subprocess.SubprocessError):
            continue
        if result.returncode != 1:
            continue
        for line in result.stdout.splitlines():
            if line.strip():
                notices.append('%s: stale worktree %s; remove it with worker-release or git worktree remove' % (
                    os.path.basename(path.rstrip('/')) or path, line.strip()))
    return notices


REAP_ORPHAN_SCRIPT = Path(__file__).with_name('reap-orphan-tests.sh')
REAP_ORPHAN_REMOTE = 'bash "$HOME/dotfiles/script/reap-orphan-tests.sh" || echo "reap-orphan-tests failed"'


PROBE_END_LINE = 'PROBE-END'
PROBE_POLL_SECONDS = 2
PROBE_DEADLINE_SECONDS = 60


def _probe_output_until_end(rpc_call, host, handle, deadline=PROBE_DEADLINE_SECONDS):
    """Poll the probe terminal until its end line shows up, then return the read (#2078).

    A remote terminal made with --command keeps its shell open after the command ends, so its status stays
    `running` and `terminal wait --for exit` never returns (and rpc() caps that wait at 15 s, which raised and
    marked the host unread). The probe therefore prints PROBE_END_LINE last, and this polls the output for it."""
    deadline = time.monotonic() + deadline
    while True:
        read = rpc_call('terminal', 'read', '--environment', host, '--terminal', handle, '--limit', '200')
        tail = ((read or {}).get('terminal') or {}).get('tail') or []
        if any(str(line).strip() == PROBE_END_LINE for line in tail) or time.monotonic() >= deadline:
            return read
        time.sleep(PROBE_POLL_SECONDS)


def reap_orphan_remote_lines(rpc_call, host, command=REAP_ORPHAN_REMOTE, deadline=PROBE_DEADLINE_SECONDS):
    """Run reap-orphan-tests.sh (or another probe command) on a remote host the way start-remote-worker.sh runs a probe: a terminal there."""
    worktrees = (rpc_call('worktree', 'list', '--environment', host) or {}).get('worktrees') or []
    rows = [r for r in worktrees if isinstance(r, dict) and r.get('path') and not r.get('isArchived')]
    rows.sort(key=lambda r: not r.get('isMainWorktree'))
    if not rows:
        return []
    created = rpc_call('terminal', 'create', '--environment', host, '--worktree', 'path:%s' % rows[0]['path'],
                       '--command', '%s; echo %s' % (command, PROBE_END_LINE))
    handle = ((created or {}).get('terminal') or {}).get('handle')
    if not handle:
        return []
    try:
        read = _probe_output_until_end(rpc_call, host, handle, deadline)
    finally:
        close_worker_terminal(rpc_call, handle, host)
    return [str(line) for line in ((read or {}).get('terminal') or {}).get('tail') or []]


def orphan_reaper_notices(config, rpc_call=None, run=None):
    """Run reap-orphan-tests.sh on this host and on every other host_caps host; one notice per kill line (#1954).

    Runs only when the private config has an "orphan_reaper" block that is not {"enabled": false}, so a test config or a
    host that opted out kills nothing. A host that cannot be reached is skipped: the next pass runs it again."""
    block = config.get('orphan_reaper')
    if not isinstance(block, dict) or block.get('enabled') is False:
        return []
    rpc_call = rpc_call or rpc
    run = run or subprocess.run
    local_host = (config.get('local_host') or '').strip() or 'local'
    hosts = [(local_host, None)] + [(h, h) for h in (config.get('host_caps') or {}) if h != local_host]
    notices = []
    for name, remote in hosts:
        try:
            if remote is None:
                result = run(['bash', str(REAP_ORPHAN_SCRIPT)], capture_output=True, text=True, timeout=60)
                lines = (result.stdout or '').splitlines()
            else:
                lines = reap_orphan_remote_lines(rpc_call, remote)
        except (OSError, subprocess.SubprocessError, OrcaReadError, TerminalNotFound):
            continue
        for line in lines:
            line = line.strip()
            if line.startswith('reaped '):
                notices.append('%s: orphan test runner %s' % (name, line))
            elif line == 'reap-orphan-tests failed':
                notices.append('%s: reap-orphan-tests failed to run' % name)
    return notices


SIM_STALL_SCRIPT = Path(__file__).with_name('sim-stall-list.sh')
SIM_STALL_REMOTE = 'bash "$HOME/dotfiles/script/sim-stall-list.sh"'
SIM_STALL_SECONDS = 15 * 60
SIM_RECORD_RE = re.compile(r'SIM\|(\d+)\|(\d+(?:\.\d+)?)\|(\d+)\|([^|]*)\|(.*?)\|EOR')


def sim_stall_processes(rpc_call, host, run=subprocess.run, remote=SIM_STALL_REMOTE):
    """xcodebuild and build-and-test.sh processes on one host ('' is this one), or None when it cannot be read.
    `remote` is the command a remote host runs; it prints the same records (hung_child_processes)."""
    try:
        if host:
            lines = reap_orphan_remote_lines(rpc_call, host, remote)
        else:
            done = run(['bash', str(SIM_STALL_SCRIPT)], capture_output=True, text=True, timeout=60)
            if done.returncode != 0:
                return None
            lines = (done.stdout or '').splitlines()
    except (OSError, subprocess.SubprocessError, OrcaReadError, TerminalNotFound) + SEND_ERRORS:
        return None
    # A terminal read returns screen rows, so a long record may be wrapped: join the rows, then cut on the markers.
    text = ''.join(str(line) for line in lines)
    if 'SIM-END' not in text:
        return None
    return [{'pid': int(pid), 'cpu': float(cpu), 'age': int(age), 'cwd': cwd, 'command': command}
            for pid, cpu, age, cwd, command in SIM_RECORD_RE.findall(text)]


def _sim_owner(proc, rows):
    """The live worker row whose checkout holds the process's directory or is named in its command."""
    for row in rows:
        path = (worker_checkout_path(row) or str(row.get('_host_workspace') or '').split('::')[-1]).rstrip('/')
        if not path.startswith('/'):
            continue
        if proc['cwd'] == path or proc['cwd'].startswith(path + '/') or (path + '/') in proc['command']:
            return row
    return None


def sim_stall_pass(config, state, now, workers, rpc_call, processes=sim_stall_processes, env_names=None):
    """Report an xcodebuild or build-and-test.sh of a live worker that sat at 0% CPU for 15 minutes (#1970).

    The worker gets one terminal line per process and the coordinator one line per pass. Nothing is stopped or killed.
    This host is always read; a remote host only when the config lists it under sim_stall.hosts."""
    block = config.get('sim_stall') if isinstance(config.get('sim_stall'), dict) else {}
    if block.get('enabled') is False:
        return []
    remote_hosts = {str(h).lower() for h in block.get('hosts') or []}
    by_host = {}
    for row in workers or []:
        if not isinstance(row, dict) or not worker_row_is_live(row):
            continue
        env = row.get('_host') or ''
        if not env and worker_is_remote(row, config):
            env = remote_environment(row)
        if env:
            if env_names is None:
                env_names = environment_name_by_id()
            if host_cap_name(env, config, env_names).lower() not in remote_hosts:
                continue
        by_host.setdefault(env, []).append(row)
    book = state.setdefault('sim_stall', {})
    notices = []
    seen, unread = set(), set()
    for env, rows in by_host.items():
        procs = processes(rpc_call, env)
        if procs is None:
            unread.add(env)
            continue
        for proc in procs:
            owner = _sim_owner(proc, rows)
            if owner is None or proc['cpu'] > 0:
                continue
            key = '%s:%s' % (env, proc['pid'])
            entry = book.get(key)
            # A reused pid is a younger process than the one first seen.
            if not entry or proc['age'] < entry.get('age', 0):
                entry = book[key] = {'since': now}
            entry['age'] = proc['age']
            seen.add(key)
            if proc['age'] < SIM_STALL_SECONDS or now - entry['since'] < SIM_STALL_SECONDS:
                continue
            text = ('PID %d (%s) has been at 0%% CPU for %d minutes, likely stuck on the shared booted simulator. '
                    'Nothing was killed.' % (proc['pid'], proc['command'][:80], int((now - entry['since']) // 60)))
            handle = owner.get('_host_terminal') or worker_terminal_handle(owner)
            if handle and not entry.get('told'):
                try:
                    rpc_call('terminal', 'send', '--terminal', handle, '--text', text, '--enter', *_env_args(env))
                    entry['told'] = True
                    note_remote_typing(state, owner, now)
                except SEND_ERRORS as error:
                    log_send_failed(handle, error)
            notices.append(Urgent('iOS simulator stall, worker %s%s: %s' % (
                owner.get('dispatchId'), ' on %s' % host_cap_name(env, config, env_names) if env else '', text)))
    for key in [k for k in book if k not in seen and k.rsplit(':', 1)[0] not in unread]:
        book.pop(key)
    return notices


MAILBOX_ALERT_TIMEOUT = 60  # a hung mailbox must not push the pass past PASS_HARD_END and the 280 s precheck


def mailbox_alert_pass(config):
    """Run each repo_roots checkout's bin/support-mailbox-alert.py with the status send command (#1976).

    The send type is status: the sender has no Dispatch, so Orca refuses escalation and the alert would resend each tick (#2297).
    The script appends --subject/--body, sends and dedups by mail UID itself, so it is run once and never
    resent here. A checkout without it is skipped. Returns one `mailbox_alert=` log part per script run."""
    runs = config_runs(config)
    run_id = (runs[0].get('id') or '') if runs else ''
    sender = terminal_handle_for_configured_run(config, run_id)
    if not sender:
        return []
    send = shlex.split(os.environ.get('ORCA_CLI_COMMAND', 'orca')) + [
        'orchestration', 'send', '--to', 'run:%s' % run_id, '--run', run_id, '--from', sender, '--type', 'status']
    parts = []
    for path in iter_repo_root_paths(config.get('repo_roots')):
        script = Path(path, 'bin', 'support-mailbox-alert.py')
        if not script.is_file():
            continue
        try:
            result = subprocess.run([sys.executable, str(script), '--'] + send, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, errors='replace', timeout=MAILBOX_ALERT_TIMEOUT)
        except (OSError, subprocess.SubprocessError):
            parts.append('mailbox_alert=unknown')
            continue
        for line in result.stdout.splitlines():
            print('fleet-watch: ' + line)
        parts.append('mailbox_alert=0' if result.returncode == 0 else 'mailbox_alert=unknown')
    return parts


def wrap_up_notices(config, state, now, stamp_age=None, act=None, issue_exists=None):
    """Open one issue per host when the last wrap-up round line is older than the stale limit."""
    block = config.get('wrap_up') or {}
    hosts = block.get('hosts') or {}
    repo = block.get('issue_repo')
    if not hosts or not repo:
        return [], []
    if stamp_age is None:
        stamp_age = wrap_up_last_line_age_seconds
    if act is None:
        act = run_gh
    if issue_exists is None:
        issue_exists = open_fixed_title_issue_exists
    limit = block.get('stale_limit_seconds', WRAP_UP_STALE_LIMIT)
    tracked = state.setdefault('wrap_up_issues', {})
    notices = []
    log_bits = []
    for host, path in hosts.items():
        age = stamp_age(path, now)
        if age is not None:
            log_bits.append('wrap_up_age_%s=%d' % (host, int(age)))
            if age > WRAP_UP_STALE_LOG:
                log_bits.append('wrap_up_stale_%s' % host)
        if age is None or age <= limit:
            tracked.pop(host, None)
            continue
        title = WRAP_UP_STALE_TITLE % host
        if tracked.get(host):
            continue
        exists = issue_exists(repo, title)
        if exists is None:
            continue
        if exists:
            tracked[host] = True
            continue
        if act(['gh', 'issue', 'create', '--repo', repo, '--title', title,
                '--body', 'last wrap-up log line on host %s is %ds old; see %s' % (host, int(age), path)]):
            notices.append('%s, issue not opened' % title)
            continue
        tracked[host] = True
        notices.append(title)
    return notices, log_bits


def fetch_failed_runs(repo):
    """Recent failed runs in one gh call, or None when gh fails."""
    command = ['gh', 'run', 'list', '--repo', repo, '--status', 'failure', '--limit', '30',
               '--json', 'databaseId,workflowName,attempt,headSha,url,createdAt']
    try:
        output = subprocess.run(command, capture_output=True, text=True, timeout=30, check=True)
        return json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def fetch_main_checks_run(repo):
    """Latest finished Checks run on main, {} when there is none, None when gh fails."""
    command = ['gh', 'run', 'list', '--repo', repo, '--workflow', 'Checks', '--branch', 'main',
               '--event', 'push',
               '--status', 'completed', '--limit', '1', '--json', 'databaseId,conclusion,url']
    try:
        output = subprocess.run(command, capture_output=True, text=True, timeout=30, check=True)
        return (json.loads(output.stdout) or [{}])[0]
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


GITHUB_RATE_LIMIT_FLOOR = 500
GITHUB_BUDGET_LOG = '[budget] GitHub core rate_limit < 500: pausing non-essential gh scans.'


def github_rate_limit_remaining(run=subprocess.run):
    """GitHub REST core rate_limit remaining count, or None when gh fails or is unparseable (R13, #3180)."""
    try:
        proc = run(['gh', 'api', 'rate_limit'], capture_output=True, text=True, timeout=15, check=False)
    except (subprocess.SubprocessError, OSError):
        return None
    if getattr(proc, 'returncode', 1) != 0:
        return None
    raw = (getattr(proc, 'stdout', None) or '').strip()
    if not raw:
        return None
    if raw.isdigit():
        return int(raw)
    try:
        data = json.loads(raw)
    except ValueError:
        return None
    if isinstance(data, int) and not isinstance(data, bool):
        return data
    if not isinstance(data, dict):
        return None
    core = (data.get('resources') or {}).get('core') if isinstance(data.get('resources'), dict) else None
    remaining = core.get('remaining') if isinstance(core, dict) else None
    if remaining is None and isinstance(data.get('rate'), dict):
        remaining = data['rate'].get('remaining')
    return remaining if isinstance(remaining, int) and not isinstance(remaining, bool) else None


def github_budget_read_only(remaining):
    """True when core GitHub rate_limit remaining is strictly below GITHUB_RATE_LIMIT_FLOOR (R13, #3180)."""
    return isinstance(remaining, int) and not isinstance(remaining, bool) and remaining < GITHUB_RATE_LIMIT_FLOOR


def record_github_rate_limit(state, now, remaining):
    """Persist the latest core rate_limit reading into fleet-watch state for elon-tick.py (R13, #3180)."""
    if not isinstance(state, dict) or not isinstance(remaining, int) or isinstance(remaining, bool):
        return
    state['github_rate_limit'] = {
        'remaining': remaining,
        'at': now,
        'read_only': github_budget_read_only(remaining),
    }


def run_gh(command):
    try:
        return subprocess.run(command, capture_output=True, timeout=30).returncode
    except (subprocess.SubprocessError, OSError):
        return 1


def fleet_watch_log_path():
    """Return log path; set FLEET_WATCH_LOG_PATH to override the default under HOME."""
    override = (os.environ.get('FLEET_WATCH_LOG_PATH') or '').strip()
    if override:
        return Path(override)
    return Path.home() / '.orca' / 'logs' / 'fleet-watch.log'


def log_fleet_watch(message):
    """Append one line to ~/.orca/logs/fleet-watch.log. Never log terminal screen text."""
    path = fleet_watch_log_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        line = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()) + ' ' + message + '\n'
        with path.open('a', encoding='utf-8') as f:
            f.write(line)
    except OSError:
        pass


METRICS_TAIL_BYTES = 8 * 1024 * 1024
_RECEIPT_FIRST_RE = re.compile(r'^(Review|Verdict): (PASS|FAIL)\b')


def _first_receipts(pr):
    """{'Review': 'PASS'|'FAIL', 'Verdict': ...}: the first receipt of each kind on the PR, in comment order."""
    first = {}
    for comment in pr.get('comments') or []:
        body = (comment.get('body') or '') if isinstance(comment, dict) else ''
        match = _RECEIPT_FIRST_RE.match(body)
        if match and match.group(1) not in first:
            first[match.group(1)] = match.group(2)
    return first


def _rate(passed, total):
    return '%d/%d' % (passed, total) if total else 'n/a'


def hourly_metrics_line(log_lines, merged_prs, hour_start):
    """One `metrics` line for the hour starting at `hour_start` (#1957).

    Pass lines give mean live workers (`live=N`), failed dispatches (`failed=N`) and the dispatch ids that were
    start_unknown or a second live worker on the same `#N|role` title (counted once each per hour). Merged PRs
    in the hour give merged/h, the first Review and first Verdict PASS rates, and the median open to merge hours.
    No dollar usage reading exists, so cost is always n/a."""
    prefix = time.strftime('%Y-%m-%dT%H', time.gmtime(hour_start))
    lives, failed, unknown, dupes = [], 0, set(), set()
    for raw in log_lines:
        if not raw.startswith(prefix) or ' pass ' not in ' ' + raw[21:]:
            continue
        for token in raw[21:].replace(';', ' ').split():
            key, _sep, value = token.partition('=')
            if key == 'live' and value.isdigit():
                lives.append(int(value))
            elif key == 'failed' and value.isdigit():
                failed += int(value)
            elif key == 'start_unknown':
                unknown.update(v for v in value.split(',') if v)
            elif key == 'dup_workers':
                dupes.update(v for v in value.split(',') if v)
    merged, hours, review, verdict = 0, [], [0, 0], [0, 0]
    for pr in merged_prs or []:
        merged_at = _iso_epoch(pr.get('mergedAt'))
        if merged_at is None or not hour_start <= merged_at < hour_start + 3600:
            continue
        merged += 1
        created = _iso_epoch(pr.get('createdAt'))
        if created is not None:
            hours.append((merged_at - created) / 3600.0)
        first = _first_receipts(pr)
        for kind, tally in (('Review', review), ('Verdict', verdict)):
            if kind in first:
                tally[1] += 1
                tally[0] += first[kind] == 'PASS'
    hours.sort()
    if not hours:
        median = 'n/a'
    else:
        mid = len(hours) // 2
        median = '%.1f' % (hours[mid] if len(hours) % 2 else (hours[mid - 1] + hours[mid]) / 2)
    mean_live = '%.1f' % (sum(lives) / float(len(lives))) if lives else 'n/a'
    wasted = len(unknown) + len(dupes) + failed
    return ('metrics hour=%s merged_per_h=%d review_first_pass=%s verdict_first_pass=%s '
            'wasted_starts=%d (start_unknown=%d duplicate=%d failed_dispatch=%d) '
            'median_open_to_merge_h=%s mean_live=%s cost: n/a') % (
        prefix, merged, _rate(*review), _rate(*verdict), wasted, len(unknown), len(dupes), failed, median, mean_live)


def read_log_tail(path=None, limit=METRICS_TAIL_BYTES):
    path = path or fleet_watch_log_path()
    try:
        with open(path, 'rb') as handle:
            handle.seek(0, os.SEEK_END)
            handle.seek(max(0, handle.tell() - limit))
            return handle.read().decode('utf-8', 'replace').splitlines()
    except OSError:
        return []


def fetch_merged_for_metrics(repo, since, run=None):
    """PRs merged since `since` (epoch) with open and merge times and receipts, or [] when gh fails."""
    command = [
        'gh', 'pr', 'list', '--repo', repo, '--state', 'merged', '--limit', '100',
        '--search', 'merged:>=%s' % time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(since)),
        '--json', 'number,createdAt,mergedAt,comments',
    ]
    try:
        out = (run or subprocess.run)(command, capture_output=True, text=True, timeout=30, check=True).stdout
        rows = json.loads(out)
    except (subprocess.SubprocessError, OSError, ValueError):
        return []
    return rows if isinstance(rows, list) else []


def maybe_log_hourly_metrics(config, state, now, fetch=None, log_lines=None):
    """Once per clock hour: log the metrics line for the hour that just ended. Returns the line or None."""
    hour = int(now // 3600) * 3600
    last = state.get('metrics_hour_at')
    if not isinstance(last, (int, float)):
        state['metrics_hour_at'] = hour  # first pass: start counting from this hour
        return None
    if hour <= last:
        return None
    previous = hour - 3600
    rows = []
    for repo in babysit_repos(config):
        rows.extend((fetch or fetch_merged_for_metrics)(repo, previous))
    line = hourly_metrics_line(read_log_tail() if log_lines is None else log_lines, rows, previous)
    log_fleet_watch(line)
    state['metrics_hour_at'] = hour
    return line


def metrics_digest(log_lines, count=12):
    """The last `count` hourly metrics lines, oldest first (wrap-up prints the last 12 hours)."""
    lines = [line for line in log_lines if line[21:].startswith('metrics hour=')]
    return lines[-count:] if count > 0 else []


def pass_waste_parts(workers):
    """`live=N`, plus the dispatch ids that are start_unknown or a second live worker on one `#N|role` title."""
    real = real_live_count()
    parts = ['live=%d' % (active_worker_count(workers) if real is None else real)]
    unknown, seen, dupes = [], set(), []
    for w in workers or []:
        if not isinstance(w, dict):
            continue
        dispatch = str(w.get('dispatchId') or w.get('id') or '')
        if worker_inventory_status(w) == 'start_unknown' and dispatch:
            unknown.append(dispatch)
        if not worker_row_is_live(w):
            continue
        title = next((str(w.get(k) or '') for k in _VERIFIER_TITLE_KEYS if str(w.get(k) or '').startswith('#')), '')
        match = re.match(r'^#\d+\|[a-z][a-z-]*', title)
        if not match:
            continue
        if match.group(0) in seen and dispatch:
            dupes.append(dispatch)
        seen.add(match.group(0))
    if unknown:
        parts.append('start_unknown=%s' % ','.join(sorted(unknown)))
    if dupes:
        parts.append('dup_workers=%s' % ','.join(sorted(dupes)))
    return parts


class PassCounts:
    """One pass: six counters plus a refusal histogram. Zero stays on the line."""

    def __init__(self):
        self.started = 0
        self.refused = 0
        self.parked = 0
        self.failed = 0
        self.sent = 0
        self.send_failed = 0
        self.reasons = {}
        self.phases = []
        self._phase_name = None
        self._phase_started = None
        self.starts = []
        self.worker_starts = 0
        self.host_starts = {}
        self.restarted_dispatches = set()

    def phase(self, name, now=None):
        """Close the running phase and open `name` (None closes only)."""
        now = time.time() if now is None else now
        if self._phase_name is not None:
            self.phases.append((self._phase_name, now - self._phase_started))
        self._phase_name = name
        self._phase_started = now if name is not None else None

    def phases_line(self, now=None):
        """`phases a=1.2,b=0.3`, with the phase still running last, so a killed pass names where it stopped."""
        rows = list(self.phases)
        if self._phase_name is not None:
            now = time.time() if now is None else now
            rows.append((self._phase_name, now - self._phase_started))
        if not rows:
            return ''
        line = 'phases ' + ','.join('%s=%.1f' % (name, seconds) for name, seconds in rows)
        if self.starts:
            line += ' starts=' + ','.join('%.1f' % seconds for seconds in self.starts)
        return line

    def line(self):
        fields = ' '.join('%s=%d' % (name, getattr(self, name)) for name in (
            'started', 'refused', 'parked', 'failed', 'sent', 'send_failed'))
        reasons = ','.join('%s:%d' % (key, self.reasons[key]) for key in sorted(self.reasons))
        return '%s refused_reasons=%s' % (fields, reasons)


_PASS = None
_ENV_PASS_ID = None
_ENV_NAMES_CACHE = None
_LOADS_UNSET = object()
_LOADS_PASS_ID = None
_LOADS_SNAPSHOT = _LOADS_UNSET


def begin_pass_counts():
    """Start a new pass. Counts from the previous pass are dropped."""
    global _PASS, _ENV_PASS_ID, _ENV_NAMES_CACHE, _LOADS_PASS_ID, _LOADS_SNAPSHOT
    _PASS = PassCounts()
    _ENV_PASS_ID = id(_PASS)
    _ENV_NAMES_CACHE = None
    _LOADS_PASS_ID = id(_PASS)
    _LOADS_SNAPSHOT = _LOADS_UNSET
    return _PASS


def set_pass_host_loads(loads):
    """Store the pass's single load-sensor snapshot for every caller in this pass (#3184)."""
    global _LOADS_PASS_ID, _LOADS_SNAPSHOT
    _LOADS_PASS_ID = id(_PASS) if _PASS is not None else None
    _LOADS_SNAPSHOT = loads


def pass_host_loads(host_loads=None):
    """Explicit ``host_loads``, else the current pass snapshot, else None (never reads the real sensor)."""
    if host_loads is not None:
        return host_loads
    if _PASS is not None and _LOADS_PASS_ID == id(_PASS) and _LOADS_SNAPSHOT is not _LOADS_UNSET:
        return _LOADS_SNAPSHOT
    return None


def _host_start_key(host, config=None):
    local = ((config or {}).get('local_host') or '').strip() if isinstance(config, dict) else ''
    name = (host or '').strip()
    if not name or name == 'local':
        return local or 'local'
    return name


def count_host_started(host, config=None):
    """Record one completed start on ``host`` in the current pass so hardware headroom shrinks per start (#3184)."""
    if _PASS is None:
        return
    key = _host_start_key(host, config)
    _PASS.host_starts[key] = _PASS.host_starts.get(key, 0) + 1


def pass_host_started(host, config=None):
    """Completed starts recorded on ``host`` so far in the current pass (#3184)."""
    if _PASS is None:
        return 0
    return _PASS.host_starts.get(_host_start_key(host, config), 0)


def pass_phase(name):
    """Mark the start of a pass phase; the previous phase ends here."""
    if _PASS is not None:
        _PASS.phase(name)


def pass_phases_line():
    return _PASS.phases_line() if _PASS is not None else ''


def log_killed_pass(started, now=None):
    """The wrapper's TERM at its timeout: log the phases so far, so a killed pass names its slow phase."""
    now = time.time() if now is None else now
    phases = pass_phases_line()
    log_fleet_watch('pass killed %.1fs; %s' % (now - started, phases or 'phases none'))


def pass_counts_line():
    counts = _PASS if _PASS is not None else PassCounts()
    return counts.line()


def _pass_note(field):
    if _PASS is not None:
        setattr(_PASS, field, getattr(_PASS, field) + 1)


def count_started():
    _pass_note('started')


def count_worker_started():
    """A start that adds a live worker: counted as started, and against work_order.max_workers this pass (#1957)."""
    count_started()
    if _PASS is not None:
        _PASS.worker_starts += 1


def count_failed():
    _pass_note('failed')


def count_parked():
    _pass_note('parked')


def count_sent():
    _pass_note('sent')


def count_send_failed():
    _pass_note('send_failed')


def reason_token(reason):
    text = re.sub(r'[^a-z0-9]+', '_', str(reason or '').lower()).strip('_')
    return text or 'unknown'


def refusal_token(reason):
    text = str(reason or '').lower()
    if 'usage gate' in text or 'usage_gate' in text:
        return 'usage_gate'
    if 'cap' in text:
        return 'host_cap'
    return reason_token(reason)


ISSUE_CLAIM_LABEL = 'status:進行中'  # worker-startup.sh claim_issue
ISSUE_RESTART_GRACE_SECONDS = 1800  # a started issue restarts only this long after its start (#1811)
# A pending start older than this was left by a killed pass (#2483). Counted from pass start: past PASS_HARD_END plus the 180 s start timeout.
ISSUE_PENDING_STALE_SECONDS = 600


def start_delivered_refusal(reason):
    """'delivered by merged PR #n' when worker-startup refused the issue as already delivered, else None (#1811)."""
    match = re.search(r'already delivered by merged PR ((?:#\d+[ ,]*)+)', str(reason or ''))
    if not match:
        return None
    return 'delivered by merged PR %s' % ' '.join(re.findall(r'#\d+', match.group(1)))


def transient_overlap_refusal(reason):
    """True when a start refusal is transient overlap or live-worker contention (#2742)."""
    text = str(reason or '').lower()
    return 'overlaps other work in flight' in text or 'already has live' in text


def start_gate_refusal(reason):
    """True when worker-startup refused on a gate that says nothing about the brief (#1170 follow-up, #1839, #3239)."""
    text = str(reason or '').lower()
    return ('is ready and not started' in text or transient_overlap_refusal(text)
            or 'cannot read the live task list' in text
            or 'refused: could not read the labels of' in text
            or 'is already checked out' in text)


def pr_branch_checked_out_refusal(reason):
    """True when worker-startup refused --pr because a worktree on that host already holds the branch (#3239)."""
    return 'is already checked out' in str(reason or '').lower()


def _command_for_remote_pr_host(command, repo, candidate):
    """Clone a --pr start command to target remote host ``candidate`` with --repo owner/name (#3239)."""
    cmd = [part for part in command if part != '--local-only']
    if '--repo' in cmd:
        cmd[cmd.index('--repo') + 1] = repo
    if '--on' in cmd:
        cmd[cmd.index('--on') + 1] = candidate
    else:
        cmd += ['--on', candidate]
    return cmd


def count_refused(token):
    if _PASS is None:
        return
    token = reason_token(token)
    _PASS.refused += 1
    _PASS.reasons[token] = _PASS.reasons.get(token, 0) + 1


def one_line_reason(text):
    cleaned = re.sub(r'[\s,;]+', ' ', str(text or '')).strip()
    return cleaned or 'unknown'


def write_automation_summary(text):
    path = (os.environ.get('AUTOMATION_TRACE_SUMMARY_FILE') or '').strip()
    if not path:
        return
    try:
        Path(path).write_text(text + '\n', encoding='utf-8')
    except OSError:
        pass


def finish_pass(message):
    """Append the pass line and give the wrapper the same counts."""
    counts = pass_counts_line()
    line = (message or '').strip()
    if counts not in line:
        line = (line + ' ' + counts).strip() if line else counts
    log_fleet_watch(line)
    write_automation_summary(counts)
    return counts


def _normalize_terminal_time_ms(value):
    """lastOutputAt may be ms since epoch or seconds; return seconds since epoch or None."""
    if value is None:
        return None
    try:
        v = float(value)
    except (TypeError, ValueError):
        return None
    if v == 0:
        return None
    if v > 1e12:  # milliseconds
        return v / 1000.0
    if v > 1e10:  # unlikely stray unit
        return v / 1000.0
    return v


GONE_REMOTE_KEY = '_remote_gone'
ASK_REPLY_SECONDS = 5 * 60
ASK_TYPES = ('question', 'escalation')
INBOX_LIMIT = 5000  # one inbox read; a reply this long may have cut older messages, such as an ask


def _remote_ready_record(w):
    """A remote row with a `ready` state and no local terminal: a server record, whether or not it names `server`."""
    host = w.get('host')
    return ((w.get('state') or w.get('workerState')) == 'ready'
            and (_remote_server_row(w) or (isinstance(host, str) and host not in ('', 'local')
                                           and not (w.get('projection') or w.get('agentTerminalHandle')
                                                    or w.get('terminalState') or w.get('resource')))))


def gone_remote_dispatch_notices(workers, state, rpc_call):
    """Mark remote server-record rows whose dispatch has no terminal on its host, and report each once (#1781).

    Remote rows say `ready` whether the worker is working, idle or gone, and `asOf` is not a heartbeat, so the row
    alone proves nothing. The dispatch's terminal (worker-show) must appear in `terminal list --environment <host>`.
    A host whose list or show cannot be read leaves its rows as they were."""
    candidates = {}
    for w in workers or []:
        if (isinstance(w, dict) and _remote_ready_record(w) and worker_row_is_live(w)
                and w.get('dispatchId')):
            candidates.setdefault(projection_host_id(w), []).append(w)
    reported = state.setdefault('gone_remote', [])
    notices = []
    for host, rows in candidates.items():
        try:
            listed = rpc_call('terminal', 'list', '--environment', host)
        except SEND_ERRORS:
            continue
        times = {t.get('handle'): t.get('lastOutputAt')
                 for t in (listed or {}).get('terminals') or [] if isinstance(t, dict)}
        handles = set(times)
        for w in rows:
            dispatch = w['dispatchId']
            try:
                shown = rpc_call('orchestration', 'worker-show', '--dispatch', dispatch, '--environment', host)
            except SEND_ERRORS:
                continue
            if isinstance(shown, dict) and isinstance(shown.get('worker'), dict):
                shown = shown['worker']
            handle = worker_terminal_handle(shown if isinstance(shown, dict) else {})
            if handle in handles - {''}:
                # The coordinator's row has no terminal and no output time: keep its own host's (#2996).
                w['_host_terminal'], w['_host_last_output'] = handle, times[handle]
                continue
            w[GONE_REMOTE_KEY] = True
            if dispatch not in reported:
                reported.append(dispatch)
                notices.append(Urgent('dead dispatch %s on %s: no terminal on the host; release it with script/release-worker.sh --live %s' % (
                    dispatch, host, dispatch)))
    return notices


def _reply_ids(messages, dispatch, handle):
    targets = {'dispatch:' + dispatch, handle} - {''}
    return {m['id'] for m in messages
            if isinstance(m, dict) and m.get('id') and m.get('to') in targets and m.get('from') != handle
            and m.get('type') not in ASK_TYPES}


def _threaded_reply(messages, ask_id):
    """True when a non-ask message threads to the ask: `orca orchestration reply --id` sends 'Re: Question'
    with its thread id set to the ask id, whatever its recipient handle (#1814)."""
    return any(isinstance(m, dict) and m.get('id') != ask_id and m.get('type') not in ASK_TYPES
               and ask_id in (m.get('threadId'), m.get('thread_id')) for m in messages)


def _settled_dispatch(messages, dispatch, ask_id):
    """True when the asking dispatch sent worker_done after the ask: it finished, so no answer is owed (#2403).
    The inbox lists newest first, so only a worker_done above the ask counts; a done that was bounced before the
    ask does not settle it, and neither does one Orca rejected (any rejection code)."""
    for m in messages:
        if not isinstance(m, dict):
            continue
        if m.get('id') == ask_id:
            return False
        if (m.get('type') == 'worker_done' and isinstance(m.get('payload'), dict)
                and m['payload'].get('dispatchId') == dispatch
                and not m['payload'].get('_orcaLifecycleRejection')
                and not str(m.get('body') or '').startswith('Orca rejected this worker_done')):
            return True
    return False


def read_inbox_reply_threads():
    """Ask id to the senders of non-ask messages threaded to it, from one inbox --full read. The concise inbox the
    pass reads has no thread id, so an `orca orchestration reply --id` answer is only visible here (#2403)."""
    inbox = rpc('orchestration', 'inbox', '--limit', '5000', '--full')
    if not isinstance(inbox, dict) or not isinstance(inbox.get('messages'), list):
        raise OrcaReadError('malformed full inbox reply')
    threads = {}
    for m in inbox['messages']:
        if not isinstance(m, dict) or m.get('type') in ASK_TYPES:
            continue
        thread = m.get('thread_id') or m.get('threadId')
        if thread and thread != m.get('id'):
            threads.setdefault(thread, set()).add(m.get('from_handle') or m.get('from') or '')
    return threads


def answered_asks_path():
    """Ask ids that orca-reply.sh found already answered (answer_conflict, #1838)."""
    return Path(os.environ.get('ORCA_REPLY_ANSWERED_FILE')
                or Path.home() / '.local/state/agent-team/answered-asks.txt')


def read_answered_asks(path=None):
    try:
        text = Path(path or answered_asks_path()).read_text(errors='replace')
    except OSError:
        return set()
    return {line.strip() for line in text.splitlines()[-500:] if line.strip()}


def unanswered_ask_notices(state, now, messages, workers, answered=(), read_threads=None):
    """Urgent notice, once per message, for a question or escalation from a live worker that nothing answered
    within 5 minutes (#1781, #1947).

    Messages carry no timestamp, so the age runs from the pass that first saw the ask. Inbox `handled` only means
    read, so it is no answer (#1947). An ask has an answer when its id is in `answered` (orca-reply.sh got
    answer_conflict) (#1838), when a later
    non-ask message went to the worker's dispatch or terminal (one not already in the inbox when the ask was first
    seen), when any non-ask message has the ask id as its thread id (what `orca orchestration reply --id` sends),
    or when the asking dispatch already sent worker_done. The concise inbox carries no thread id, so before an
    ask is raised `read_threads` (one inbox --full read, at most once a pass) supplies the thread links; a failed
    read means no thread links this pass, and later passes read again while that ask stays open (#2403)."""
    live = {w['dispatchId']: w for w in workers or [] if isinstance(w, dict) and w.get('dispatchId') and worker_row_is_live(w)}
    book = state.setdefault('open_asks', {})
    seen = set()
    notices = []
    threads = None
    read_failed = False
    for m in messages or []:
        if not isinstance(m, dict) or m.get('type') not in ASK_TYPES or not m.get('id'):
            continue
        payload = m.get('payload') if isinstance(m.get('payload'), dict) else {}
        dispatch = payload.get('dispatchId')
        if dispatch not in live:
            continue
        mid = m['id']
        seen.add(mid)
        handle = worker_terminal_handle(live[dispatch]) or m.get('from') or ''
        replies = _reply_ids(messages, dispatch, handle)
        is_new = mid not in book
        row = book.setdefault(mid, {'at': now, 'dispatch': dispatch, 'before': sorted(replies)})
        if is_new:
            row.update(type=m['type'], subject=m.get('subject') or '', asked=m.get('created_at') or utc_stamp(now))
        was_answered = bool(row.get('answered'))
        if (mid in answered or replies - set(row['before']) or _threaded_reply(messages, mid)
                or _settled_dispatch(messages, dispatch, mid)):
            row['answered'] = True
        if (not row.get('answered') and (not row.get('notified') or row.get('threads_unread'))
                and now - row['at'] >= ASK_REPLY_SECONDS and read_threads):
            if threads is None and not read_failed:
                try:
                    threads = read_threads()
                except Exception as error:  # noqa: BLE001  no thread links this pass, never skip the rest
                    print('fleet-watch: thread read skipped: %s' % (repr(error),), file=sys.stderr)
                read_failed = threads is None
            if read_failed:
                row['threads_unread'] = True
            else:
                row.pop('threads_unread', None)
                if threads.get(mid, set()) - {m.get('from') or '', handle}:
                    row['answered'] = True
        asked = row.get('asked') or utc_stamp(row['at'])
        if is_new:
            log_fleet_watch('ask %s %s from %s asked %s%s' % (
                m['type'], mid, dispatch, asked, ' (already answered)' if row.get('answered') else ''))
        elif row.get('answered') and not was_answered:
            line = 'reply to %s %s from %s: asked %s, answer seen %s, waited %d minutes' % (
                m['type'], mid, dispatch, asked, utc_stamp(now), (now - row['at']) // 60)
            log_fleet_watch(line)
            state.setdefault('ask_reply_lines', []).append(line)
        if row.get('answered') or row.get('notified') or now - row['at'] < ASK_REPLY_SECONDS:
            continue
        row['notified'] = True
        notices.append(Urgent('unanswered %s %s from %s for %d minutes (asked %s): %s; reply to it' % (
            m['type'], mid, dispatch, (now - row['at']) // 60, asked, m.get('subject') or '(no subject)')))
    for mid in list(book):
        if mid not in seen:
            book.pop(mid)
    return notices


def take_ask_reply_lines(state):
    """Stamped reply lines unanswered_ask_notices recorded this pass, for the digest; cleared once taken (#1843)."""
    return state.pop('ask_reply_lines', None) or []


def utc_stamp(epoch):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))


def open_work_path(state_path):
    """Open asks and live claims, beside the pass state file, printed by elon-startup.sh (#1843).
    Beside the state file, so a test with a temporary state never writes the coordinator's copy."""
    return Path(os.environ.get('ELON_OPEN_WORK_FILE') or Path(state_path).with_name('elon-open-work.md'))


def write_open_work(state, workers, config, now, path, repo_of=None):
    """Rewrite the open work file from unanswered open_asks rows and live workers with an issue, so a compacted
    coordinator still knows them. An answered ask or an ended worker drops out on the next pass."""
    repo_of = repo_of or (lambda w: repo_for_worker(w, config))
    live = [w for w in workers or [] if isinstance(w, dict) and w.get('dispatchId') and worker_row_is_live(w)]
    live_ids = {w['dispatchId'] for w in live}
    asks = ['- %s %s from %s, asked %s: %s' % (row.get('type') or 'ask', mid, row.get('dispatch'),
                                                row.get('asked') or utc_stamp(row.get('at') or now),
                                                row.get('subject') or '(no subject)')
            for mid, row in sorted((state.get('open_asks') or {}).items())
            if isinstance(row, dict) and not row.get('answered') and row.get('dispatch') in live_ids]
    claims = []
    for w in live:
        number = _worker_issue_number(w)
        if not number:
            continue
        try:
            repo = repo_of(w) or '?'
        except (OSError, subprocess.SubprocessError):
            repo = '?'
        claims.append(('- %s#%s %s %s' % (repo, number, w['dispatchId'], w.get('name') or '')).rstrip())
    text = '# Open asks and live claims (fleet-watch, %s)\n\n## Open asks\n%s\n\n## Live claims\n%s\n' % (
        utc_stamp(now), '\n'.join(asks) or 'none', '\n'.join(sorted(claims)) or 'none')
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    temporary = target.with_name(target.name + '.tmp')
    temporary.write_text(text)
    temporary.replace(target)


def waiting_on_coordinator(state, workers):
    """Dispatch ids of live workers holding an ask nobody answered."""
    live = {w.get('dispatchId') for w in workers or [] if isinstance(w, dict) and worker_row_is_live(w)}
    return {row['dispatch'] for row in (state.get('open_asks') or {}).values()
            if not row.get('answered') and row['dispatch'] in live}


_FINISHED_WORKER_STATES = ('succeeded', 'completed', 'failed', 'cancelled', 'released', 'abandoned', 'stopped')


def worker_row_is_live(w):
    """True when this worker-list row is an in-progress supervised worker (both JSON shapes)."""
    w = w or {}
    if w.get(GONE_REMOTE_KEY):
        return False
    if 'dispatchStatus' in w or 'projection' in w:
        proj = w.get('projection') or {}
        liv = proj.get('liveness') or {}
        ver = liv.get('verdict') if isinstance(liv, dict) else liv
        term_live = w.get('terminalState') in ('active', 'retained') or (
            _remote_server_row(w) and w.get('workerState') in ('ready', 'starting', 'running', 'active')
        )
        return (term_live
                and w.get('dispatchStatus') not in ('completed', 'failed', 'cancelled', 'abandoned')
                and (proj.get('outcome') or 'in_progress') == 'in_progress'
                and ver != 'exited')
    return (w.get('state') not in _FINISHED_WORKER_STATES
            and w.get('stage') != 'released' and w.get('terminalState') != 'released'
            and w.get('liveness') != 'exited')


def holds_pass_terminal(w):
    """True when a fleet_rows row's terminal and worktree stay open this pass. A remote row whose own host says
    it finished (`_state`) does not hold them, though the coordinator's stub can still say ready."""
    if (w or {}).get('_host') and w.get('_state') in _FINISHED_WORKER_STATES:
        return False
    return worker_row_is_live(w)


def _server_as_of_epoch_seconds(w):
    srv = (w or {}).get('server')
    if not isinstance(srv, dict):
        return None
    token = srv.get('asOf')
    if not isinstance(token, str) or not token.strip():
        return None
    age = wait_log_line_age_seconds(token.strip(), 0.0)
    return -age if age is not None else None


def worker_liveness_verdict(w):
    """Orca liveness.verdict when present ('live' means active tool use — not an output stall)."""
    w = w or {}
    proj = w.get('projection') or {}
    liv = proj.get('liveness')
    if isinstance(liv, dict):
        return liv.get('verdict') or liv.get('state')
    if liv:
        return liv
    return w.get('liveness') if isinstance(w.get('liveness'), str) else None


def worker_should_restart_for_terminal_stall(w, now, last_s, stall_limit):
    """True when lastOutputAt staleness should trigger stop/restart for this row (matches local vs remote liveness rule)."""
    if last_s is None:
        return False
    idle = now - last_s
    if idle < stall_limit:
        return False
    if worker_liveness_verdict(w) == 'live':
        return False
    return True


def worker_execution_host_id(w):
    return projection_host_id(w)


def worker_task_id(w):
    w = w or {}
    tid = w.get('taskId')
    if tid:
        return tid
    proj = w.get('projection') or {}
    return proj.get('taskId') or ''


def worker_agent_id(w):
    """Agent id for worker-start, when the row carries one."""
    w = w or {}
    for key in ('agent', 'agentId'):
        a = w.get(key)
        if isinstance(a, str) and a:
            return a
    proj = w.get('projection') or {}
    for key in ('agent', 'agentId'):
        a = proj.get(key)
        if isinstance(a, str) and a:
            return a
    prov = proj.get('provider')
    if isinstance(prov, dict):
        aid = prov.get('id')
        if isinstance(aid, str) and aid:
            return aid
    return ''


def worker_worktree_selector(w):
    """Selector string for --worktree on worker-start (required when using --terminal)."""
    w = w or {}
    resource = w.get('resource') or {}
    ws = w.get('workspace')
    if isinstance(ws, str) and ws:
        return ws
    workspace = (w.get('projection') or {}).get('workspace')
    workspace_id = workspace.get('id') if isinstance(workspace, dict) else None
    wid = resource.get('worktreeId') or w.get('worktreeId') or workspace_id
    if isinstance(wid, str) and wid:
        return wid
    return ''


def worker_branch_name(w):
    """Git branch for gh pr list --head when the row has no PR number."""
    w = w or {}
    for key in ('headRefName', 'branch', 'headBranch'):
        b = w.get(key)
        if isinstance(b, str) and b:
            return b
    proj = w.get('projection') or {}
    for key in ('headRefName', 'branch', 'headBranch'):
        b = proj.get(key)
        if isinstance(b, str) and b:
            return b
    return ''


def terminal_handle_for_configured_run(config, run_id):
    """Sender terminal from config runs[] for this run id, or None when missing or not configured."""
    if not isinstance(run_id, str) or not run_id.strip():
        return None
    needle = run_id.strip()
    for run in config.get('runs') or []:
        if not isinstance(run, dict):
            continue
        rid = run.get('id')
        if not (isinstance(rid, str) and rid.strip() == needle):
            continue
        t = run.get('terminal')
        if isinstance(t, str) and t.strip():
            return t.strip()
        return None
    return None


def worker_stall_restart_start_args(w, old_dispatch_id, run_id, config):
    """Orca worker-start args after a stop; None when the row cannot supply a valid start.

    After worker-stop the previous terminal is closed; do not pass --terminal. Agent and model
    come from the stopped dispatch row or persisted stop record. run_id scopes worker-start to the
    same Run as worker-list (Orca returns task_not_found without --run when the CLI default Run differs).
    Requires a non-empty ``terminal`` on the matching ``runs[]`` row so fleet-watch can pass ``--from``
    when the process has no active sender terminal (cron).
    """
    tid = worker_task_id(w)
    if not tid:
        return None
    wt = worker_worktree_selector(w)
    if not wt:
        return None
    agent = worker_agent_id(w)
    model = worker_model_id(w)
    if not agent or stall_restart_agy_unusable(w, config):
        return None
    rid = run_id_for_stall_restart(w, run_id)
    if not rid:
        return None
    term_from = terminal_handle_for_configured_run(config or {}, rid)
    if term_from is None:
        return None
    args = [
        'bash', _issue_scan_startup_script(config or {}), '--run', rid, '--task', tid,
        '--retry-of', old_dispatch_id, '--worktree', wt, '--agent', agent,
        '--from', term_from,
    ]
    if model:
        args.extend(['--model', model])
    return args


def stall_restart_agy_unusable(w, config):
    """True when an antigravity row's host is signed out of agy, so a restart there would fail (#1966)."""
    host = host_cap_name((w or {}).get('_host') or remote_environment(w), config, None)
    return not _agy_signin().usable(worker_agent_id(w), host, config or {})


def worker_model_id(w):
    w = w or {}
    prov = (w.get('projection') or {}).get('provider')
    if isinstance(prov, dict):
        m = prov.get('model')
        if isinstance(m, str) and m:
            return m
    return ''


def resolve_pr_number_for_worker(w, label_repo, act, branch_hint=''):
    """PR number from the row, or gh pr list --head from the branch.

    Returns (pr_number_or_None, status):
    - ``ok`` — a PR number was found (from the row or from gh).
    - ``lookup_failed`` — gh could not be run or its output was not reliable (retry next pass).
    - ``no_pr`` — lookup succeeded but there is no matching PR for that head (fallback issue).
    """
    n = worker_pr_number(w)
    if n:
        return (n, 'ok')
    branch = worker_branch_name(w) or branch_hint
    if not branch or not label_repo:
        return (None, 'no_pr')
    command = ['gh', 'pr', 'list', '--repo', label_repo, '--head', branch, '--state', 'all', '--limit', '1', '--json', 'number']
    try:
        out = subprocess.run(command, capture_output=True, text=True, timeout=30, check=True)
    except (subprocess.SubprocessError, OSError):
        return (None, 'lookup_failed')
    try:
        data = json.loads(out.stdout)
    except (ValueError, TypeError):
        return (None, 'lookup_failed')
    if not isinstance(data, list):
        return (None, 'lookup_failed')
    if not data:
        return (None, 'no_pr')
    first = data[0]
    if not isinstance(first, dict):
        return (None, 'lookup_failed')
    num = first.get('number')
    if isinstance(num, int) and num > 0:
        return (num, 'ok')
    return (None, 'no_pr')


def worker_terminal_handle(w):
    w = w or {}
    t = w.get('terminal')
    if isinstance(t, str) and t:
        return t
    return w.get('agentTerminalHandle') or ''


def worker_pr_number(w):
    """Optional GitHub PR number from a worker-list row for labeling."""
    w = w or {}
    for key in ('githubPullRequestNumber', 'pullRequestNumber', 'prNumber'):
        n = w.get(key)
        if isinstance(n, int) and n > 0:
            return n
        if isinstance(n, str) and n.strip().isdigit():
            v = int(n.strip(), 10)
            if v > 0:
                return v
    proj = w.get('projection') or {}
    for key in ('githubPullRequestNumber', 'pullRequestNumber', 'prNumber', 'number'):
        n = proj.get(key)
        if isinstance(n, int) and n > 0:
            return n
        if isinstance(n, str) and n.strip().isdigit():
            v = int(n.strip(), 10)
            if v > 0:
                return v
    return None


def _git_branch_short_from_ref(ref):
    """refs/heads/foo -> foo, or '' when missing or not a local branch ref."""
    if not isinstance(ref, str) or not ref.startswith('refs/heads/'):
        return ''
    return ref[len('refs/heads/'):]


def terminal_last_output_map(result):
    """Map terminal handle -> lastOutputAt from terminal list result dict."""
    terminals = (result or {}).get('terminals') or []
    out = {}
    for t in terminals:
        h = t.get('handle')
        if h:
            out[h] = t.get('lastOutputAt')
    return out


NUDGE_ECHO_SECONDS = 90  # output this soon after a line fleet-watch typed is that line, not the worker resuming


def remote_own_output(state, w):
    """A remote worker's own last terminal output in epoch seconds, or None when it is unknown (#2996).

    A line fleet-watch types into the terminal moves the output time its host reports. Output up to
    NUDGE_ECHO_SECONDS after such a line (note_remote_typing) is the line itself, so the time from before it
    stands. Later output is the worker's own."""
    last_s = _normalize_terminal_time_ms(w.get('_host_last_output'))
    typed = (state.get('remote_typed') or {}).get(w.get('dispatchId'))
    if last_s is None or not typed or last_s > typed['at'] + NUDGE_ECHO_SECONDS:
        return last_s
    return typed['before']


def note_remote_typing(state, w, now):
    """Record that fleet-watch typed a line into a remote worker's terminal, for remote_own_output.

    Nothing is recorded for a local row, or while the output time is unknown: there is no earlier time to keep."""
    before = remote_own_output(state, w)
    if before is not None:
        state.setdefault('remote_typed', {})[w['dispatchId']] = {'at': now, 'before': before}


def worker_output_clock(w, term_times, state):
    """(terminal handle, last terminal output in epoch seconds or None) for one pass row (#2996).

    A worker on another host has no terminal in the coordinator's row, so its handle and output time are the ones
    its own host listed (`_host_terminal`, `_host_last_output`, kept by gone_remote_dispatch_notices). That handle
    belongs to its host: a send to it takes `--environment`. Its output time is its own output
    (remote_own_output), so no pass reads a line fleet-watch typed there as the worker resuming. None is an
    unknown output time (the host was not read, or the terminal has printed nothing yet); a caller never reads it
    as silence."""
    w = w or {}
    handle = w.get('_host_terminal') or worker_terminal_handle(w)
    if '_host_last_output' in w:
        return handle, remote_own_output(state, w)
    return handle, _normalize_terminal_time_ms((term_times or {}).get(handle)) if handle else None


def terminal_branch_map(result):
    """Map terminal handle -> short branch name (from refs/heads/...) for gh pr list --head."""
    terminals = (result or {}).get('terminals') or []
    out = {}
    for t in terminals:
        h = t.get('handle')
        if h:
            b = _git_branch_short_from_ref(t.get('branch') or '')
            if b:
                out[h] = b
    return out


_TERMINAL_ISSUE_TITLE_RE = re.compile(r'^#(\d+)\|')


def terminal_title_set(result):
    """Set of live terminal titles from `terminal list --json`."""
    terminals = (result or {}).get('terminals') or []
    out = set()
    for t in terminals:
        if not isinstance(t, dict):
            continue
        title = str(t.get('title') or '').strip()
        if title:
            out.add(title)
    return out


TERMINAL_TITLES_CACHE_SECONDS = 3600


def fleet_terminal_titles(config, rpc_call, local_term_out=None, hosts=None,
                          state=None, now=None, local_read_ok=None, log_bits=None):
    """Set of live terminal titles across this host and every remote Orca environment (#3184).

    Caches each host's last good read in ``state['terminal_titles_cache']`` for up to 60 minutes so a
    temporarily unreadable host still holds known duplicates and logs ``terminal_list_failed=<host>``."""
    out = set()
    ts = time.time() if now is None else float(now)
    cache = state.setdefault('terminal_titles_cache', {}) if isinstance(state, dict) else None
    recorded = log_bits if log_bits is not None else []

    def _record_good(host_key, titles):
        out.update(titles)
        if cache is not None:
            cache[host_key] = {'titles': sorted(titles), 'at': ts}

    def _record_fail(host_key, label):
        bit = 'terminal_list_failed=%s' % label
        recorded.append(bit)
        log_fleet_watch(bit)
        if cache is not None:
            entry = cache.get(host_key)
            if isinstance(entry, dict) and ts - float(entry.get('at') or 0) <= TERMINAL_TITLES_CACHE_SECONDS:
                out.update(t for t in (entry.get('titles') or ()) if isinstance(t, str) and t)

    target_hosts = sweep_hosts(config) if hosts is None else hosts
    handled_local = False
    if local_term_out is not None:
        _record_good('', terminal_title_set(local_term_out))
        handled_local = True
    elif local_read_ok is False:
        _record_fail('', 'local')
        handled_local = True

    for host in target_hosts:
        if not host:
            if handled_local:
                continue
            handled_local = True
        host_key = host or ''
        label = host or 'local'
        try:
            _record_good(host_key, terminal_title_set(rpc_call('terminal', 'list', *_env_args(host_key), '--json')))
        except SEND_ERRORS:
            _record_fail(host_key, label)
    return out


def live_terminal_issue_numbers(workers=None, terminal_titles=None):
    """Issue numbers currently held by any live worker or terminal titled `#<issue>|...`, regardless of role."""
    nums = set()
    for title in (terminal_titles or ()):
        match = _TERMINAL_ISSUE_TITLE_RE.match(str(title or '').strip())
        if match:
            nums.add(int(match.group(1)))
    for w in (workers or ()):
        if not isinstance(w, dict) or not worker_row_is_live(w):
            continue
        for key in ('_task_title', 'title', 'name'):
            match = _TERMINAL_ISSUE_TITLE_RE.match(str(w.get(key) or '').strip())
            if match:
                nums.add(int(match.group(1)))
    return nums


def stall_state_key(w):
    """Persist one restart per task; fall back to dispatch when task id is missing."""
    tid = worker_task_id(w)
    if tid:
        return tid
    did = w.get('dispatchId')
    return 'dispatch:%s' % did if did else ''


def stall_restart_start_blocked_log(old_dispatch_id, config, w, run_id):
    """Log line when worker_stall_restart_start_args would return None; empty string when start is possible."""
    if not worker_task_id(w):
        return 'stall_pending_no_args=%s' % old_dispatch_id
    if not worker_worktree_selector(w):
        return 'stall_pending_no_args=%s' % old_dispatch_id
    if not worker_agent_id(w):
        return 'stall_pending_no_args=%s' % old_dispatch_id
    if stall_restart_agy_unusable(w, config):
        return 'stall_restart_agy_unusable=%s' % old_dispatch_id
    rid = run_id_for_stall_restart(w, run_id) or default_list_run_id(config)
    if not rid:
        return 'stall_pending_no_args=%s' % old_dispatch_id
    if terminal_handle_for_configured_run(config, rid) is None:
        return 'stall_no_sender_terminal=%s' % old_dispatch_id
    return ''


def _dispatch_id_in(data):
    if not isinstance(data, dict):
        return ''
    for key in ('dispatchId', 'dispatch_id'):
        val = data.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    for key in ('result', 'worker'):
        found = _dispatch_id_in(data.get(key))
        if found:
            return found
    return ''


def dispatch_id_from_text(text):
    """Dispatch id from a worker-start JSON reply, or '' when the text has none."""
    raw = text if isinstance(text, str) else ''
    decoder = json.JSONDecoder()
    idx = 0
    while True:
        start = raw.find('{', idx)
        if start < 0:
            return ''
        try:
            data, end = decoder.raw_decode(raw[start:])
        except json.JSONDecodeError:
            idx = start + 1
            continue
        found = _dispatch_id_in(data)
        if found:
            return found
        idx = start + max(end, 1)


def dispatch_id_from_start(result):
    if isinstance(result, dict):
        return _dispatch_id_in(result)
    did = getattr(result, 'dispatch_id', None)
    if isinstance(did, str) and did.strip():
        return did.strip()
    return ''


def record_own_dispatch(state, dispatch_id, kind, retry_of=None, restart_at=None, restarted=False, repo=None):
    """Remember a dispatch fleet-watch started. Empty ids are ignored. `repo` feeds fleet_rows' `_repo` (#1958)."""
    did = dispatch_id.strip() if isinstance(dispatch_id, str) else ''
    if not did:
        return
    bucket = state.setdefault('own_dispatches', {})
    if not isinstance(bucket, dict):
        bucket = {}
        state['own_dispatches'] = bucket
    row = bucket.get(did)
    if not isinstance(row, dict):
        row = {}
        bucket[did] = row
    row.setdefault('kind', kind)
    if retry_of and not row.get('retry_of'):
        row['retry_of'] = retry_of
    if restarted:
        row['restarted'] = True
    if restart_at is not None and row.get('restart_at') is None:
        row['restart_at'] = restart_at
    if repo:
        row.setdefault('repo', repo)


def remember_started_dispatch(state, result, kind, repo=None):
    """Record a verifier, rework worker, or scanned issue. Other starts are not ours to restart."""
    if kind not in ('verifier', 'rework', 'issue', 'secops'):
        return
    record_own_dispatch(state, dispatch_id_from_start(result), kind, repo=repo)


def _own_row(state, dispatch_id):
    row = (state.get('own_dispatches') or {}).get(dispatch_id)
    return row if isinstance(row, dict) else None


def _retry_recorded(state, dispatch_id):
    bucket = state.get('own_dispatches') or {}
    if not isinstance(bucket, dict):
        return False
    for row in bucket.values():
        if isinstance(row, dict) and row.get('retry_of') == dispatch_id:
            return True
    return False


def _report_foreign_stall(state, dispatch_id, notices, log_bits):
    reported = state.setdefault('stall_reported', {})
    if not isinstance(reported, dict):
        reported = {}
        state['stall_reported'] = reported
    if reported.get(dispatch_id):
        return
    reported[dispatch_id] = True
    log_bits.append('stall_report=%s' % dispatch_id)
    notices.append(Urgent(
        'stalled worker %s is not one fleet-watch started; fleet-watch nudges it after %d stall windows with '
        'no new commit and stops and releases it after %d, unless it holds unpushed work; recover it by hand with '
        '~/dotfiles/.agents/skills/orca-team/worker-watch.sh' % (dispatch_id, STALL_NUDGE_WINDOWS, STALL_RELEASE_WINDOWS)))


def _report_remote_own_stall(state, dispatch_id, notices, log_bits):
    reported = state.setdefault('stall_reported', {})
    if not isinstance(reported, dict):
        reported = {}
        state['stall_reported'] = reported
    if reported.get(dispatch_id):
        return
    reported[dispatch_id] = True
    log_bits.append('stall_hold=%s' % dispatch_id)
    notices.append(Urgent(
        'stalled worker %s runs on another host, so fleet-watch did not stop or restart it: its checkout cannot '
        'be read here and may hold unpushed work; check it with '
        '~/dotfiles/.agents/skills/orca-team/worker-watch.sh' % dispatch_id))


REMOTE_READ_PAGE = 100
REMOTE_READ_MAX_PAGES = 20
_ACTIVITY_BLOCK_TYPES = ('tool-call', 'tool-result')


def remote_worker_activity(rpc_call, dispatch_id, environment, now, stall_limit):
    """'active', 'silent' or 'unknown' for a remote dispatch; see remote_last_activity."""
    return remote_last_activity(rpc_call, dispatch_id, environment, now, stall_limit)[0]


def remote_last_activity(rpc_call, dispatch_id, environment, now, stall_limit):
    """('active' | 'silent' | 'unknown', newest tool activity in epoch seconds or None) for a remote dispatch.

    The fallback clock for a remote row whose host terminal list gave no output time (worker_output_clock).
    Every page is read until the transcript ends: no cursor, an empty page, or a cursor that does not move. Orca
    returns the last two on its final page, with a cursor still set (#2996). A transcript longer than the page
    cap, or a read that fails twice, is 'unknown' and the worker is neither flagged nor stopped. A failed read is
    tried once more before that (#1842); the page cap is not, since a retry cannot pass it. A reply with no
    transcript (an agent with no transcript file answers with its terminal screen), or one with no dated tool
    activity, is 'unknown' too: only a dated activity older than the limit is 'silent' (#2996).
    """
    newest = None
    cursor = ''
    retry_left = 1
    for _ in range(REMOTE_READ_MAX_PAGES):
        args = ['orchestration', 'worker-read', '--dispatch', dispatch_id, '--limit', str(REMOTE_READ_PAGE)]
        if environment:
            args += ['--environment', environment]
        if cursor:
            args += ['--cursor', cursor]
        try:
            result = rpc_call(*args)
        except SEND_ERRORS:
            if not retry_left:
                return 'unknown', None
            retry_left = 0
            try:
                result = rpc_call(*args)
            except SEND_ERRORS:
                return 'unknown', None
        transcript = result.get('transcript') if isinstance(result, dict) else None
        if not isinstance(transcript, dict):
            return 'unknown', None
        messages = [m for m in (transcript.get('messages') or []) if isinstance(m, dict)]
        for message in messages:
            blocks = message.get('blocks') or []
            if not any(isinstance(b, dict) and b.get('type') in _ACTIVITY_BLOCK_TYPES for b in blocks):
                continue
            stamp = _normalize_terminal_time_ms(message.get('timestamp'))
            if stamp is not None and (newest is None or stamp > newest):
                newest = stamp
        following = transcript.get('nextCursor') or ''
        if not messages or not following or following == cursor:
            break
        cursor = following
    else:
        return 'unknown', None
    if newest is None:
        return 'unknown', None
    return ('active' if now - newest < stall_limit else 'silent'), newest


def _stall_notice_reason(reason, code):
    """Recorded message, with the error code kept when the message does not already contain it."""
    text = reason or ''
    if code and code not in text:
        text = '%s (%s)' % (text, code) if text else code
    return text


def _park_own_stall(state, dispatch_id, now, reason, notices, log_bits, config,
                    repo='', pr=None, fail_log=True):
    """Park one own-worker stall once. The notice keeps the recorded message and the error code."""
    record_own_dispatch(state, dispatch_id, 'restart')
    row = _own_row(state, dispatch_id)
    key = park_id('stall', dispatch_id)
    if (row is not None and row.get('parked')) or park_is_active(state, key, config):
        return
    if row is not None:
        row['parked'] = True
        row['parked_at'] = now
        row['park_reason'] = reason
    pr_num = pr if isinstance(pr, int) else None
    park_failure(
        state, key, reason or '', config, dispatch=dispatch_id,
        repo=repo or '', pr=pr_num,
    )
    log_bits.append('stall_parked=%s' % dispatch_id)
    if fail_log:
        log_bits.append('stall_restart_fail=%s:%s' % (dispatch_id, reason or 'parked'))
    notices.append(park_notice('stall', dispatch_id, reason))


def _dispatch_is_pending(pending, dispatch_id):
    for pend in pending.values():
        if (
            isinstance(pend, dict)
            and pend.get('old_dispatch') == dispatch_id
            and not pend.get('started')
            and not pend.get('gave_up')
        ):
            return True
    return False


def _drop_pending_dispatch(pending, dispatch_id):
    for skey, pend in list(pending.items()):
        if isinstance(pend, dict) and pend.get('old_dispatch') == dispatch_id:
            pending.pop(skey, None)


def _remember_stall_stop(state, w, did, label_repo):
    stopped = {'dispatch': did}
    if isinstance(label_repo, str) and label_repo:
        stopped['repo'] = label_repo
    pr_num = worker_pr_number(w)
    if pr_num:
        stopped['pr'] = pr_num
    state.setdefault('stall_stopped', {})[worker_task_id(w) or did] = stopped


def _record_stall_restart(state, old_dispatch, result, now, log_bits, pending):
    record_own_dispatch(state, old_dispatch, 'restart', restarted=True, restart_at=now)
    row = _own_row(state, old_dispatch)
    if row is not None:
        row['restarted'] = True
        row['restart_at'] = now
    new_id = dispatch_id_from_start(result)
    if new_id and new_id != old_dispatch:
        kind = (row or {}).get('kind') or 'restart'
        record_own_dispatch(state, new_id, kind, retry_of=old_dispatch, restart_at=now)
        _own_row(state, new_id).update(
            {name: row[name] for name in ('repo', 'pr', 'head', 'avoid_family', 'builder_agent', 'builder_model')
             if row and name in row})
    _drop_pending_dispatch(pending, old_dispatch)
    log_bits.append('stall_restart=%s' % old_dispatch)


def _defer_stall_restart(pending, w, did, run_for_start, reason, repo, pr_num):
    skey = stall_state_key(w) or did
    wt_sel = worker_worktree_selector(w)
    snap = {
        'taskId': worker_task_id(w),
        'resource': {'worktreeId': wt_sel} if wt_sel else {},
        'projection': {
            'provider': {
                'id': worker_agent_id(w),
                'model': worker_model_id(w) or None,
            },
        },
    }
    r_id = run_id_for_stall_restart(w, run_for_start)
    if isinstance(r_id, str) and r_id.strip():
        snap['runId'] = r_id.strip()
    pending[skey] = {
        'old_dispatch': did,
        'stall_restart_run_id': run_for_start,
        'row_snapshot': snap,
        'started': False,
        'failures': 0,
        'reason': reason,
        'repo': repo,
        'pr': pr_num,
    }


STALL_NUDGE_WINDOWS = 2  # nudge once a stall has lasted this many windows with no new commit
STALL_RELEASE_WINDOWS = 3  # stop and release after this many, and at least one window after the nudge
STALL_NUDGE_TEXT = ('fleet-watch: no new commit for %d minutes. Commit and push your progress, or send '
                    'worker_done or an ask. With no new commit in %d minutes this worker is stopped and released.')


def set_board_status(rpc_call, worker, status, environment=''):
    """Move the worker's Orca card. Board trouble never breaks the caller."""
    path = worker_checkout_path(worker)
    if not path.startswith('/'):
        return False
    args = ['worktree', 'set', '--worktree', 'path:%s' % path, '--workspace-status', status]
    if environment:
        args += ['--environment', environment]
    try:
        rpc_call(*args)
    except SEND_ERRORS:
        return False
    return True


# Terminals a release never closes, refreshed each pass: coordinator and lead handles, and
# handle -> dispatch for every live worker the pass saw (#1947).
_PROTECTED_HANDLES = set()
_LIVE_TERMINALS = {}
_UNREAD_WORKER_HOSTS = set()  # hosts whose worker list fleet_rows could not read this pass
# worker-stop answers this for a dispatch that is already gone, so there is nothing left to stop (#1958).
_STOP_SETTLED_CODES = frozenset(('dispatch_not_found',))


def _env_args(environment):
    return ('--environment', environment) if environment else ()


def _shown_terminal(shown):
    if isinstance(shown, dict) and isinstance(shown.get('worker'), dict) and not shown.get('terminal'):
        shown = shown['worker']
    if not isinstance(shown, dict):
        return ''
    term = shown.get('terminal')
    if isinstance(term, dict):
        term = term.get('handle')
    return term if isinstance(term, str) and term else worker_terminal_handle(shown)


def resolve_worker_terminal(rpc_call, dispatch_id, environment='', handle=''):
    """The dispatch's terminal handle, asked of the host that holds it first. A coordinator row for a remote
    worker carries no terminal, so the handle comes from worker-show there (#1947). '' when none is known."""
    if handle:
        return handle
    for where in ((_env_args(environment),) if environment else ()) + ((),):
        try:
            found = _shown_terminal(rpc_call('orchestration', 'worker-show', '--dispatch', dispatch_id, *where))
        except SEND_ERRORS:
            continue
        if found:
            return found
    return ''


def close_guard(handle, dispatch_id=''):
    """Why `handle` must stay open, else ''. The coordinator's and leads' terminals, and a terminal another
    live dispatch uses, are never closed (#1947)."""
    if not handle:
        return 'no_handle'
    if handle in _PROTECTED_HANDLES or handle == (os.environ.get('ORCA_TERMINAL_HANDLE') or '').strip():
        return 'coordinator'
    owner = _LIVE_TERMINALS.get(handle)
    if owner and owner != dispatch_id:
        return 'live:' + owner
    return ''


def close_worker_terminal(rpc_call, handle, environment='', dispatch_id=''):
    """Close a terminal on the host that holds it, through close_guard. worker-stop and worker-release leave a
    remote terminal open (#1947). Returns 'closed', 'kept:<why>' or 'failed'."""
    why = close_guard(handle, dispatch_id)
    if why:
        return 'kept:' + why
    try:
        rpc_call('terminal', 'close', *_env_args(environment), '--terminal', handle)
    except SEND_ERRORS:
        return 'failed'
    log_fleet_watch('closed terminal %s%s%s' % (
        handle, ' on ' + environment if environment else '', ' of ' + dispatch_id if dispatch_id else ''))
    return 'closed'


# ---- heavy jobs and what they leave behind (#2068) ------------------------------------------------------------

HEAVY_RES_RE = re.compile(r'HR\|(\w+)\|(\d*)\|([^|]*)\|(\d*)\|([^|]*)\|([^|]*)\|(.*?)\|EOR')
HEAVY_JOB_KINDS = ('xcodebuild', 'build', 'tsc', 'playwright', 'regression', 'tests')


def classify_process(command):
    """(type, kind) of one process command line: ('dev', 'dev server'), ('emu', 'emulator'),
    ('job', <HEAVY_JOB_KINDS>) or ('', ''). The program name decides, so an agent whose brief
    only mentions `next build` never matches (the way reap-orphan-tests.sh reads a command)."""
    words = command.split()
    if not words:
        return '', ''
    prog = os.path.basename(words[0])
    rest = [os.path.basename(w) if '/' in w and not w.startswith('-') else w for w in words[1:]]
    first = rest[0] if rest else ''
    second = rest[1] if len(rest) > 1 else ''
    if prog == 'xcodebuild':
        return 'job', 'xcodebuild'
    if prog in ('bash', 'sh', 'zsh') and first == 'build-and-test.sh':
        return 'job', 'xcodebuild'
    if prog == 'emulator' or prog.startswith('qemu-system'):
        return 'emu', 'emulator'
    if prog in ('bun', 'bunx', 'npm', 'npx', 'pnpm', 'yarn'):
        joined = ' '.join(rest)
        if re.match(r'(?:run )?build\b', joined):
            return 'job', 'build'
        if re.match(r'(?:run )?dev\b|--hot\b', joined):
            return 'dev', 'dev server'
        if first == 'next' and second in ('build', 'dev'):
            return ('job', 'build') if second == 'build' else ('dev', 'dev server')
        if first == 'test':
            return 'job', 'tests'
        if first == 'playwright' or joined.startswith('run playwright'):
            return 'job', 'playwright'
        if first == 'tsc':
            return 'job', 'tsc'
        if 'regression' in joined:
            return 'job', 'regression'
        return '', ''
    if prog == 'node' or prog.startswith('node'):
        if first == 'next':
            return ('job', 'build') if second == 'build' else ('dev', 'dev server') if second == 'dev' else ('', '')
        if first in ('tsc', 'tsc.js'):
            return 'job', 'tsc'
        if first in ('playwright', 'cli.js') and second == 'test':
            return 'job', 'playwright'
        if first in ('vite', 'nuxt', 'astro'):
            return 'dev', 'dev server'
    if prog.startswith('next-server') or prog == 'vite':
        return 'dev', 'dev server'
    if prog == 'php' and first == 'artisan' and second == 'serve':
        return 'dev', 'dev server'
    if prog == 'tsc':
        return 'job', 'tsc'
    if prog == 'playwright' and first == 'test':
        return 'job', 'playwright'
    return '', ''


def _etime_seconds(text):
    days, _, clock = text.rpartition('-')
    parts = [int(p) for p in clock.split(':') if p.isdigit()]
    seconds = 0
    for part in parts:
        seconds = seconds * 60 + part
    return seconds + (int(days) * 86400 if days.isdigit() else 0)


def process_cwd(pid):
    """Working directory of a process: /proc where it exists, else lsof; '' when unknown."""
    try:
        return os.readlink('/proc/%d/cwd' % pid)
    except OSError:
        pass
    try:
        out = subprocess.run(['lsof', '-a', '-p', str(pid), '-d', 'cwd', '-Fn'], capture_output=True, text=True,
                             timeout=10, check=False).stdout
    except (OSError, subprocess.SubprocessError):
        return ''
    return next((line[1:] for line in out.splitlines() if line.startswith('n')), '')


def xcode_first_launch_done(run=subprocess.run):
    """True only when `xcodebuild -checkFirstLaunchStatus` exits 0 (#2612). Any other exit (69 while Xcode's
    first launch setup is not done), a timeout or a missing xcodebuild is False, so simctl is never started."""
    try:
        return run(['xcodebuild', '-checkFirstLaunchStatus'], capture_output=True, text=True,
                   timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def heavy_resources_local(run=subprocess.run):
    """This host's booted simulators and emulators, dev servers and running heavy jobs, as dicts (#2068):
    type (sim, emu, dev, job), id (udid or pid), name, pid, age seconds, cwd, kind, command."""
    found = []
    devices = {}
    if xcode_first_launch_done(run):
        try:
            listing = run(['xcrun', 'simctl', 'list', 'devices', 'booted', '-j'], capture_output=True, text=True,
                          timeout=30)
            devices = json.loads(listing.stdout or '{}').get('devices') or {}
        except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
            devices = {}
    for group in devices.values() if isinstance(devices, dict) else []:
        for device in group if isinstance(group, list) else []:
            if isinstance(device, dict) and device.get('state') == 'Booted' and device.get('udid'):
                found.append({'type': 'sim', 'id': device['udid'], 'name': str(device.get('name') or ''), 'pid': 0,
                              'age': 0, 'cwd': '', 'kind': 'simulator', 'command': ''})
    try:
        ps = run(['ps', '-ww', '-u', str(os.getuid()), '-o', 'pid=,etime=,command='], capture_output=True, text=True,
                 timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        ps = ''
    for line in ps.splitlines():
        parts = line.split(None, 2)
        if len(parts) != 3 or not parts[0].isdigit() or int(parts[0]) == os.getpid():
            continue
        kind_type, kind = classify_process(parts[2])
        if not kind_type:
            continue
        pid = int(parts[0])
        name = ''
        if kind_type == 'emu':
            avd = re.search(r'(?:-avd\s+|\s@)(\S+)', parts[2])
            if not avd:
                continue
            name = avd.group(1)
        found.append({'type': kind_type, 'id': str(pid), 'name': name, 'pid': pid, 'age': _etime_seconds(parts[1]),
                      'cwd': process_cwd(pid), 'kind': kind, 'command': parts[2][:120].replace('|', '/')})
    return found


def format_heavy_resources(found):
    return ['HR|%s|%s|%s|%d|%s|%s|%s|EOR' % (r['type'], r['pid'] or '', r['name'], r['age'], r['cwd'], r['kind'],
                                           (r['id'] if r['type'] == 'sim' else r['command']))
            for r in found] + ['HR-END']


def parse_heavy_resources(lines):
    """Resources from the lines format_heavy_resources prints, or None when the read did not end (#2068).
    A terminal read wraps long lines, so the rows are joined and cut on the markers."""
    text = ''.join(str(line) for line in lines)
    if 'HR-END' not in text:
        return None
    found = []
    for kind_type, pid, name, age, cwd, kind, tail in HEAVY_RES_RE.findall(text):
        found.append({'type': kind_type, 'id': tail if kind_type == 'sim' else pid, 'name': name,
                      'pid': int(pid) if pid else 0, 'age': int(age or 0), 'cwd': cwd, 'kind': kind,
                      'command': '' if kind_type == 'sim' else tail})
    return found


HEAVY_RES_REMOTE = 'python3 "$HOME/dotfiles/script/fleet-watch.py" --heavy-resources %s %s'


def heavy_resources_on(rpc_call, host):
    """Resources on one host ('' is this one), or None when they cannot be read."""
    if not host:
        return heavy_resources_local()
    try:
        lines = reap_orphan_remote_lines(rpc_call, host, HEAVY_RES_REMOTE % ('list', ''))
    except (OSError, subprocess.SubprocessError, OrcaReadError, TerminalNotFound) + SEND_ERRORS:
        return None
    return parse_heavy_resources(lines)


def _workspaces_root():
    return os.path.realpath(os.environ.get('FLEET_WATCH_WORKSPACES_ROOT') or os.path.expanduser('~/orca/workspaces'))


def teardown_path_ok(path):
    """True for an absolute worktree path at least two levels below the Orca workspaces folder (<repo>/<name>)."""
    if not isinstance(path, str) or not path.startswith('/') or '..' in path.split('/'):
        return False
    real = os.path.realpath(path)
    root = _workspaces_root()
    return real.startswith(root + '/') and len(real[len(root) + 1:].split('/')) >= 2


def _under(cwd, path):
    return bool(cwd) and (cwd == path or cwd.startswith(path.rstrip('/') + '/'))


def owner_tokens(path):
    """Words that name a worktree in a simulator or emulator name: its folder name and every number in it."""
    base = os.path.basename(path.rstrip('/'))
    return base, re.findall(r'\d{2,}', base)


def name_owned_by(name, path):
    """A booted device belongs to a worktree when its name holds the folder name or a number from it (verify-10779-se)."""
    base, numbers = owner_tokens(path)
    if not name:
        return False
    return (bool(base) and base in name) or any(re.search(r'(?<!\d)%s(?!\d)' % n, name) for n in numbers)


def resource_owned_by(res, path):
    """A simulator is the worktree's by name; an emulator by name or by a working directory under it; a dev server or job by directory."""
    if res['type'] == 'sim':
        return name_owned_by(res['name'], path)
    if res['type'] == 'emu':
        return name_owned_by(res['name'], path) or _under(res['cwd'], path)
    return _under(res['cwd'], path)


def stop_process(pid, grace=None, alive=None, kill=os.kill):
    """TERM, wait up to the grace, then KILL. By pid only. True when it is gone."""
    grace = float(os.environ.get('FLEET_WATCH_TEARDOWN_GRACE', '3')) if grace is None else grace
    alive = alive or (lambda p: _pid_alive(p))
    try:
        kill(pid, signal.SIGTERM)
    except OSError:
        return not alive(pid)
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline and alive(pid):
        time.sleep(0.1)
    if alive(pid):
        try:
            kill(pid, signal.SIGKILL)
        except OSError:
            pass
        time.sleep(0.1)
    return not alive(pid)


def _pid_alive(pid):
    try:
        done, _status = os.waitpid(pid, os.WNOHANG)  # a child of this process that exited is a zombie until reaped
        if done:
            return False
    except ChildProcessError:
        pass
    except OSError:
        pass
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def teardown_heavy_resources(path, resources=None, run=subprocess.run):
    """Shut down every simulator or emulator and every dev server that belongs to the worktree `path` (#2068).

    A simulator or emulator is the worktree's when its name holds the folder name or the issue number, a dev server
    when its working directory is under the path. Nothing else is touched, so the shared booted simulator that other
    runs use stays up. Returns one line per resource. A path outside the Orca workspaces folder tears down nothing."""
    if not teardown_path_ok(path):
        return []
    real = os.path.realpath(path)
    found = heavy_resources_local() if resources is None else resources
    lines = []
    for res in found:
        if res['type'] not in ('sim', 'emu', 'dev') or not (resource_owned_by(res, path) or resource_owned_by(res, real)):
            continue
        if res['type'] == 'sim':
            try:
                done = run(['xcrun', 'simctl', 'shutdown', res['id']], capture_output=True, text=True, timeout=60)
                gone = done.returncode == 0
            except (OSError, subprocess.SubprocessError):
                gone = False
        else:
            gone = stop_process(res['pid'])
        label = {'sim': 'simulator', 'emu': 'emulator', 'dev': 'dev server'}[res['type']]
        lines.append('%s %s %s' % ('stopped' if gone else 'could not stop', label, res['name'] or res['command'][:60] or res['id']))
    return lines


HEAVY_GATE_RELEASE_START = 'heavy-gate-release-start'
HEAVY_GATE_RELEASE_DONE = 'heavy-gate-release-finished'
HEAVY_GATE_RELEASE_TIMEOUT_SECONDS = 120  # heavy-gate.py release can wait up to 60 s per job before SIGKILL
# A remote terminal echoes the typed command, so each marker is printed in two halves: the joined line is only output.
HEAVY_GATE_RELEASE_REMOTE = ("printf '%%s-%%s\\n' heavy-gate-release start;"
                             ' python3 "$HOME/dotfiles/script/heavy-gate.py" release %s 2>&1'
                             ' || echo "could not stop heavy-gate jobs: release exited $?";'
                             " printf '%%s-%%s\\n' heavy-gate-release finished")


def _say(line):
    """A diagnostic print that never stops a release: stdout can be a closed pipe."""
    try:
        print(line, flush=True)
    except OSError:
        pass


def _text(out):
    return out.decode(errors='replace') if isinstance(out, bytes) else out if isinstance(out, str) else ''


def release_heavy_gate_jobs(rpc_call, row):
    """Stop the heavy-gate jobs the worker started (queued or running), on its host (#2476).
    heavy-gate.py owns the job records and the release marker; this only calls it. It shuts down no simulator:
    teardown_heavy_resources does that for the worktree's own clones. Never raises. Returns the report lines."""
    row = row or {}
    host = row.get('_host') or ''
    flags = []
    if row.get('dispatchId'):
        flags += ['--dispatch', row['dispatchId']]
    handle = row.get('_host_terminal') or worker_terminal_handle(row)
    if handle and not close_guard(handle, row.get('dispatchId') or ''):  # never the coordinator's or another live worker's
        flags += ['--terminal', handle]
    if not flags:
        return []
    try:
        if not host:
            try:
                done = subprocess.run([sys.executable, str(Path(__file__).resolve().with_name('heavy-gate.py')), 'release'] + flags,
                                      capture_output=True, text=True, timeout=HEAVY_GATE_RELEASE_TIMEOUT_SECONDS)
            except subprocess.TimeoutExpired as error:  # keep what it printed before the cap
                lines = _text(error.stdout).splitlines() + _text(error.stderr).splitlines() + [
                    'could not stop heavy-gate jobs: release timed out after %d s' % HEAVY_GATE_RELEASE_TIMEOUT_SECONDS]
            else:
                stdout, stderr = _text(done.stdout), _text(done.stderr)
                lines = stdout.splitlines()
                if done.returncode != 0:
                    lines.append('could not stop heavy-gate jobs: release exited %d: %s' % (
                        done.returncode, ' '.join(stderr.split())[:200]))
                else:
                    lines += stderr.splitlines()
        else:
            screen = [str(l).strip() for l in reap_orphan_remote_lines(
                rpc_call, host, HEAVY_GATE_RELEASE_REMOTE % ' '.join(shlex.quote(f) for f in flags),
                HEAVY_GATE_RELEASE_TIMEOUT_SECONDS)]
            # Only the release's own output counts: what follows the last start marker, up to the end marker.
            # The banner, the echoed command and the prompts are screen text and are never logged.
            starts = [i for i, l in enumerate(screen) if l == HEAVY_GATE_RELEASE_START]
            lines = screen[starts[-1] + 1:] if starts else []
            if HEAVY_GATE_RELEASE_DONE in lines:
                lines = lines[:lines.index(HEAVY_GATE_RELEASE_DONE)]
            else:  # no terminal, or it timed out: keep what it printed
                lines.append('could not stop heavy-gate jobs: the release did not finish on %s' % host)
    except Exception as error:  # a heavy-gate failure must never keep a worker from being released
        lines = ['could not stop heavy-gate jobs: %r' % error]
    lines = [str(l).strip() for l in lines if str(l).strip()]
    for line in lines:
        _say('heavy-gate: ' + line)
        log_fleet_watch('heavy-gate release %s%s: %s' % (row.get('dispatchId') or '', ' on ' + host if host else '', line))
    return lines


def teardown_worker_resources(rpc_call, row):
    """On worker end, stop the worker's heavy-gate jobs, then shut down what it left running in its worktree, on its host (#2068, #2476).
    The jobs go first, so nothing is still starting a simulator when the clones are shut down.
    Never raises and never changes what release_worker returns. Returns the teardown lines."""
    release_heavy_gate_jobs(rpc_call, row)
    try:
        host = (row or {}).get('_host') or ''
        path = (worker_checkout_path(row) or str((row or {}).get('_host_workspace') or '').split('::')[-1]).rstrip('/')
        if not path.startswith('/'):
            return []
        if not host:
            lines = teardown_heavy_resources(path)
        else:
            lines = [str(l).strip() for l in reap_orphan_remote_lines(
                rpc_call, host, HEAVY_RES_REMOTE % ('teardown --worktree', shlex.quote(path)))
                if str(l).strip().startswith(('stopped ', 'could not stop '))]
    except Exception as error:  # a teardown failure must never keep a worker from being released
        log_fleet_watch('heavy teardown skipped for %s: %r' % ((row or {}).get('dispatchId'), error))
        return []
    for line in lines:
        log_fleet_watch('heavy teardown %s%s: %s' % ((row or {}).get('dispatchId') or '', ' on ' + host if host else '', line))
    return lines


def heavy_job_report(config, now, workers, rpc_call, lister=None, env_names=None):
    """Per host: running heavy jobs and orphans (#2068), for the fleet-watch state and elon-tick.

    A job is owned by a live worker whose checkout holds its working directory, or by head checks when it runs in a
    `_checks-run-*` worktree. An orphan is a booted simulator or emulator no live worker's name matches (and no heavy
    job on the host could be using), or a dev server whose directory no live worker holds. Hosts that cannot be read
    are listed under `unread`."""
    lister = lister or heavy_resources_on
    env_names = environment_name_by_id() if env_names is None else env_names
    rows_by_host = {}
    for row in workers or []:
        if isinstance(row, dict) and worker_row_is_live(row):
            env = row.get('_host') or ''
            if not env and worker_is_remote(row, config):
                env = remote_environment(row)
            key = host_cap_name(env, config, env_names).lower() if env else ''
            rows_by_host.setdefault(key, []).append(row)
    report = {'at': now, 'hosts': {}, 'unread': []}
    local = (config.get('local_host') or '').strip() or 'local'
    for env in sweep_hosts(config):
        found = lister(rpc_call, env)
        name = local if not env else host_cap_name(env, config, env_names)
        if found is None:
            report['unread'].append(name)
            continue
        rows = rows_by_host.get(name.lower() if env else '', [])
        paths = [(row, (worker_checkout_path(row) or str(row.get('_host_workspace') or '').split('::')[-1]).rstrip('/'))
                 for row in rows]
        busy = any(r['type'] == 'job' and r['kind'] == 'xcodebuild' for r in found)
        jobs, orphans = [], []
        for res in found:
            owner = next((row.get('dispatchId') for row, path in paths if path.startswith('/') and (
                resource_owned_by(res, path))), None)
            if res['type'] == 'job' or (owner is not None and res['type'] in ('sim', 'emu')):
                if owner is None and re.search(r'/_checks(?:-run-\d+-[A-Za-z0-9]+|-\d+)?(?:/|$)', res['cwd'] or ''):
                    owner = 'head-checks'
                jobs.append({'worker': owner or 'no live worker', 'kind': res['kind'], 'minutes': res['age'] // 60})
            elif owner is None and res['type'] != 'job':
                if res['type'] == 'sim' and busy:
                    continue  # the shared booted simulator while a test run uses it
                orphans.append({'type': res['type'], 'name': res['name'] or res['command'][:60], 'id': res['id'],
                                'minutes': res['age'] // 60})
        if jobs or orphans:
            report['hosts'][name] = {'env': env, 'jobs': jobs, 'orphans': orphans}
    return report


def heavy_jobs_pass(config, state, now, workers, rpc_call, lister=None, env_names=None):
    """Write the heavy job report into the fleet-watch state for elon-tick to read (#2068)."""
    state['heavy_jobs'] = heavy_job_report(config, now, workers, rpc_call, lister, env_names)
    return state['heavy_jobs']


def release_worker(rpc_call, row):
    """The one retire path (#1958): stop, release, close the terminal, mark the row released.

    worker-stop and worker-release go to the row's host (`_host`, '' for this one) and, for a remote row, here
    too. A stop error other than an already gone dispatch returns 'stop_failed:<code>' and does nothing else.
    Returns 'closed', 'kept:<why>', 'failed' or 'stop_failed:<code>'."""
    did = (row or {}).get('dispatchId') or ''
    if not did:
        return 'kept:no_dispatch'
    host = row.get('_host') or ''
    wheres = ((_env_args(host),) if host else ()) + ((),)
    handle = '' if row.get('_terminal_gone') else resolve_worker_terminal(
        rpc_call, did, host, row.get('_host_terminal') or worker_terminal_handle(row))
    for where in wheres:
        try:
            rpc_call('orchestration', 'worker-stop', '--dispatch', did, *where)
        except SEND_ERRORS as exc:
            code = orchestration_failure_log_code(exc) or 'error'
            if code not in _STOP_SETTLED_CODES:
                return 'stop_failed:' + code
    # #2068: a simulator or dev server the worker left running dies with it. The handle worker-show gave goes too,
    # so a heavy-gate job started with only ORCA_TERMINAL_HANDLE is released (#2482).
    teardown_worker_resources(rpc_call, dict(row, _host_terminal=handle) if handle else row)
    for where in wheres:
        try:
            rpc_call('orchestration', 'worker-release', '--dispatch', did, *where)
        except SEND_ERRORS:
            pass
    closed = close_worker_terminal(rpc_call, handle, host, did)
    _mark_worker_released(row)
    return closed


def _release_row(row):
    """The default release callback: one row in, release_worker's result out."""
    return release_worker(rpc, row)


def row_for_dispatch(rows, dispatch_id, host=''):
    """The pass row for `dispatch_id`, else a minimal row that release_worker can still act on."""
    for row in rows or []:
        if isinstance(row, dict) and row.get('dispatchId') == dispatch_id:
            return row
    return {'dispatchId': dispatch_id, '_host': host or ''}


def protect_pass_terminals(config, workers):
    """Refresh the handles a release never closes, from the pass config and worker rows."""
    _PROTECTED_HANDLES.clear()
    _LIVE_TERMINALS.clear()
    for row in list((config or {}).get('runs') or []) + list((config or {}).get('leads') or []):
        if isinstance(row, dict):
            for key in ('terminal', 'coordinator_handle', 'handle'):
                if isinstance(row.get(key), str) and row[key].strip():
                    _PROTECTED_HANDLES.add(row[key].strip())
    for w in workers or []:
        if isinstance(w, dict) and w.get('dispatchId') and holds_pass_terminal(w):
            handle = w.get('_host_terminal') or worker_terminal_handle(w)
            if handle:
                _LIVE_TERMINALS[handle] = w['dispatchId']


def _worker_state(w):
    """Worker state in either worker-list shape: workerState (--full), state, or projection.stage.worker."""
    stage = (w.get('projection') or {}).get('stage') if isinstance(w.get('projection'), dict) else None
    return w.get('workerState') or w.get('state') or (stage.get('worker') if isinstance(stage, dict) else None)


START_UNKNOWN_RESEND_SECONDS = 10 * 60
START_UNKNOWN_REAP_SECONDS = 20 * 60  # from first seen; the reap waits for a real resend too


def resend_brief(rpc_call, row):
    """Send the dispatch's brief into its terminal again, on the row's host. True when it was sent (#1962)."""
    did = (row or {}).get('dispatchId') or ''
    task = row.get('taskId')
    host = row.get('_host') or ''
    handle = resolve_worker_terminal(rpc_call, did, host, row.get('_host_terminal') or worker_terminal_handle(row))
    if not task or not handle or close_guard(handle, did):
        return False
    try:
        shown = rpc_call('orchestration', 'dispatch-show', '--task', task, '--preamble', *_env_args(host))
        brief = shown.get('preamble') if isinstance(shown, dict) else None
        if not isinstance(brief, str) or not brief.strip():
            return False
        rpc_call('terminal', 'send', *_env_args(host), '--terminal', handle, '--text', brief, '--enter')
    except SEND_ERRORS:
        return False
    return True


def _start_unknown_relabel(w, act):
    """Put the row's issue back to ready-for-agent. Returns the log suffix."""
    number = _worker_issue_number(w)
    repo = w.get('_repo') or ''
    if not number or worker_pr_number(w):
        return ''
    if repo and (act or run_gh)(['gh', 'issue', 'edit', str(number), '--repo', repo, '--add-label',
                                 'ready-for-agent', '--remove-label', ISSUE_CLAIM_LABEL]) == 0:
        return '; %s#%d back to ready-for-agent' % (repo, number)
    return '; put issue #%d back to ready-for-agent by hand (%s)' % (
        number, 'gh edit failed' if repo else 'repo unknown here')


def _start_unknown_agent(w):
    """The row's agent family; a row with none takes it from its launch record (#1967)."""
    agent = worker_agent_id(w).split('/')[0]
    if agent:
        return agent
    pair = _launch_record_pair(w.get('dispatchId'))
    return pair[0] if pair else ''


def start_unknown_agy_host(config, w, rpc_call, now):
    """The host name when the row's screen is agy's sign-in screen and the host is now marked, else None (#1967).

    The mark is keyed by host name, the key placement reads. A failed read or mark returns None, so the
    row waits for a later pass and nothing is booked."""
    env = w.get('_host') or ''
    handle = w.get('_host_terminal') or worker_terminal_handle(w)
    if not handle:
        return None
    try:
        screen = json.dumps(rpc_call('terminal', 'read', '--terminal', handle, '--screen', *_env_args(env)))
    except SEND_ERRORS:
        return None
    agy = _agy_signin()
    if not agy.is_sign_in_screen(screen):
        return None
    host = host_cap_name(env, config, environment_name_by_id()) if env else ((config or {}).get('local_host') or 'local')
    try:
        agy.mark(host, now=now, config=config or {})
    except OSError as error:
        print('fleet-watch: agy-unavailable record failed: %s' % (repr(error),), file=sys.stderr)
        return None
    return host


AGY_PROBE_EVERY = 30 * 60
AGY_PROBE_TITLE = 'agy-signin-probe'  # not '#N|role' or '<job> run N', so the orphan terminal sweep (#1963) leaves it
AGY_PROBE_COMMAND = '"$HOME/dotfiles/bin/agy" models; exit'  # without the exit the shell stays open and wait --for exit never ends
AGY_PROBE_WAIT_MS = 12000  # under the 15 s orca CLI timeout in rpc()


def _probe_worktree(rpc_call, env):
    """An existing worktree on the host, since a remote refuses a terminal without one (start-remote-worker.sh)."""
    listed = rpc_call('worktree', 'list', *env)
    rows = (listed.get('result', listed) if isinstance(listed, dict) else {}).get('worktrees') or []
    rows = [r for r in rows if isinstance(r, dict) and not r.get('isArchived') and r.get('path')]
    rows.sort(key=lambda r: not r.get('isMainWorktree'))
    return 'path:' + rows[0]['path'] if rows else ''


def agy_probe(host, rpc_call=None, local=False):
    """Run `agy models` in an Orca terminal on the host, read it, and always close it, on a timeout too (#1968).

    An Orca terminal runs in the host's own session like a real worker. Over ssh agy cannot reach the
    keychain and says signed out on a signed in host. Returns 'in', 'out' or '' (no answer)."""
    rpc_call = rpc_call or rpc
    env = () if local else ('--environment', host)
    try:
        worktree = _probe_worktree(rpc_call, env)
        if not worktree:
            return ''
        made = rpc_call('terminal', 'create', *env, '--worktree', worktree,
                        '--title', AGY_PROBE_TITLE, '--command', AGY_PROBE_COMMAND)
    except SEND_ERRORS:
        return ''
    made = made.get('result', made) if isinstance(made, dict) else {}
    terminal = (made.get('terminal') or {}).get('handle') if isinstance(made.get('terminal'), dict) else ''
    if not terminal:
        return ''
    try:
        rpc_call('terminal', 'wait', *env, '--terminal', terminal, '--for', 'exit',
                 '--timeout-ms', str(AGY_PROBE_WAIT_MS))
        return _agy_signin().probe_result(json.dumps(rpc_call('terminal', 'read', *env, '--terminal', terminal,
                                                               '--screen')))
    except SEND_ERRORS:
        return ''
    finally:
        try:
            rpc_call('terminal', 'close', *env, '--terminal', terminal)
        except SEND_ERRORS:
            pass


def agy_probe_notices(config, state, now, probe=None):
    """Probe one host_caps host per pass, the one probed longest ago, each at most every 30 minutes (#1968).

    `out` marks the host, so placement skips it for antigravity (#1966). Only `in`, or `out` after the mark
    was written, is cached: no answer, an error or a failed mark leaves the host due next pass."""
    agy = _agy_signin()
    probe = probe or (lambda host: agy_probe(host, local=_is_local_coordinator_host(host, config)))
    cache = state.setdefault('agy_probe', {})
    due_hosts = []
    for host in sorted(h for h in (config.get('host_caps') or {}) if isinstance(h, str) and h):
        last = cache.get(host) if isinstance(cache.get(host), dict) else {}
        at = last.get('at') if isinstance(last.get('at'), (int, float)) else None
        if (at is not None and now - at < AGY_PROBE_EVERY) or not agy.usable('antigravity', host, config, now=now):
            continue
        due_hosts.append((at if at is not None else float('-inf'), host))
    notices = []
    for _at, host in sorted(due_hosts)[:1]:
        result = probe(host)
        if result == 'out':
            try:
                due = agy.mark(host, now=now, config=config)
            except OSError as error:
                print('fleet-watch: agy-unavailable record failed: %s' % (repr(error),), file=sys.stderr)
                continue
            if due:
                notices.append(_agy_signin_line(host))
        if result in ('in', 'out'):
            cache[host] = {'at': now, 'result': result}
    return notices


CLAUDE_HEALTH_PROBE_EVERY = 30 * 60  # once per 30 minutes per host (#2843)
_CHECK_FLEET_AGENTS = Path(__file__).resolve().parent / 'check-fleet-agents.py'


_ALERT_COOLDOWN = 6 * 3600  # re-emit each alert at most once per 6h per host


def claude_health_probe_notices(config, state, now):
    """Probe one host_caps host per pass with check-fleet-agents.py, at most every 30 minutes (#2843).

    Calls the sibling script with --host <host> --json for the host probed longest ago. A crash of the script
    is logged and leaves the host due, behind the due hosts that did not crash.
    Returns coordinator notices for account_mismatch, claude_unknown and claude_check_failed.
    Deduplicates each alert type per host with a 6h cooldown; never emits agy_unavailable
    (agy_probe_notices handles that with its own 6h dedup)."""
    if not _CHECK_FLEET_AGENTS.is_file():
        return []
    cache = state.setdefault('claude_health_probe', {})
    cfg_path = config.get('_config_path')
    due = []
    for host in sorted(h for h in (config.get('host_caps') or {}) if isinstance(h, str) and h):
        last = cache.get(host) if isinstance(cache.get(host), dict) else {}
        at = last.get('at') if isinstance(last.get('at'), (int, float)) else None
        if at is None or now - at >= CLAUDE_HEALTH_PROBE_EVERY:
            due.append((last.get('crashed_at') or 0, at if at is not None else float('-inf'), host))
    if not due:
        return []
    host = sorted(due)[0][-1]
    # mark host probed now so a timeout does not stall the next pass
    last_entry = cache.get(host) if isinstance(cache.get(host), dict) else {}
    cache[host] = {**{k: v for k, v in last_entry.items() if k != 'crashed_at'}, 'at': now}
    cmd = [sys.executable, str(_CHECK_FLEET_AGENTS), '--host', host, '--json']
    if cfg_path:
        cmd += ['--fleet-config', cfg_path]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=90)
    except Exception as error:
        print('fleet-watch: claude health probe on %s skipped: %s' % (host, type(error).__name__),
              file=sys.stderr)
        return []
    try:
        payload = json.loads(result.stdout)
    except ValueError:
        payload = None
    if not isinstance(payload, dict):  # a crash prints no result
        print('fleet-watch: claude health probe on %s crashed: %s'
              % (host, ((result.stderr or '').strip().splitlines() or ['no output'])[-1][:200]), file=sys.stderr)
        cache[host] = {**last_entry, 'crashed_at': now}
        return []
    emitted = last_entry.get('emitted') if isinstance(last_entry.get('emitted'), dict) else {}
    alerts = []
    for probe_result in (payload.get('probed') or []):
        for alert in (probe_result.get('alerts') or []):
            if alert == 'agy_unavailable':
                continue  # agy_probe_notices deduplicates this with a 6h cooldown
            last_emitted = emitted.get(alert, 0)
            if now - last_emitted < _ALERT_COOLDOWN:
                continue  # already alerted within cooldown window
            emitted[alert] = now
            if alert == 'account_mismatch':
                hint = ((probe_result.get('claude') or {}).get('account_mismatch_hint') or
                        'check ~/.claude/.credentials.json vs ~/.claude.json account')
                alerts.append('%s: Claude account mismatch detected (%s); re-login may be needed'
                              % (host, hint))
            elif alert in ('claude_unknown', 'claude_check_failed'):
                alerts.append('%s: claude health probe failed (%s)' % (host, alert))
    cache[host]['emitted'] = emitted
    return alerts


LAN_CHECK_EVERY = 30 * 60
LAN_CHECK_TCC_EXIT = 20  # script/check-local-network.sh, which owns the verdict
_CHECK_LOCAL_NETWORK = Path(__file__).resolve().parent / 'check-local-network.sh'


def local_network_notices(config, state, now):
    """Check one host_caps host per pass for the macOS Local Network fault, the one checked longest ago, each at
    most every 30 minutes (#3051). One line per host when the fault appears; a clean check re-arms it. An
    answer that is neither (an endpoint down, no terminal) changes nothing."""
    cache = state.setdefault('local_network', {})
    due = [(cache.get(host, {}).get('at') or 0, host) for host in (config.get('host_caps') or {})
           if isinstance(host, str) and host]
    due = sorted(row for row in due if now - row[0] >= LAN_CHECK_EVERY)
    if not due:
        return []
    host = due[0][1]
    entry = cache.setdefault(host, {})
    entry['at'] = now
    done = subprocess.run(['bash', str(_CHECK_LOCAL_NETWORK), '--host', host], capture_output=True, text=True,
                          timeout=90)
    if done.returncode == 0:
        entry['alerted'] = False
    if done.returncode != LAN_CHECK_TCC_EXIT or entry.get('alerted'):
        return []
    entry['alerted'] = True
    return [done.stdout.strip()]


def start_unknown_reaper(config, state, now, rows, rpc_call, release, act=None):
    """A worker still start_unknown after 10 minutes gets its brief once more; at 20 minutes, with the resend
    done, it is released and its issue put back to ready-for-agent, with one Urgent (#1962). The book is
    state['start_unknown']; a row whose host could not be read is left for a later pass. An antigravity row on
    agy's sign-in screen is released at once instead: its host is marked, its issue put back, and one
    coordinator line per host names script/agy-signin-host.sh (#1967). Returns the notices."""
    book = state.setdefault('start_unknown', {})
    seen, notices, agy_hosts = set(), [], set()
    for w in rows or []:
        if not isinstance(w, dict) or not w.get('dispatchId'):
            continue
        if w.get('_host_read') is False:
            if w['dispatchId'] in book:
                seen.add(w['dispatchId'])
            continue
        if (w.get('_state') or _worker_state(w)) != 'start_unknown':
            continue
        did = w['dispatchId']
        if release_held(state, did):
            continue
        seen.add(did)
        entry = book.setdefault(did, {'at': now})
        if entry.get('reaped'):
            continue
        if _start_unknown_agent(w) in ('antigravity', 'agy'):
            host = start_unknown_agy_host(config, w, rpc_call, now)
            if host is not None:
                closed = release(w)
                if closed not in ('closed', 'kept:no_handle'):
                    log_fleet_watch('start_unknown %s: agy sign-in screen, release %s, retry next pass' % (did, closed))
                    continue
                entry['reaped'] = True
                log_fleet_watch('start_unknown %s: agy sign-in screen on %s: released, terminal %s%s' % (
                    did, host, closed, _start_unknown_relabel(w, act)))
                if host not in agy_hosts:
                    agy_hosts.add(host)
                    notices.append(_agy_signin_line(host))
                continue
        if not entry.get('resent_at'):
            if now - entry['at'] >= START_UNKNOWN_RESEND_SECONDS:
                sent = resend_brief(rpc_call, w)
                if sent:
                    entry['resent_at'] = now
                log_fleet_watch('start_unknown %s: brief resent%s' % (did, '' if sent else ' failed, retry next pass'))
            continue
        if (now - entry['at'] < START_UNKNOWN_REAP_SECONDS
                or now - entry['resent_at'] < START_UNKNOWN_REAP_SECONDS - START_UNKNOWN_RESEND_SECONDS):
            continue
        closed = release(w)
        if closed not in ('closed', 'kept:no_handle'):
            log_fleet_watch('start_unknown %s: release %s, retry next pass' % (did, closed))
            continue
        entry['reaped'] = True
        line = 'start_unknown %s did not start in %d minutes after a resent brief: released, terminal %s%s' % (
            did, (now - entry['at']) // 60, closed, _start_unknown_relabel(w, act))
        log_fleet_watch(line)
        notices.append(Urgent(line))
    for did in list(book):
        if did not in seen:
            book.pop(did)
    return notices


QUIET_READY_RESEND_SECONDS = 5 * 60
QUIET_READY_REAP_SECONDS = 15 * 60  # from the real send time
QUIET_READY_CAP_SECONDS = 30 * 60  # an open entry that decided nothing by now is left to the stall ladder
_CLAUDE_RULE_RE = re.compile(r'^\s*─{10,}\s*$')
_CLAUDE_INPUT_RE = re.compile(r'^\s*❯')
_CLAUDE_ACTIVE_RE = re.compile(r'esc to interrupt|^\s*[⏺●]|^\s*[✻✽✶✳✢]\s*\S.*…|^\s*[✻✽✶✳✢]\s+\S.* for \d+[smh]\b', re.M)


def screen_class(text, agent):
    """'active' when a Claude screen shows a turn (agent text, tool call, spinner, `esc to interrupt`, a finished-turn `✻ ... for 4m` line), 'idle'
    when it shows the input box with no such line, else 'unknown' (#2137). The brief text decides nothing: it
    looks the same unsent, sent with no turn, and sent with a turn. Any other agent is 'unknown'."""
    if agent != 'claude' or not isinstance(text, str):
        return 'unknown'
    if _CLAUDE_ACTIVE_RE.search(text):
        return 'active'
    lines = text.splitlines()
    if any(_CLAUDE_INPUT_RE.match(line) and _CLAUDE_RULE_RE.match(lines[i - 1]) for i, line in enumerate(lines) if i):
        return 'idle'
    return 'unknown'


def _quiet_ready_screen(rpc_call, handle, host):
    """The terminal's screen text, or None when it cannot be read."""
    try:
        read = rpc_call('terminal', 'read', '--terminal', handle, '--screen', *_env_args(host))
    except SEND_ERRORS:
        return None
    term = (read or {}).get('terminal') if isinstance(read, dict) else None
    tail = (term.get('tail') if 'tail' in term else term.get('screen')) if isinstance(term, dict) else None
    text = '\n'.join(str(line) for line in tail) if isinstance(tail, list) else tail
    return text if isinstance(text, str) else None


def _orca_own_notice(m):
    return str(m.get('id') or '').startswith('msg_rest_') or 'brief may not have been submitted' in str(m.get('subject') or '').lower()


def _quiet_ready_mailed(messages, did, handle):
    """True when the worker itself sent mail: its payload names the dispatch, or it came from its terminal. Orca's
    own notices (`msg_rest_*` ids, "brief may not have been submitted" and their replies) carry the same dispatch
    and terminal but are not the worker speaking, so they never count."""
    for m in messages or []:
        if isinstance(m, dict) and not _orca_own_notice(m) and (_message_payload(m).get('dispatchId') == did or (handle and m.get('from') == handle)):
            return True
    return False


def quiet_ready_reaper(config, state, now, rows, rpc_call, release, act=None, messages=None, holds_ok=True):
    """A live `ready` Claude worker whose screen shows no turn gets its brief once more after 5 minutes, and is
    released (issue back to ready-for-agent, one Urgent) when the screen still shows no turn 15 minutes after the
    real send (#2137). Orca lists such a worker as started, so start_unknown_reaper never sees it. The terminal
    output time plays no part: only the screen class, mail from the dispatch and the Orca row decide.

    The book is state['quiet_ready'] by dispatch: {at, resent_at, done}, `done` one of started, mail, not_ready,
    released, cap. A closed entry stays until the dispatch leaves a good inventory, so it never re-arms. A gap
    (host unread, holds not ok, failed or unknown screen) keeps an entry and its timers and takes no action.
    Returns the notices."""
    book = state.setdefault('quiet_ready', {})
    present, notices = set(), []
    for w in rows or []:
        if not isinstance(w, dict) or not w.get('dispatchId'):
            continue
        did = w['dispatchId']
        present.add(did)
        entry = book.get(did)
        if entry and entry.get('done'):
            continue
        if w.get('_host_read') is False or not holds_ok or release_held(state, did):
            continue
        host = w.get('_host') or ''
        handle = w.get('_host_terminal') or worker_terminal_handle(w)
        if (w.get('_state') or _worker_state(w)) != 'ready' or not worker_row_is_live(w):
            if entry:
                entry['done'] = 'not_ready'
            continue
        if _quiet_ready_mailed(messages, did, handle):
            if entry:
                entry['done'] = 'mail'
            continue
        text = _quiet_ready_screen(rpc_call, handle, host) if handle else None
        cls = screen_class(text, _start_unknown_agent(w))
        if cls == 'active':
            if entry:
                entry['done'] = 'started'
            continue
        if entry is None:
            if cls == 'idle':
                book[did] = {'at': now}
            continue
        if now - entry['at'] >= QUIET_READY_CAP_SECONDS:
            entry['done'] = 'cap'
            log_fleet_watch('quiet_ready %s: no decision in 30 minutes, left to the stall ladder' % did)
            continue
        if cls != 'idle':
            continue
        resent_at = entry.get('resent_at')
        if not resent_at:
            if now - entry['at'] >= QUIET_READY_RESEND_SECONDS:
                if resend_brief(rpc_call, w):
                    entry['resent_at'] = time.time()
                    log_fleet_watch('quiet_ready %s: brief resent' % did)
                else:
                    log_fleet_watch('quiet_ready %s: brief resend failed, retry next pass' % did)
            continue
        waited = time.time() - resent_at
        if waited < QUIET_READY_REAP_SECONDS:
            continue
        closed = release(w)
        if closed not in ('closed', 'kept:no_handle'):
            log_fleet_watch('quiet_ready %s: release %s, retry next pass' % (did, closed))
            continue
        entry['done'] = 'released'
        line = 'quiet_ready %s showed no turn %d minutes after a resent brief: released, terminal %s%s' % (
            did, waited // 60, closed, _start_unknown_relabel(w, act))
        log_fleet_watch(line)
        notices.append(Urgent(line))
    for did in list(book):
        if did not in present:
            book.pop(did)
    return notices


def reaper_owned(state):
    """Dispatches the start_unknown and open quiet_ready reapers are handling, which the stall ladder leaves alone."""
    open_quiet = {d for d, e in (state.get('quiet_ready') or {}).items() if not (e or {}).get('done')}
    return set(state.get('start_unknown') or {}) | open_quiet


PARKED_UNREAD_SECONDS = 2 * 60
PARKED_UNREAD_REPEAT_SECONDS = 30 * 60
PARKED_UNREAD_CONFIRM_SECONDS = 3
# A running turn: the footer hint, or the live spinner line, which ends in `…` or `… (12s · ...)`.
_CLAUDE_BUSY_RE = re.compile(r'esc to interrupt|^\s*[✻✽✶✳✢·]\s+\S[^…]*…\s*(\(.*)?$|^\s*[⏺●]\s+(\S+…\s*$|\S[^…]*…\s*\()', re.M)


def claude_prompt_idle(text, agent):
    """True when a Claude screen shows its input box and no running turn (#2867). Unlike screen_class, a finished
    turn above the box is idle here. Only the lines after the last prompt the worker got decide. Any other agent
    or screen (a permission menu, a failed read) is False."""
    if agent != 'claude' or not isinstance(text, str):
        return False
    lines = text.splitlines()
    boxes = [i for i, line in enumerate(lines) if i and _CLAUDE_INPUT_RE.match(line) and _CLAUDE_RULE_RE.match(lines[i - 1])]
    if not boxes:
        return False
    start = max((i for i in range(boxes[-1]) if _CLAUDE_INPUT_RE.match(lines[i])), default=0)
    return not _CLAUDE_BUSY_RE.search('\n'.join(lines[start:]))


def _parked_unread_recovery(w, host):
    """The command that relaunches a parked worker on its own host and worktree, for the coordinator to run.
    A row without the start details gives the inspect command instead."""
    did, run, task = w['dispatchId'], run_id_for_stall_restart(w), worker_task_id(w)
    path = worker_checkout_path({'workspace': w.get('_host_workspace')} if w.get('_host_workspace') else w)
    agent, _, model = worker_agent_id(w).partition('/')
    model = model or worker_model_id(w)
    if not (run and task and path and agent):
        return shlex.join(['orca', 'orchestration', 'worker-show', '--dispatch', did])
    # usage-gate-hook.py refuses a direct remote worker-start.
    start = ['bash', str(Path(__file__).with_name('start-remote-worker.sh'))] if w.get('_host') else ['orca', 'orchestration', 'worker-start']
    start += ['--run', run, '--task', task, '--retry-of', did, '--worktree', 'path:' + path, '--agent', agent]
    start += (['--model', model] if model else []) + (['--on', host] if w.get('_host') else ['--environment', 'local'])
    stop = ['bash', str(Path(__file__).with_name('release-worker.sh')), '--live', did]
    return shlex.join(stop) + ' && ' + shlex.join(start)


def parked_unread_pass(config, state, now, rows, rpc_call, sleep=time.sleep):
    """One Urgent alert for a live worker idle at its prompt while mail to it sat unread over 2 minutes (#2867).

    Orca stores a worker's mail under `dispatch:<id>` in the inbox of the worker's host, so that inbox is read, not
    the pass's. A hit is read again a few seconds later, since Orca hands queued mail over as a turn ends. This only
    reads: it never types into a terminal. state['parked_unread'] holds the last alert time by dispatch. It repeats
    after 30 minutes while the mail is unread; it clears when the mail is read or the dispatch is gone."""
    book = state.setdefault('parked_unread', {})
    live = {w['dispatchId']: w for w in rows or [] if isinstance(w, dict) and w.get('dispatchId') and holds_pass_terminal(w)}
    for did in list(book):
        if did not in live:
            book.pop(did)
    due = [w for did, w in live.items() if w.get('_host_read') is not False and _start_unknown_agent(w) == 'claude']

    def handle_of(w):
        return w.get('_host_terminal') or worker_terminal_handle(w)

    def read_inboxes(workers):
        boxes = {}
        for host in {w.get('_host') or '' for w in workers}:
            try:
                inbox = rpc_call('orchestration', 'inbox', '--limit', str(INBOX_LIMIT), '--full', *_env_args(host))
                if not isinstance(inbox['messages'], list):
                    raise TypeError('messages is not a list')
                boxes[host] = [m for m in inbox['messages'] if isinstance(m, dict)]
            except (*SEND_ERRORS, TypeError) as error:
                log_fleet_watch('parked_unread: inbox of %s not read: %r' % (host or 'this host', error))
        return boxes

    def stale_mail(w, messages):
        handle = handle_of(w)
        targets = {'dispatch:' + w['dispatchId'], handle} - {''}
        return [m for m in messages if m.get('to_handle') in targets and not m.get('read') and m.get('from_handle') != handle
                and (wait_log_line_age_seconds(str(m.get('created_at')), now) or 0) > PARKED_UNREAD_SECONDS]

    def parked(workers):
        boxes, found = read_inboxes(workers), []
        for w in workers:
            host, handle = w.get('_host') or '', handle_of(w)
            if host not in boxes:
                continue
            mail = stale_mail(w, boxes[host])
            if not mail:
                book.pop(w['dispatchId'], None)
            elif (handle and now - book.get(w['dispatchId'], float('-inf')) >= PARKED_UNREAD_REPEAT_SECONDS
                    and claude_prompt_idle(_quiet_ready_screen(rpc_call, handle, host), 'claude')):
                found.append((w, mail))
        return found

    found = parked(due)
    if found:
        sleep(PARKED_UNREAD_CONFIRM_SECONDS)
        found = parked([w for w, _mail in found])
    names = environment_name_by_id() if any(w.get('_host') for w, _mail in found) else {}
    notices = []
    for w, mail in found:
        did, host = w['dispatchId'], w.get('_host') or ''
        shown = names.get(host, host) or config.get('local_host') or 'local'
        path = worker_checkout_path({'workspace': w.get('_host_workspace')} if w.get('_host_workspace') else w)
        waited = max(wait_log_line_age_seconds(m['created_at'], now) for m in mail)
        line = 'HIGH parked_unread %s on %s in %s: idle at its prompt with %d unread message(s) for %d minutes (%s); a relaunch gets a new dispatch, so send it that mail again; recover: %s' % (
            did, shown, path or 'unknown worktree', len(mail), waited // 60, ', '.join(str(m.get('id')) for m in mail),
            _parked_unread_recovery(w, shown))
        book[did] = now
        log_fleet_watch(line)
        notices.append(Urgent(line))
    return notices


ACTIVE_WORKER_PAGES = 10


def host_workers(rpc_call, on):
    """One host's worker rows: the newest page of the list plus every page of the active list (#1947).

    The list runs to thousands of rows, so only its newest page is read; every running worker holds an
    active terminal, so the active pages cover the rest. Returns None when the active list runs past
    ACTIVE_WORKER_PAGES pages or a page is not a list. Raises the read error."""
    first = rpc_call('orchestration', 'worker-list', *on) or {}
    rows = first.get('workers') if isinstance(first, dict) else None
    if not isinstance(rows, list):
        return None
    rows = [w for w in rows if isinstance(w, dict)]
    cursor = None
    for _page in range(ACTIVE_WORKER_PAGES):
        args = ['orchestration', 'worker-list', '--terminal-state', 'active', *on]
        if cursor:
            args += ['--cursor', cursor]
        page = rpc_call(*args) or {}
        more = page.get('workers') if isinstance(page, dict) else None
        if not isinstance(more, list):
            return None
        rows += [w for w in more if isinstance(w, dict)]
        cursor = page.get('nextCursor') or None
        if not cursor:
            return rows
    return None


ORPHAN_IDLE_SECONDS = 15 * 60
WORKTREE_SWEEP_GRACE_SECONDS = 5 * 60
_PR_OPEN_TRUNCATION_LIMIT = 50
_WORKER_TITLE_RE = re.compile(r'^#\d+\|[\w-]+')
_RUN_TITLE_RE = re.compile(r'^([\w.-]+) run \d+\b')
_RUN_WORKTREE_RE = re.compile(r'^auto-([\w.-]+)-run-\d+')
RUN_ENDED_STATUSES = frozenset({'completed'})  # automation run records; other statuses are not known to end a run
_PROTECTED_WORKTREE_NAMES = frozenset({
    'spookfish', 'sailfish', 'muggle-scratch', 'muggle-live',
    '_live-check', 'evidence', 'shots', 'wt', 'orca-rh',
})
_PROTECTED_WORKTREE_PREFIXES = ('_checks', 'walk-', 'slot-', 'muggle-', '_live-check', 'lead-')
_PROTECTED_WORKTREE_BRANCHES = frozenset({'main', 'master', 'staging', 'production', 'head'})
_SETUP_TERMINAL_TITLES = frozenset({'Setup', '初始設定'})
_KNOWN_TEST_OUTPUT_DIRS = (
    'test-results',
    'playwright-report',
    'blob-report',
    'coverage',
)
_KNOWN_TEST_OUTPUT_FOLDERS = frozenset(
    prefix + d
    for prefix in ('', 'web/')
    for d in _KNOWN_TEST_OUTPUT_DIRS
)
_KNOWN_TEST_OUTPUT_PREFIXES = tuple(sorted(f + '/' for f in _KNOWN_TEST_OUTPUT_FOLDERS))
_WTCHK_RE = re.compile(r'WTCHK\|(\d+)\|([01])\|([01u])\|([01u])\|([01u])\|([0-9a-f]{40,64}|u)\|EOR')
_WTKL_RE = re.compile(r'WTKL\|(\d+)\|([^|\r\n]+)\|EOR')
_WTUO_RE = re.compile(r'WTUO\|(\d+)\|([^|\r\n]+)\|EOR')
_WTCLEAN_RE = re.compile(r'WTCLEAN\|([01])\|([^|\r\n]+)\|EOR')
_COMMIT_SHA_RE = re.compile(r'^[0-9a-f]{40,64}$')
_REMOTE_WT_SAFETY_PY = '\n'.join((
    'import base64, json, os, subprocess, sys',
    'paths = json.loads(base64.b64decode(sys.argv[2]).decode("utf-8"))',
    'PREFIXES = %r' % (_KNOWN_TEST_OUTPUT_PREFIXES,),
    'def known_dir(rel):',
    '    if not rel or rel.startswith("/"):',
    '        return ""',
    '    parts = rel.split("/")',
    '    if any(x in ("", ".", "..") for x in parts[:-1]) or parts[-1] in (".", ".."):',
    '        return ""',
    '    for pf in PREFIXES:',
    '        if rel.startswith(pf) and len(rel) > len(pf):',
    '            return pf[:-1]',
    '    return ""',
    'def g(p, *a):',
    '    try:',
    '        return subprocess.run(["git", "-C", p, "--no-optional-locks", *a], capture_output=True, text=True, timeout=10)',
    '    except Exception:',
    '        return None',
    'for i, p in enumerate(paths):',
    '    lk = 1 if (os.path.exists(p + ".lock") or os.path.exists(os.path.join(p, ".lock"))) else 0',
    '    td, ut, m, h = "u", "u", "u", "u"',
    '    kl, uo = set(), []',
    '    if os.path.isdir(p):',
    '        r = g(p, "status", "--porcelain", "-z", "--untracked-files=all")',
    '        if r is not None and r.returncode == 0:',
    '            tdirty = False',
    '            toks = r.stdout.split("\\0")',
    '            j = 0',
    '            while j < len(toks):',
    '                e = toks[j]; j += 1',
    '                if not e:',
    '                    continue',
    '                if len(e) < 4 or e[2] != " ":',
    '                    tdirty = True; continue',
    '                xy, rel = e[:2], e[3:]',
    '                if xy == "??":',
    '                    kd = known_dir(rel)',
    '                    if kd:',
    '                        kl.add(kd)',
    '                    else:',
    '                        uo.append(rel)',
    '                else:',
    '                    tdirty = True',
    '                    if xy[0] in ("R", "C") or xy[1] in ("R", "C"):',
    '                        j += 1',
    '            td = "1" if tdirty else "0"',
    '            ut = "1" if (kl or uo) else "0"',
    '        rh = g(p, "rev-parse", "HEAD")',
    '        if rh is not None and rh.returncode == 0:',
    '            h = rh.stdout.strip()',
    '        m = "0"',
    '        for ref in ("refs/remotes/origin/main", "refs/remotes/origin/master"):',
    '            rv = g(p, "rev-parse", "--verify", "-q", ref)',
    '            if rv is not None and rv.returncode == 0:',
    '                rm = g(p, "merge-base", "--is-ancestor", "HEAD", ref)',
    '                m = "1" if (rm is not None and rm.returncode == 0) else ("0" if (rm is not None and rm.returncode == 1) else "u")',
    '                break',
    '    print("WTCHK|%d|%d|%s|%s|%s|%s|EOR" % (i, lk, td, ut, m, h))',
    '    for d in sorted(kl):',
    '        print("WTKL|%d|%s|EOR" % (i, d))',
    '    if uo:',
    '        nm = sorted(uo)[0].replace("|", "_").replace("\\r", "").replace("\\n", "")[:48] or "untracked"',
    '        print("WTUO|%d|%s|EOR" % (i, nm))',
))
_REMOTE_WT_CLEAN_PY = '\n'.join((
    'import base64, json, os, subprocess, sys',
    'cfg = json.loads(base64.b64decode(sys.argv[2]).decode("utf-8"))',
    'p = cfg["path"].rstrip("/")',
    'allowed = set(cfg["folders"])',
    'expected_head = cfg["head"]',
    'PREFIXES = %r' % (_KNOWN_TEST_OUTPUT_PREFIXES,),
    'def known_dir(rel):',
    '    if not rel or rel.startswith("/"):',
    '        return ""',
    '    parts = rel.split("/")',
    '    if any(x in ("", ".", "..") for x in parts[:-1]) or parts[-1] in (".", ".."):',
    '        return ""',
    '    for pf in PREFIXES:',
    '        if rel.startswith(pf) and len(rel) > len(pf):',
    '            return pf[:-1]',
    '    return ""',
    'def g(*a):',
    '    try:',
    '        return subprocess.run(["git", "-C", p, "--no-optional-locks", *a], capture_output=True, text=True, timeout=10)',
    '    except Exception:',
    '        return None',
    'def run():',
    '    if not p or not os.path.isdir(p) or os.path.exists(p + ".lock") or os.path.exists(os.path.join(p, ".lock")):',
    '        return "0|locked_or_missing"',
    '    rh = g("rev-parse", "HEAD")',
    '    if rh is None or rh.returncode != 0 or rh.stdout.strip() != expected_head:',
    '        return "0|head_mismatch"',
    '    rs = g("status", "--porcelain", "-z", "--untracked-files=all")',
    '    if rs is None or rs.returncode != 0:',
    '        return "0|status_failed"',
    '    root_real = os.path.realpath(p)',
    '    toks = rs.stdout.split("\\0")',
    '    targets = []',
    '    j = 0',
    '    while j < len(toks):',
    '        e = toks[j]; j += 1',
    '        if not e:',
    '            continue',
    '        if len(e) < 4 or e[2] != " ":',
    '            return "0|tracked_dirty"',
    '        xy, rel = e[:2], e[3:]',
    '        if xy != "??":',
    '            return "0|tracked_dirty"',
    '        kd = known_dir(rel)',
    '        if not kd or kd not in allowed:',
    '            return "0|other_untracked"',
    '        cur = p',
    '        parts = rel.split("/")',
    '        for seg in parts[:-1]:',
    '            cur = os.path.join(cur, seg)',
    '            if os.path.islink(cur):',
    '                return "0|symlink"',
    '        target = os.path.join(cur, parts[-1])',
    '        parent_real = os.path.realpath(os.path.dirname(target))',
    '        if parent_real != root_real and not parent_real.startswith(root_real + os.sep):',
    '            return "0|escape"',
    '        targets.append((target, kd))',
    '    for target, _kd in targets:',
    '        try:',
    '            os.unlink(target)',
    '        except FileNotFoundError:',
    '            pass',
    '        except OSError:',
    '            return "0|unlink_failed"',
    '    pruned = set()',
    '    for target, kd in targets:',
    '        stop = os.path.normpath(os.path.join(p, kd))',
    '        cur = os.path.normpath(os.path.dirname(target))',
    '        while cur not in pruned:',
    '            if cur != stop and not cur.startswith(stop + os.sep):',
    '                break',
    '            pruned.add(cur)',
    '            try:',
    '                os.rmdir(cur)',
    '            except OSError:',
    '                break',
    '            if cur == stop:',
    '                break',
    '            cur = os.path.dirname(cur)',
    '    return "1|ok"',
    'print("WTCLEAN|%s|EOR" % run())',
))


def _norm_worktree_path(path):
    if not isinstance(path, str):
        return ''
    cleaned = path.strip()
    return '/' if cleaned == '/' else cleaned.rstrip('/')


def _path_overlaps(path, targets):
    if not path:
        return False
    for target in targets:
        if not target:
            continue
        if path == target or path.startswith(target + '/') or target.startswith(path + '/'):
            return True
    return False


def _is_idle_ms(last, now, threshold):
    return (not isinstance(last, bool) and isinstance(last, (int, float)) and last > 0
            and now - last / 1000.0 >= threshold)


def _is_protected_worktree_path(path):
    """True when `path` is empty, root, or matches a protected workspace name or prefix (#3230)."""
    norm = _norm_worktree_path(path)
    if not norm or norm == '/':
        return True
    parts = [p for p in norm.split('/') if p]
    if not parts:
        return True
    base = parts[-1]
    if base in _PROTECTED_WORKTREE_NAMES or any(base.startswith(p) for p in _PROTECTED_WORKTREE_PREFIXES):
        return True
    for seg in parts[:-1]:
        if (seg in ('spookfish', 'sailfish', 'muggle-scratch', 'muggle-live', 'orca-rh')
                or seg.startswith(('muggle-', 'walk-', 'slot-', '_checks', 'lead-'))):
            return True
    return False


def _is_protected_worktree_branch(branch):
    low = (branch or '').strip().lower()
    if not low:
        return False
    return low in _PROTECTED_WORKTREE_BRANCHES or low.startswith('archive/')


def _host_worktrees(rpc_call, env):
    """List worktree dicts on `env`, or None when unreadable or truncated (fail closed)."""
    try:
        listed = rpc_call('worktree', 'list', *_env_args(env))
    except SEND_ERRORS:
        return None
    if not isinstance(listed, dict) or listed.get('truncated') is True:
        return None
    rows = listed.get('worktrees')
    if not isinstance(rows, list):
        return None
    return [w for w in rows if isinstance(w, dict)]


def _main_worktree_paths(config, worktrees):
    """Normalized main checkout paths from config repo_roots and Orca worktree list entries."""
    mains = set()
    cfg = config if isinstance(config, dict) else {}
    for source in (cfg.get('repo_roots'), (cfg.get('babysit') or {}).get('repo_roots'),
                   (cfg.get('issue_scan') or {}).get('repo_roots')):
        for p in iter_repo_root_paths(source):
            norm = _norm_worktree_path(p)
            if norm:
                mains.add(norm)
    for wt in worktrees or ():
        if not isinstance(wt, dict):
            continue
        git_info = wt.get('git') if isinstance(wt.get('git'), dict) else {}
        if wt.get('isMainWorktree') is True or git_info.get('isMainWorktree') is True:
            norm = _norm_worktree_path(wt.get('path') or git_info.get('path') or '')
            if norm:
                mains.add(norm)
    return mains


def _is_linked_worker_worktree(wt, main_paths):
    """True only for a linked non-main, non-bare, non-pinned, non-protected Git worker worktree (#3230)."""
    if not isinstance(wt, dict) or wt.get('isArchived') or wt.get('isPinned'):
        return False
    git_info = wt.get('git') if isinstance(wt.get('git'), dict) else {}
    is_main = wt.get('isMainWorktree')
    if is_main is None:
        is_main = git_info.get('isMainWorktree')
    if is_main is not False or git_info.get('isMainWorktree') is True:
        return False
    if wt.get('isBare') or git_info.get('isBare'):
        return False
    project_id = str(wt.get('projectId') or '').strip()
    if project_id.startswith(('folder:', 'repo:')):
        return False
    path = _norm_worktree_path(wt.get('path') or '')
    if not path or _is_protected_worktree_path(path) or _path_overlaps(path, main_paths):
        return False
    branch = _git_branch_short_from_ref(wt.get('branch') or git_info.get('branch') or '')
    if _is_protected_worktree_branch(branch):
        return False
    return True


def _known_test_output_dir(rel_path):
    """Return the allowlisted test output folder for an untracked relative path, or '' (#3241)."""
    if not isinstance(rel_path, str) or not rel_path or rel_path.startswith('/'):
        return ''
    parts = rel_path.split('/')
    if any(p in ('', '.', '..') for p in parts[:-1]) or parts[-1] in ('.', '..'):
        return ''
    for prefix in _KNOWN_TEST_OUTPUT_PREFIXES:
        if rel_path.startswith(prefix) and len(rel_path) > len(prefix):
            return prefix[:-1]
    return ''


def _parse_git_status_porcelain_z(raw):
    """Split `git status --porcelain -z --untracked-files=all` into (tracked_dirty, untracked_paths) (#3241)."""
    tracked_dirty = False
    untracked = []
    tokens = (raw or '').split('\0')
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if not entry:
            continue
        if len(entry) < 4 or entry[2] != ' ':
            tracked_dirty = True
            continue
        xy, rel = entry[:2], entry[3:]
        if xy == '??':
            untracked.append(rel)
        else:
            tracked_dirty = True
            if xy[0] in ('R', 'C') or xy[1] in ('R', 'C'):
                i += 1
    return tracked_dirty, sorted(untracked)


def _classify_untracked(paths):
    """Split untracked relative paths into (known_leftover_folders, other_untracked_paths) (#3241)."""
    known = set()
    other = []
    for rel in sorted(paths or ()):
        folder = _known_test_output_dir(rel)
        if folder:
            known.add(folder)
        else:
            other.append(rel)
    return sorted(known), other


def _normalize_safety(safety):
    """Validate and normalize a local, remote, or test safety dict; returns None when unreadable (#3241)."""
    if not isinstance(safety, dict):
        return None
    locked = safety.get('locked')
    in_main = safety.get('in_main')
    head = str(safety.get('head') or '').strip()
    if not isinstance(locked, bool) or not isinstance(in_main, bool) or not _COMMIT_SHA_RE.match(head):
        return None
    if any(k in safety for k in ('tracked_dirty', 'untracked', 'known_leftovers', 'other_untracked')):
        tracked_dirty = safety.get('tracked_dirty')
        if not isinstance(tracked_dirty, bool):
            return None
        if 'known_leftovers' in safety or 'other_untracked' in safety:
            kl = safety.get('known_leftovers')
            ou = safety.get('other_untracked')
            if not isinstance(kl, list) or not isinstance(ou, list):
                return None
            known_leftovers = []
            other_untracked = [str(x) for x in ou]
            for folder in kl:
                if folder in _KNOWN_TEST_OUTPUT_FOLDERS:
                    known_leftovers.append(folder)
                else:
                    other_untracked.append(str(folder))
            untracked = [str(x) for x in (safety.get('untracked') or ())]
        else:
            raw_untracked = safety.get('untracked')
            if not isinstance(raw_untracked, list):
                return None
            untracked = [str(x) for x in raw_untracked]
            known_leftovers, other_untracked = _classify_untracked(untracked)
    else:
        dirty = safety.get('dirty')
        if not isinstance(dirty, bool):
            return None
        tracked_dirty = dirty
        untracked = []
        known_leftovers = []
        other_untracked = []
    return {
        'locked': locked,
        'tracked_dirty': tracked_dirty,
        'untracked': sorted(untracked),
        'known_leftovers': sorted(set(known_leftovers)),
        'other_untracked': sorted(other_untracked),
        'in_main': in_main,
        'head': head,
    }


def _format_untracked_skip_reason(names):
    cleaned = [str(n) for n in (names or ()) if n]
    if not cleaned:
        return 'untracked file'
    if len(cleaned) == 1:
        return 'untracked file %s' % cleaned[0]
    return 'untracked file %s (+%d more)' % (cleaned[0], len(cleaned) - 1)


def _local_worktree_git_safety(path, run=subprocess.run):
    """Inspect a local worktree for lock files, tracked changes, untracked files, HEAD SHA, and origin/main ancestry (#3230, #3241).

    Returns a safety dict or None when unreadable (fail closed)."""
    norm = _norm_worktree_path(path)
    if not norm or not os.path.isdir(norm):
        return None
    locked = os.path.exists(norm + '.lock') or os.path.exists(os.path.join(norm, '.lock'))

    def git_call(*args):
        try:
            return run(['git', '-C', norm, '--no-optional-locks', *args], capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError, UnicodeError):
            return None

    st = git_call('status', '--porcelain', '-z', '--untracked-files=all')
    if st is None or getattr(st, 'returncode', 1) != 0:
        return None
    tracked_dirty, untracked = _parse_git_status_porcelain_z(getattr(st, 'stdout', '') or '')
    known_leftovers, other_untracked = _classify_untracked(untracked)
    hd = git_call('rev-parse', 'HEAD')
    if hd is None or getattr(hd, 'returncode', 1) != 0:
        return None
    head = (getattr(hd, 'stdout', '') or '').strip()
    if not _COMMIT_SHA_RE.match(head):
        return None
    in_main = False
    for ref in ('refs/remotes/origin/main', 'refs/remotes/origin/master'):
        rv = git_call('rev-parse', '--verify', '-q', ref)
        if rv is not None and getattr(rv, 'returncode', 1) == 0:
            rm = git_call('merge-base', '--is-ancestor', 'HEAD', ref)
            if rm is None:
                return None
            rc = getattr(rm, 'returncode', 2)
            if rc == 0:
                in_main = True
            elif rc == 1:
                in_main = False
            else:
                return None
            break
    return {
        'locked': locked,
        'tracked_dirty': tracked_dirty,
        'untracked': untracked,
        'known_leftovers': known_leftovers,
        'other_untracked': other_untracked,
        'dirty': tracked_dirty or bool(untracked),
        'in_main': in_main,
        'head': head,
    }


def _local_clean_known_leftovers(path, safety, run=subprocess.run):
    """Delete only the exact known test output untracked files from `safety` in local worktree `path` (#3241)."""
    norm = _norm_worktree_path(path)
    if not norm or not os.path.isdir(norm):
        return False
    if os.path.exists(norm + '.lock') or os.path.exists(os.path.join(norm, '.lock')):
        return False
    expected_head = str((safety or {}).get('head') or '').strip()
    allowed_folders = set((safety or {}).get('known_leftovers') or ()) & _KNOWN_TEST_OUTPUT_FOLDERS
    untracked = list((safety or {}).get('untracked') or ())
    if not expected_head or not allowed_folders or not untracked:
        return False
    try:
        hd = run(['git', '-C', norm, '--no-optional-locks', 'rev-parse', 'HEAD'],
                 capture_output=True, text=True, timeout=10)
        st = run(['git', '-C', norm, '--no-optional-locks', 'status', '--porcelain', '-z', '--untracked-files=all'],
                 capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return False
    if getattr(hd, 'returncode', 1) != 0 or (getattr(hd, 'stdout', '') or '').strip() != expected_head:
        return False
    if getattr(st, 'returncode', 1) != 0:
        return False
    live_tracked_dirty, live_untracked = _parse_git_status_porcelain_z(getattr(st, 'stdout', '') or '')
    if live_tracked_dirty:
        return False
    live_known, live_other = _classify_untracked(live_untracked)
    if live_other or not set(live_known).issubset(allowed_folders):
        return False
    root_real = os.path.realpath(norm)
    targets = []
    for rel in untracked:
        folder = _known_test_output_dir(rel)
        if not folder or folder not in allowed_folders:
            return False
        cur = norm
        parts = rel.split('/')
        for seg in parts[:-1]:
            cur = os.path.join(cur, seg)
            if os.path.islink(cur):
                return False
        target = os.path.join(cur, parts[-1])
        parent_real = os.path.realpath(os.path.dirname(target))
        if parent_real != root_real and not parent_real.startswith(root_real + os.sep):
            return False
        targets.append((target, folder))
    for target, _folder in targets:
        try:
            os.unlink(target)
        except FileNotFoundError:
            pass
        except OSError:
            return False
    pruned = set()
    for target, folder in targets:
        stop = os.path.normpath(os.path.join(norm, folder))
        cur = os.path.normpath(os.path.dirname(target))
        while cur not in pruned:
            if cur != stop and not cur.startswith(stop + os.sep):
                break
            pruned.add(cur)
            try:
                os.rmdir(cur)
            except OSError:
                break
            if cur == stop:
                break
            cur = os.path.dirname(cur)
    return True


def _parse_remote_worktree_safety(lines, paths):
    """Parse batched WTCHK/WTKL/WTUO lines from a remote probe terminal into {path: safety_dict_or_None} (#3230, #3241)."""
    if not any(str(line).strip() == PROBE_END_LINE for line in lines or ()):
        return {}
    kl_by_idx, uo_by_idx = {}, {}
    for line in lines or ():
        text = str(line)
        m_kl = _WTKL_RE.search(text)
        if m_kl:
            kl_by_idx.setdefault(int(m_kl.group(1)), []).append(m_kl.group(2).strip())
        m_uo = _WTUO_RE.search(text)
        if m_uo:
            uo_by_idx.setdefault(int(m_uo.group(1)), []).append(m_uo.group(2).strip())
    out = {}
    for line in lines or ():
        match = _WTCHK_RE.search(str(line))
        if not match:
            continue
        idx = int(match.group(1))
        if idx < 0 or idx >= len(paths):
            continue
        locked = match.group(2) == '1'
        td_tok, ut_tok, m_tok, h_tok = match.group(3), match.group(4), match.group(5), match.group(6)
        if td_tok == 'u' or ut_tok == 'u' or m_tok == 'u' or h_tok == 'u':
            out[paths[idx]] = None
            continue
        known_leftovers = []
        other_untracked = list(uo_by_idx.get(idx, ()))
        for folder in kl_by_idx.get(idx, ()):
            if folder in _KNOWN_TEST_OUTPUT_FOLDERS:
                known_leftovers.append(folder)
            else:
                other_untracked.append(folder)
        known_leftovers = sorted(set(known_leftovers))
        other_untracked = sorted(set(other_untracked))
        if (ut_tok == '1' and not (known_leftovers or other_untracked)) or (
            ut_tok == '0' and (known_leftovers or other_untracked)
        ):
            out[paths[idx]] = None
            continue
        out[paths[idx]] = {
            'locked': locked,
            'tracked_dirty': td_tok == '1',
            'untracked': other_untracked + [f + '/' for f in known_leftovers],
            'known_leftovers': known_leftovers,
            'other_untracked': other_untracked,
            'dirty': (td_tok == '1') or (ut_tok == '1'),
            'in_main': m_tok == '1',
            'head': h_tok,
        }
    return out


def _remote_worktrees_git_safety(rpc_call, env, paths, worktrees):
    """Probe candidate worktrees on remote host `env` in one temporary probe terminal (#3230). Fail closed on error."""
    if not paths:
        return {}
    rows = [r for r in worktrees or () if isinstance(r, dict) and r.get('path') and not r.get('isArchived')]
    rows.sort(key=lambda r: not r.get('isMainWorktree'))
    if not rows:
        return {}
    script_b64 = base64.b64encode(_REMOTE_WT_SAFETY_PY.encode('utf-8')).decode('ascii')
    paths_b64 = base64.b64encode(json.dumps(list(paths)).encode('utf-8')).decode('ascii')
    cmd = 'python3 -c "import base64,sys;exec(base64.b64decode(sys.argv[1]))" %s %s; echo %s' % (
        script_b64, paths_b64, PROBE_END_LINE,
    )
    try:
        created = rpc_call('terminal', 'create', '--environment', env,
                           '--worktree', 'path:%s' % rows[0]['path'], '--command', cmd)
    except SEND_ERRORS:
        return {}
    handle = ((created or {}).get('terminal') or {}).get('handle')
    if not handle:
        return {}
    try:
        read = _probe_output_until_end(rpc_call, env, handle, PROBE_DEADLINE_SECONDS)
    except SEND_ERRORS:
        return {}
    finally:
        close_worker_terminal(rpc_call, handle, env)
    tail = ((read or {}).get('terminal') or {}).get('tail') or []
    return _parse_remote_worktree_safety(tail, paths)


def _remote_clean_known_leftovers(rpc_call, env, path, safety, worktrees):
    """Delete only known test output leftovers on remote host `env` after re-verifying safety on host (#3241)."""
    rows = [r for r in worktrees or () if isinstance(r, dict) and r.get('path') and not r.get('isArchived')]
    rows.sort(key=lambda r: not r.get('isMainWorktree'))
    folders = sorted(set((safety or {}).get('known_leftovers') or ()) & _KNOWN_TEST_OUTPUT_FOLDERS)
    head = str((safety or {}).get('head') or '').strip()
    if not rows or not path or not folders or not _COMMIT_SHA_RE.match(head):
        return False
    script_b64 = base64.b64encode(_REMOTE_WT_CLEAN_PY.encode('utf-8')).decode('ascii')
    payload = {'path': path, 'folders': folders, 'head': head}
    payload_b64 = base64.b64encode(json.dumps(payload).encode('utf-8')).decode('ascii')
    cmd = 'python3 -c "import base64,sys;exec(base64.b64decode(sys.argv[1]))" %s %s; echo %s' % (
        script_b64, payload_b64, PROBE_END_LINE,
    )
    try:
        created = rpc_call('terminal', 'create', '--environment', env,
                           '--worktree', 'path:%s' % rows[0]['path'], '--command', cmd)
    except SEND_ERRORS:
        return False
    handle = ((created or {}).get('terminal') or {}).get('handle')
    if not handle:
        return False
    try:
        read = _probe_output_until_end(rpc_call, env, handle, PROBE_DEADLINE_SECONDS)
    except SEND_ERRORS:
        return False
    finally:
        close_worker_terminal(rpc_call, handle, env)
    tail = ((read or {}).get('terminal') or {}).get('tail') or []
    if not any(str(line).strip() == PROBE_END_LINE for line in tail):
        return False
    for line in tail:
        match = _WTCLEAN_RE.search(str(line))
        if match:
            return match.group(1) == '1'
    return False


def _worktrees_git_safety(rpc_call, env, paths, worktrees):
    """Map each candidate worktree path on `env` to its git+lock safety dict, or None when unreadable."""
    if not env:
        return {p: _local_worktree_git_safety(p) for p in paths}
    return _remote_worktrees_git_safety(rpc_call, env, paths, worktrees)


def _clean_worktree_known_leftovers(rpc_call, env, path, safety, worktrees):
    """Remove only known test output leftovers on `env` before re-checking worktree safety (#3241)."""
    if not env:
        return _local_clean_known_leftovers(path, safety)
    return _remote_clean_known_leftovers(rpc_call, env, path, safety, worktrees)


def _worktree_github_repo(wt, config):
    """owner/repo for a worktree from Orca projectId (`github:owner/repo`), else config repo_roots."""
    if isinstance(wt, dict):
        pid = str(wt.get('projectId') or '').strip()
        if pid.startswith('github:'):
            repo = pid[len('github:'):].strip()
            if '/' in repo:
                return repo
        path = _norm_worktree_path(wt.get('path') or '')
        if path:
            return repo_for_worker({'workspace': path}, config) or ''
    return ''


def _is_setup_or_worktree_shell(title, path):
    """True for an Orca `Setup` (or `初始設定`) terminal or a default shell terminal titled after its worktree folder."""
    if not path:
        return False
    stripped = title.strip()
    if stripped in _SETUP_TERMINAL_TITLES:
        return True
    base = path.split('/')[-1]
    return bool(base) and stripped == base


def _terminal_holds_worktree(t, live_handles):
    """True when terminal `t` is a live agent, active worker/run, or guarded terminal holding its worktree."""
    handle = t.get('handle') or ''
    if not handle or handle in live_handles or close_guard(handle):
        return True
    if t.get('connected') is False:
        return False
    if t.get('agentIdentity'):
        return True
    title = str(t.get('title') or '')
    return bool(_WORKER_TITLE_RE.match(title) or _RUN_TITLE_RE.match(title))


def _sweep_live_state(rows, hosts, state=None):
    """Return (unread_envs, live_handles, live_paths) for terminal and worktree sweeps."""
    names = environment_name_by_id() if any(hosts or ()) else {}
    unread, live_handles, live_paths = set(_UNREAD_WORKER_HOSTS), set(), set()
    for row in rows or ():
        if not isinstance(row, dict):
            continue
        host = row.get('_host') or ''
        if row.get('_host_read') is False:
            unread.add(names.get(host) or host)
        if not holds_pass_terminal(row):
            continue
        live_handles.add(row.get('_host_terminal') or worker_terminal_handle(row))
        ws = row.get('_host_workspace') or worker_checkout_path(row)
        live_paths.add(_norm_worktree_path(ws.split('::', 1)[1] if '::' in ws else ws))
    if isinstance(state, dict):
        for pend in (state.get('stall_pending_start') or {}).values():
            if not isinstance(pend, dict) or pend.get('started') or pend.get('gave_up'):
                continue
            snap = pend.get('row_snapshot')
            if isinstance(snap, dict):
                ws = snap.get('_host_workspace') or worker_checkout_path(snap)
                live_paths.add(_norm_worktree_path(ws.split('::', 1)[1] if '::' in ws else ws))
    live_handles.discard('')
    live_paths.discard('')
    return unread, live_handles, live_paths


def run_terminal_job(title, path):
    """The job of an automation run terminal (`<job> run N` title or `auto-<job>-run-<n>` worktree), else ''."""
    m = _RUN_TITLE_RE.match(title) or _RUN_WORKTREE_RE.match(path.split('/')[-1])
    return m.group(1) if m else ''


def run_records_ended(rpc_call, env):
    """Worktree paths of the automation runs that the Orca record on `env` says completed (#2002). A failed read is none."""
    try:
        runs = (rpc_call('automations', 'runs', '--limit', '100', *_env_args(env)) or {}).get('runs')
    except SEND_ERRORS:
        return set()
    out = set()
    for r in runs if isinstance(runs, list) else ():
        ws = str(r.get('workspaceId') or '') if isinstance(r, dict) else ''
        if isinstance(r, dict) and r.get('status') in RUN_ENDED_STATUSES and '::' in ws:
            out.add(ws.split('::', 1)[1].rstrip('/'))
    return out


def run_tail_finished(rpc_call, handle, env, job):
    """True when the terminal's tail holds the wrapper's `ok <job>` or `FAILED <job>` reply line (#2002)."""
    try:
        read = rpc_call('terminal', 'read', '--terminal', handle, '--limit', '200', *_env_args(env))
    except SEND_ERRORS:
        return False
    tail = ((read or {}).get('terminal') or {}).get('tail') or []
    reply = re.compile(r'\s*(?:ok|FAILED) %s(?=[:\s])' % re.escape(job))
    return any(reply.match(str(line)) for line in tail)


def orphan_terminal_sweep(config, now, rpc_call, hosts, rows, dry_run=None):
    """Close orphaned worker (`#N|role`), automation run (`<job> run N` or `auto-<job>-run-<n>`), `Setup`
    (and Traditional Chinese `初始設定`), and default worktree-named shell terminals that no live row holds on
    each fleet host (#1963, #3230, #3241). Worker, `Setup`/`初始設定`, and worktree-named shell terminals close
    when idle 15 minutes or more; `Setup`/`初始設定` and worktree-named shell terminals also require a linked
    non-main, non-protected worker worktree with no live dispatch and no live agent terminal (failing closed if
    `worktree list` cannot be read). A run terminal whose job has finished closes without that wait (#2002): its
    Orca run record is `completed`, or its tail has the job's `ok <job>` or `FAILED <job>` reply line. `hosts`
    are environment names, '' for this host; `rows` are the pass's fleet_rows. A host whose terminal list cannot
    be read, whose rows carry `_host_read: False`, or whose worker list fleet_rows could not read, is skipped. A
    terminal with no lastOutputAt counts as not idle. Closing goes through close_worker_terminal, so close_guard
    keeps the coordinator's and live terminals. With `dry_run`, each terminal it would close is passed to
    dry_run as one line and nothing is closed. Returns the handles closed."""
    ended_by_env = {}
    unread, live_handles, live_paths = _sweep_live_state(rows, hosts)
    closed = []
    for env in hosts or ():
        if env in unread:
            continue
        try:
            terms = (rpc_call('terminal', 'list', *_env_args(env)) or {}).get('terminals')
        except SEND_ERRORS:
            continue
        if not isinstance(terms, list):
            continue
        closing_handles = set()
        shell_candidates = []
        for t in terms:
            if not isinstance(t, dict) or not t.get('handle'):
                continue
            handle, title = t['handle'], str(t.get('title') or '')
            path = _norm_worktree_path(t.get('worktreePath') or '')
            if not (_WORKER_TITLE_RE.match(title) or _RUN_TITLE_RE.match(title)
                    or _RUN_WORKTREE_RE.match(path.split('/')[-1])):
                if _is_setup_or_worktree_shell(title, path) and not t.get('agentIdentity'):
                    shell_candidates.append((t, handle, title, path))
                continue
            if handle in live_handles or _path_overlaps(path, live_paths) or close_guard(handle):
                continue
            last = t.get('lastOutputAt')  # ms; 0 or a bool is no known output time
            idle = _is_idle_ms(last, now, ORPHAN_IDLE_SECONDS)
            job = '' if _WORKER_TITLE_RE.match(title) else run_terminal_job(title, path)
            if not idle and not (job and _run_job_finished(rpc_call, env, handle, path, job, ended_by_env)):
                continue
            if dry_run is not None:
                how = 'idle %dm' % ((now - last / 1000.0) // 60) if idle else 'run finished'
                dry_run('orphan sweep: would close %s (%s) on %s, %s' % (handle, title, env or 'this host', how))
                closing_handles.add(handle)
            elif close_worker_terminal(rpc_call, handle, env) == 'closed':
                closed.append(handle)
                closing_handles.add(handle)
        if not shell_candidates:
            continue
        worktrees = _host_worktrees(rpc_call, env)
        if worktrees is None:
            continue
        main_paths = _main_worktree_paths(config, worktrees)
        linked_paths = {
            _norm_worktree_path(wt.get('path') or '')
            for wt in worktrees if _is_linked_worker_worktree(wt, main_paths)
        }
        held_paths = set(live_paths)
        for other in terms:
            if not isinstance(other, dict) or not other.get('handle') or other['handle'] in closing_handles:
                continue
            if _terminal_holds_worktree(other, live_handles):
                op = _norm_worktree_path(other.get('worktreePath') or '')
                if op:
                    held_paths.add(op)
        for t, handle, title, path in shell_candidates:
            if handle in live_handles or close_guard(handle):
                continue
            if path not in linked_paths or _path_overlaps(path, held_paths):
                continue
            last = t.get('lastOutputAt')
            if not _is_idle_ms(last, now, ORPHAN_IDLE_SECONDS):
                continue
            if dry_run is not None:
                dry_run('orphan sweep: would close %s (%s) on %s, idle %dm' % (
                    handle, title, env or 'this host', (now - last / 1000.0) // 60))
            elif close_worker_terminal(rpc_call, handle, env) == 'closed':
                closed.append(handle)
    return closed


def finished_worktree_sweep(config, state, now, rpc_call, hosts, rows,
                            pr_fetch=None, open_pr_fetch=None, commit_pr_fetch=None,
                            git_safety=None, clean_leftovers=None, dry_run=None):
    """Remove settled linked worker worktrees across fleet hosts via `orca worktree rm --delete-branch` (#3230, #3241).

    Removes a worktree only when all hold: it is a linked non-main worker worktree (not protected, not `lead-*`,
    not under `orca-rh`, not pinned, not on a protected or `archive/*` branch), no live dispatch or live
    agent/guarded terminal holds it, GitHub open PRs for its repo were read cleanly and none matches its branch
    or head, it is past WORKTREE_SWEEP_GRACE_SECONDS (5 min), and the host git+lock check confirms no `.lock`
    file, no changed tracked files, no non-allowlisted untracked files, and no unmerged local commits (on-disk
    HEAD is an ancestor of `origin/main` or `origin/master`, matches a `MERGED` PR's `headRefOid`, or links via
    GitHub `commits/SHA/pulls` to a PR with `merged_at` set and no open PR). When every other condition passes
    and the only leftovers are known test output folders (`test-results/`, `playwright-report/`, `blob-report/`,
    `coverage/` at top level or under `web/`), deletes only those leftovers, re-checks safety, and removes the
    worktree without `--force`. Logs one skip line per merged-PR worktree until its skip reason changes. Fails
    closed with zero deletions when any worker, terminal, worktree, git probe, or GitHub PR list cannot be read.
    Returns `[(env, path), ...]` removed (empty under `dry_run`)."""
    pr_fetch = pr_fetch or fetch_prs
    open_pr_fetch = open_pr_fetch or fetch_open_prs
    commit_pr_fetch = commit_pr_fetch or fetch_commit_prs
    git_safety = git_safety or _worktrees_git_safety
    clean_leftovers = clean_leftovers or _clean_worktree_known_leftovers
    hosts = sweep_hosts(config) if hosts is None else hosts
    unread, live_handles, live_paths = _sweep_live_state(rows, hosts, state)
    seen = state.setdefault('worktree_sweep_seen', {}) if isinstance(state, dict) else None
    skip_logged = state.setdefault('worktree_sweep_skipped', {}) if isinstance(state, dict) else None
    open_prs_by_repo, all_prs_by_repo, commit_prs_by_key = {}, {}, {}

    def get_open_prs(repo):
        if repo not in open_prs_by_repo:
            try:
                res = open_pr_fetch(repo)
            except (*SEND_ERRORS, OSError, subprocess.SubprocessError, ValueError):
                res = None
            if isinstance(res, list) and len(res) >= _PR_OPEN_TRUNCATION_LIMIT:
                log_fleet_watch('worktree sweep: skipping %s (open PR list hit %d row cap)' % (
                    repo, _PR_OPEN_TRUNCATION_LIMIT))
                res = None
            open_prs_by_repo[repo] = res if isinstance(res, list) else None
        return open_prs_by_repo[repo]

    def get_all_prs(repo):
        if repo not in all_prs_by_repo:
            try:
                res = pr_fetch(repo)
            except (*SEND_ERRORS, OSError, subprocess.SubprocessError, ValueError):
                res = None
            all_prs_by_repo[repo] = res if isinstance(res, list) else None
        return all_prs_by_repo[repo]

    def get_commit_prs(repo, sha):
        key = (repo, sha)
        if key not in commit_prs_by_key:
            try:
                res = commit_pr_fetch(repo, sha)
            except (*SEND_ERRORS, OSError, subprocess.SubprocessError, ValueError):
                res = None
            commit_prs_by_key[key] = res if isinstance(res, list) else None
        return commit_prs_by_key[key]

    def record_skip(skey, path, env, reason):
        if dry_run is not None:
            dry_run('worktree sweep: would skip %s on %s reason=%s' % (path, env or 'this host', reason))
            return
        if skip_logged is not None and skip_logged.get(skey) == reason:
            return
        log_fleet_watch('worktree sweep: skipped %s on %s reason=%s' % (path, env or 'local', reason))
        if skip_logged is not None:
            skip_logged[skey] = reason

    removed = []
    for env in hosts or ():
        if pass_deadline_reached():
            break
        if env in unread:
            continue
        try:
            terms = (rpc_call('terminal', 'list', *_env_args(env)) or {}).get('terminals')
        except SEND_ERRORS:
            continue
        if not isinstance(terms, list):
            continue
        worktrees = _host_worktrees(rpc_call, env)
        if worktrees is None:
            continue
        main_paths = _main_worktree_paths(config, worktrees)
        listed_paths = {_norm_worktree_path(wt.get('path') or '') for wt in worktrees}
        listed_paths.discard('')
        if dry_run is None:
            prefix = env + '::'
            for book in (seen, skip_logged):
                if book is None:
                    continue
                for key in list(book):
                    if key.startswith(prefix) and key[len(prefix):] not in listed_paths:
                        book.pop(key, None)
        candidates = []
        for wt in worktrees:
            if pass_deadline_reached():
                break
            if not _is_linked_worker_worktree(wt, main_paths):
                continue
            path = _norm_worktree_path(wt.get('path') or '')
            if _path_overlaps(path, live_paths):
                continue
            grace = WORKTREE_SWEEP_GRACE_SECONDS
            held = False
            for t in terms:
                if not isinstance(t, dict):
                    continue
                t_path = _norm_worktree_path(t.get('worktreePath') or '')
                if not t_path or not (t_path == path or t_path.startswith(path + '/')):
                    continue
                if _terminal_holds_worktree(t, live_handles):
                    held = True
                    break
                if not _is_idle_ms(t.get('lastOutputAt'), now, grace):
                    held = True
                    break
            if held:
                continue
            git_info = wt.get('git') if isinstance(wt.get('git'), dict) else {}
            branch = _git_branch_short_from_ref(wt.get('branch') or git_info.get('branch') or '')
            head = str(wt.get('head') or git_info.get('head') or '').strip()
            repo = _worktree_github_repo(wt, config)
            if not repo:
                continue
            open_prs = get_open_prs(repo)
            if open_prs is None:
                continue
            if any(isinstance(p, dict) and ((branch and p.get('headRefName') == branch)
                                            or (head and p.get('headRefOid') == head))
                   for p in open_prs):
                continue
            settled_prs = []
            merged_pr_from_list = None
            is_completed = str(wt.get('workspaceStatus') or '').strip() == 'completed'
            if branch:
                all_prs = get_all_prs(repo)
                if all_prs is None:
                    continue
                if any(isinstance(p, dict) and p.get('state') == 'OPEN' and p.get('headRefName') == branch
                       for p in all_prs):
                    continue
                settled_prs = [
                    p for p in all_prs
                    if isinstance(p, dict)
                    and p.get('state') in ('MERGED', 'CLOSED')
                    and (p.get('headRefName') == branch or (head and p.get('headRefOid') == head))
                ]
                merged_pr_from_list = next((p for p in settled_prs if p.get('state') == 'MERGED'), None)
            elif head:
                all_prs = get_all_prs(repo)
                if all_prs is None:
                    continue
                merged_pr_from_list = next(
                    (p for p in all_prs
                     if isinstance(p, dict) and p.get('state') == 'MERGED' and p.get('headRefOid') == head),
                    None,
                )
            pr_timestamps = [ts for p in settled_prs for ts in (_parse_iso_ts(p.get('updatedAt')),) if ts is not None]
            if pr_timestamps and now - max(pr_timestamps) < grace:
                continue
            last_act = wt.get('lastActivityAt')
            if not isinstance(last_act, bool) and isinstance(last_act, (int, float)) and last_act > 0:
                if now - last_act / 1000.0 < grace:
                    continue
            else:
                if seen is None:
                    continue
                skey = '%s::%s' % (env, path)
                first_seen = seen.get(skey)
                if isinstance(first_seen, bool) or not isinstance(first_seen, (int, float)):
                    if dry_run is None:
                        seen[skey] = now
                    continue
                if now - first_seen < grace:
                    continue
            candidates.append((path, branch, repo, open_prs, merged_pr_from_list, bool(settled_prs), is_completed))
        if not candidates or pass_deadline_reached():
            continue
        safety_map = git_safety(rpc_call, env, [c[0] for c in candidates], worktrees)
        if not isinstance(safety_map, dict):
            for path, _branch, _repo, _open_prs, merged_pr_from_list, _has_settled, _is_comp in candidates:
                if merged_pr_from_list is not None:
                    record_skip('%s::%s' % (env, path), path, env, 'unreadable')
            continue
        for path, branch, repo, open_prs, merged_pr_from_list, has_settled_pr, is_completed in candidates:
            if pass_deadline_reached():
                break
            skey = '%s::%s' % (env, path)
            safety = _normalize_safety(safety_map.get(path))
            if safety is None:
                if merged_pr_from_list is not None:
                    record_skip(skey, path, env, 'unreadable')
                continue
            disk_head = safety['head']
            if any(isinstance(p, dict) and p.get('headRefOid') == disk_head for p in open_prs):
                continue
            merged_pr = merged_pr_from_list
            merged_proof = ''
            commit_pr_unreadable = False
            has_open_commit_pr = False
            too_recent = False
            skip_pre_reason = ''
            if safety['locked']:
                skip_pre_reason = 'locked'
            elif safety['tracked_dirty']:
                skip_pre_reason = 'changed file'
            elif safety['other_untracked']:
                skip_pre_reason = _format_untracked_skip_reason(safety['other_untracked'])

            if skip_pre_reason and merged_pr is not None:
                record_skip(skey, path, env, skip_pre_reason)
                continue

            if safety['in_main']:
                if not branch or has_settled_pr or is_completed:
                    merged_proof = 'in_main'
            else:
                all_prs = get_all_prs(repo)
                if all_prs is None:
                    if merged_pr is not None:
                        record_skip(skey, path, env, 'unreadable')
                    continue
                merged_match = next(
                    (p for p in all_prs
                     if isinstance(p, dict) and p.get('state') == 'MERGED' and p.get('headRefOid') == disk_head),
                    None,
                )
                if merged_match is not None:
                    ts = _parse_iso_ts(merged_match.get('updatedAt'))
                    if ts is not None and now - ts < WORKTREE_SWEEP_GRACE_SECONDS:
                        too_recent = True
                    else:
                        merged_proof = 'PR #%s MERGED' % merged_match.get('number')
                        merged_pr = merged_pr or merged_match
                else:
                    commit_prs = get_commit_prs(repo, disk_head)
                    if commit_prs is None:
                        commit_pr_unreadable = True
                    elif any(isinstance(p, dict) and str(p.get('state') or '').lower() == 'open' for p in commit_prs):
                        has_open_commit_pr = True
                    else:
                        commit_merged = next(
                            (p for p in commit_prs
                             if isinstance(p, dict) and isinstance(p.get('merged_at'), str)
                             and bool(p.get('merged_at').strip())),
                            None,
                        )
                        if commit_merged is not None:
                            ts_list = [
                                ts for k in ('updated_at', 'merged_at')
                                for ts in (_parse_iso_ts(commit_merged.get(k)),) if ts is not None
                            ]
                            if ts_list and now - max(ts_list) < WORKTREE_SWEEP_GRACE_SECONDS:
                                too_recent = True
                            else:
                                merged_proof = 'PR #%s MERGED' % commit_merged.get('number')
                                merged_pr = merged_pr or commit_merged

            if has_open_commit_pr or too_recent:
                continue
            if skip_pre_reason:
                if merged_pr is not None:
                    record_skip(skey, path, env, skip_pre_reason)
                continue
            if not merged_proof:
                if merged_pr is not None:
                    record_skip(skey, path, env, 'unreadable' if commit_pr_unreadable else 'commit not merged')
                continue

            if safety['known_leftovers']:
                if dry_run is not None:
                    dry_run('worktree sweep: would clean leftovers (%s) and remove %s (%s) on %s' % (
                        ', '.join(safety['known_leftovers']), path, merged_proof, env or 'this host'))
                    continue
                if not clean_leftovers(rpc_call, env, path, safety, worktrees):
                    if merged_pr is not None:
                        record_skip(skey, path, env, 'unreadable')
                    continue
                safety2_map = git_safety(rpc_call, env, [path], worktrees)
                safety2 = _normalize_safety(safety2_map.get(path)) if isinstance(safety2_map, dict) else None
                if safety2 is None:
                    if merged_pr is not None:
                        record_skip(skey, path, env, 'unreadable')
                    continue
                if safety2['locked']:
                    if merged_pr is not None:
                        record_skip(skey, path, env, 'locked')
                    continue
                if safety2['tracked_dirty']:
                    if merged_pr is not None:
                        record_skip(skey, path, env, 'changed file')
                    continue
                if safety2['other_untracked'] or safety2['known_leftovers']:
                    if merged_pr is not None:
                        names = safety2['other_untracked'] or safety2['untracked'] or safety2['known_leftovers']
                        record_skip(skey, path, env, _format_untracked_skip_reason(names))
                    continue
                if safety2['head'] != disk_head:
                    if merged_pr is not None:
                        record_skip(skey, path, env, 'commit not merged')
                    continue

            if dry_run is not None:
                dry_run('worktree sweep: would remove %s (%s) on %s' % (path, merged_proof, env or 'this host'))
            else:
                try:
                    rpc_call('worktree', 'rm', *_env_args(env), '--worktree', 'path:' + path, '--delete-branch')
                except SEND_ERRORS as error:
                    log_fleet_watch('worktree sweep: failed to remove %s on %s: %r' % (
                        path, env or 'this host', error))
                    continue
                log_fleet_watch('worktree sweep: removed %s on %s branch=%s commit=%s reason=%s' % (
                    path, env or 'local', branch or '(detached)', disk_head, merged_proof))
                if seen is not None:
                    seen.pop(skey, None)
                if skip_logged is not None:
                    skip_logged.pop(skey, None)
                removed.append((env, path))
    return removed


def _run_job_finished(rpc_call, env, handle, path, job, ended_by_env):
    """True when the run record on `env` says this run's worktree completed, or the tail shows its reply line. The
    record is read once per host per pass (#2002)."""
    if env not in ended_by_env:
        ended_by_env[env] = run_records_ended(rpc_call, env)
    return (bool(path) and path.rstrip('/') in ended_by_env[env]) or run_tail_finished(rpc_call, handle, env, job)


def sweep_hosts(config):
    """'' for this host plus every Orca environment name except the coordinator's own."""
    local = (config or {}).get('local_host')
    return [''] + sorted(n for n in set(environment_name_by_id().values()) if n and n != local)


def _set_row_host(row, config, state=None):
    """Tag a coordinator row with `_host`, `_state` and `_repo`, the fields every release reads (#1958)."""
    row['_host'] = remote_environment(row) if worker_is_remote(row, config) else ''
    row['_state'] = _worker_state(row)
    own = (state or {}).get('own_dispatches') or {}
    rec = own.get(row.get('dispatchId')) if isinstance(own, dict) else None
    row['_repo'] = repo_for_worker(row, config) or (rec.get('repo') if isinstance(rec, dict) else '') or ''
    row.setdefault('_host_read', True)
    return row


def fleet_rows(config, coordinator_rows, hosts, rpc_call, state=None):
    """The pass's worker rows, one per dispatchId (#1958). The coordinator row is the base; for a remote
    dispatch the host's own row adds `_state` and the terminal handle (`_host_terminal`). The host fields stay
    in underscore keys, so the passes that read `terminal` or `projection` see the row as before.
    A host that cannot be read sets `_host_read: False` on its rows and is kept in _UNREAD_WORKER_HOSTS, even with
    no coordinator row on it. Host rows the coordinator lacks are dropped."""
    names = environment_name_by_id() if any(hosts or ()) else {}
    on_host, unread = {}, set()
    _UNREAD_WORKER_HOSTS.clear()
    for env in hosts or ():
        if not env:
            continue
        try:
            listed = host_workers(rpc_call, _env_args(env))
        except SEND_ERRORS:
            listed = None
        if listed is None:
            unread.add(env)
            _UNREAD_WORKER_HOSTS.add(env)
            continue
        for w in listed:
            if w.get('dispatchId'):
                on_host.setdefault(w['dispatchId'], w)
    rows, index = [], {}
    for raw in coordinator_rows or []:
        if not isinstance(raw, dict):
            continue
        did = raw.get('dispatchId')
        row = dict(raw)
        if did in index:
            rows[index[did]].update({k: v for k, v in row.items() if v is not None})
            continue
        _set_row_host(row, config, state)
        host = row['_host']
        if host:
            mine = on_host.get(did)
            if mine is not None:
                row['_state'] = _worker_state(mine) or row['_state']
                handle = worker_terminal_handle(mine)
                if handle:
                    row['_host_terminal'] = handle
                workspace = worker_worktree_selector(mine)
                if workspace:
                    row['_host_workspace'] = workspace
            row['_host_read'] = (names.get(host) or host) not in unread
        if did:
            index[did] = len(rows)
        rows.append(row)
    return rows


def release_worker_by_fragment(fragment, config, rpc_call, hosts, allow_live=False):
    """release-worker.sh: release the one dispatch, or close the one terminal, whose id contains `fragment` (#1947).

    Every host's worker list and terminal list is read. More than one match, or none, closes nothing. The
    coordinator's terminal, the caller's and a terminal another live dispatch uses are never closed; a live
    target needs allow_live. A dispatch goes through release_worker (#1958). Returns (exit code, message)."""
    fragment = (fragment or '').strip()
    if len(fragment) < 4:
        return 2, 'give at least 4 characters of a dispatch, task or terminal id'
    rows, terminals = [], []
    for env in hosts:
        on = _env_args(env)
        try:
            listed = host_workers(rpc_call, on)
            if listed is None:
                return 1, 'cannot read the worker list on %s; nothing closed' % (env or 'this host')
            rows += [_set_row_host(dict(w), config) if not env else dict(w, _host=env) for w in listed]
            for t in (rpc_call('terminal', 'list', *on) or {}).get('terminals') or []:
                if isinstance(t, dict) and t.get('handle'):
                    terminals.append((env, t))
        except SEND_ERRORS as error:
            return 1, 'cannot read %s: %r; nothing closed' % (env or 'this host', error)
    protect_pass_terminals(config, rows)
    try:
        for run in (rpc_call('orchestration', 'run-list', '--full') or {}).get('runs') or []:
            if isinstance(run, dict) and isinstance(run.get('coordinator_handle'), str):
                _PROTECTED_HANDLES.add(run['coordinator_handle'].strip())
    except SEND_ERRORS:
        return 1, 'cannot read the run list to find the coordinator; nothing closed'
    # A remote worker shows here without a terminal and on its host with one: the host's row comes first.
    rows.sort(key=lambda w: not w.get('_host'))
    found = {}
    for w in rows:
        did = w.get('dispatchId') or ''
        if did and did not in found and any(fragment in i for i in (did, w.get('taskId') or '', worker_terminal_handle(w)) if i):
            found[did] = w
    matched_handles = {worker_terminal_handle(w) for w in found.values()}
    bare = [(env, t) for env, t in terminals if fragment in t['handle'] and t['handle'] not in matched_handles]
    if len(found) + len(bare) != 1:
        names = sorted(found) + [t['handle'] for _e, t in bare]
        return 1, ('no worker or terminal matches %s' % fragment if not names
                   else '%s matches %d: %s; give more of the id' % (fragment, len(names), ' '.join(names)))
    if bare:
        env, t = bare[0]
        handle, did, row = t['handle'], '', None
    else:
        did = next(iter(found))
        row = row_for_dispatch(rows, did)
        env = row.get('_host') or ''
        handle = resolve_worker_terminal(rpc_call, did, env, worker_terminal_handle(row))
        row['_host_terminal'] = handle
    why = close_guard(handle, did)
    if why and why != 'no_handle':
        return 1, 'refused: %s is %s; nothing closed' % (handle, why)
    if row is not None and worker_row_is_live(row) and not allow_live:
        return 1, 'refused: %s is still live; pass --live to stop it; nothing closed' % did
    if row is not None and handle not in {t['handle'] for e, t in terminals if e == env}:
        # The terminal is already gone from the host's list: release without closing it (#1999). The flag stops
        # release_worker from asking worker-show again, which can still name the gone handle. The handle stays on
        # the row for the heavy-gate release, so a job started with only ORCA_TERMINAL_HANDLE still stops (#2482).
        row.update(_host_terminal=handle, _terminal_gone=True)
        handle = ''
    result = release_worker(rpc_call, row) if row is not None else close_worker_terminal(rpc_call, handle, env)
    if result == 'kept:no_handle' and row is not None:
        return 0, '%s released; terminal already gone on %s' % (did, env or 'this host')
    if result != 'closed':
        return 1, '%s released, terminal %s' % (did or handle, result)
    try:
        still = any(t.get('handle') == handle
                    for t in (rpc_call('terminal', 'list', *_env_args(env)) or {}).get('terminals') or [])
    except SEND_ERRORS:
        return 1, '%s closed on %s, but the terminal list could not be read to confirm' % (handle, env or 'this host')
    if still:
        return 1, '%s still listed on %s after close' % (handle, env or 'this host')
    return 0, '%s released; terminal %s closed on %s and gone from its terminal list' % (
        did or '(no dispatch)', handle, env or 'this host')


def stop_and_release_stalled(rpc_call, worker, dispatch_id, environment=''):
    """The one place the stall ladder stops and releases a worker and archives its card (#1842).

    Returns '' on success, else the stop failure code; nothing is released when the stop fails.
    The release goes through release_worker on the row's host (#1958); a row with no `_host` takes `environment`.
    """
    worker.setdefault('dispatchId', dispatch_id)
    worker.setdefault('_host', environment or '')
    result = release_worker(rpc_call, worker)
    if result.startswith('stop_failed:'):
        return result[len('stop_failed:'):]
    set_board_status(rpc_call, worker, 'archived', worker['_host'])
    return ''


def worktree_head(worker):
    """HEAD sha of a worker checkout on this machine, or '' when it cannot be read."""
    path = safe_workspace_path(worker_checkout_path(worker))
    if not path or not os.path.isdir(path):
        return ''
    try:
        proc = subprocess.run(['git', '-C', path, 'rev-parse', 'HEAD'], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return ''
    return proc.stdout.strip() if proc.returncode == 0 else ''


def stall_holds_work(worker):
    """False only for a checkout on this machine with no unpushed commits and no changed files.
    A remote or unreadable checkout counts as holding work, so it is never stopped."""
    if _unpushed_resource(worker):
        return True
    path = safe_workspace_path(worker_checkout_path(worker))
    if not path or not os.path.isdir(path):
        return True
    return worktree_has_unpushed_commits(path) or worktree_disposition(path) != 'clean'


def worker_stall_pass(config, state, now, workers, term_times, rpc_call, act=None, terminal_list_ok=True,
                     terminal_branches=None, inventory_ok=True, head_of=None, holds_work=None, pr_list=None,
                     waiting=(), reaper=()):
    """Restart our own silent workers once; report every other stalled worker once and do not stop it.

    `waiting` keeps a worker off the nudge ladder; `reaper` (the start_unknown reaper's dispatches) is left alone.

    A failed restart is parked with the recorded message. A usage-gate or host-cap refusal is retried.
    """
    cfg = config.get('worker_stall') or {}
    fixed_repo = cfg.get('label_repo')
    if not isinstance(fixed_repo, str) or not fixed_repo.strip():
        fixed_repo = ''
    else:
        fixed_repo = fixed_repo.strip()
    from_system = bool(cfg.get('from_system'))
    if not fixed_repo and not from_system:
        return [], []

    def label_target(worker):
        if fixed_repo:
            return fixed_repo
        return repo_for_worker(worker, config) or ''

    def fault_target():
        # A configured label_repo is the old single-repo behavior. System passes
        # open faults in the private fleet repo; the PR label uses the worker's repo.
        if fixed_repo and not from_system:
            return fixed_repo
        return FAULT_REPO

    stall_limit = stall_idle_limit_seconds(config)
    try:
        record_ttl = int(cfg.get('stall_restart_record_ttl_seconds', STALL_RESTART_RECORD_TTL_DEFAULT))
    except (TypeError, ValueError):
        record_ttl = STALL_RESTART_RECORD_TTL_DEFAULT
    notices = []
    log_bits = []
    if not inventory_ok:
        log_bits.append('orca_inventory_failed_stall_skipped')
        return notices, log_bits
    if not terminal_list_ok:
        log_bits.append('terminal_list_failed')
        return notices, log_bits

    bucket = state.setdefault('worker_stall', {})
    pending = state.setdefault('stall_pending_start', {})
    # Legacy one-restart records expire by age. New restarts live on own_dispatches.
    for skey in list(bucket.keys()):
        st_entry = bucket.get(skey)
        if not isinstance(st_entry, dict):
            continue
        ra = st_entry.get('restart_at')
        try:
            ra_f = float(ra) if ra is not None else None
        except (TypeError, ValueError):
            ra_f = None
        if ra_f is not None and now - ra_f >= record_ttl:
            bucket.pop(skey, None)
            pending.pop(skey, None)

    if not workers and not pending:
        log_bits.append('stall_skipped_empty_workers')
        return notices, log_bits

    for skey, pend in list(pending.items()):
        if not isinstance(pend, dict) or pend.get('started') or pend.get('gave_up'):
            continue
        row_snapshot = pend.get('row_snapshot')
        old_dispatch = pend.get('old_dispatch')
        if not row_snapshot or not old_dispatch:
            pending.pop(skey, None)
            continue
        if park_is_active(state, park_id('stall', old_dispatch), config):
            pending.pop(skey, None)
            continue
        pr_num = pend.get('pr') if isinstance(pend.get('pr'), int) else None
        repo = pend.get('repo') or ''
        if int(pend.get('failures') or 0) >= STALL_RESTART_ATTEMPTS:
            _park_own_stall(
                state, old_dispatch, now, pend.get('reason') or '', notices, log_bits, config,
                repo=repo, pr=pr_num,
            )
            pending.pop(skey, None)
            continue
        run_for_start = run_id_for_stall_restart(
            row_snapshot, pend.get('stall_restart_run_id') or '') or default_list_run_id(config)
        start_args = worker_stall_restart_start_args(row_snapshot, old_dispatch, run_for_start, config)
        if not start_args:
            line = stall_restart_start_blocked_log(old_dispatch, config, row_snapshot, run_for_start)
            if line:
                log_bits.append(line)
            continue
        try:
            result = rpc_call(*start_args)
        except SEND_ERRORS as exc:
            reason, exit_code = exception_start_failure(exc)
            if exit_code in BABYSIT_DEFERRED_EXITS:
                log_bits.append('stall_restart_deferred=%s:%s' % (old_dispatch, reason or exit_code))
                continue
            _park_own_stall(
                state, old_dispatch, now, _stall_notice_reason(reason, orchestration_failure_log_code(exc)),
                notices, log_bits, config, repo=repo, pr=pr_num,
            )
            pending.pop(skey, None)
            continue
        _record_stall_restart(state, old_dispatch, result, now, log_bits, pending)

    def grok_verifier_row(did):
        row = _own_row(state, did) or {}
        return row.get('kind') == 'verifier' and row.get('agent') == 'grok'

    def restart_own(w, did):
        if grok_verifier_row(did):
            # A stalled Grok verifier is not restarted on Grok: release it, and babysit starts the next family.
            outcome = release_worker(rpc_call, w)
            log_bits.append('grok_stall_release=%s:%s' % (did, outcome))
            return
        row = _own_row(state, did)
        key = park_id('stall', did)
        if row is not None and row.get('parked'):
            if park_is_active(state, key, config):
                return
            for name in ('parked', 'parked_at', 'park_reason', 'restarted', 'restart_at'):
                row.pop(name, None)
        elif park_is_active(state, key, config):
            return
        if _dispatch_is_pending(pending, did):
            return
        if row is not None and (row.get('retry_of') or row.get('restarted')):
            if row.get('restarted') and not row.get('retry_of') and _retry_recorded(state, did):
                return
            try:
                restarted_at = float(row.get('restart_at'))
            except (TypeError, ValueError):
                restarted_at = None
            if restarted_at is not None and now - restarted_at >= stall_limit:
                _park_own_stall(
                    state, did, now, 'still silent after restart', notices, log_bits, config,
                    repo=label_target(w) or fault_target(),
                    pr=worker_pr_number(w), fail_log=False,
                )
            return
        run_for_start = run_id_for_stall_restart(w, '') or default_list_run_id(config)
        start_args = worker_stall_restart_start_args(w, did, run_for_start, config)
        repo = label_target(w) or fault_target()
        pr_num = worker_pr_number(w)
        if not start_args:
            line = stall_restart_start_blocked_log(did, config, w, run_for_start)
            if line:
                log_bits.append(line)
            if not str(line).startswith('stall_no_sender_terminal='):
                _park_own_stall(
                    state, did, now, 'restart failed (no start args)', notices, log_bits, config,
                    repo=repo, pr=pr_num,
                )
            return
        try:
            # A restart, not a retire: stop only, on the row's host, then start again (#1958).
            rpc_call('orchestration', 'worker-stop', '--dispatch', did, *_env_args(w.get('_host') or ''))
            _remember_stall_stop(state, w, did, repo)
        except SEND_ERRORS as exc:
            reason, exit_code = exception_start_failure(exc)
            if exit_code in BABYSIT_DEFERRED_EXITS:
                log_bits.append('stall_restart_deferred=%s:%s' % (did, reason or exit_code))
                return
            _park_own_stall(
                state, did, now, _stall_notice_reason(reason, orchestration_failure_log_code(exc)),
                notices, log_bits, config, repo=repo, pr=pr_num,
            )
            return
        try:
            try:
                result = rpc_call(*start_args)
            except SEND_ERRORS as first:
                first_reason, first_code = exception_start_failure(first)
                if (first_code in BABYSIT_DEFERRED_EXITS or not startup_failure_text(first_reason)
                        or not startup_retry_taken(state, key)):
                    raise
                log_bits.append('startup_retry=%s' % did)
                result = rpc_call(*start_args)
        except SEND_ERRORS as exc:
            reason, exit_code = exception_start_failure(exc)
            if exit_code in BABYSIT_DEFERRED_EXITS:
                _defer_stall_restart(pending, w, did, run_for_start, reason, repo, pr_num)
                log_bits.append('stall_restart_deferred=%s:%s' % (did, reason or exit_code))
                return
            _park_own_stall(
                state, did, now, _stall_notice_reason(reason, orchestration_failure_log_code(exc)),
                notices, log_bits, config, repo=repo, pr=pr_num,
            )
            return
        _record_stall_restart(state, did, result, now, log_bits, pending)

    def retry_startup_failed(w, did):
        """An own worker that died at startup is released and started once more, then parked (#1221).
        Needs a startup stage or error on the row (worker-list rows carry no lastError); without one nothing fires."""
        row = _own_row(state, did)
        if row is None or row.get('startup_handled') or _retry_recorded(state, did) or grok_verifier_row(did):
            return  # babysit replaces a dead Grok verifier with the next family (ADR 0003)
        row['startup_handled'] = True
        repo = label_target(w) or fault_target()
        pr_num = worker_pr_number(w)
        if row.get('retry_of'):
            _park_own_stall(state, did, now, 'failed at startup after a retry', notices, log_bits, config,
                            repo=repo, pr=pr_num)
            return
        run_for_start = run_id_for_stall_restart(w, '') or default_list_run_id(config)
        start_args = worker_stall_restart_start_args(w, did, run_for_start, config)
        if not start_args:
            _park_own_stall(state, did, now, 'startup retry failed (no start args)', notices, log_bits, config,
                            repo=repo, pr=pr_num)
            return
        try:
            # A restart, not a retire: release only, on the row's host, then start again (#1958).
            rpc_call('orchestration', 'worker-release', '--dispatch', did, *_env_args(w.get('_host') or ''))
        except SEND_ERRORS:
            pass
        try:
            result = rpc_call(*start_args)
        except SEND_ERRORS as exc:
            reason, _exit_code = exception_start_failure(exc)
            _park_own_stall(state, did, now, _stall_notice_reason(reason, orchestration_failure_log_code(exc)),
                            notices, log_bits, config, repo=repo, pr=pr_num)
            return
        _record_stall_restart(state, did, result, now, log_bits, pending)
        log_bits.append('startup_retry=%s' % did)

    head_of = head_of or worktree_head
    holds_work = holds_work or stall_holds_work
    ladder = state.setdefault('stall_ladder', {})
    laddered = set()

    def release_issue(w, repo):
        """Put the issue back in the queue. Only an issue builder with no open PR has one to give back."""
        number = _worker_issue_number(w)
        if not number or not repo or worker_pr_number(w):
            return None
        if pr_list is not None:
            rows = pr_list(repo)
            if rows is None:
                log_bits.append('stall_issue_skipped=%d:pr_list' % number)
                return None
            if open_pr_for_issue(rows, number):
                return None
        edit = act or run_gh
        if edit(['gh', 'issue', 'edit', str(number), '--repo', repo,
                 '--add-label', 'ready-for-agent', '--remove-label', ISSUE_CLAIM_LABEL]) != 0:
            log_bits.append('stall_issue_label_failed=%d' % number)
            return None
        return number

    def climb_ladder(w, did, last_s, is_stalled):
        """Nudge once after 2 stall windows with no new commit; stop and release after 3 (owner Q6, #1842).

        Terminal output after the nudge does not reset the count, since the nudge itself makes output.
        Only a new commit does. A worker that holds unpushed commits or changed files is never stopped.
        A worker on another host has no head to read here: its own output (remote_own_output) resets the count,
        and it is never stopped.
        """
        laddered.add(did)
        if did in waiting or worker_settled_kind(w) or worker_terminal_released(w):
            ladder.pop(did, None)
            return
        # A remote checkout is not on this disk; a local path with the same name proves nothing.
        remote = worker_execution_host_id(w) != 'local'
        head = '' if remote else head_of(w) or ''
        rec = ladder.get(did)
        if isinstance(rec, dict) and head and rec.get('head') and head != rec['head']:
            ladder.pop(did, None)
            rec = None
        if not isinstance(rec, dict):
            if not is_stalled or last_s is None:
                return
            # The first pass only records the stall, so a lost state file never nudges on sight.
            ladder[did] = {'since': last_s, 'head': head}
            return
        if not rec.get('nudged_at') and not is_stalled:
            ladder.pop(did, None)
            return
        if head and not rec.get('head'):
            rec['head'] = head
        if rec.get('done') or stall_limit <= 0:
            return
        windows = (now - float(rec['since'])) / stall_limit
        environment = remote_environment(w) if worker_is_remote(w, config) else ''
        if not rec.get('nudged_at'):
            if windows < STALL_NUDGE_WINDOWS:
                return
            # Only a nudge that reached the worker starts the last window, so no worker is stopped unwarned.
            # A worker on another host is reached through the handle its own host listed (#2996).
            term = w.get('_host_terminal') or worker_terminal_handle(w)
            if not term:
                return
            text = STALL_NUDGE_TEXT % (int(now - float(rec['since'])) // 60, stall_limit // 60)
            try:
                rpc_call('terminal', 'send', '--terminal', term, '--text', text, '--enter',
                         *(('--environment', environment) if environment else ()))
            except SEND_ERRORS as error:
                log_send_failed(term, error)
                return
            rec['nudged_at'] = now
            note_remote_typing(state, w, now)
            log_bits.append('stall_nudge=%s' % did)
            return
        if windows < STALL_RELEASE_WINDOWS or now - float(rec['nudged_at']) < stall_limit:
            return
        rec['done'] = True
        if remote or holds_work(w):
            log_bits.append('stall_hold=%s' % did)
            notices.append(Urgent(
                'stalled worker %s: no new commit for %d windows after a nudge, but it holds unpushed commits '
                'or changed files (or its checkout is on another host), so fleet-watch did not stop it'
                % (did, STALL_RELEASE_WINDOWS)))
            return
        failed = stop_and_release_stalled(rpc_call, w, did, environment)
        if failed:
            log_bits.append('stall_stop_failed=%s:%s' % (did, failed))
            rec.pop('done', None)
            return
        number = release_issue(w, label_target(w))
        log_bits.append('stall_release=%s' % did)
        notices.append(Urgent(
            'stalled worker %s stopped and released: no new commit for %d windows after a nudge%s'
            % (did, STALL_RELEASE_WINDOWS, '; issue #%d is back in ready-for-agent' % number if number else '')))

    local_handles = set(term_times.keys())
    for w in workers:
        did = w.get('dispatchId')
        if not isinstance(did, str) or not did:
            continue
        if not worker_row_is_live(w):
            if worker_startup_failed(w):
                retry_startup_failed(w, did)
            continue
        # A held dispatch is never nudged, stopped or restarted; the hold notice reports it instead (#1849).
        # Nor is one the start_unknown reaper owns: it resends and releases it (#1962).
        if release_held(state, did) or did in reaper:
            continue
        # The coordinator's row can still say ready after the worker's own host says it finished: the output
        # time its terminal left behind is not a stall (#2996).
        if not holds_pass_terminal(w):
            continue
        term = worker_terminal_handle(w)
        host_id = worker_execution_host_id(w)
        if not term:
            if host_id == 'local':
                continue
            last_s = _server_as_of_epoch_seconds(w)
        else:
            last_s = _normalize_terminal_time_ms(term_times.get(term))
        is_stalled = worker_should_restart_for_terminal_stall(w, now, last_s, stall_limit)
        own = _own_row(state, did)
        # Verifier and rework workers are restarted on the same worktree; issue builders and
        # foreign workers climb the nudge, stop and release ladder.
        use_ladder = own is None or own.get('kind') == 'issue'
        if host_id != 'local':
            on_ladder = use_ladder and did in ladder
            if '_host_last_output' in w:
                # Its own host's terminal list was read this pass: its own output there is the clock (#2996).
                newest = remote_own_output(state, w)
                if on_ladder and newest is not None and newest > float(ladder[did]['since']):
                    # It printed after the output this stall counts from: that stall is over.
                    ladder.pop(did)
                    on_ladder = False
                activity = 'unknown' if newest is None else 'silent' if now - newest >= stall_limit else 'active'
                if activity == 'active' and not on_ladder:
                    continue
            else:
                # No output time from its host: its transcript decides, and the ladder counts from its last
                # tool activity.
                if not is_stalled and not on_ladder:
                    continue
                activity, newest = remote_last_activity(rpc_call, did, remote_environment(w), now, stall_limit)
            log_bits.append('remote_stall_check=%s:%s' % (did, activity))
            if activity == 'unknown' and on_ladder:
                laddered.add(did)
            if activity != 'silent':
                continue
            is_stalled = True
            if newest is not None:
                last_s = newest
        elif term not in local_handles:
            continue
        if not use_ladder:
            if is_stalled and host_id != 'local':
                # A restart stops the worker first. Its checkout is on another host and cannot be read here, so
                # it may hold unpushed work: report it and stop nothing (#2996).
                _report_remote_own_stall(state, did, notices, log_bits)
            elif is_stalled:
                restart_own(w, did)
            continue
        if is_stalled and own is None:
            _report_foreign_stall(state, did, notices, log_bits)
        climb_ladder(w, did, last_s, is_stalled)

    for did in list(ladder):
        if did not in laddered:
            ladder.pop(did, None)
    typed = state.get('remote_typed') or {}
    for did in set(typed) - {w.get('dispatchId') for w in workers}:
        typed.pop(did)
    return notices, log_bits


# Size budgets (#2996, owner 2026-12-26), in minutes: terminal silence before a nudge, silence before an urgent
# escalation, and total runtime before the worker is validated. L is also a builder whose issue has no size label.
STALL_BUDGET_MINUTES = {'S': (10, 15, 25), 'M': (20, 30, 45), 'L': (30, 45, 75), 'verifier': (15, 25, 30)}
STALL_BUDGET_KEYS = ('nudge_minutes', 'urgent_minutes', 'runtime_minutes')
VERIFIER_BUDGET_ROLES = ('qa-sdet', 'secops-finops')
BUDGET_NUDGE_TEXT = ('fleet-watch: no terminal output for %d minutes, past the %d minute budget for a size %s task. '
                     'If you are stuck or waiting on input, say what blocks you. Otherwise commit and push your '
                     'progress and carry on.')
BUDGET_RUNTIME_TEXT = ('fleet-watch: this task has run %d minutes, past the %d minute budget for a size %s task. '
                       'Commit and push your progress and send your coordinator what is left.')


def stall_budget_seconds(config, size_class):
    """(nudge, urgent, runtime) seconds for S, M, L or verifier. `worker_stall.budgets.<class>.<key>`, in minutes,
    overrides one default; a value that is not a positive number keeps the default."""
    rows = ((config or {}).get('worker_stall') or {}).get('budgets')
    row = rows.get(size_class) if isinstance(rows, dict) else None
    row = row if isinstance(row, dict) else {}
    out = []
    for key, default in zip(STALL_BUDGET_KEYS, STALL_BUDGET_MINUTES[size_class]):
        value = row.get(key, default)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or value <= 0:
            value = default
        out.append(int(value * 60))
    return tuple(out)


def stall_budget_class(worker, state, config, labels_of=None):
    """verifier, S, M or L for a worker, kept per dispatch in state['stall_budget'].

    A verifier is known by its role (qa-sdet, secops-finops). A builder takes its issue's size label. No issue, no
    size label, or labels that cannot be read give L, the most lenient; unread labels are asked again next pass."""
    did = worker.get('dispatchId')
    rec = state.setdefault('stall_budget', {}).setdefault(did, {})
    if rec.get('class') in STALL_BUDGET_MINUTES:
        return rec['class']
    own = _own_row(state, did) or {}
    if (own.get('kind') == 'verifier' or _worker_titled_verifier(worker)
            or _builder_role(worker) in VERIFIER_BUDGET_ROLES):
        rec['class'] = 'verifier'
        return 'verifier'
    number = _worker_issue_number(worker)
    fixed = ((config or {}).get('worker_stall') or {}).get('label_repo')
    repo = worker.get('_repo') or repo_for_worker(worker, config) or (fixed.strip() if isinstance(fixed, str) else '')
    if number and repo:
        names = (labels_of or issue_label_names_or_none)(repo, number)
        if names is None:
            return 'L'
        rec['class'] = next((size for size in ('L', 'M', 'S') if 'size:' + size in names), 'L')
    else:
        rec['class'] = 'L'
    return rec['class']


def worker_budget_pass(config, state, now, workers, term_times, rpc_call, children=None, waiting=(), skip=(),
                       labels_of=None, holds_work=None):
    """Validate each live worker against its size budget, by silence and by total runtime (#2996, owner 2026-12-26).

    Silence is the time since the terminal's last output (worker_output_clock). Runtime counts from the first pass
    that saw the worker. Past the nudge budget: one notice, and one nudge typed into the worker's own terminal, on
    its own host. Past the urgent budget, or past the runtime budget: one urgent line for the coordinator. Each
    line says what was inspected: the silence, the child processes (`children`, from hung_child_pass; None when
    that check did not run, which reads as not read) and the checkout. Output right after the nudge is the nudge
    itself, so the silence keeps counting through it; later output ends the episode, and a new one nudges again.
    The first pass over a budget only nudges, so the urgent line always comes at least one pass after the nudge.
    An unknown output time is reported as unknown, never as silence. A worker in `waiting` (it asked the
    coordinator something) is not counted silent, and one in `skip` (the start_unknown reaper owns it, or it
    already sent worker_done) is left alone.
    This pass only writes messages: it never stops, releases, interrupts or kills a worker.
    It runs under the same config as worker_stall_pass. Returns (notices, log_bits)."""
    cfg = config.get('worker_stall') or {}
    if not (isinstance(cfg.get('label_repo'), str) and cfg['label_repo'].strip()) and not cfg.get('from_system'):
        return [], []
    holds_work = holds_work or stall_holds_work
    book = state.setdefault('stall_budget', {})
    floor_nudge, _urgent, floor_runtime = (min(stall_budget_seconds(config, name)[i] for name in STALL_BUDGET_MINUTES)
                                           for i in range(3))
    notices, log_bits, live = [], [], set()
    # A standing verifier waits at its prompt between PRs by design: no silence or runtime budget fits it.
    standing = {rec.get('dispatch_id') for rec in (state.get('standing_verifiers') or {}).values()
                if isinstance(rec, dict)}

    def send(w, handle, text):
        if not handle:
            return False
        remote = w.get('_host') or (remote_environment(w) if worker_is_remote(w, config) else '')
        try:
            rpc_call('terminal', 'send', '--terminal', handle, '--text', text, '--enter', *_env_args(remote))
        except SEND_ERRORS as error:
            log_send_failed(handle, error)
            return False
        note_remote_typing(state, w, now)
        return True

    def inspected(w, did, quiet):
        parts = ['terminal output time unknown' if quiet is None else 'terminal silent %d min' % (quiet // 60),
                 'child processes %s' % (
                     'not read' if children is None else children.get(did) or 'show no hung command')]
        if w.get('_host') or worker_execution_host_id(w) != 'local':
            parts.append('checkout on another host, not read')
        elif holds_work(w):
            parts.append('checkout holds unpushed commits or changed files, or cannot be read')
        else:
            parts.append('checkout clean and pushed')
        return 'Inspected: %s. Nothing was stopped.' % '; '.join(parts)

    for w in workers or ():
        did = w.get('dispatchId') if isinstance(w, dict) else None
        if not isinstance(did, str) or not did or not holds_pass_terminal(w):
            continue
        live.add(did)
        rec = book.setdefault(did, {})
        rec.setdefault('first_seen', now)
        title = str(w.get('_task_title') or w.get('title') or '').strip()
        # A held dispatch is left alone, as in worker_stall_pass. The roles the worker limits exempt carry no size.
        if (did in skip or did in standing or release_held(state, did) or _builder_role(w) in EXEMPT_WORKER_ROLES
                or 'regression' in title.lower()):
            continue
        handle, last_s = worker_output_clock(w, term_times, state)
        nudged_at = rec.get('nudged_at')
        if nudged_at and last_s is not None and last_s > nudged_at + NUDGE_ECHO_SECONDS:
            for key in ('nudged_at', 'quiet_since', 'noticed', 'urgent'):
                rec.pop(key, None)  # it printed again after the nudge: this silence is over
            nudged_at = None
        if last_s is None:
            quiet = None
        elif nudged_at:
            quiet = now - rec.get('quiet_since', last_s)
        else:
            quiet = now - last_s
        runtime = now - rec['first_seen']
        if (quiet is None or quiet < floor_nudge) and runtime < floor_runtime:
            if not nudged_at:
                rec.pop('noticed', None)
                rec.pop('urgent', None)
            continue  # under every class's budget: the size label is not read
        size = stall_budget_class(w, state, config, labels_of)
        nudge_s, urgent_s, runtime_s = stall_budget_seconds(config, size)
        label = 'worker %s%s' % (did, ' (%s)' % title if title else '')
        if quiet is not None and quiet < nudge_s and not nudged_at:
            rec.pop('noticed', None)
            rec.pop('urgent', None)
        if quiet is not None and quiet >= nudge_s and did not in waiting:
            minutes = int(quiet // 60)
            if quiet >= urgent_s and rec.get('noticed') and not rec.get('urgent'):
                rec['urgent'] = True
                log_bits.append('budget_urgent=%s:silence' % did)
                notices.append(Urgent('%s: silent %d min, past its size %s urgent budget of %d min. %s' % (
                    label, minutes, size, urgent_s // 60, inspected(w, did, quiet))))
            if not nudged_at and send(w, handle, BUDGET_NUDGE_TEXT % (minutes, nudge_s // 60, size)):
                rec['nudged_at'], rec['quiet_since'] = now, last_s
                log_bits.append('budget_nudge=%s' % did)
            if not rec.get('noticed'):
                rec['noticed'] = True
                if not rec.get('nudged_at'):
                    log_bits.append('budget_nudge_undelivered=%s' % did)
                notices.append('%s: silent %d min, past its size %s nudge budget of %d min; %s. %s' % (
                    label, minutes, size, nudge_s // 60,
                    'nudged in its terminal' if rec.get('nudged_at') else 'the nudge could not be delivered',
                    inspected(w, did, quiet)))
        if runtime >= runtime_s and not rec.get('runtime'):
            rec['runtime'] = True
            minutes = int(runtime // 60)
            send(w, handle, BUDGET_RUNTIME_TEXT % (minutes, runtime_s // 60, size))
            log_bits.append('budget_urgent=%s:runtime' % did)
            notices.append(Urgent('%s: running %d min, past its size %s runtime budget of %d min. %s' % (
                label, minutes, size, runtime_s // 60, inspected(w, did, quiet))))
    for did in list(book):
        if did not in live:
            book.pop(did, None)
    return notices, log_bits


AGENT_CLI_RE = re.compile(r'^(?:\S*/)?(?:claude|agy|grok)(?:\s|$)')
# A command tree that matches is never a hung command: a helper the agent keeps open, a wait the worker started on
# purpose, a build sim_stall_pass already reports, a dev server or a file watcher.
HUNG_CHILD_SKIP_RE = re.compile('|'.join((
    r'\bmcp\b|mcp-|\bcaffeinate\b|protocol\.ext\.allow=never',
    r'(?:^|[\s/;&|(])sleep\s|heavy-gate|\bxcodebuild\b|build-and-test\.sh|\bsimctl\b',
    r'\bgh (?:pr checks|run watch)\b|\borca orchestration (?:check|ask|wait)\b|\btail -[fF]\b',
    r'\bpr-review\.sh\b',
    r'--watch\b|\btsc\b.*\s-w\b|\b(?:fswatch|watchman|chokidar|watchexec|inotifywait|entr|nodemon)\b',
    r'\b(?:npm|pnpm|yarn|bun)(?: run)? (?:dev|start|serve|watch|storybook|preview)\b',
    r'\b(?:next|vite|nuxt|astro|remix|expo|webpack|parcel|turbo|ng|storybook) (?:dev|start|serve|preview)\b',
    r'\b(?:webpack-dev-server|metro|http-server|live-server|browser-sync|uvicorn|gunicorn)\b',
    r'\bphp artisan (?:serve|queue:work|queue:listen|horizon|schedule:work|reverb:start|pail)\b',
    r'\brails s(?:erver)?\b|-m http\.server\b|\bmanage\.py runserver\b|\bflask run\b',
    r'\bdocker(?:-| )compose up\b|\bstripe listen\b|\bngrok\b|\bcloudflared\b',
)), re.I)
CHILD_LIST_REMOTE = 'python3 "$HOME/dotfiles/script/fleet-watch.py" --list-worker-children'
HUNG_CHILD_TEXT = ('fleet-watch: %s. If it waits on input, stop it and run it again without a prompt. '
                   'Nothing was killed.')


def _etime_seconds(text):
    """Seconds of a ps etime, [[dd-]hh:]mm:ss."""
    days, _, clock = text.rpartition('-')
    seconds = 0
    for part in clock.split(':'):
        seconds = seconds * 60 + int(part)
    return int(days or 0) * 86400 + seconds


def worker_child_processes(run=subprocess.run):
    """The tool commands running under an agent CLI on this host, or None when ps or lsof cannot be read (#2996).
    Read only.

    A tool command is a direct child of a claude, agy or grok process. Each is one record: the %CPU of
    the command and everything under it, the agent's directory (the worker's checkout), and the pid, age and command
    line of its deepest child, which is the one that waits. A tree that matches HUNG_CHILD_SKIP_RE, or that holds
    another agent CLI, is left out."""
    try:
        done = run(['ps', '-axww', '-o', 'pid=,ppid=,pcpu=,etime=,command='],
                   capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    if done.returncode != 0:
        return None
    procs, kids = {}, {}
    for line in (done.stdout or '').splitlines():
        parts = line.split(None, 4)
        try:
            pid, parent = int(parts[0]), int(parts[1])
            procs[pid] = {'cpu': float(parts[2]), 'age': _etime_seconds(parts[3]), 'command': parts[4]}
        except (IndexError, ValueError):
            continue
        kids.setdefault(parent, []).append(pid)
    records = []
    for agent, row in procs.items():
        if not AGENT_CLI_RE.match(row['command']):
            continue
        cwd = None
        for pid in kids.get(agent, ()):
            tree, queue = [], [pid]
            while queue and len(tree) < 256:
                tree.append(queue.pop())
                queue.extend(kids.get(tree[-1], ()))
            commands = [procs[q]['command'] for q in tree]
            if any(HUNG_CHILD_SKIP_RE.search(c) or AGENT_CLI_RE.match(c) for c in commands):
                continue
            if cwd is None:
                try:
                    found = run(['lsof', '-a', '-p', str(agent), '-d', 'cwd', '-Fn'],
                                capture_output=True, text=True, timeout=10)
                except (OSError, subprocess.SubprocessError):
                    return None
                cwd = next((n[1:] for n in (found.stdout or '').splitlines() if n.startswith('n')), '')
                if not cwd:
                    # A command with no directory belongs to no worker, which would read as "nothing hung".
                    return None
            records.append({'pid': tree[-1], 'cpu': sum(procs[q]['cpu'] for q in tree), 'age': procs[tree[-1]]['age'],
                            'cwd': cwd, 'command': commands[-1][:160]})
    return records


def hung_child_processes(rpc_call, host):
    """worker_child_processes of one host ('' is this one), or None when it cannot be read."""
    if not host:
        return worker_child_processes()
    return sim_stall_processes(rpc_call, host, remote=CHILD_LIST_REMOTE)


def hung_child_pass(config, state, now, workers, rpc_call, processes=hung_child_processes, labels_of=None,
                    env_names=None):
    """Report a worker's tool command that sat at 0% CPU for the worker's nudge budget (#2996). Report only.

    A spinner keeps the terminal printing while the command under it waits on input that never comes, so the
    silence clock cannot see it. A command of a live worker that is at 0% CPU, children included, on every pass
    for the worker's nudge budget gets the worker one terminal line and the coordinator one urgent line. Any CPU
    use starts the count again. Nothing is stopped or killed.
    This host is always read; a remote host only when the config lists it under hung_child.hosts, and
    `"hung_child": {"enabled": false}` turns the check off.
    Returns (notices, {dispatch id: what the check found, for worker_budget_pass}), or (notices, None) when the
    check is off."""
    block = config.get('hung_child') if isinstance(config.get('hung_child'), dict) else {}
    if block.get('enabled') is False:
        return [], None
    remote_hosts = {str(h).lower() for h in block.get('hosts') or []}
    by_host, findings = {}, {}
    for row in workers or []:
        if not isinstance(row, dict) or not holds_pass_terminal(row):
            continue
        env = row.get('_host') or ''
        if not env and worker_is_remote(row, config):
            env = remote_environment(row)
        if env:
            if env_names is None:
                env_names = environment_name_by_id()
            if host_cap_name(env, config, env_names).lower() not in remote_hosts:
                findings[row.get('dispatchId')] = 'not read'
                continue
        by_host.setdefault(env, []).append(row)
    book = state.setdefault('hung_child', {})
    floor = min(stall_budget_seconds(config, name)[0] for name in STALL_BUDGET_MINUTES)
    notices = []
    seen, unread = set(), set()
    for env, rows in by_host.items():
        procs = processes(rpc_call, env)
        if procs is None:
            unread.add(env)
            findings.update((row.get('dispatchId'), 'not read') for row in rows)
            continue
        for proc in procs:
            owner = _sim_owner(proc, rows)
            if owner is None or proc['cpu'] > 0:
                continue
            key = '%s:%s' % (env, proc['pid'])
            entry = book.get(key)
            # A reused pid is a younger process than the one first seen.
            if not entry or proc['age'] < entry.get('age', 0):
                entry = book[key] = {'since': now}
            entry['age'] = proc['age']
            seen.add(key)
            idle = min(now - entry['since'], proc['age'])
            if idle < floor or idle < stall_budget_seconds(
                    config, stall_budget_class(owner, state, config, labels_of))[0]:
                continue
            did = owner.get('dispatchId')
            text = 'PID %d (%s) has been at 0%% CPU for %d minutes' % (
                proc['pid'], proc['command'][:80], int((now - entry['since']) // 60))
            findings[did] = '%s; %s' % (findings[did], text) if findings.get(did) else text
            if entry.get('reported'):
                continue
            entry['reported'] = True
            handle = owner.get('_host_terminal') or worker_terminal_handle(owner)
            if handle:
                try:
                    rpc_call('terminal', 'send', '--terminal', handle, '--text', HUNG_CHILD_TEXT % text, '--enter',
                             *_env_args(env))
                    note_remote_typing(state, owner, now)
                except SEND_ERRORS as error:
                    log_send_failed(handle, error)
            notices.append(Urgent('hung command, worker %s%s: %s, likely waiting on input that never comes. '
                                  'Nothing was killed.' % (
                                      did, ' on %s' % host_cap_name(env, config, env_names) if env else '', text)))
    for key in [k for k in book if k not in seen and k.rsplit(':', 1)[0] not in unread]:
        book.pop(key)
    return notices, findings


SIGNAL_LIMIT_DEFAULT = 15 * 60


def signal_limit_seconds(config):
    """Seconds a CI run may be in progress, or a worker may sit with no push and no output, before it is flagged."""
    cfg = (config or {}).get('worker_signals') or {}
    try:
        return max(60, int(cfg.get('limit_seconds', SIGNAL_LIMIT_DEFAULT)))
    except (TypeError, ValueError):
        return SIGNAL_LIMIT_DEFAULT


def fetch_branch_runs(repo, branch):
    """Newest runs on one branch (any status), or None when gh fails."""
    command = ['gh', 'run', 'list', '--repo', repo, '--branch', branch, '--limit', '10',
               '--json', 'databaseId,workflowName,status,createdAt,startedAt,headSha,headBranch']
    try:
        output = subprocess.run(command, capture_output=True, text=True, timeout=30, check=True)
        return json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def _iso_epoch(token):
    try:
        return calendar.timegm(time.strptime(token, '%Y-%m-%dT%H:%M:%SZ'))
    except (TypeError, ValueError):
        return None


def worker_signal_pass(config, state, now, workers, term_times, terminal_branches=None, runs_fn=None,
                       repo_of=None, inventory_ok=True, terminal_list_ok=True):
    """One escalation per worker and signal (#1741). The signal fires again only after it has cleared.

    ci: a run on the worker's branch has been in progress longer than the limit (check it, it may be slow or hung).
    idle: no new push (newest run head) and no new terminal output for the limit.
    """
    notices, log_bits = [], []
    if not inventory_ok or not terminal_list_ok:
        return notices, log_bits
    limit = signal_limit_seconds(config)
    runs_fn = runs_fn or fetch_branch_runs
    bucket = state.setdefault('worker_signals', {})
    live = set()
    for w in workers:
        did = w.get('dispatchId')
        if not isinstance(did, str) or not did or not holds_pass_terminal(w):
            continue
        term, last_out = worker_output_clock(w, term_times, state)
        branch = worker_branch_name(w) or (terminal_branches or {}).get(term) or ''
        repo = repo_of(w) if repo_of else repo_for_worker(w, config)
        if not (last_out is not None or (branch and repo)):
            continue
        live.add(did)
        rec = bucket.setdefault(did, {'fired': {}})
        fired = rec.setdefault('fired', {})
        runs = runs_fn(repo, branch) if (branch and repo) else None
        if runs is not None:
            head = (runs[0].get('headSha') or '') if runs else ''
            if head != rec.get('head', ''):
                if 'head' in rec:
                    rec['head_at'] = now  # a changed head is a push; the first read is only a baseline
                rec['head'] = head
            rec.setdefault('head', head)
        rec.setdefault('head_at', now)
        label = 'worker %s' % did
        pr = worker_pr_number(w)
        if pr:
            label += ' (PR #%d)' % pr
        slow = None
        for run in runs or ():
            if run.get('status') != 'in_progress':
                continue
            began = _iso_epoch(run.get('startedAt') or run.get('createdAt'))
            if began is not None and now - began > limit and (slow is None or began < slow[0]):
                slow = (began, run)
        if slow:
            if not fired.get('ci'):
                fired['ci'] = True
                age = int((now - slow[0]) // 60)
                notices.append(Urgent(
                    '%s: signal ci. Run %s (%s) has been in_progress for %d min, more than %d min. '
                    'Check it: read the job step log. Steps still advancing means slow, wait up to 45 min. '
                    'No step for 15 min or past 45 min means a hang. '
                    'A PR check job over 20 min is cancelled and rerun by fleet-watch.'
                    % (label, slow[1].get('databaseId'), slow[1].get('workflowName') or 'checks', age, limit // 60)))
                log_bits.append('signal_ci=%s' % did)
        elif runs is not None:
            fired.pop('ci', None)  # a failed gh read leaves the flag alone
        newest = max(last_out, rec['head_at']) if last_out is not None else None
        if newest is None:
            pass  # output time unknown: never claim silence
        elif now - newest > limit:
            if not fired.get('idle'):
                fired['idle'] = True
                notices.append(Urgent(
                    '%s: signal idle. No new push and no new terminal output for %d min, more than %d min.'
                    % (label, int((now - newest) // 60), limit // 60)))
                log_bits.append('signal_idle=%s' % did)
        else:
            fired.pop('idle', None)
    for did in list(bucket):
        if did not in live:
            bucket.pop(did, None)
    return notices, log_bits


WORKER_SOFT_MINUTES = 60
WORKER_HARD_MINUTES = 90
EXEMPT_WORKER_ROLES = ('elon', 'coordinator', 'support-csm', 'release-manager')
CI_JOB_LIMIT_SECONDS = 30 * 60  # with fewer than CI_JOB_MIN_SAMPLES recent successful runs of the check
CI_JOB_MIN_SAMPLES = 10
CI_JOB_RECENT_SAMPLES = 30


def worker_durations():
    return _sibling('worker_durations', 'worker-durations.py')


def worker_size(repo, number, labels_of=None):
    """S or L from the issue's size label, else M. '' when there is no issue or its labels cannot be read."""
    if not repo or not number:
        return ''
    names = (labels_of or issue_label_names)(repo, number)
    if not names:
        return ''
    return next((size for size in ('S', 'L') if 'size:' + size in names), 'M')


def worker_limit_minutes(config, role, size):
    """(soft, hard) for one job type: worker_limits.types['role/size'], else worker_limits, else 60 and 90."""
    cfg = (config or {}).get('worker_limits') or {}
    row = (cfg.get('types') or {}).get('%s/%s' % (role, size or 'M')) or {}
    return tuple(
        row.get(key) or cfg.get(key) or default
        for key, default in (('soft_minutes', WORKER_SOFT_MINUTES), ('hard_minutes', WORKER_HARD_MINUTES)))


def worker_duration_pass(config, state, now, workers, messages, repo_of=None, labels_of=None, log_path=None):
    """Log each worker's start and end, and flag a live one past its soft or hard limit once each (#1978)."""
    durations = worker_durations()
    logged = durations.read(log_path)
    done = {
        _message_payload(m).get('dispatchId')
        for m in messages or () if isinstance(m, dict) and m.get('type') == 'worker_done'
    }
    flagged = state.setdefault('worker_limits', {})
    notices, log_bits, live = [], [], set()
    for w in workers:
        did = w.get('dispatchId')
        if not isinstance(did, str) or not did:
            continue
        row = logged.get(did) or {}
        running = worker_row_is_live(w) and did not in done
        if 'ended' in row or (not running and 'started' not in row):
            continue
        title = str(w.get('_task_title') or w.get('title') or row.get('title') or '').strip()
        role = _builder_role(dict(w, _task_title=title)) or 'unknown'
        size = row.get('size')
        if not size:
            match = _NEW_TITLE_RE.match(title)
            repo = repo_of(w) if repo_of else repo_for_worker(w, config)
            size = worker_size(repo, int(match.group(1)) if match else None, labels_of)
        facts = {'dispatch': did, 'role': role, 'size': size, 'title': title,
                 'agent': row.get('agent') or worker_agent_id(w)}
        if not running:
            if did in done:
                outcome = 'done'
            else:
                outcome = 'failed' if worker_inventory_status(w) == 'failed' else 'released'
            durations.append(dict(facts, event='end', at=now, outcome=outcome), log_path)
            continue
        live.add(did)
        if 'started' not in row or (size and not row.get('size')):
            durations.append(dict(facts, event='start', at=row.get('started', now)), log_path)
        if role in EXEMPT_WORKER_ROLES or 'regression' in title.lower():
            continue
        soft, hard = worker_limit_minutes(config, role, size)
        age = (now - row.get('started', now)) / 60
        level = 'hard' if age >= hard else 'soft' if age >= soft else ''
        if not level or level in flagged.get(did, ()):
            continue
        flagged.setdefault(did, []).append(level)
        label = 'worker %s (%s)' % (did, title or role)
        if level == 'hard':
            text = ('%s: past the hard limit, %d of %d min. Tell it to push and report what is left, then release it. '
                    'Keep the rest on the same issue.' % (label, age, hard))
        else:
            text = '%s: past the soft limit, %d of %d min. Hard limit at %d min.' % (label, age, soft, hard)
        notices.append(Urgent(text))
        log_bits.append('limit_%s=%s' % (level, did))
    for did in list(flagged):
        if did not in live:
            flagged.pop(did)
    return notices, log_bits


def ci_job_limit_seconds(prs, check_name):
    """1.5x the p90 duration of the check's recent successful runs when there are 10 or more, never below the 30
    minute floor.

    A fixed 20 minutes cancelled healthy full script-tests runs of 19 to 21 minutes (#1978). Recent runs are often
    docs-only PRs under a minute, so a sampled limit alone cancelled a full run that waited in the heavy gate queue
    (#2320)."""
    runs = []
    for pr in prs or ():
        for c in (pr.get('statusCheckRollup') or []) if isinstance(pr, dict) else ():
            if not isinstance(c, dict) or c.get('name') != check_name or c.get('status') != 'COMPLETED' \
                    or c.get('conclusion') != 'SUCCESS':
                continue
            start, end = _iso_epoch(c.get('startedAt')), _iso_epoch(c.get('completedAt'))
            if start is not None and end is not None and end > start:
                runs.append((end, end - start))
    durations = sorted(d for _end, d in sorted(runs)[-CI_JOB_RECENT_SAMPLES:])
    if len(durations) < CI_JOB_MIN_SAMPLES:
        return CI_JOB_LIMIT_SECONDS
    return max(CI_JOB_LIMIT_SECONDS, 1.5 * durations[max(0, -(-9 * len(durations) // 10) - 1)])


def ci_hang_pass(config, state, now, fetch=None, act=None):
    """A PR check job running past its limit (ci_job_limit_seconds): cancel its run, rerun it once, flag a second
    hang (#1978)."""
    fetch = fetch or fetch_prs
    act = act or run_gh
    notices, log_bits = [], []
    seen = state.setdefault('ci_hangs', {})
    for repo in babysit_repos(config):
        prs = fetch(repo)
        if not isinstance(prs, list):
            continue
        runs, limits = {}, {}

        def limit(name):
            if name not in limits:
                limits[name] = ci_job_limit_seconds(prs, name)
            return limits[name]
        for pr in prs:
            if pr.get('state') != 'OPEN':
                continue
            for check in pr.get('statusCheckRollup') or []:
                run_id = _workflow_run_id_from_check(check)
                if run_id:
                    runs.setdefault(run_id, (pr.get('number'), []))[1].append(check)
        old = seen.get(repo) or {}
        kept = {}
        for run_id, (number, checks) in runs.items():
            step = old.get(run_id)
            hung = [
                c for c in checks
                if c.get('status') == 'IN_PROGRESS' and _iso_epoch(c.get('startedAt')) is not None
                and now - _iso_epoch(c.get('startedAt')) > limit(c.get('name'))
            ]
            where = '%s #%s run %s' % (repo, number, run_id)
            if step is None and hung:
                if act(['gh', 'run', 'cancel', run_id, '--repo', repo]) == 0:
                    step = 'cancelled'
                    log_bits.append('ci_cancel=%s' % run_id)
            elif step == 'cancelled' and all(c.get('status') == 'COMPLETED' for c in checks):
                # gh refuses a rerun until the cancel has finished, so this waits for a later pass.
                # A run with no cancelled check was already rerun or finished on its own: leave it (#2320).
                if not any(c.get('conclusion') == 'CANCELLED' for c in checks):
                    step = 'superseded'
                    log_bits.append('ci_rerun_skipped=%s' % run_id)
                elif act(['gh', 'run', 'rerun', run_id, '--repo', repo]) == 0:
                    step = 'rerun'
                    log_bits.append('ci_rerun=%s' % run_id)
            elif step == 'rerun' and hung:
                step = 'flagged'
                notices.append(Urgent(
                    '%s: check %s hung again, over %d min after one cancel and rerun. Read the job step log.'
                    % (where, hung[0].get('name') or 'job', limit(hung[0].get('name')) // 60)))
                log_bits.append('ci_hung=%s' % run_id)
            if step:
                kept[run_id] = step
        seen[repo] = kept
    return notices, log_bits


_ISSUE_ACCEPTANCE_RE = re.compile(
    r'^(?:## (?:[0-9]+[.)] +)?(?:Acceptance(?: criteria)?|Done check)\b|\*\*Acceptance(?: criteria)?:\*\*)',
    re.I | re.M)


def issue_scan_has_acceptance(text):
    return bool(_ISSUE_ACCEPTANCE_RE.search(text or ''))


def issue_scan_brief_text(issue):
    """The newest comment with acceptance criteria (the triage Agent Brief), else the body.
    A `Setup: none` or `Heavy: yes` line in the issue body is kept when the chosen comment lacks it (#2292)."""
    body = issue.get('body') or ''
    comments = [entry.get('body') or '' for entry in (issue.get('comments') or []) if isinstance(entry, dict)]
    for text in reversed(comments):
        if issue_scan_has_acceptance(text):
            for pattern, line in ((r'^Setup: none', 'Setup: none'), (r'^Heavy:\s*yes\b', 'Heavy: yes')):
                if re.search(pattern, body, re.M | re.I) and not re.search(pattern, text, re.M | re.I):
                    text = text.rstrip() + '\n\n' + line
            return text
    return body


def issue_scan_blocked(issue):
    blocked = issue.get('blockedBy')
    if isinstance(blocked, dict):
        for node in blocked.get('nodes') or []:
            if not isinstance(node, dict):
                continue
            state = (node.get('state') or '').upper()
            if state in ('', 'OPEN'):
                return True
    return False


# `Blocked by #n` or `Blocked by owner/repo#n` on its own line (bullets allowed), or under a `## Blocked by` heading (#1788).
# `Blocked by red gate #n` is the red-gate hold, handled elsewhere.
_BLOCKED_BY_LINE_RE = re.compile(r'^\s*(?:[-*]\s+)?blocked by\b:?(?!\s+red gate\b)(.*)$', re.I)
_BLOCKED_BY_HEADING_RE = re.compile(r'^#{1,6}\s*blocked by\b:?(.*)$', re.I)
_ANY_HEADING_RE = re.compile(r'^#{1,6}\s')
_ISSUE_REF_RE = re.compile(r'(?:([\w.-]+/[\w.-]+))?#(\d+)\b')


def _blocked_by_texts(issue):
    """The text of each `Blocked by` line, heading and section item in the body, blank ones left out."""
    in_section = False
    for line in (issue.get('body') or '').splitlines():
        if _ANY_HEADING_RE.match(line.strip()):
            heading = _BLOCKED_BY_HEADING_RE.match(line.strip())
            in_section = heading is not None
            if not heading:
                continue
            text = heading.group(1)
        else:
            line_match = _BLOCKED_BY_LINE_RE.match(line)
            if line_match:
                text = line_match.group(1)
            elif in_section:
                text = line
            else:
                continue
        if text.strip():
            yield text


# A blocker line that also waits for a person. A closed issue number never answers for that person (#2943).
_HUMAN_GATE_RE = re.compile(
    r"\b(?:owner|elon|approv(?:al|als|e|ed|es|ing)|sign(?:ed|s|ing)?[- ]?off|written (?:answer|reply|confirmation|consent)|in writing|by hand)\b", re.I)


def issue_human_gate(issue):
    """The first word on a blocker line that asks for a person, or None. The owner/repo part of a ref is not read."""
    for text in _blocked_by_texts(issue):
        match = _HUMAN_GATE_RE.search(_ISSUE_REF_RE.sub(' ', text))
        if match:
            return match.group(0).lower()
    return None


def issue_blocker_refs(issue, repo):
    """(repo, number) for each issue the body says this one is blocked by, in body order, without repeats."""
    refs = []
    for text in _blocked_by_texts(issue):
        for match in _ISSUE_REF_RE.finditer(text):
            ref = (match.group(1) or repo, int(match.group(2)))
            if ref != (repo, int(issue.get('number') or 0)) and ref not in refs:
                refs.append(ref)
    return refs


def _blocker_label(ref, repo):
    ref_repo, number = ref
    return '#%d' % number if ref_repo == repo else '%s#%d' % (ref_repo, number)


def issue_open_blockers(issue, repo, issue_state, cache):
    """(open, unknown) blockers of an issue. unknown are refs whose state gh could not read (None). Cache is per pass."""
    open_refs, unknown = [], []
    for ref in issue_blocker_refs(issue, repo):
        if ref not in cache:
            cache[ref] = issue_state(*ref)
        if cache[ref] is None:
            unknown.append(ref)
        elif cache[ref] == 'OPEN':
            open_refs.append(ref)
    return open_refs, unknown


def fetch_issue_state(repo, number, run=subprocess.run):
    """OPEN or CLOSED for an issue, or None when gh fails or answers something else."""
    try:
        proc = run(['gh', 'issue', 'view', str(number), '--repo', repo, '--json', 'state', '--jq', '.state'],
                   capture_output=True, text=True, timeout=30, check=False)
    except (subprocess.SubprocessError, OSError):
        return None
    state = proc.stdout.strip().upper() if proc.returncode == 0 else ''
    return state if state in ('OPEN', 'CLOSED') else None


ISSUE_HOLD_LABELS = frozenset((
    'blocked', 'owner', 'deferred', 'tracking', 'needs-triage', 'needs-elon', 'needs-redesign',
))


def _issue_label_names(issue):
    return {entry.get('name') for entry in (issue.get('labels') or []) if isinstance(entry, dict)}


# A muggle walks code-blind in a scratch folder with a hand-written brief, so only the coordinator starts it (#3045).
MANUAL_DISPATCH_ROLE_LABELS = frozenset(('role:muggle',))
MANUAL_DISPATCH_SKIP = 'muggle_hand_dispatch'
MANUAL_DISPATCH_REPEAT_SECONDS = 6 * 60 * 60

# R10 (#3180): role:growth routes exclusively to always-on bot:sales-agent, never retired one-shot sales-marketing workers.
BOT_HANDOFF_ROLE_ROUTES = {
    'role:growth': 'bot:sales-agent',
}
BOT_HANDOFF_ROLE_LABELS = frozenset(BOT_HANDOFF_ROLE_ROUTES)
BOT_HANDOFF_SKIP = 'bot_sales_agent_handoff'
BOT_HANDOFF_REPEAT_SECONDS = 6 * 60 * 60


def issue_bot_handoff_target(issue):
    """Bot target (such as 'bot:sales-agent') when the issue routes to an always-on bot instead of a one-shot worker."""
    labels = _issue_label_names(issue)
    if 'role:dev' in labels:
        return None
    for label, target in BOT_HANDOFF_ROLE_ROUTES.items():
        if label in labels:
            return target
    return None


def issue_needs_bot_handoff(issue):
    """True for a ready, unheld, unclaimed issue that hands off to an always-on bot instead of one-shot dispatch (R10)."""
    labels = _issue_label_names(issue)
    return ('ready-for-agent' in labels and bool(issue_bot_handoff_target(issue))
            and not labels & ISSUE_HOLD_LABELS and ISSUE_CLAIM_LABEL not in labels)


def bot_handoff_line(repo, number, target='bot:sales-agent'):
    """Clear handoff notice when skipping retired one-shot worker dispatch for a bot-owned role (R10, #3180)."""
    return ('handoff %s#%d (role:growth) to %s: one-shot sales-marketing workers are retired; '
            'route via orca orchestration send --to %s --type handoff' % (repo, number, target, target))


def issue_needs_hand_dispatch(issue):
    """True for a ready, unheld, unclaimed issue that the scan must leave to the coordinator (#3045)."""
    labels = _issue_label_names(issue)
    return ('ready-for-agent' in labels and bool(labels & MANUAL_DISPATCH_ROLE_LABELS)
            and not labels & ISSUE_HOLD_LABELS and ISSUE_CLAIM_LABEL not in labels)


def hand_dispatch_line(repo, number):
    """The digest line. elon-tick prints the same one. With no state label, issue-label-gate.sh would add needs-triage."""
    return ('hand dispatch %s#%d (role:muggle): start the muggle yourself in its scratch folder, then swap ready-for-agent '
            'for %s (elon-dispatch.md, Walk and Audit dispatch)' % (repo, number, ISSUE_CLAIM_LABEL))


def issue_scan_eligible(issue):
    labels = _issue_label_names(issue)
    if 'ready-for-agent' not in labels or labels & ISSUE_HOLD_LABELS or ISSUE_CLAIM_LABEL in labels:
        return False
    if labels & MANUAL_DISPATCH_ROLE_LABELS:
        return False
    if issue_bot_handoff_target(issue):
        return False
    if issue_scan_blocked(issue):
        return False
    texts = [issue.get('body') or '']
    texts += [entry.get('body') or '' for entry in (issue.get('comments') or []) if isinstance(entry, dict)]
    return any(issue_scan_has_acceptance(text) for text in texts)


_EPIC_REF_RE = re.compile(r'((?:[\w.-]+/)+[\w.-]+)?#(\d+)')


def _local_refs(repo, text):
    """Numbers text names in this repo: #N or <repo>#N, not <other owner>/<other repo>#N."""
    return {int(n) for prefix, n in _EPIC_REF_RE.findall(text or '') if prefix.lower() in ('', repo.lower())}


def idle_tracking_epics(repo, issues, prs, live):
    """Numbers of open `tracking` epics (not deferred, not blocked) with no active slice (#2434).

    A slice is the epic or an open issue whose body names it. An epic is active when live(number) is true for
    a slice, or an open PR names a slice in its title, body or branch. issues and prs are repo's open rows."""
    idle = []
    for epic in issues:
        labels = _issue_label_names(epic)
        if 'tracking' not in labels or labels & {'deferred', 'blocked'}:
            continue
        number = epic['number']
        slices = {number} | {i['number'] for i in issues
                             if number in _local_refs(repo, i.get('body')) and 'tracking' not in _issue_label_names(i)}
        branch = re.compile(r'(?<!\d)(?:%s)(?!\d)' % '|'.join(map(str, slices)))
        if any(slices & _local_refs(repo, '%s\n%s' % (pr.get('title') or '', pr.get('body') or ''))
               or branch.search(pr.get('headRefName') or '') for pr in prs):
            continue
        if not any(live(n) for n in slices):
            idle.append(number)
    return sorted(idle)


def idle_tracking_epic_line(repo, number):
    return ('tracking epic %s#%d has no active slice; audit remaining slices or close' % (repo, number))


TRACKING_CHECK_SECONDS = 6 * 60 * 60


def _fetch_all_open(kind, repo, fields, run):
    """Every open row, or None when gh fails or the list reaches the limit and may be cut off."""
    command = ['gh', kind, 'list', '--repo', repo, '--state', 'open', '--limit', '1000', '--json', fields]
    try:
        rows = json.loads(run(command, capture_output=True, text=True, timeout=30, check=True).stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None
    return rows if isinstance(rows, list) and len(rows) < 1000 else None


def fetch_open_issue_rows(repo, run=subprocess.run):
    return _fetch_all_open('issue', repo, 'number,body,labels', run)


def fetch_tracking_prs(repo, run=subprocess.run):
    return _fetch_all_open('pr', repo, 'title,body,headRefName', run)


def tracking_epic_pass(config, state, now, workers, list_issues=fetch_open_issue_rows, list_prs=fetch_tracking_prs):
    """Digest lines for idle tracking epics, at most once per TRACKING_CHECK_SECONDS per repo. Read only."""
    notices = []
    checked = state.setdefault('tracking_epic_checked', {})
    for repo in (config.get('issue_scan') or {}).get('repos') or []:
        if now - float(checked.get(repo) or 0) < TRACKING_CHECK_SECONDS:
            continue
        issues = list_issues(repo)
        prs = list_prs(repo)
        if not isinstance(issues, list) or not isinstance(prs, list):
            continue  # unreadable is not idle; the next pass asks again
        checked[repo] = now
        # Another repo's worker on the same number does not count; a worker of unknown repo does.
        mine = [w for w in workers or [] if (repo_for_worker(w, config) or repo).lower() == repo.lower()]
        for number in idle_tracking_epics(repo, issues, prs, lambda n: issue_has_live_dispatch(mine, n)):
            line = idle_tracking_epic_line(repo, number)
            notices.append(Relisted(line, 'tracking:%s#%d' % (repo, number)))
    return notices


def open_pr_for_issue(prs, number):
    """The open PR that closes or refs issue ``number`` or has the number in its branch name, else None."""
    ref = re.compile(r'\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\s*:?\s+(?:[\w.-]+/[\w.-]+)?#%d(?!\d)' % number, re.I)
    branch = re.compile(r'(?<!\d)%d(?!\d)' % number)
    for pr in prs or ():
        if not pr_open_for_dispatch(pr):
            continue
        if ref.search(pr.get('body') or '') or branch.search(pr.get('headRefName') or ''):
            return pr
    return None


_FIX_ROUND_HEADING_RE = re.compile(r'^\s*##\s+Fix round\b', re.I | re.M)


def issue_has_fix_round_heading(row):
    """True when the issue body carries a `## Fix round` heading (#3239)."""
    return bool(_FIX_ROUND_HEADING_RE.search((row or {}).get('body') or ''))


def fix_round_ready_issue(row):
    """True when an issue is ready-for-agent without a hold/claim label and has a `## Fix round` heading (#3239)."""
    labels = _issue_label_names(row)
    return (
        'ready-for-agent' in labels
        and not (labels & ISSUE_HOLD_LABELS)
        and ISSUE_CLAIM_LABEL not in labels
        and issue_has_fix_round_heading(row)
    )


def pr_has_unanswered_fail_at_head(pr_row):
    """True when a PR's current head carries an unanswered Review or Verdict FAIL (#3239)."""
    head = (pr_row or {}).get('headRefOid') or ''
    if not head:
        return False
    return review_failed_at_head(pr_row) or head in uncovered_verdict_fails(pr_row).values()


def issue_scan_priority(issue):
    """P0 to P3 as 0 to 3. A `bug` label ranks as P0 (owner 2026-11-25, #1791). No P label ranks as P2."""
    labels = _issue_label_names(issue)
    if 'bug' in labels:
        return 0
    for rank, name in enumerate(('P0', 'P1', 'P2', 'P3')):
        if name in labels:
            return rank
    return 2


def issue_scan_size(issue):
    """size:S 0, no size label (M) 1, size:L 2."""
    labels = _issue_label_names(issue)
    if 'size:L' in labels:
        return 2
    return 0 if 'size:S' in labels else 1


def issue_scan_sort_key(issue):
    """Priority, then the older issue, then the lower number, then size (owner 2026-12-26, #3047)."""
    return (issue_scan_priority(issue), issue.get('createdAt') or '', int(issue.get('number') or 0),
            issue_scan_size(issue))


def _queue_group_matches(entry, repo, title):
    """True when one work_order.queue_groups entry takes this issue (#2500).

    `repo` matches the whole `owner/name` when it has a slash, else the repo name; `title_words` matches any listed
    word in the title, any case, on word boundaries. An entry with both needs both. An entry with neither is the catch all.
    A malformed entry never matches."""
    if not isinstance(entry, dict):
        return False
    want_repo = entry.get('repo')
    words = entry.get('title_words')
    if 'repo' in entry:
        if not isinstance(want_repo, str) or not want_repo.strip():
            return False
        want = want_repo.strip().lower()
        have = str(repo).lower()
        if have != want and ('/' in want or have.rsplit('/', 1)[-1] != want):
            return False
    if 'title_words' in entry:
        if not isinstance(words, list):
            return False
        words = [w.strip() for w in words if isinstance(w, str) and w.strip()]
        if not words:
            return False
        pattern = r'\b(?:%s)\b' % '|'.join(re.escape(w) for w in words)
        if not re.search(pattern, title, re.IGNORECASE):
            return False
    return True


def issue_queue_group(repo, issue, config=None):
    """Queue group rank: the index of the first work_order.queue_groups entry that matches (#2500, owner 2026-12-13).

    No match ranks after every group. With the key absent, not a list or empty: dotfiles 0, every other repo 1."""
    block = config.get('work_order') if isinstance(config, dict) else None
    groups = block.get('queue_groups') if isinstance(block, dict) else None
    if not isinstance(groups, list) or not groups:
        return 0 if str(repo).rsplit('/', 1)[-1] == 'dotfiles' else 1
    title = str(issue.get('title') or '')
    for rank, entry in enumerate(groups):
        if _queue_group_matches(entry, repo, title):
            return rank
    return len(groups)


# Dispatch order of the platforms in a project repo (owner 2026-12-26, #3047). An issue that names none is Web.
ISSUE_PLATFORMS = tuple(re.compile(r'(?<![a-z0-9])(?:%s)(?![a-z0-9])' % words, re.IGNORECASE)
                        for words in (r'web\d*', r'liff', r'ios|iphone|ipad(?:os)?', r'android'))


def issue_platform_rank(repo, issue):
    """Web 0, LIFF 1, iOS 2, Android 3. Always 0 in dotfiles, which ships no app.

    The labels decide, then the title before its first colon (`feat(ios): ...`), then the whole title. The first of
    them that names a platform wins, so `fix(android): match iOS` is Android. One that names several takes the earliest."""
    if _is_dotfiles_repo(repo):
        return 0
    title = str(issue.get('title') or '')
    for text in (' '.join(str(name) for name in _issue_label_names(issue)), title.partition(':')[0], title):
        for rank, pattern in enumerate(ISSUE_PLATFORMS):
            if pattern.search(text):
                return rank
    return 0


def issue_repo_rank(repo, repos):
    """dotfiles 0, then each repo by its place in ``repos`` (the configured order), then a repo not listed."""
    if _is_dotfiles_repo(repo):
        return 0
    repos = list(repos)
    return 1 + (repos.index(repo) if repo in repos else len(repos))


def issue_scan_queue_key(repo, issue, config=None, repos=()):
    """Queue order: red main or red gate fix, then P0 or `bug` in any repo, then the rest. In each tier: queue group,
    repo order, P label, platform, then the rest of the sort key.

    Owner rules 2026-11-20 (dotfiles first), 2026-11-25 (P0 and bug first, #1791), 2026-12-13 (work_order.queue_groups,
    #2500), 2026-12-24 (``repos`` order, #2915) and 2026-12-26 (Web, LIFF, iOS, Android, then oldest first, #3047)."""
    group = issue_queue_group(repo, issue, config)
    # A red main fix and a red gate fix go before everything else, in any repo (#1677, #1746).
    main_red_first = 0 if str(issue.get('title') or '').startswith((MAIN_RED_TITLE_PREFIX, RED_GATE_TITLE_PREFIX)) else 1
    urgent_first = 0 if issue_scan_priority(issue) == 0 else 1
    priority, *rest = issue_scan_sort_key(issue)
    return (main_red_first, urgent_first, group, issue_repo_rank(repo, repos), priority, issue_platform_rank(repo, issue), *rest)


def order_candidates_multilane(candidates, config=None, repos=()):
    """Keep red-main and P0 urgent fixes at the top, then interleave remaining candidates round-robin by lane.

    With ``work_order.queue_groups`` configured, each ``(group, repo_rank, repo)`` is a lane so lane 0 (dotfiles)
    gets the first slot of each round while filling remaining slots across all other independent lanes. Without
    ``queue_groups``, distinct repos form lanes (or distinct platforms when only one repo is present)."""
    ordered = sorted(candidates, key=lambda pair: issue_scan_queue_key(*pair, config, repos))
    if len(ordered) <= 1:
        return ordered
    urgent = []
    rest = []
    for pair in ordered:
        key = issue_scan_queue_key(*pair, config, repos)
        if key[0] == 0 or key[1] == 0:
            urgent.append(pair)
        else:
            rest.append(pair)
    if len(rest) <= 1:
        return urgent + rest
    block = config.get('work_order') if isinstance(config, dict) else None
    groups = block.get('queue_groups') if isinstance(block, dict) else None
    has_groups = isinstance(groups, list) and bool(groups)
    distinct_repos = {repo for repo, _row in rest}
    lanes = collections.OrderedDict()
    for pair in rest:
        repo, row = pair
        group = issue_queue_group(repo, row, config)
        if has_groups or len(distinct_repos) > 1:
            lane_key = (group, issue_repo_rank(repo, repos), repo)
        else:
            lane_key = (group, issue_platform_rank(repo, row))
        lanes.setdefault(lane_key, []).append(pair)
    interleaved = []
    depth = 0
    while True:
        added = False
        for items in lanes.values():
            if depth < len(items):
                interleaved.append(items[depth])
                added = True
        if not added:
            break
        depth += 1
    return urgent + interleaved


def next_ready_issue(repos, list_issues, config=None):
    """(repo, issue) an eligible ready issue first in queue order across ``repos``, or None. Same key as the issue scan."""
    pairs = [(repo, row) for repo in repos for row in (list_issues(repo) or []) if issue_scan_eligible(row)]
    return min(pairs, key=lambda pair: issue_scan_queue_key(*pair, config, repos)) if pairs else None


# role label -> (worker title role, usage-gate preset role). No role label means fullstack-dev.
# R10 (#3180): role:growth is retired from one-shot worker dispatch and hands off to bot:sales-agent (BOT_HANDOFF_ROLE_ROUTES).
ISSUE_ROLE_ROUTES = (
    ('role:pm', 'architect-pm', 'architect-pm'),
    ('role:qa', 'qa-sdet', 'qa-sdet'),
    ('role:ops', 'release-manager', 'release-manager'),
    ('role:secops', 'secops-finops', 'secops-finops'),
    ('role:ux', 'ux-uat', 'ux-uat'),
    ('role:support', 'support-csm', 'support-csm'),
)


STRONG_TIER_ROLES = ('fullstack-dev', 'release-manager')  # size:L raises these to --tier strong (#1396)

_SENSITIVE_ISSUE_RE = re.compile(
    r'(?i)(?:\b(?:payments?|auth|authn|authz|oauth|authentication|authorization|sign[- ]?in|permissions?)\b'
    r'|wallets?\b|ledgers?\b|prisma/schema|\bdatabase schema\b)'
)
_OUT_OF_SCOPE_SECTION_RE = re.compile(r'^## Out of scope\b.*?(?=^## |\Z)', re.I | re.M | re.S)


def issue_scan_sensitive(issue):
    """True when an issue touches payments, wallet, ledger, auth, permissions or prisma/schema (#2117).
    An `## Out of scope` section names what the unit must not touch, so it does not count (#2123)."""
    if not isinstance(issue, dict):
        return False
    text = '\n'.join((
        str(issue.get('title') or ''),
        _OUT_OF_SCOPE_SECTION_RE.sub('', str(issue.get('body') or '')),
        _OUT_OF_SCOPE_SECTION_RE.sub('', str(issue_scan_brief_text(issue) or '')),
        ' '.join(sorted(str(name) for name in _issue_label_names(issue) if name)),
    ))
    return bool(_SENSITIVE_ISSUE_RE.search(text))


_BUILDER_ROLES = frozenset({'builder', 'fullstack-dev', 'fullstack-dev-small', 'fullstack-dev-strong'})


def is_builder_scan_role(role):
    return role in _BUILDER_ROLES


_ALLOWED_START_RE = re.compile(r'^(?:## Allowed files\b|(?:\*\*Allowed files:\*\*|Allowed files:)(.*))', re.I)
_ALLOWED_STOP_RE = re.compile(r'^(?:#|(?:- )?\*\*[^*]+:\*\*|[A-Z][A-Za-z -]*: )')


def issue_scan_allowed_paths(issue):
    """The path-like names under `## Allowed files` or an `Allowed files:` label, of the brief, else of the body.
    Reads the forms brief-lint.sh and check-issue-overlap.sh accept."""
    for text in (issue_scan_brief_text(issue), issue.get('body') or ''):
        paths, inside = [], False
        for line in re.sub(r'^```.*?^```', '', text, flags=re.M | re.S).splitlines():
            start = _ALLOWED_START_RE.match(line)
            if start:
                inside, line = True, start.group(1) or ''
            elif _ALLOWED_STOP_RE.match(line):
                inside = False
            if inside:
                names = (word.lstrip('-*([`"\'').rstrip('.,;:)]`"\'') for word in re.split(r'[\s,]+', line))
                paths += [name for name in names if name != 'N/A' and re.search(r'/|\.[A-Za-z0-9]+$', name)]
        if paths:
            return paths
    return []


def dotfiles_code_paths(repo, paths):
    """True when a dotfiles unit names a file that is not Markdown. Such a build never takes Sonnet, Haiku or Grok:
    it starts --sensitive, Claude Opus high then Antigravity gemini-helium-high (#2703, #2727)."""
    is_doc = _sibling('pr_tier', 'pr-tier.py').is_doc
    return _is_dotfiles_repo(repo) and any(not is_doc(path) for path in paths)


def dotfiles_code_build(repo, issue):
    """dotfiles_code_paths for a builder start. An issue that lists no file counts as code."""
    return _is_dotfiles_repo(repo) and dotfiles_code_paths(repo, issue_scan_allowed_paths(issue) or ['unlisted'])


def issue_scan_bounded(issue):
    """True for a small non-sensitive builder issue (size:S, not size:L, not a non-builder role): passes --bounded (#2374)."""
    if not isinstance(issue, dict):
        return False
    labels = _issue_label_names(issue)
    if 'size:S' not in labels or 'size:L' in labels:
        return False
    labelled = issue_scan_route(issue)
    if labelled is not None and not is_builder_scan_role(labelled[0]):
        return False
    return not issue_scan_sensitive(issue)


def issue_scan_route(issue):
    """(title_role, pick_role, tier) for an issue, or None for the default fullstack-dev route."""
    labels = _issue_label_names(issue)
    if labels & MANUAL_DISPATCH_ROLE_LABELS:  # before role:dev and the sizes: never a builder (#3045)
        return 'muggle', 'muggle', None
    bot_target = issue_bot_handoff_target(issue)
    if bot_target:
        return bot_target, bot_target, None
    large = 'size:L' in labels
    # role:dev is a build, whatever role:secops sits beside it: secops-finops never builds (#2359).
    for label, title_role, pick in () if 'role:dev' in labels else ISSUE_ROLE_ROUTES:
        if label in labels:
            return title_role, pick, 'strong' if large and pick in STRONG_TIER_ROLES else None
    if large:
        return 'fullstack-dev', 'fullstack-dev', 'strong'
    if 'size:S' in labels:
        return 'fullstack-dev-small', 'fullstack-dev-small', None
    return None


def issue_label_names(repo, number, run=subprocess.run):
    """An issue's label names, or [] when gh fails."""
    return issue_label_names_or_none(repo, number, run) or []


def issue_label_names_or_none(repo, number, run=subprocess.run):
    """An issue's label names ([] for none), or None when gh fails, so unknown stays apart from unlabeled (#2244)."""
    try:
        proc = run(['gh', 'issue', 'view', str(number), '--repo', repo, '--json', 'labels',
                    '--jq', '.labels[].name'], capture_output=True, text=True, timeout=30, check=False)
    except (subprocess.SubprocessError, OSError):
        return None
    return proc.stdout.split() if proc.returncode == 0 else None


_SIZE_ORDER = ('S', 'M', 'L')


def pr_budget_size(repo, pr_row, labels_of=None):
    """S, M or L from the PR's closing issues (the largest when it closes several; no size label is M), or '' when an
    issue's labels cannot be read. A PR that closes no issue is M (#2244, owner decision 2026-12-01)."""
    numbers = sorted({int(n) for n in _CLOSING_REF.findall(pr_row.get('body') or '')})
    sizes = []
    for number in numbers:
        names = (labels_of or issue_label_names_or_none)(repo, number)
        if names is None:
            return ''
        sizes.append(next((size for size in ('L', 'S') if 'size:' + size in names), 'M'))  # both labels: L, as ship.sh
    return max(sizes, key=_SIZE_ORDER.index) if sizes else 'M'


_CLOSING_REF = re.compile(r'(?i)\b(?:closes|fixes|resolves)\s+#(\d+)\b')

# Same paths as dotfiles_m_protected in ship.sh: protected_path plus the gate scripts, hooks and settings.
_DOTFILES_M_PROTECTED = re.compile(
    r'^(?:(?:.*/)?\.claude/hooks/.*|(?:.*/)?\.claude/settings\.json|bin/owner-approve\.sh|.*\.rules|docs/intent/.*'
    r'|script/lib/protected-paths\.sh|templates/agent-team/.*|script/agent-team\.sh|script/agent-hooks/guard\.sh|script/ship\.sh|script/post-verdict\.sh|script/guard-.*|script/pr-body-gate\.py'
    r'|script/pr-review-gates\.sh|script/lib/pr-review-gates\.sh)$')


def dotfiles_m_no_verifier(repo, pr_row, labels_of=None):
    """True when ship.sh takes the small lane for a dotfiles size:M PR: Review PASS and green Checks, no qa verifier.
    The repo is dotfiles, a closing issue exists, every closing issue is size M, and no changed path is protected.
    A file list that may be cut off (100 files) or unreadable counts as protected."""
    if not (repo or '').endswith('/dotfiles') or not _CLOSING_REF.search(pr_row.get('body') or ''):
        return False
    if pr_budget_size(repo, pr_row, labels_of) != 'M':
        return False
    files = pr_row.get('files')
    if not isinstance(files, list) or not files or len(files) >= 100:
        return False
    for row in files:
        path = row.get('path') if isinstance(row, dict) else None
        if not path or _DOTFILES_M_PROTECTED.match(path):
            return False
    return True


# size:M backend lane (#2525): ship.sh and pr-review.sh load this file and call these same functions, so all three agree.
# A UI path: pr-tier.py is_ui, plus the app router, native and translation paths.
_SIZE_M_BACKEND_UI = re.compile(
    r'(?:^|/)(?:src/app|ios|android|components|i18n|messages|translations)/'
    r'|\.(?:swift|storyboard|xib|strings|xcstrings|po)$|\.xcassets/', re.I)
# A sensitive path besides pr-tier.py is_protected, _DOTFILES_M_PROTECTED and the money paths: agent config, CI,
# schema, sign in, permissions and the path lists themselves.
_SIZE_M_BACKEND_SENSITIVE = re.compile(
    r'(?:^|/)(?:\.claude|\.agents|\.github|\.orca|prisma|templates/agent-team)/'
    r'|(?:^|[^a-z0-9])(?:money|permissions?|sign-?in|login|session|wallet|ledger|billing|stripe|subscription)(?:[^a-z0-9]|$)'
    r'|(?:^|/)(?:money-paths|protected-paths)\.sh$', re.I)
_SIZE_M_BACKEND_DB_TEST = re.compile(r'\.database\.test\.', re.I)
# Strong reviewer models and their family (#2525). Any other model, grok-4.7 included, is not Strong.
STRONG_REVIEW_MODELS = {'fable': 'claude', 'opus': 'claude', 'gemini-4-neon-high': 'gemini'}
_BUILDER_LINE = re.compile(r'^Builder: agent=([A-Za-z0-9._-]+) model=([A-Za-z0-9._:-]+)[ \t]*$', re.M)
_SIMULATOR_LINE = re.compile(r'^Simulator: yes[ \t]*$', re.M | re.I)


def _money_paths_re():
    """REVIEW_MODEL_MONEY from lib/money-paths.sh, the one money path list. None when it cannot be read."""
    try:
        text = (Path(__file__).resolve().parent / 'lib' / 'money-paths.sh').read_text()
        return re.compile(re.search(r"^REVIEW_MODEL_MONEY='([^']+)'", text, re.M).group(1), re.I)
    except (OSError, AttributeError, re.error):
        return None


def size_m_backend_path_ok(path):
    """True for a path the backend lane accepts: no UI, sensitive, protected, money or *.database.test.* path."""
    if not isinstance(path, str) or not path:
        return False
    tier = _sibling('pr_tier', 'pr-tier.py')
    money = _money_paths_re()
    if money is None or money.search(path):
        return False
    return not (tier.is_ui(path) or tier.is_protected(path) or _DOTFILES_M_PROTECTED.match(path)
                or _SIZE_M_BACKEND_UI.search(path) or _SIZE_M_BACKEND_SENSITIVE.search(path)
                or _SIZE_M_BACKEND_DB_TEST.search(path))


def size_m_backend_issue_ok(labels, body):
    """True for a closing issue the backend lane accepts: labeled size:M, not size:S, size:L or design:review,
    and no `Simulator: yes` line."""
    names = set(labels or ())
    return ('size:M' in names and not names & {'size:S', 'size:L', 'design:review'}
            and not _SIMULATOR_LINE.search(body or ''))


def size_m_backend_eligible(issues, paths):
    """True when every closing issue (labels, body) and every changed path (old names of renames included) fit the
    backend lane. No closing issue or no path is not eligible."""
    issues, paths = list(issues or ()), list(paths or ())
    return (bool(issues) and bool(paths) and all(size_m_backend_issue_ok(*row) for row in issues)
            and all(size_m_backend_path_ok(path) for path in paths))


def strong_review_family(model):
    """The family of a Strong reviewer model id, or None when the model is not Strong. claude-opus-5-5 is opus."""
    lowered = (model or '').lower() if isinstance(model, str) else ''
    if lowered in STRONG_REVIEW_MODELS:
        return STRONG_REVIEW_MODELS[lowered]
    if lowered.startswith('claude-'):
        word = _sibling('usage_gate_family', 'usage-gate.py').claude_model(lowered)
        return STRONG_REVIEW_MODELS.get(word) if word in ('fable', 'opus') else None
    return None


def strong_cross_family_review(review_model, pr_body):
    """True when the Review model is Strong and of another family than the body's last Builder line. An unknown
    family on either side, or no Builder line, is False."""
    review_family = strong_review_family(review_model)
    builders = _BUILDER_LINE.findall(pr_body or '')
    if not review_family or not builders:
        return False
    builder_family = _sibling('usage_gate_family', 'usage-gate.py').model_family(*builders[-1])
    return bool(builder_family) and builder_family != review_family


def issue_labels_and_body_or_none(repo, number, run=subprocess.run):
    """(label names, body) of an issue, or None when gh fails."""
    try:
        proc = run(['gh', 'issue', 'view', str(number), '--repo', repo, '--json', 'labels,body'],
                   capture_output=True, text=True, timeout=30, check=False)
        data = json.loads(proc.stdout) if proc.returncode == 0 else None
    except (subprocess.SubprocessError, OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    return [row.get('name') for row in data.get('labels') or [] if isinstance(row, dict)], str(data.get('body') or '')


def _newest_review_model_at_head(pr_row):
    """(result, model) of the newest counted Review at the PR head, or (None, '') when there is none."""
    comment = rs.newest_comment_receipt(rs.counted_receipt_comments(pr_row.get('comments')), 'Review',
                                        pr_row.get('headRefOid') or '')
    if not comment:
        return None, ''
    first = rs.receipt_first_line(comment.get('body'))
    model = re.search(r'(?:^| )model=(\S+)', first)
    return ('PASS' if first.startswith('Review: PASS') else 'FAIL'), (model.group(1) if model else '')


def size_m_backend_no_verifier(repo, pr_row, issue_of=None):
    """True when a size:M pure backend PR in any repo ships on a Strong cross-family cold Review PASS (#2525).
    Before a cold Review PASS lands at the head this is True so the verifier waits for it; once one lands it must be Strong
    and of another family than the Builder line. A file list that may be cut off (100 files) or unreadable is not eligible."""
    numbers = sorted({int(n) for n in _CLOSING_REF.findall(pr_row.get('body') or '')})
    files = pr_row.get('files')
    if not numbers or not isinstance(files, list) or not files or len(files) >= 100:
        return False
    paths = []
    for row in files:
        if not isinstance(row, dict):
            return False
        paths += [p for p in (row.get('path'), row.get('previous_filename') or row.get('previousFilename')) if p]
    if not all(size_m_backend_path_ok(path) for path in paths):
        return False
    issues = []
    for number in numbers:
        found = (issue_of or issue_labels_and_body_or_none)(repo, number)
        if found is None:
            return False
        issues.append(found)
    if not size_m_backend_eligible(issues, paths):
        return False
    result, model = _newest_review_model_at_head(pr_row)
    if result != 'PASS' or model in ('', 'none'):
        return True
    return strong_cross_family_review(model, pr_row.get('body'))


# The line ship.sh and brief-lint.sh read: at the start of a line, outside a code fence.
_SWEEP_LINE = re.compile(r'(?:- )?(?:\*\*)?Sweep:')


def declares_sweep(body):
    """True when an issue body has a `Sweep:` line outside a code fence."""
    fenced = False
    for line in (body or '').splitlines():
        if line.lstrip().startswith('```'):
            fenced = not fenced
        elif not fenced and _SWEEP_LINE.match(line):
            return True
    return False


def ui_sweep(repo, pr_row, issue_of=None):
    """True when a PR closes a `Sweep:` issue and touches a UI path, so ship.sh takes only a cross-family Verdict (#2971).
    A file list that is empty or may be cut off (100 files) counts as UI, and an unreadable issue as a sweep."""
    if not repo:
        return False
    paths = pr_file_paths(pr_row)
    paths += [old for row in pr_row.get('files') or [] if isinstance(row, dict)
              for old in (row.get('previous_filename') or row.get('previousFilename'),) if old]
    is_ui = _sibling('pr_tier', 'pr-tier.py').is_ui
    if paths and len(paths) < 100 and not any(is_ui(path) or _SIZE_M_BACKEND_UI.search(path) for path in paths):
        return False
    for issue_repo, number in closing_issue_refs(repo, pr_row.get('body')):
        found = (issue_of or issue_labels_and_body_or_none)(issue_repo, number)
        if found is None or declares_sweep(found[1]):
            return True
    return False


def small_lane_no_verifier(repo, pr_row, labels_of=None, issue_of=None):
    """'size-s', 'size-m-dotfiles', 'size-m-backend' or '': the lane that ships on a cold Review PASS with no qa verifier.
    A UI sweep has no such lane (#2978)."""
    if not repo:
        return ''
    size = pr_budget_size(repo, pr_row, labels_of)
    lane = ''
    if size == 'S':
        lane = 'size-s'
    elif size == 'M' and dotfiles_m_no_verifier(repo, pr_row, labels_of):
        lane = 'size-m-dotfiles'
    elif size == 'M' and size_m_backend_no_verifier(repo, pr_row, issue_of):
        return 'size-m-backend'  # this lane takes no UI path
    return '' if lane and ui_sweep(repo, pr_row, issue_of) else lane


def rework_needs_strong(repo, pr, rounds_done):
    """Owner #1396 Q3: Strong from the second rework round, or from round 1 when the PR or its closing issue is size:L."""
    if rounds_done >= 1 or pr_has_label(pr, 'size:L'):
        return True
    return any('size:L' in issue_label_names(repo, number)
               for number in _CLOSING_REF.findall(pr.get('body') or ''))


def issue_scan_sorted_eligible(issues):
    rows = [row for row in issues if issue_scan_eligible(row)]
    return sorted(rows, key=issue_scan_sort_key)


def checks_pass_at_head(pr):
    head = pr.get('headRefOid') or ''
    kind = newest_checks_kind(pr.get('comments'), head)
    if kind == 'PASS':
        return True
    if kind == 'FAIL':
        return False
    rollup = [
        check for check in (pr.get('statusCheckRollup') or [])
        if isinstance(check, dict)
        and (
            'head-checks' in (check.get('context') or check.get('name') or '').lower()
            or (check.get('context') or check.get('name') or '').lower() in (
                'checks', 'script-tests', 'script tests', 'shellcheck',
            )
        )
    ]
    return bool(rollup) and all(check.get('conclusion') == 'SUCCESS' for check in rollup)


def checks_fail_at_head(pr):
    return newest_checks_kind(pr.get('comments'), pr.get('headRefOid') or '') == 'FAIL'


def checks_receipt_at_head(pr):
    return newest_checks_kind(pr.get('comments'), pr.get('headRefOid') or '') in ('PASS', 'FAIL')


def checks_skipped_at_head(pr):
    """True when the newest Checks receipt at this head is SKIPPED: a light-only host refused a heavy step (#2148).

    It is no verdict and no FAIL, so no rework; rerunning on the same host would only refuse again."""
    comment = newest_checks_comment(pr.get('comments'), pr.get('headRefOid') or '')
    if not comment:
        return False
    match = rs.HEAD_RECEIPT_RE.match(_receipt_first_line(comment.get('body')))
    return bool(match and match.group('status') == 'SKIPPED')


HEAD_CHECKS_INFRA_RERUNS = 2


def checks_infra_runs(pr):
    """How many Checks: INFRA receipts sit at this PR's head. Each is one finished run.

    A receipt that names a red gate does not count: the wait on the gate must not use up the reruns (#1746)."""
    head = pr.get('headRefOid') or ''
    count = 0
    for comment in pr.get('comments') or []:
        match = rs.HEAD_RECEIPT_RE.match(_receipt_first_line(comment.get('body')))
        if match and match.group('label') == 'Checks' and match.group('status') == 'INFRA' and match.group('head') == head:
            if not _RED_GATE_HOLD_RE.search(comment.get('body') or ''):
                count += 1
    return count


_RED_GATE_HOLD_RE = re.compile(r'^blocked by red gate #(\d+)\b', re.M)


def red_gate_hold(pr, open_gates):
    """Number of the red gate issue the newest Checks INFRA receipt at this head names, while it is open.

    open_gates(repo-less) is called only when a receipt names one. None means run head checks as usual (#1746)."""
    head = pr.get('headRefOid') or ''
    comment = newest_checks_comment(pr.get('comments'), head)
    if not comment:
        return None
    match = rs.HEAD_RECEIPT_RE.match(_receipt_first_line(comment.get('body')))
    if not match or match.group('status') != 'INFRA':
        return None
    named = _RED_GATE_HOLD_RE.search(comment.get('body') or '')
    if not named:
        return None
    number = int(named.group(1))
    gates = open_gates()
    # gh failed (None): keep waiting, the next pass asks again. A rerun would hit the broken gate.
    if gates is None:
        return number
    return number if number in gates else None


def fetch_red_gate_numbers(repo, run=subprocess.run):
    """Open red gate issue numbers of a repo, or None when gh fails."""
    gates = _sibling('red_gate', 'red-gate.py').open_gates(repo, run)
    return None if gates is None else set(gates)


def head_checks_infra_cap(config):
    value = (config.get('head_checks') or {}).get('infra_reruns', HEAD_CHECKS_INFRA_RERUNS)
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        return HEAD_CHECKS_INFRA_RERUNS
    return value


def review_verdict_at_head(pr):
    head = pr.get('headRefOid') or ''
    comments = pr.get('comments') or []
    return (
        newest_comment_receipt(comments, 'Review', head) is not None
        or newest_comment_receipt(comments, 'Verdict', head) is not None
    )


def pr_has_label(pr, label_name):
    for item in pr.get('labels') or []:
        if isinstance(item, dict) and item.get('name') == label_name:
            return True
        if item == label_name:
            return True
    return False


def _workflow_run_id_from_check(check):
    url = (check.get('detailsUrl') or '') if isinstance(check, dict) else ''
    match = re.search(r'/actions/runs/(\d+)', url)
    return match.group(1) if match else None


def status_rollup_failure_after_rerun(pr, workflow_watch_state, repo):
    watched = (workflow_watch_state or {}).get(repo, {})
    for check in pr.get('statusCheckRollup') or []:
        if not isinstance(check, dict) or check.get('conclusion') != 'FAILURE':
            continue
        attempt = check.get('attempt')
        if attempt is not None and attempt >= 2:
            return True
        run_id = _workflow_run_id_from_check(check)
        if run_id and watched.get(run_id) in ('rerun', 'issue'):
            return True
    return False


_VERDICT_LINE_RE = re.compile(
    r'^Verdict: (?P<status>PASS\+NOTES|PASS|FAIL) head=(?P<head>[0-9a-f]{40})'
    r'(?: verifier=(?P<verifier>[A-Za-z0-9_-]+) author=(?P<author>[A-Za-z0-9_-]+)'
    r'(?: agent=[A-Za-z0-9._-]+ model=[A-Za-z0-9._:-]+)?)?$'
)


def pr_checks_all_success(pr_row):
    if checks_fail_at_head(pr_row):
        return False
    required = [
        c for c in (pr_row.get('statusCheckRollup') or [])
        if isinstance(c, dict) and c.get('isRequired', True) is not False
    ]
    return bool(required) and all(
        (c.get('status') or 'COMPLETED') == 'COMPLETED'
        and (c.get('conclusion') or c.get('state') or '') == 'SUCCESS'
        for c in required
    )


def _git_base_ref(repo_root):
    rc = subprocess.run(
        ['git', '-C', repo_root, 'rev-parse', '--verify', '-q', 'origin/main'],
        capture_output=True, timeout=10,
    ).returncode
    return 'origin/main' if rc == 0 else 'main'


def _git_patch_id(repo_root, sha):
    if not repo_root or not os.path.isdir(repo_root):
        return None
    try:
        if subprocess.run(['git', '-C', repo_root, 'cat-file', '-e', '%s^{commit}' % sha],
                          capture_output=True, timeout=15).returncode != 0:
            subprocess.run(['git', '-C', repo_root, 'fetch', 'origin', sha],
                           capture_output=True, timeout=30, check=True)
        base = subprocess.run(
            ['git', '-C', repo_root, 'merge-base', _git_base_ref(repo_root), sha],
            capture_output=True, text=True, timeout=15, check=True,
        ).stdout.strip()
        if not base:
            return None
        diff = subprocess.run(
            ['git', '-C', repo_root, 'diff', '%s..%s' % (base, sha)],
            capture_output=True, timeout=30, check=True,
        ).stdout
        pid = subprocess.run(
            ['git', '-C', repo_root, 'patch-id', '--stable'],
            input=diff, capture_output=True, timeout=15, check=True,
        ).stdout.decode('utf-8', errors='replace').split()
        return pid[0] if pid else None
    except (subprocess.SubprocessError, OSError):
        return None


def pr_verdict_valid_for_head(pr_row, repo_root=None):
    head = pr_row.get('headRefOid') or ''
    if not re.fullmatch(r'[0-9a-f]{40}', head):
        return False
    comments = sorted(
        [(idx, c) for idx, c in enumerate(pr_row.get('comments') or []) if isinstance(c, dict)],
        key=lambda pair: (pair[1].get('createdAt') or '', pair[0]), reverse=True,
    )
    for _, comment in comments:
        match = _VERDICT_LINE_RE.match(_receipt_first_line(comment.get('body')))
        if not match:
            continue
        status = match.group('status')
        if (comment.get('includesCreatedEdit') or comment.get('isMinimized')
                or comment.get('edited') or comment.get('minimized')) and status != 'FAIL':
            continue
        if match.group('verifier') and match.group('verifier') == match.group('author'):
            return False
        if status not in ('PASS', 'PASS+NOTES') or not match.group('verifier'):
            return False
        verdict_head = match.group('head')
        if verdict_head == head:
            return True
        pid_v = _git_patch_id(repo_root, verdict_head)
        return bool(pid_v and pid_v == _git_patch_id(repo_root, head))
    return False


SHIP_FALLBACK_AFTER = 15 * 60
# A ship.sh run that broke on GitHub or the clock, not on a gate, tries the same head again (#2346).
SHIP_RETRY_AFTER = 10 * 60
SHIP_RETRY_MAX = 3  # tries in all for one head: the first and up to 2 retries
# ship.sh's refusals that come from gh, git or the clock: its 'cannot read/list/resolve/fetch/...' lines, a failed
# merge or read-back, and GitHub not having computed mergeability yet. Any other refusal is a gate.
_SHIP_TRANSIENT_RE = re.compile(
    r'timed out|\bcannot (?:read|list|resolve|build|create|fetch|find)\b|cannot be fetched|gh pr merge failed'
    r'|not MERGED after merge|has no merge commit|mergeable=UNKNOWN')


def verdict_age_seconds(pr_row, now):
    """Seconds since the newest Verdict comment was posted. An unreadable time reads as old, so it never blocks."""
    newest = ''
    for comment in pr_row.get('comments') or []:
        if isinstance(comment, dict) and _VERDICT_LINE_RE.match(_receipt_first_line(comment.get('body'))):
            newest = max(newest, comment.get('createdAt') or '')
    try:
        return now - calendar.timegm(time.strptime(newest, '%Y-%m-%dT%H:%M:%SZ'))
    except ValueError:
        return SHIP_FALLBACK_AFTER


def pr_has_conflict(pr_row, repo_root=None):
    if (pr_row.get('conflict') is True or pr_row.get('behindMainConflict') is True
            or pr_row.get('mergeable') == 'CONFLICTING'
            or pr_row.get('mergeStateStatus') in ('DIRTY', 'CONFLICTING')):
        return True
    head = pr_row.get('headRefOid') or ''
    if repo_root and head and os.path.isdir(repo_root):
        try:
            base_ref = _git_base_ref(repo_root)
            if (subprocess.run(['git', '-C', repo_root, 'cat-file', '-e', '%s^{commit}' % head],
                               capture_output=True, timeout=10).returncode == 0
                    and subprocess.run(['git', '-C', repo_root, 'merge-base', '--is-ancestor', base_ref, head],
                                       capture_output=True, timeout=10).returncode != 0):
                return subprocess.run(
                    ['git', '-C', repo_root, 'merge-tree', '--write-tree', base_ref, head],
                    capture_output=True, timeout=15,
                ).returncode != 0
        except (subprocess.SubprocessError, OSError):
            pass
    return False


def pr_reports_merge_conflict(pr_row):
    """True when GitHub has marked this PR CONFLICTING or DIRTY (#2569).

    MERGEABLE, CLEAN and UNKNOWN stay false. UNKNOWN means GitHub has not computed the merge yet.
    """
    if not isinstance(pr_row, dict):
        return False
    return pr_row.get('mergeable') == 'CONFLICTING' or pr_row.get('mergeStateStatus') == 'DIRTY'


def pr_has_unresolved_threads(pr_row):
    if pr_row.get('reviewDecision') == 'CHANGES_REQUESTED':
        return True
    unresolved = pr_row.get('unresolvedReviewThreads', pr_row.get('unresolved_threads'))
    if (isinstance(unresolved, int) and unresolved > 0) or (isinstance(unresolved, list) and unresolved):
        return True
    threads = pr_row.get('reviewThreads')
    if isinstance(threads, dict):
        threads = threads.get('nodes')
    return isinstance(threads, list) and any(
        isinstance(t, dict) and not t.get('isResolved', t.get('resolved', False)) for t in threads
    )


def _file_set(items):
    out = set()
    for item in items or ():
        path = item if isinstance(item, str) else ((item.get('path') or item.get('filename')) if isinstance(item, dict) else '')
        if isinstance(path, str) and path:
            out.add(path)
    return out


def pr_red_check_in_diff(pr_row, workflow_watch_state=None, repo=''):
    diff_files = _file_set(pr_row['files']) if 'files' in pr_row and pr_row['files'] is not None else None
    if checks_fail_at_head(pr_row):
        if diff_files is None:
            return True
        comment = newest_comment_receipt(pr_row.get('comments') or [], 'Checks', pr_row.get('headRefOid') or '')
        rest = '\n'.join(((comment or {}).get('body') or '').splitlines()[1:]).strip()
        return any(f in rest for f in diff_files) if rest else bool(diff_files)
    for check in pr_row.get('statusCheckRollup') or []:
        if not isinstance(check, dict):
            continue
        if (check.get('conclusion') or check.get('state') or '') not in ('FAILURE', 'ERROR'):
            continue
        if (check.get('context') or check.get('name') or '').lower() == 'review':
            continue
        explicit = _file_set([check.get('file'), check.get('path')] + (check.get('failingFiles') or []) + (check.get('files') or []))
        text = '\n'.join(str(check.get(k)) for k in ('summary', 'title', 'description', 'text', 'output') if check.get(k))
        if diff_files is not None:
            if explicit and (explicit & diff_files):
                return True
            if not explicit and text and any(f in text for f in diff_files):
                return True
        elif not explicit and status_rollup_failure_after_rerun({'statusCheckRollup': [check]}, workflow_watch_state, repo):
            return True
    return False


def rework_needed_at_head(pr, workflow_watch_state=None, repo='', repo_root=None):
    return (
        pr_has_conflict(pr, repo_root=repo_root)
        or pr_has_unresolved_threads(pr)
        or review_failed_at_head(pr)
        or pr_red_check_in_diff(pr, workflow_watch_state, repo)
    )


def pr_tier(pr_row):
    """0, 1 or 2 from the PR's changed files and line counts (script/pr-tier.py, #1730)."""
    try:
        files = pr_row.get('files')
        return _sibling('pr_tier', 'pr-tier.py').classify(files if isinstance(files, list) else None)[0]
    except Exception:
        return 2


def classify_open_pr(pr_row, workflow_watch_state=None, repo='', repo_root=None):
    if pr_row.get('state') != 'OPEN' or pr_row.get('isDraft'):
        return 'waiting'
    if rework_needed_at_head(pr_row, workflow_watch_state, repo, repo_root=repo_root):
        return 'needs_fix'
    # UNKNOWN means GitHub has not calculated the merge yet. ship.sh rereads it.
    # CONFLICTING is already needs_fix via rework_needed_at_head.
    if (pr_row.get('mergeable') != 'CONFLICTING'
            and pr_row.get('mergeStateStatus') not in ('DIRTY', 'CONFLICTING')
            and pr_checks_all_success(pr_row)
            # ship.sh refuses any role's unanswered FAIL, so such a PR does not spend its ship try (#2346).
            and not uncovered_verdict_fails(pr_row)
            and (pr_verdict_valid_for_head(pr_row, repo_root=repo_root)
                 # Tier 0 (tests and docs only, #1730) ships on Review PASS at the head, with no Verdict.
                 or (pr_tier(pr_row) == 0 and cold_review_passed_at_head(pr_row) and not ui_sweep(repo, pr_row))
                 # So does a PR whose closing issues are all size:S (#2259); ship.sh reads the size the same way.
                 # And a non-protected dotfiles size:M PR (ship.sh dotfiles_m_lane).
                 or (repo and cold_review_passed_at_head(pr_row) and small_lane_no_verifier(repo, pr_row))
                 # A template-sync-pr.sh PR has no builder family for a verifier, so it ships --mechanical (#2804).
                 or template_sync_mechanical_ready(pr_row))):
        return 'ready'
    return 'waiting'


TEMPLATE_SYNC_BUILDER = ('script', 'template-sync-pr.sh')


def template_sync_pr(pr_row):
    """True when template-sync-pr.sh opened this PR: its body's Builder line is agent=script model=template-sync-pr.sh."""
    return builder_pair_from_body(pr_row) == TEMPLATE_SYNC_BUILDER


def template_sync_mechanical_ready(pr_row):
    """True when a template-sync-pr.sh PR has Checks: PASS, green required checks and a cold Review: PASS at its head,
    so ship.sh --mechanical may land it with no Verdict (#2804). Review: PASS model=none is posted with no reader, so it
    does not count. ship.sh's mechanical lane still refuses any diff that is not a pure substitution."""
    return (template_sync_pr(pr_row) and checks_pass_at_head(pr_row) and pr_checks_all_success(pr_row)
            and cold_review_passed_at_head(pr_row) and not review_failed_at_head(pr_row))


def pr_has_live_fix_worker(workers, pr_row):
    number = pr_row.get('number')
    branch = pr_row.get('headRefName') or ''
    names = {'rework-%s' % number, 'fix-%s' % number, 'rework #%s' % number, 'fix #%s' % number} if number is not None else set()
    for w in workers or ():
        if not isinstance(w, dict) or worker_terminal_released(w) or worker_freed_by_terminal_exit(w):
            continue
        if worker_inventory_status(w) in ('completed', 'succeeded', 'failed', 'released', 'cancelled', 'abandoned', 'stopped'):
            continue
        proj = w.get('projection') or {}
        if (proj.get('role') or w.get('role') or '').lower() in ('qa', 'qa-sdet', 'reviewer', 'verifier'):
            continue
        if (number is not None and worker_pr_number(w) == number) or (branch and worker_branch_name(w) == branch):
            return True
        if any((w.get(k) or proj.get(k)) in names for k in ('name', 'title')):
            return True
    return False


def pr_has_live_worker(workers, pr_row, repo=None, config=None):
    """True when any live worker (builder, rework, or verifier) holds ``pr_row`` (#3239)."""
    number = pr_row.get('number')
    branch = pr_row.get('headRefName') or ''
    names = (
        {
            'rework-%s' % number, 'fix-%s' % number, 'verify-%s' % number,
            'rework #%s' % number, 'fix #%s' % number, 'verify #%s' % number,
        }
        if number is not None else set()
    )
    for w in workers or ():
        if not isinstance(w, dict) or worker_terminal_released(w) or worker_freed_by_terminal_exit(w):
            continue
        if worker_inventory_status(w) in ('completed', 'succeeded', 'failed', 'released', 'cancelled', 'abandoned', 'stopped'):
            continue
        if repo:
            w_repo = w.get('_repo') or (repo_for_worker(w, config) if config else None)
            if w_repo and w_repo.lower() != repo.lower():
                continue
        proj = w.get('projection') or {}
        if (number is not None and worker_pr_number(w) == number) or (branch and worker_branch_name(w) == branch):
            return True
        if number is not None and issue_has_live_dispatch([w], number):
            return True
        if any((w.get(k) or proj.get(k)) in names for k in ('name', 'title')):
            return True
    return False


def classify_fix_round_pr(
    open_pr, row, repo, workers, state, config,
    needs_elon='needs-elon', needs_redesign='needs-redesign',
):
    """Return ``(open_pr, None, None)`` when a fix round is due, else ``(None, log_token, skip_reason)`` (#3239)."""
    if not fix_round_ready_issue(row) or open_pr.get('isDraft') or not pr_has_unanswered_fail_at_head(open_pr):
        return None, 'issue_open_pr', 'open_pr'
    if pr_has_label(open_pr, needs_elon) or pr_has_label(open_pr, needs_redesign):
        return None, 'issue_fix_round_held', 'fix_round_held'
    if pr_has_live_worker(workers, open_pr, repo=repo, config=config):
        return None, 'issue_fix_round_live', 'fix_round_live'
    head = open_pr.get('headRefOid') or ''
    if state.get('issue_scan_rework', {}).get(repo, {}).get(head):
        return None, 'issue_fix_round_seen', 'fix_round_seen'
    if int(state.get('issue_scan_rework_rounds', {}).get(repo, {}).get(str(open_pr['number']), 0)) >= 2:
        return None, 'issue_fix_round_cap', 'fix_round_cap'
    return open_pr, None, None


REWORK_EXCERPT_CAP = 20000  # head-checks.sh posts at most 20000 characters, so a receipt always fits whole
REWORK_STEP_TAIL_LINES = 40


_BODY_GATE_COMMENT_RE = re.compile(
    r'^\s*(?:pr[- ]body[- ]gate|body[- ]gate)\s*:|^\s*verifier not started:.*\bPR body\b',
    re.I | re.M,
)
_RECEIPT_HEADER_RE = re.compile(r'^\s*(?:Checks|Review|Verdict)\s*:', re.I)


def body_gate_comment_excerpt(pr_row):
    """Newest active body-gate comment text when the PR body still fails pr-body-gate (#2742)."""
    try:
        reason = _sibling('pr_body_gate', 'pr-body-gate.py').finish_block_reason(pr_row.get('body') or '')
    except Exception:
        return ''
    if not reason:
        return ''
    for comment in reversed(pr_row.get('comments') or []):
        if not isinstance(comment, dict):
            continue
        body = comment.get('body') or ''
        if _RECEIPT_HEADER_RE.match(body):
            continue
        if _BODY_GATE_COMMENT_RE.search(body):
            return _rework_comment_text(comment)
    return ''


def _rework_comment_text(comment):
    """The comment link and its full body, capped at REWORK_EXCERPT_CAP."""
    body = comment.get('body') or ''
    if len(body) > REWORK_EXCERPT_CAP:
        body = body[:REWORK_EXCERPT_CAP] + '\n[... comment cut at %d characters, see the link]' % REWORK_EXCERPT_CAP
    url = comment.get('url')
    return ('Comment: %s\n' % url if url else '') + body


def checks_failing_step(body):
    """(step name, last 40 output lines) of the failing step in a head-checks receipt, or None.

    A retried step (``retrying once``) is not the failure. A receipt cut to fit its cap lists the
    failing Result lines before any Command line; the failing step is then the last Command."""
    lines = (body or '').splitlines()

    def failing(line):
        return (line.startswith('Result: ') and not line.startswith('Result: exit 0')
                and 'retrying once' not in line)

    def tail(start, stop):
        kept = [l for l in lines[start:stop] if l.strip() and not l.startswith(('Result: ', 'Duration: ', 'Total: '))]
        return kept[-REWORK_STEP_TAIL_LINES:]

    command = ''
    start = 0
    for idx, line in enumerate(lines):
        if line.startswith('Command: '):
            command, start = line[len('Command: '):].strip(), idx + 1
        elif failing(line):
            if command:
                return command, '\n'.join(tail(start, idx) + [line])
            commands = [i for i, l in enumerate(lines) if l.startswith('Command: ')]
            if not commands:
                return None
            last = commands[-1]
            return lines[last][len('Command: '):].strip(), '\n'.join(tail(last + 1, len(lines)) + [line])
    return None


def rework_failure_excerpt(pr_row):
    head = pr_row.get('headRefOid') or ''
    comments = pr_row.get('comments') or []
    comment = newest_comment_receipt(comments, 'Checks', head)
    if comment:
        first = _receipt_first_line(comment.get('body'))
        if first.startswith('Checks: FAIL'):
            text = _rework_comment_text(comment)
            step = checks_failing_step(comment.get('body'))
            if step:
                text = 'Failing step: %s\nLast %d lines of that step:\n%s\n\n%s' % (
                    step[0], REWORK_STEP_TAIL_LINES, step[1], text)
            return text
    for label in ('Review', 'Verdict'):
        comment = newest_comment_receipt(comments, label, head)
        if comment and rs.newest_receipt_kind(comments, label, head) == 'FAIL':
            return _rework_comment_text(comment)
    for check in pr_row.get('statusCheckRollup') or []:
        if not isinstance(check, dict) or _check_conclusion(check) not in ('FAILURE', 'ERROR'):
            continue
        name = check.get('context') or check.get('name') or 'check'
        parts = ['statusCheckRollup FAILURE: %s' % name]
        summary = check.get('summary') or check.get('title') or check.get('description')
        if summary:
            parts.append(summary)
        return '\n'.join(parts)
    return 'Rework after failure on head %s' % head


_HOST_FAULT_RE = re.compile(r'host fault|^Tests executed: 0\s*$', re.IGNORECASE | re.MULTILINE)


def checks_fail_is_host_fault(pr_row):
    """True when the newest Checks FAIL at this head says host fault, or its database step ran no tests."""
    comment = newest_comment_receipt(pr_row.get('comments') or [], 'Checks', pr_row.get('headRefOid') or '')
    if not comment or not _receipt_first_line(comment.get('body')).startswith('Checks: FAIL'):
        return False
    return bool(_HOST_FAULT_RE.search(comment.get('body') or ''))


def _repo_checks_workspace(repo_root):
    try:
        output = subprocess.run(
            ['git', '-C', repo_root, 'config', '--get', 'remote.origin.url'],
            capture_output=True, text=True, timeout=10, check=False,
        )
        remote = (output.stdout or '').strip()
    except (subprocess.SubprocessError, OSError):
        remote = ''
    name = os.path.basename(remote.rstrip('/')) if remote else os.path.basename(repo_root)
    if name.endswith('.git'):
        name = name[:-4]
    return os.path.expanduser(os.path.join('~', 'orca', 'workspaces', name))


def head_checks_lock_live(repo_root, lock_live=None):
    if lock_live is not None:
        return lock_live(repo_root)
    return _live_checks_run(_repo_checks_workspace(repo_root)) is not None


def _live_checks_run(workspace):
    """The path that shows a live head-checks run in one ~/orca/workspaces/<repo> directory, else None (#3038).

    A run works in _checks-run-<pid>-<rand>. A held _checks*.lock is a run of an older head-checks.sh."""
    for path in sorted(Path(workspace).glob('_checks-run-*')):
        match = re.fullmatch(r'_checks-run-(\d+)-[A-Za-z0-9]+', path.name)
        if match and path.is_dir() and not path.is_symlink() and _pid_live(match.group(1)):
            return str(path)
    for lock in sorted(Path(workspace).glob('_checks*.lock')):
        if _lock_holder_live(str(lock)):
            return str(lock)
    return None


def head_checks_gate_lock(host):
    """The lock path when a head checks run on this host holds the database step on `host`, else None (#1844).

    head-checks.sh takes ~/orca/workspaces/<repo>/_db-<host>_<dir>.lock for the whole database step, from before
    the remote heavy-gate wait to the end of the step, and that gate samples `host`'s own free memory.
    """
    # The lock key is <host>_<remote dir> with every other character turned into _, and the dir is absolute,
    # so <host>__ starts it: host-a never matches the lock of host-a-2 (host_a_2__...).
    key = re.sub(r'[^A-Za-z0-9._]', '_', host or '') + '__'
    if key == '__':
        return None
    for lock in sorted(Path.home().glob('orca/workspaces/*/_db-*.lock')):
        if lock.name[len('_db-'):].startswith(key) and _lock_holder_live(str(lock)):
            return str(lock)
    return None


def head_checks_running():
    """The path that shows a live head-checks run on this host (any repo), else None (#2068).

    The runner counts as a heavy job: it builds and type checks in its worktree."""
    return next(filter(None, map(_live_checks_run, sorted(Path.home().glob('orca/workspaces/*')))), None)


def heavy_gate_slots_held():
    """How many heavy-gate slots on this host a live job holds (#2068)."""
    held = 0
    for slot in Path.home().glob('.cache/heavy-gate/slot-*'):
        try:
            pid = int((slot / 'pid').read_text().strip())
            os.kill(pid, 0)
        except (OSError, ValueError):
            continue
        held += 1
    return held


def _lock_holder_live(lock):
    if not os.path.isdir(lock):
        return False
    pid_path = os.path.join(lock, 'pid')
    try:
        with open(pid_path, encoding='utf-8') as stream:
            holder = stream.read().strip()
    except OSError:
        return False
    return _pid_live(holder)


def _pid_live(pid):
    if not pid.isdigit():
        return False
    try:
        os.kill(int(pid), 0)
    except (OSError, OverflowError):
        return False
    return True


def build_head_checks_command(config, repo, pr_row):
    if (repo or '').split('/')[-1] == 'dotfiles':
        return None
    root = _issue_scan_repo_root(config, repo)
    if not root:
        return None
    head = pr_row.get('headRefOid') or ''
    if not head:
        return None
    script = str(Path(__file__).with_name('head-checks.sh'))
    return ['bash', script, '--repo', root, '--pr', str(pr_row['number'])]


def ship_gate_fingerprint(pr_row):
    """What can clear a ship.sh refusal with no new commit: the PR body, Countersign and Verdict comments (#2346)."""
    signs = [line for line in (_receipt_first_line(c.get('body')) for c in pr_row.get('comments') or []
                               if isinstance(c, dict)) if line.startswith(('Countersign: Elon head=', 'Verdict: '))]
    return hashlib.sha256(json.dumps([pr_row.get('body') or '', signs]).encode('utf-8')).hexdigest()


def ship_failure_transient(code, reason):
    """True when ship.sh stopped on GitHub, the network or the clock rather than on a gate it checks (#2346)."""
    return code != 0 and (not reason or 'refused' not in reason or bool(_SHIP_TRANSIENT_RE.search(reason)))


def ship_retry_due(retries, pr_num, head, now):
    """True when the last ship try of this head failed transiently, waited SHIP_RETRY_AFTER, and tries remain."""
    rec = retries.get(str(pr_num)) or {}
    return (rec.get('head') == head and rec.get('tries', 0) < SHIP_RETRY_MAX
            and now - (rec.get('at') or 0) >= SHIP_RETRY_AFTER)


def build_ship_command(repo, pr_row, root=None):
    script = str(Path(__file__).with_name('ship.sh'))
    command = ['bash', script, '--repo', repo, '--pr', str(pr_row['number'])]
    if template_sync_mechanical_ready(pr_row):
        command.append('--mechanical')
    if root:
        # ship.sh refuses a cwd that is not the repo checkout (#1326), so start it from there.
        return ['bash', '-c', 'cd "$1" || exit 1; shift; exec "$@"', 'ship-in-checkout', root] + command
    return command


def default_detached_start(command, extra_env=None, popen=subprocess.Popen):
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    try:
        popen(command, start_new_session=True, env=env)
        return BabysitStartResult(0)
    except OSError as exc:
        return BabysitStartResult(1, _start_reason(str(exc)))


def review_failed_at_head(pr):
    if rs.review_failed_at_head(pr):
        return True
    saw_failure = False
    for check in pr.get('statusCheckRollup') or []:
        if not isinstance(check, dict):
            continue
        if (check.get('context') or check.get('name') or '').lower() != 'review':
            continue
        conclusion = _check_conclusion(check)
        if conclusion == 'SUCCESS':
            return False
        if conclusion in ('FAILURE', 'ERROR'):
            saw_failure = True
    return saw_failure


def fetch_ready_issues(repo, run=subprocess.run, label='ready-for-agent'):
    command = [
        'gh', 'issue', 'list', '--repo', repo, '--label', label, '--state', 'open',
        '--limit', '100', '--json', 'number,title,body,labels,comments,createdAt,updatedAt,blockedBy',
    ]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        return json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, json.JSONDecodeError):
        return None


def fetch_blocked_issues(repo, run=subprocess.run):
    """Open issues labeled `blocked`, with the fields of the ready list (#2610)."""
    return fetch_ready_issues(repo, run=run, label='blocked')


def fetch_claimed_issues(repo, run=subprocess.run):
    """Open issues that carry the in-progress status label worker-startup's claim sets (#1811)."""
    command = [
        'gh', 'issue', 'list', '--repo', repo, '--label', ISSUE_CLAIM_LABEL, '--state', 'open',
        '--limit', '100', '--json', 'number,title,body,labels,updatedAt',
    ]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        return json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, json.JSONDecodeError):
        return None


def _issue_scan_startup_script(config):
    scan = config.get('issue_scan') or {}
    configured = (scan.get('startup') or '').strip()
    if configured:
        return configured
    return str(Path(__file__).with_name('worker-startup.sh'))


def _write_issue_scan_spec(text):
    handle, path = tempfile.mkstemp(prefix='fleet-watch-spec-', suffix='.md')
    os.close(handle)
    Path(path).write_text(text, encoding='utf-8')
    return path


def _issue_scan_repo_root(config, repo):
    roots = (config.get('issue_scan') or {}).get('repo_roots') or {}
    root = roots.get(repo)
    if isinstance(root, str) and root:
        return root
    return None


def _brief_lint_script():
    return str(Path(__file__).with_name('brief-lint.sh'))


def brief_lint_missing(spec_path, run=subprocess.run):
    try:
        proc = run(
            ['bash', _brief_lint_script(), spec_path],
            capture_output=True, text=True, errors='replace', timeout=30, check=False,
        )
    except (subprocess.SubprocessError, OSError, UnicodeDecodeError):
        return ['brief-lint failed']
    if proc.returncode == 0:
        return []
    out = (proc.stdout or proc.stderr or '').strip()
    missing = [
        line.split('brief-lint: missing ', 1)[1].strip()
        for line in out.splitlines()
        if line.startswith('brief-lint: missing ')
    ]
    return missing or [out or 'brief-lint failed']


def lint_issue_body(body, run=subprocess.run, labels=()):
    """brief-lint.sh --issue-body on the issue body alone (#2310).

    Returns ('clean', []), ('fail', parts) or ('tool_error', []). Exit 0 is clean, exit 1 is fail with the
    `brief-lint: missing X` parts (else the first output line). Any other exit, a timeout, OSError or a decode
    error is tool_error."""
    try:
        with tempfile.NamedTemporaryFile('w', suffix='.md', encoding='utf-8', delete=False) as handle:
            handle.write(body)
            path = handle.name
    except OSError:
        return 'tool_error', []
    try:
        label_args = ['--labels', ','.join(sorted(n for n in labels if n))] if labels else []
        proc = run(['bash', _brief_lint_script(), '--issue-body', *label_args, path],
                   capture_output=True, text=True, timeout=30, check=False)
    except (subprocess.SubprocessError, OSError, UnicodeDecodeError):
        return 'tool_error', []
    finally:
        with contextlib.suppress(OSError):
            os.unlink(path)
    if proc.returncode == 0:
        return 'clean', []
    if proc.returncode != 1:
        return 'tool_error', []
    lines = [line.strip() for line in ((proc.stdout or '') + '\n' + (proc.stderr or '')).splitlines() if line.strip()]
    parts = [line.split('brief-lint: missing ', 1)[1].strip() for line in lines if line.startswith('brief-lint: missing ')]
    return 'fail', parts or lines[:1] or ['brief-lint failed']


# One body lint result: verdict clean, fail, tool_error or closed; hold None means ok, else the deferral reason (#2310).
BodyLint = collections.namedtuple('BodyLint', 'verdict parts hold')


def settle_body_lint(state, now, repo, row, act, lint):
    """The one owner of the "issue body fails brief-lint" state (#2310).

    Only writer of issue_scan_body_lint (lint cache, one lint per body version) and issue_scan_lint_fix (the fix
    queue elon-tick prints), and the only poster of the lint comment. It never relabels. The body is row['body']
    alone, never a comment. A fail is ok only once its marked comment is on the issue."""
    key = str(row['number'])
    cache = state.setdefault('issue_scan_body_lint', {}).setdefault(repo, {})
    fixes = state.setdefault('issue_scan_lint_fix', {}).setdefault(repo, {})
    for stale in [k for k, e in cache.items() if k not in fixes and now - float(e.get('at', 0)) > ISSUE_DEFER_GAP_SECONDS]:
        cache.pop(stale)
    if str(row.get('state') or 'OPEN').upper() == 'CLOSED':
        cache.pop(key, None)
        fixes.pop(key, None)
        return BodyLint('closed', [], None)
    body = row.get('body') or ''
    body_hash = hashlib.sha256(body.encode('utf-8')).hexdigest()
    # Only size:L + ready-for-agent makes the labels matter (#2434), so only then do they change the cache key.
    labels = _issue_label_names(row)
    large = {'size:L', 'ready-for-agent'} <= labels
    cache_hash = body_hash + (':size:L' if large else '')
    cached = cache.get(key)
    if cached and cached.get('hash') == cache_hash:
        verdict, parts = cached.get('verdict'), list(cached.get('parts') or [])
        cached['at'] = now
    else:
        verdict, parts = lint(body, labels=labels) if large else lint(body)
        if verdict == 'tool_error':
            return BodyLint('tool_error', [], 'brief_lint_tool_failed')
        cache[key] = {'hash': cache_hash, 'verdict': verdict, 'parts': list(parts), 'at': now}
    if verdict == 'clean':
        fixes.pop(key, None)
        return BodyLint('clean', [], None)
    missing = ' and '.join(parts)
    marker = '(body %s)' % body_hash[:12]
    commented = (fixes.get(key) or {}).get('hash') == body_hash or any(
        ((c.get('body') or '').splitlines()[:1] or [''])[0].rstrip().endswith(marker)
        for c in (row.get('comments') or []) if isinstance(c, dict))
    if not commented:
        text = '\n'.join(['brief-lint: issue body missing %s %s' % (missing, marker)]
                         + ['brief-lint: missing %s' % part for part in parts])
        if act(['gh', 'issue', 'comment', key, '--repo', repo, '--body', text]) != 0:
            return BodyLint('fail', parts, 'brief_lint_comment_failed: missing %s' % missing)
    fixes[key] = {'hash': body_hash, 'parts': list(parts), 'at': now}
    return BodyLint('fail', parts, None)


def fetch_lint_issue(repo, number, run=subprocess.run):
    """State, body and comments of one issue for the lint sweep (#2310), or None when gh fails."""
    command = ['gh', 'issue', 'view', str(number), '--repo', repo, '--json', 'state,body,comments']
    try:
        row = json.loads(run(command, capture_output=True, text=True, timeout=30, check=True).stdout)
    except (subprocess.SubprocessError, OSError, ValueError, UnicodeDecodeError):
        return None
    return row if isinstance(row, dict) else None


def relabel_for_lint(outcome, act, repo, number):
    """The one lint relabel (#2310): needs-triage only for a body that fails lint with its comment on the issue."""
    if outcome is None or outcome.verdict != 'fail' or outcome.hold:
        return False
    return act(['gh', 'issue', 'edit', str(number), '--repo', repo,
                '--add-label', 'needs-triage', '--remove-label', 'ready-for-agent']) == 0


def _repo_id_in_list(result, repo):
    key = 'github.com/%s' % str(repo or '').lower()
    for row in (result.get('repos') if isinstance(result, dict) else None) or []:
        if not isinstance(row, dict) or not row.get('id'):
            continue
        identity = row.get('gitRemoteIdentity') or {}
        if str(identity.get('canonicalKey') or '').lower() == key:
            return row['id']
    return None


def default_repo_id_lookup(host, repo):
    """Orca repo id of owner/name on an environment, matched by git remote since paths differ per host."""
    try:
        result = rpc('repo', 'list', '--environment', host)
    except Exception:
        return None
    return _repo_id_in_list(result, repo)


def default_local_repo_id(repo):
    """Orca repo id of owner/name on this machine."""
    try:
        result = rpc('repo', 'list')
    except Exception:
        return None
    return _repo_id_in_list(result, repo)


def pr_base_ref(root, branch, run=subprocess.run):
    """Fetch the PR head branch from origin and name it as a remote ref, since a PR opened on another host has no local ref."""
    try:
        run(['git', '-C', root, 'fetch', '-q', 'origin', branch], capture_output=True, timeout=60)
    except (subprocess.SubprocessError, OSError):
        pass
    return 'origin/' + branch


def checks_local_applies(root):
    """True when this checkout has script/checks-local.sh."""
    if not isinstance(root, str) or not root:
        return False
    return (Path(root) / 'script' / 'checks-local.sh').is_file()


def checks_local_verify_text(root, present):
    """Verify text. A repo without the script gets one sentence and no other command."""
    if checks_local_applies(root):
        return present
    return 'checks-local.sh does not apply to this repo'


def local_repo_selector(root):
    """--repo id:<id> for the Orca repo at root (#1204), else path:<root> when Orca cannot name it."""
    try:
        repos = rpc('repo', 'list').get('repos') or []
    except Exception:
        repos = []
    for repo in repos:
        if isinstance(repo, dict) and repo.get('id') and repo.get('path') == root:
            return 'id:' + repo['id']
    return 'path:' + root


def live_start_title(command, workers, terminal_titles=None):
    """True when a live worker or terminal already carries this start's #<issue or PR>| prefix, whatever its role or suffix."""
    title = command[command.index('--title') + 1] if '--title' in command else ''
    prefix = title.split('|', 1)[0] + '|' if '|' in title else title
    if not prefix:
        return False
    if any(str(t or '').strip().startswith(prefix) for t in (terminal_titles or ())):
        return True
    return any(
        isinstance(w, dict) and str(w.get('_task_title') or '').startswith(prefix) and worker_row_is_live(w)
        for w in workers or []
    )


_SPEC_REFS_LINE_RE = re.compile(r'^(?:Issues|Refs):?\s.*$', re.M)
_BRANCH_ISSUE_RE = re.compile(r'(?:^|/)[bw]([0-9]+)$')


def _live_row_names_issue(w, number):
    """True when the row's task title starts with '#<number>|', its task spec has #<number> on a Refs or Issues
    line, or its branch (or worktree folder) is <user>/b<number> or w<number> (#1692, #1960)."""
    if str(w.get('_task_title') or '').startswith('#%d|' % number):
        return True
    refs = ' '.join(_SPEC_REFS_LINE_RE.findall(str(w.get('_task_spec') or '')))
    if re.search(r'#%d(?![0-9])' % number, refs):
        return True
    for name in (worker_branch_name(w), worker_checkout_path(w), w.get('_host_workspace')):
        match = _BRANCH_ISSUE_RE.search(str(name or '').rstrip('/'))
        if match and int(match.group(1)) == number:
            return True
    return False


def issue_has_live_dispatch(workers, number):
    """True when a live worker holds issue <number> by task title, task spec or branch, whatever the issue's labels
    say (#1692). A hand start whose title never set still blocks a second builder (#1960)."""
    return any(isinstance(w, dict) and worker_row_is_live(w) and _live_row_names_issue(w, number)
               for w in workers or [])


_ISSUES_LINE_RE = re.compile(r'^(?:#{1,6}[ \t]*)?Issues(?::|(?=[ \t]+#))(.*)$')
_ISSUES_HEADING_RE = re.compile(r'^#{1,6}[ \t]*Issues[ \t]*:?[ \t]*$')


def issue_bundle_numbers(row):
    """Same repo issue numbers a bundle brief lists on its Issues line or under its ## Issues heading (#2104).

    A Refs line is not read: sibling tickets all ref their parent, which must not hold them."""
    listed = []
    in_section = False
    for line in issue_scan_brief_text(row).splitlines():
        line = line.strip()
        if _ISSUES_HEADING_RE.match(line):
            in_section = True
            continue
        if _ANY_HEADING_RE.match(line):
            in_section = False
        match = _ISSUES_LINE_RE.match(line)
        if match:
            listed.append(match.group(1))
        elif in_section:
            listed.append(line)
    return {int(n) for n in re.findall(r'(?<![\w/.-])#(\d+)', ' '.join(listed))}


def issue_live_ref(workers, row):
    """The issue number a live worker holds for this start (its own, or one its brief bundles), else None (#2062)."""
    for number in [row['number']] + sorted(issue_bundle_numbers(row) - {row['number']}):
        if issue_has_live_dispatch(workers, number):
            return number
    return None


OVERLAP_HOLD_PASSES = 6  # an overlap refusal is not retried for this many passes unless the issue or the open PRs change (#2062)


def overlap_fingerprint(row, pr_rows):
    """Brief text plus the open PR heads: the two things check-issue-overlap.sh reads (#2062)."""
    prs = sorted('%s@%s' % (p.get('number'), p.get('headRefOid') or '') for p in pr_rows or [] if isinstance(p, dict))
    return hashlib.sha256((issue_scan_brief_text(row) + '\0' + ','.join(prs)).encode('utf-8')).hexdigest()


def overlap_hold(state, repo, row, pr_rows):
    """True while an overlap refusal still stands: same fingerprint and fewer than OVERLAP_HOLD_PASSES passes (#2062)."""
    book = state.get('issue_scan_overlap', {}).get(repo, {})
    entry = book.get(str(row['number']))
    if not entry:
        return False
    if entry.get('fp') != overlap_fingerprint(row, pr_rows) or entry.get('passes', 0) >= OVERLAP_HOLD_PASSES:
        book.pop(str(row['number']), None)
        return False
    entry['passes'] = entry.get('passes', 0) + 1
    return True


def _paths_meet(one, other):
    """True when two allowed file entries can name the same file. `dir/` and the part before a `*` cover what is under them."""
    heads = []
    for path in (one, other):
        path = path[2:] if path.startswith('./') else path
        heads.append((path.split('*')[0], '*' in path or path.endswith('/')))
    (a, a_open), (b, b_open) = heads
    return a == b or (a_open and b.startswith(a)) or (b_open and a.startswith(b))


_DEFAULT_OVERLAP_SHARED_PATHS = (
    'locales/*/translation.json',
    '*/locales/*/translation.json',
    'changelog.d/',
    '*/changelog.d/',
)


def _is_overlap_shared_path(path, config=None):
    """True when ``path`` matches a shared append-only glob (locales, changelog.d/, or overlap_shared_paths)."""
    norm = str(path or '').lstrip('./')
    globs = list(_DEFAULT_OVERLAP_SHARED_PATHS)
    configured = config.get('overlap_shared_paths') if isinstance(config, dict) else None
    if isinstance(configured, list):
        globs.extend(str(g) for g in configured if isinstance(g, str) and g.strip())
    for glob in globs:
        if fnmatch.fnmatchcase(norm, glob):
            return True
    return False


def _paths_overlap_ignoring_shared(mine, theirs, config=None):
    """True when any non-placeholder, non-shared allowed file entry overlaps across two lists."""
    for a in mine or ():
        if not a or '<issue>' in a:
            continue
        if _is_overlap_shared_path(a, config):
            continue
        for b in theirs or ():
            if not b or '<issue>' in b:
                continue
            if _is_overlap_shared_path(b, config):
                continue
            if _paths_meet(a, b):
                return True
    return False


def cross_pass_overlap_blocker(repo, row, claimed_issues=None, pr_rows=None, config=None):
    """Return blocking issue/PR number if ``row``'s Allowed files overlap an active issue or open PR in ``repo``."""
    mine = issue_scan_allowed_paths(row)
    if not mine:
        return None
    own_num = row.get('number')
    for claimed in claimed_issues or ():
        if not isinstance(claimed, dict):
            continue
        other_num = claimed.get('number')
        if other_num is None or other_num == own_num:
            continue
        if 'tracking' in _issue_label_names(claimed):
            continue
        theirs = issue_scan_allowed_paths(claimed)
        if theirs and _paths_overlap_ignoring_shared(mine, theirs, config):
            return int(other_num)
    own_pat = re.compile(r'#%s(?![0-9])' % re.escape(str(own_num))) if own_num is not None else None
    for pr_row in pr_rows or ():
        if not isinstance(pr_row, dict):
            continue
        if str(pr_row.get('state') or 'OPEN').upper() != 'OPEN':
            continue
        if own_pat and own_pat.search(str(pr_row.get('body') or '')):
            continue
        if own_num is not None and open_pr_for_issue([pr_row], own_num):
            continue
        files = pr_file_paths(pr_row)
        if files and _paths_overlap_ignoring_shared(mine, files, config):
            pr_num = pr_row.get('number')
            return int(pr_num) if pr_num is not None else -1
    return None


def _issue_conflict_key(row):
    """Bundle numbers (including self) and normalized Allowed files for overlap checks (#3259)."""
    bundles = issue_bundle_numbers(row)
    num = row.get('number')
    if num is not None:
        bundles = bundles | {num}
    return bundles, issue_scan_allowed_paths(row)


def _conflict_keys_meet(key_a, key_b):
    bundles_a, paths_a = key_a
    bundles_b, paths_b = key_b
    if bundles_a & bundles_b:
        return True
    return not paths_a or not paths_b or any(_paths_meet(a, b) for a in paths_a for b in paths_b)


def issue_starts_conflict(repo, row, other_repo, other_row):
    """True when two issue starts must not overlap (#2702, #3259): same repo with shared files,
    a shared bundle issue, or a file list that names nothing. Different repos never conflict:
    worker-startup.sh allows another repo alongside dotfiles when FLEET_WATCH_DOTFILES_LANE=scheduled (#3185)."""
    if repo != other_repo:
        return False
    return _conflict_keys_meet(_issue_conflict_key(row), _issue_conflict_key(other_row))


def start_may_take_grok(command):
    """True when worker-startup may pick Grok for this start, or the command names it."""
    if '--agent' in command:
        return command[command.index('--agent') + 1] == 'grok'
    avoided = '--avoid-provider' in command and command[command.index('--avoid-provider') + 1] == 'grok'
    return '--sensitive' not in command and not avoided


def build_issue_start_command(config, repo, issue_row, placement=None, route=None, avoid_provider=None, pr_number=None):
    """placement is (host, repo_id) to start on a remote host instead of the local checkout.

    route is (title_role, agent, model[, tag]) for non-builder roles or an explicit override;
    for builders with no picked provider (route is None or agent is None), worker-startup.sh
    picks the provider once after placement from the task-fit flags passed here (#2374).
    pr_number adds ``--pr <n>`` for a due fix round (#3239)."""
    scan = config['issue_scan']
    root = _issue_scan_repo_root(config, repo)
    if not root:
        return None
    verify = checks_local_verify_text(
        root, 'Run bash script/checks-local.sh and show the Done condition.')
    labelled = issue_scan_route(issue_row)
    if route:
        role = route[0]
        agent, model = route[1], route[2]
    else:
        role = labelled[0] if labelled and is_builder_scan_role(labelled[0]) else (scan.get('role') or 'builder')
        if is_builder_scan_role(role):
            agent, model = None, None
        else:
            agent, model = scan.get('agent') or 'claude', scan.get('model') or ''
    code_build = is_builder_scan_role(role) and dotfiles_code_build(repo, issue_row)
    if code_build and role == 'fullstack-dev-small':
        role = 'fullstack-dev'  # the small title walks the Light chain, which --sensitive does not replace
    spec_path = _write_issue_scan_spec(_with_preamble(
        'Refs %s#%d\n\n%s\n\n'
        '## Verify\n'
        '%s\n\n'
        '## Finish\n'
        'Self-review, push, open the PR, wait until gh pr checks <n> --watch --fail-fast (or gh run list --branch <branch> --limit 3) passes at the final head, run orca worktree set --worktree active --workspace-status in-review, then worker_done.\n'
        % (repo, issue_row['number'], issue_scan_brief_text(issue_row).rstrip()
           + (TIER0_SAME_FAMILY_NOTE if route and len(route) > 3 and route[3] else ''), verify),
        role, repo=root))
    title = '#%d|%s' % (issue_row['number'], role)
    command = [
        'bash', _issue_scan_startup_script(config),
        '--run', scan['run'],
        '--spec', spec_path,
        '--title', title,
    ]
    if agent:
        command += ['--agent', agent]
    if model:
        command += ['--model', model]
    if placement:
        # With --pr and --on, worker-startup.sh resolves --pr via owner/name before translating --repo (#3239).
        repo_arg = ('id:' + placement[1]) if pr_number is None else repo
    else:
        repo_arg = local_repo_selector(root)
    command += [
        '--name', 'issue-%d' % issue_row['number'],
        '--repo', repo_arg,
    ]
    if is_builder_scan_role(role):
        if code_build or issue_scan_sensitive(issue_row):
            command.append('--sensitive')
        if not code_build and issue_scan_bounded(issue_row):
            command.append('--bounded')
        if labelled and labelled[2] == 'strong':
            command += ['--tier', 'strong']
        if avoid_provider:
            command += ['--avoid-provider', avoid_provider]
    elif issue_scan_sensitive(issue_row):
        command.append('--sensitive')
    if placement:
        command += ['--on', placement[0]]
    if pr_number is not None:
        command += ['--pr', str(pr_number)]
    return [part for part in command if part]


def _allowed_file_lines(pr_row):
    """The PR's files as `- <path>` lines. None leaves the Allowed files value empty, so brief-lint holds the start (#2277)."""
    return '\n'.join('- %s' % path for path in pr_file_paths(pr_row))


@_guard_missing_kickoff(lambda _config, _repo, pr_row, *_a, **_kw: '#%d|fullstack-dev' % pr_row['number'])
def build_rework_start_command(config, repo, pr_row, route=None, sensitive_pick=None, strong=False, placement=None):
    """route or sensitive_pick is an explicit (agent, model, tag) pair; when omitted, worker-startup.sh picks once
    after placement using --tier strong (when strong=True) and --sensitive (#2374).
    placement is (host, repo_id) to start on a remote host instead of the local checkout (#3239)."""
    scan = config['issue_scan']
    root = _issue_scan_repo_root(config, repo)
    if not root:
        return None
    head = pr_row.get('headRefOid') or ''
    excerpt = rework_failure_excerpt(pr_row)
    if checks_local_applies(root):
        verify = 'bash script/checks-local.sh, then the failing check:\n' + excerpt
    else:
        verify = 'checks-local.sh does not apply to this repo'
    spec_path = _write_issue_scan_spec(_with_preamble(
        'Refs %s#%d\n'
        'Rework %s PR #%d head %s\n\n'
        '## Acceptance\n'
        '- [ ] the failing check passes\n\n'
        '%s\n\n'
        '## Out of scope\n'
        'files outside this PR\n\n'
        '## Allowed files\n'
        '%s\n\n'
        'Grill approved: fleet-watch rework of PR #%d, issue Grill carries over\n\n'
        '## Verify\n'
        '%s\n\n'
        '## Finish\n'
        'Self-review, run orca worktree set --worktree active --workspace-status in-review, then worker_done.\n'
        % (repo, pr_row['number'], repo, pr_row['number'], head, excerpt, _allowed_file_lines(pr_row),
           pr_row['number'], verify),
        'fullstack-dev', repo=root))
    title = '#%d|fullstack-dev' % pr_row['number']
    agent, model = (route[0], route[1]) if route else (None, None)
    if sensitive_pick:
        agent, model = sensitive_pick[0], sensitive_pick[1]
    command = [
        'bash', _issue_scan_startup_script(config),
        '--run', scan['run'],
        '--spec', spec_path,
        '--title', title,
    ]
    if agent:
        command += ['--agent', agent]
    if model:
        command += ['--model', model]
    command += [
        '--name', 'rework-%d' % pr_row['number'],
        '--repo', repo if placement else local_repo_selector(root),
    ]
    if placement:
        # On another host, use --pr with --repo owner/name instead of --base-branch (#3239).
        command += ['--on', placement[0], '--pr', str(pr_row['number'])]
    else:
        branch = pr_row.get('headRefName')
        if branch:
            command += ['--base-branch', pr_base_ref(root, branch)]
    if route:
        command += ['--route-override', 'Strong rework (#1396)']
    elif strong:
        command += ['--tier', 'strong']
    changed = pr_file_paths(pr_row)
    if len(changed) >= _sibling('pr_tier', 'pr-tier.py').FILES_LIMIT:
        changed = changed + ['unlisted']  # gh cuts the file list there, so the rest may be code
    if issue_scan_sensitive(pr_row) or dotfiles_code_paths(repo, changed):
        command.append('--sensitive')
    return [part for part in command if part]


_BACKLOG_SWEEP_TITLE = '#0|architect-pm'  # a sweep has no issue, so it uses #0, the title triage starts with too
_BACKLOG_SWEEP_BRIEF = """Role: architect-pm. Refill and backlog sweep: take stock of every open issue, fix its labels, batch small fixes, promote clear `needs-triage` issues, file the missing tickets of accepted specs, and close finished parents. No code.

Refs #0
Setup: none
Grill approved: owner 2026-12-25 (#2940, #2943), 2026-12-26 (#3037)

Ready supply is {supply}, under the floor. The target is {target}, so make at most {room} tickets ready.

Jobs 1a and 1b share that one limit of {room}. Do 1a first, then fill what is left from 1b. Spread the tickets of both over 5 to 6 groups whose Allowed files do not overlap, so many builders can work at once. Keep at least 15 `ready-for-agent` issues that can run side by side, and stop only when no work is left.

## Before Job 1: inventory, labels and groups
1. List every open issue in this repo (`gh issue list --state open --limit 500 --json number,title,labels,body`), unlabeled ones too.
2. Run `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo>`. It gives an issue with no state label `needs-triage`, so Job 1a can read it.
3. Group the candidates by the files they change. Fold small fixes that touch the same files into one issue: move each one's facts, Acceptance and Allowed files into the issue you keep, then close the others with a comment that names it. Two ready issues on one file cannot run side by side (`overlap_held`), so they do not fill the floor.
4. Never add `Blocked by` or `blocked` for a file overlap alone. Batch the issues, or leave the later one on `needs-triage`. `Blocked by` is only for work that needs the other issue's result.

## Job 1a: promote clear `needs-triage` issues
Read every open issue in this repo labeled `needs-triage`. Skip one that also carries `ready-for-human`, `blocked`, `deferred`, `tracking`, `owner`, `needs-elon` or `needs-redesign`.

Promote an issue only when its root cause is concrete or its fix is clear, and it needs no owner product decision. Check the cause against the code on the default branch first, and skip an issue that main already fixes or that repeats another one (report it). Leave an ambiguous issue, or one that needs a product decision, as it is and report why. For each issue you promote:
1. Rewrite the body in a file. Keep the facts the reporter gave, and add nothing you did not find in the issue or the code. It must pass `bash ~/dotfiles/script/brief-lint.sh --issue-body --labels ready-for-agent,<its other labels> <file>`. Then save it with `gh issue edit <issue> --body-file <file>`.
2. Run `bash ~/dotfiles/script/check-issue-overlap.sh --repo <owner/repo> <issue>`. When it exits 0, swap `needs-triage` for `ready-for-agent`. Otherwise leave `needs-triage` on and report the overlap.

## Job 1b: file tickets from accepted specs
Read `docs/intent/*/spec.md` on the default branch of this repo. Use a spec only when its `Status:` line says Accepted and neither it nor its `intent.md` says Shipped. A spec that is only Proposed or Draft is not approved, even when its intent is: skip it.

For each such spec, find the tickets that have no issue yet. Take them from its `tickets.md`, or slice the spec with `~/.agents/skills/to-tickets/SKILL.md` when it has none. Search open and closed issues first (`gh issue list --state all --search "<words>"`), so no ticket is filed twice and no finished work is filed again.

For each ticket, until the limit is reached:
1. Write the body to a file. It must pass `bash ~/dotfiles/script/brief-lint.sh --issue-body --labels ready-for-agent,<its other labels> <file>`.
2. Create the issue with the label `needs-triage`, so nothing starts it yet.
3. Run `bash ~/dotfiles/script/check-issue-overlap.sh --repo <owner/repo> <issue>`. When it exits 0, swap `needs-triage` for `ready-for-agent`. Otherwise leave `needs-triage` on and report the overlap.
A ticket that waits for another one gets a `Blocked by: #<n>` line and the label `blocked` in place of `ready-for-agent`. Sharing a file is not waiting.

When no accepted spec has a ticket without an issue, say so and file nothing. Never invent work to reach the target.

## Job 2: held issues and finished parents
Read the rest of the held backlog: every open issue in this repo labeled `blocked`, `deferred`, `tracking` or `owner`. Find the ones whose hold looks finished.

For each issue, read the body and the comments, then check the hold against the facts:
1. `blocked`: every blocker the issue names is closed, or what it waited for has arrived.
2. `deferred`: the milestone or date it was parked for has passed.
3. `tracking`: every child slice is closed.
4. `owner`: the owner already answered. `~/dotfiles/script/owner-decisions.sh <owner/repo> <issue>` exits 0 and prints the decision. Exit 2 means the check failed: say so.

Close a `tracking` parent epic when every child is closed and its own Acceptance is met, with a comment that lists the children. Leave it open when a child or an Acceptance box is still open. For the other holds Job 2 only reports: do not change their labels, edit or close them. Do not answer an owner decision, in any job.

## Acceptance
- [ ] Every open issue has a state label, and small fixes on the same files are one issue.
- [ ] No issue got `Blocked by` or `blocked` for a file overlap alone.
- [ ] Each issue promoted from `needs-triage` has a concrete cause or a clear fix, needed no owner decision, and passed both checks before it got `ready-for-agent`.
- [ ] Each ticket filed comes from a spec whose status is Accepted, had no issue before, and passed both checks before it got `ready-for-agent`.
- [ ] `worker_done` lists each promoted issue with its file group, each `needs-triage` issue left alone with the reason, and each filed issue with its spec and file group, or says that no accepted spec has an unfiled ticket.
- [ ] When no unblocked `needs-triage` issue can be promoted and no accepted spec has an unfiled ticket, `worker_done` includes the exact line `Refill: nothing left`.
- [ ] Every open issue labeled `blocked`, `deferred`, `tracking` or `owner` in this repo was read.
- [ ] `worker_done` has one line per issue whose hold looks finished: number, label, and the evidence (a closed issue, a merged PR, a commit or a comment link). When there are none, it says so.
- [ ] Each closed issue is a parent whose children are all closed, or a small fix whose facts and Acceptance moved to the issue named in its closing comment.
- [ ] No other issue that was open before this run was changed, except for its missing labels and the `needs-triage` issues of Job 1a, and no file was changed.

## Out of scope
- Changes to issues beyond the inventory, Job 1a, Job 1b and finished parents, any issue labeled `status:進行中` or `ready-for-human`, code changes, builds, and new or edited specs.

## Allowed files
None (issues only, no file edits)

## Verify
`bash script/checks-local.sh` still passes (this worker changes no files).

## Finish
Run `orca worktree set --worktree active --workspace-status completed` before worker_done.
Send worker_done with the lines above. If no unblocked `needs-triage` issue can be promoted and no accepted spec has an unfiled ticket, include the exact line `Refill: nothing left`. The coordinator decides each label change on a `blocked`, `deferred` or `owner` issue.
"""
_BACKLOG_SWEEP_INTERVAL = 1800
_BACKLOG_SWEEP_QUEUE_MAX = 3  # the trigger with work_order null or false, which has no floor
BACKLOG_REFILL_TARGET = 24  # ready supply a refill works up to, above the 18 worker target so held issues leave enough (#3037)
_REFILL_NOTHING_LEFT_RE = re.compile(r'^\s*(?:[-*]\s+)?refill:\s*nothing left\b', re.I | re.M)
_REFILL_NO_TRIAGE_RE = re.compile(
    r'\bno\s+(?:unblocked\s+|promotable\s+|eligible\s+|open\s+)?`?needs-triage`?\s+issues?\s+(?:left|remaining|to\s+promote|available)\b',
    re.I,
)
_REFILL_NO_SPECS_RE = re.compile(
    r'\b(?:no\s+accepted\s+specs?\s+(?:with(?:out)?\s+(?:an?\s+)?(?:unfiled\s+|missing\s+)?tickets?|has\s+an?\s+unfiled\s+ticket|have\s+unfiled\s+tickets)'
    r'|no\s+(?:unfiled\s+|missing\s+)?tickets?\s+(?:left\s+|remaining\s+)?(?:from|in)\s+(?:any\s+)?accepted\s+specs?)\b',
    re.I,
)
RefillPlan = collections.namedtuple('RefillPlan', 'repo command placement agent cost')


def backlog_sweep_report_nothing_left(text):
    """True only when a finished refill clearly reports neither unblocked needs-triage work nor accepted specs without tickets (#3259)."""
    body = str(text or '')
    if not body.strip():
        return False
    if _REFILL_NOTHING_LEFT_RE.search(body):
        return True
    return bool(_REFILL_NO_TRIAGE_RE.search(body) and _REFILL_NO_SPECS_RE.search(body))


def fetch_refill_backlog(repo, run=subprocess.run):
    """Open issues a refill could still work on, as {number_str: {'updated_at': str, 'labels': [str]}}, or None when
    gh fails (#3259, #3273). A ready or in progress issue is left out: work on it is no reason for another refill."""
    command = [
        'gh', 'issue', 'list', '--repo', repo, '--state', 'open',
        '--limit', '500', '--json', 'number,updatedAt,labels',
    ]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        rows = json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, TypeError):
        return None
    if not isinstance(rows, list):
        return None
    out = {}
    for row in rows:
        if not isinstance(row, dict) or row.get('number') is None:
            continue
        labels = sorted(
            str(item.get('name')) for item in (row.get('labels') or [])
            if isinstance(item, dict) and item.get('name')
        )
        if 'ready-for-agent' in labels or ISSUE_CLAIM_LABEL in labels:
            continue
        out[str(row['number'])] = {'updated_at': str(row.get('updatedAt') or ''), 'labels': labels}
    return out


def _normalize_refill_issue_snapshot(raw):
    """Normalize an injected list_needs_triage / list_backlog answer into {key: value}, or None when unreadable."""
    if raw is None:
        return None
    if isinstance(raw, int) and not isinstance(raw, bool):
        return {} if raw <= 0 else {'_count': str(raw)}
    if isinstance(raw, dict):
        out = {}
        for k, v in raw.items():
            if isinstance(v, dict):
                out[str(k)] = {
                    'updated_at': str(v.get('updated_at', v.get('updatedAt', '')) or ''),
                    'labels': sorted(str(x) for x in (v.get('labels') or [])),
                }
            else:
                out[str(k)] = {'updated_at': str(v or ''), 'labels': []}
        return out
    if isinstance(raw, list):
        out = {}
        for item in raw:
            if isinstance(item, dict) and item.get('number') is not None:
                labels = sorted(
                    str(l.get('name') if isinstance(l, dict) else l)
                    for l in (item.get('labels') or []) if l
                )
                out[str(item['number'])] = {'updated_at': str(item.get('updatedAt') or ''), 'labels': labels}
            elif isinstance(item, int) and not isinstance(item, bool):
                out[str(item)] = {'updated_at': '', 'labels': []}
        return out
    return None


def backlog_refill_specs_snapshot(config, repos):
    """Hash docs/intent/*/*.md in each repo checkout so new or changed specs re-arm refills (#3259)."""
    specs = {}
    for repo in repos or ():
        root = _issue_scan_repo_root(config, repo)
        repo_specs = {}
        if root:
            intent_dir = Path(root) / 'docs' / 'intent'
            if intent_dir.is_dir():
                for path in sorted(intent_dir.glob('*/*.md')):
                    if not path.is_file():
                        continue
                    try:
                        digest = hashlib.sha256(path.read_bytes()).hexdigest()
                    except OSError:
                        return None
                    repo_specs[str(path.relative_to(intent_dir))] = digest
        specs[repo] = repo_specs
    return specs


def capture_refill_inputs_snapshot(config, repos, list_needs_triage=None, list_backlog=None):
    """Snapshot open issues a refill could work on and local intent specs, or None when unreadable (#3259, #3273)."""
    issues_snap = {}
    for repo in repos or ():
        if list_needs_triage is not None:
            raw = list_needs_triage(repo)
        elif list_backlog is not None:
            raw = list_backlog(repo)
        else:
            raw = fetch_refill_backlog(repo)
        norm = _normalize_refill_issue_snapshot(raw)
        if norm is None:
            return None
        issues_snap[repo] = norm
    specs_snap = backlog_refill_specs_snapshot(config, repos)
    if specs_snap is None:
        return None
    return {'issues': issues_snap, 'specs': specs_snap}


def refill_inputs_have_new_or_changed(baseline, current):
    """True when current contains any new or changed issue or spec compared to baseline (#3259)."""
    if not isinstance(baseline, dict) or not isinstance(current, dict):
        return True
    for section in ('issues', 'specs'):
        base_section = baseline.get(section) or {}
        curr_section = current.get(section) or {}
        if not isinstance(base_section, dict) or not isinstance(curr_section, dict):
            return True
        for repo, curr_items in curr_section.items():
            base_items = base_section.get(repo) or {}
            if not isinstance(base_items, dict) or not isinstance(curr_items, dict):
                return True
            for key, value in curr_items.items():
                if key not in base_items or base_items[key] != value:
                    return True
    return False


def _backlog_sweep_worker_matches(worker, dispatch_id):
    if not isinstance(worker, dict):
        return False
    if dispatch_id:
        return (worker.get('dispatchId') or worker.get('dispatch_id')) == dispatch_id
    title = str(worker.get('_task_title') or worker.get('title') or '')
    name = str(worker.get('name') or '')
    return title.startswith(_BACKLOG_SWEEP_TITLE) or name == 'backlog-architect-pm'


def heal_backlog_sweep_pending(state, now, workers):
    """Clear a refill's pending flag that outlived its start, and return its log bits (#3273).

    A pass killed between the flag and the start result leaves the flag on, and every later refill then skips."""
    if not state.get('issue_scan_backlog_sweep_pending'):
        state.pop('issue_scan_backlog_sweep_pending_at', None)
        return []
    # A flag with no time ages from the pass that first sees it.
    if now - float(state.setdefault('issue_scan_backlog_sweep_pending_at', now)) < ISSUE_PENDING_STALE_SECONDS:
        return []
    if any(_backlog_sweep_worker_matches(w, '') and worker_row_is_live(w) for w in workers or ()):
        return []
    state.pop('issue_scan_backlog_sweep_pending')
    state.pop('issue_scan_backlog_sweep_pending_at')
    return ['backlog_sweep_pending_cleared']


def reconcile_backlog_sweep_result(
    config, state, now, repos, workers, messages=None, read_full=None,
    list_needs_triage=None, list_backlog=None, persist_state=None,
):
    """Inspect a finished refill run's worker_done and record 'nothing left' only on an explicit succeeded report (#3259)."""
    run = state.get('issue_scan_backlog_sweep_run')
    if not isinstance(run, dict):
        return
    dispatch_id = str(run.get('dispatch_id') or '')
    matched_workers = [w for w in (workers or ()) if _backlog_sweep_worker_matches(w, dispatch_id)]
    if any(worker_row_is_live(w) for w in matched_workers):
        return
    worker = matched_workers[0] if matched_workers else None
    if not dispatch_id and worker is not None:
        dispatch_id = str(worker.get('dispatchId') or worker.get('dispatch_id') or '')
    done_msgs = []
    for msg in (messages or ()):
        if not isinstance(msg, dict) or msg.get('type') != 'worker_done':
            continue
        payload = _message_payload(msg)
        msg_did = str(payload.get('dispatchId') or payload.get('dispatch_id') or '')
        if dispatch_id:
            if msg_did == dispatch_id:
                done_msgs.append(msg)
        elif not msg_did:
            continue
    outcome = None
    for msg in done_msgs:
        if not worker_done_rejected(msg):
            out = _message_outcome(msg, _message_payload(msg), worker)
            if out:
                outcome = out
                break
    if outcome is None and worker is not None:
        outcome = worker_settled_kind(worker)
        if outcome is None and worker_inventory_status(worker) in ('cancelled', 'stopped', 'failed'):
            outcome = worker_inventory_status(worker)
    if outcome is None and done_msgs:
        for msg in done_msgs:
            out = _message_outcome(msg, _message_payload(msg), worker)
            if out:
                outcome = out
                break
    if outcome in ('failed', 'stopped', 'cancelled'):
        state.pop('issue_scan_backlog_sweep_run', None)
        if persist_state:
            persist_state()
        return
    if outcome == 'succeeded' and done_msgs:
        full_cache = {}

        def load_full(msg_id):
            if 'loaded' not in full_cache:
                try:
                    full_cache['loaded'] = read_full() if read_full else None
                except SEND_ERRORS:
                    full_cache['loaded'] = None
            return (full_cache['loaded'] or {}).get(msg_id)

        texts = []
        unread_truncated = False
        for msg in done_msgs:
            raw_body = str(msg.get('body') or '')
            if raw_body.endswith(_TRUNCATED_SUFFIX):
                full_text = load_full(msg.get('id'))
                if isinstance(full_text, str):
                    msg = dict(msg, body=full_text)
                else:
                    unread_truncated = True
                    continue
            text = _done_text(msg)
            if text.strip():
                texts.append(text)
        combined = '\n'.join(texts)
        if not unread_truncated and backlog_sweep_report_nothing_left(combined):
            run_repo = run.get('repo') or (repos[0] if repos else '')
            if run_repo:
                current = capture_refill_inputs_snapshot(
                    config, [run_repo], list_needs_triage=list_needs_triage, list_backlog=list_backlog,
                )
                baseline = run.get('baseline')
                if current is not None and (baseline is None or not refill_inputs_have_new_or_changed(baseline, current)):
                    exhausted_map = state.get('issue_scan_backlog_sweep_exhausted')
                    if not isinstance(exhausted_map, dict) or 'snapshot' in exhausted_map:
                        exhausted_map = {}
                        state['issue_scan_backlog_sweep_exhausted'] = exhausted_map
                    exhausted_map[run_repo] = {
                        'at': now,
                        'dispatch_id': dispatch_id,
                        'snapshot': current,
                    }
        state.pop('issue_scan_backlog_sweep_run', None)
        if persist_state:
            persist_state()
        return
    if outcome == 'succeeded':
        # Succeeded row with no worker_done body gives no clear answer: never count as nothing left.
        state.pop('issue_scan_backlog_sweep_run', None)
        if persist_state:
            persist_state()
        return
    interval = (config.get('issue_scan') or {}).get('backlog_sweep_interval_seconds', _BACKLOG_SWEEP_INTERVAL)
    try:
        started_at = float(run.get('started_at') or 0)
    except (TypeError, ValueError):
        started_at = 0.0
    if now - started_at >= interval:
        state.pop('issue_scan_backlog_sweep_run', None)
        if persist_state:
            persist_state()


def backlog_sweep_unexhausted_repos(
    config, state, repos, list_needs_triage=None, list_backlog=None, persist_state=None,
):
    """Repos still eligible for refill (not marked nothing-left, or re-armed by a new/changed issue or spec) (#3259).

    Clears a repo's exhausted entry (and the interval when all repos were previously stopped) as soon as new or
    changed work appears in that repo. An unreadable snapshot keeps that repo marked exhausted for this pass."""
    exhausted_map = state.get('issue_scan_backlog_sweep_exhausted')
    if not isinstance(exhausted_map, dict) or not exhausted_map:
        return list(repos or ())
    if 'snapshot' in exhausted_map:
        # Legacy flat format: migrate away cleanly by treating as unexhausted so per-repo entries populate.
        state.pop('issue_scan_backlog_sweep_exhausted', None)
        return list(repos or ())
    was_all_exhausted = bool(repos) and all(r in exhausted_map for r in repos)
    eligible = []
    changed = False
    for repo in repos or ():
        entry = exhausted_map.get(repo)
        if not isinstance(entry, dict):
            eligible.append(repo)
            continue
        current = capture_refill_inputs_snapshot(
            config, [repo], list_needs_triage=list_needs_triage, list_backlog=list_backlog,
        )
        if current is None:
            continue
        if refill_inputs_have_new_or_changed(entry.get('snapshot'), current):
            exhausted_map.pop(repo, None)
            eligible.append(repo)
            changed = True
    if changed:
        if not exhausted_map:
            state.pop('issue_scan_backlog_sweep_exhausted', None)
        if was_all_exhausted:
            state.pop('issue_scan_backlog_sweep_at', None)
        if persist_state:
            persist_state()
    return eligible


def issue_scan_ready_queue_count(repos, list_issues):
    total = 0
    for repo in repos:
        rows = list_issues(repo)
        if rows is None:
            return None
        total += len(rows)
    return total


def issue_scan_backlog_sweep_due(state, now, interval):
    last = state.get('issue_scan_backlog_sweep_at')
    if last is None:
        return True
    try:
        return now - float(last) >= interval
    except (TypeError, ValueError):
        return True


def backlog_refill_target(config):
    """Ready supply a refill works up to: issue_scan.backlog_refill_target, default BACKLOG_REFILL_TARGET (#3037)."""
    raw = (config.get('issue_scan') or {}).get('backlog_refill_target', BACKLOG_REFILL_TARGET)
    if isinstance(raw, bool) or not isinstance(raw, int) or raw < 1:
        print('fleet-watch: issue_scan: backlog_refill_target=%r is not a positive integer; ignored' % (raw,), file=sys.stderr)
        return BACKLOG_REFILL_TARGET
    return raw


def backlog_sweep_brief(config, supply):
    target = max(backlog_refill_target(config), backlog_floor(config) or 0)
    return _BACKLOG_SWEEP_BRIEF.format(supply=supply, target=target, room=max(target - supply, 0))


@_guard_missing_kickoff(lambda *_a, **_kw: _BACKLOG_SWEEP_TITLE)
def build_backlog_sweep_command(config, repo, agent, model, supply=0, placement=None):
    """placement is (host, repo_id) to start on a remote host, as in build_issue_start_command."""
    scan = config['issue_scan']
    root = _issue_scan_repo_root(config, repo)
    command = [
        'bash', _issue_scan_startup_script(config),
        '--run', scan['run'],
        '--spec', _write_issue_scan_spec(_with_preamble(backlog_sweep_brief(config, supply), 'architect-pm', repo=root)),
        '--title', _BACKLOG_SWEEP_TITLE,
        '--agent', agent,
        '--model', model,
        '--name', 'backlog-architect-pm',
        '--repo', 'id:' + placement[1] if placement else local_repo_selector(root),
    ]
    if placement:
        command += ['--on', placement[0]]
    return command


def local_host_block_reason(host, config, admission, extra_starts, host_loads=None, local_waiting=0):
    """None when the local host can take one more start under admission, hardware headroom and host cap (#3239, #3259)."""
    if isinstance(admission, dict) and not admission.get('admitted', True):
        return refusal_token(admission.get('reason') or 'unknown') or 'load'
    pending_local = max(extra_starts, pass_host_started(host, config)) + local_waiting
    effective_loads = pass_host_loads(host_loads)
    host_key = _host_start_key(host, config)
    if isinstance(effective_loads, dict) and host_key in effective_loads:
        local_hw = hardware_host_headroom(
            host_key, config, effective_loads,
            occupied=(admission.get('occupied') or 0) if isinstance(admission, dict) else 0,
            pending=pending_local,
        )
        if local_hw['breached'] or (local_hw['addable'] is not None and local_hw['addable'] <= 0):
            return local_hw['reason'] or 'load_ceiling'
    if not _issue_scan_has_slot(host, config, admission, pending_local):
        return 'host_cap'
    return None


def prepare_backlog_sweep(
    config, state, now, repos, supply, host, admission, extra_starts, workers,
    pick_fn=None, triage_started=False, place_remote=None, host_loads=None,
    waiting_items=(), check_budget=True, extra_cost=0.0, floor_wave=False,
    list_needs_triage=None, list_backlog=None, persist_state=None, unexhausted_repos=None,
):
    """Validate every refill guard and build a RefillPlan, or return (None, skip_log_bits) (#2613, #2943, #3259)."""
    scan = config.get('issue_scan') or {}
    if any((state.get('issue_scan_pending') or {}).values()):
        return None, ['backlog_sweep_skip_issue_pending']
    if supply is None:
        return None, ['backlog_sweep_list_failed']
    floor = backlog_floor(config)
    if supply >= (_BACKLOG_SWEEP_QUEUE_MAX if floor is None else floor):
        return None, ['backlog_sweep_skip_queue']
    rooted = [r for r in repos if _issue_scan_repo_root(config, r)]
    if not rooted:
        return None, ['backlog_sweep_skip_root']
    if unexhausted_repos is None:
        unexhausted_repos = backlog_sweep_unexhausted_repos(
            config, state, rooted, list_needs_triage=list_needs_triage, list_backlog=list_backlog,
            persist_state=persist_state,
        )
    else:
        unexhausted_repos = [r for r in rooted if r in unexhausted_repos]
    if not unexhausted_repos:
        return None, ['backlog_sweep_skip_exhausted']
    interval = scan.get('backlog_sweep_interval_seconds', _BACKLOG_SWEEP_INTERVAL)
    if not issue_scan_backlog_sweep_due(state, now, interval):
        return None, ['backlog_sweep_skip_recent']
    if state.get('issue_scan_backlog_sweep_pending'):
        return None, ['backlog_sweep_skip_pending']
    # worker-startup.sh refuses a second live architect-pm on #0. The workers list predates this pass, so it misses
    # a triage worker started a moment ago.
    if triage_started or any(
        isinstance(w, dict) and str(w.get('_task_title') or '').startswith(_BACKLOG_SWEEP_TITLE) and worker_row_is_live(w)
        for w in workers or []
    ):
        return None, ['backlog_sweep_skip_live']
    if at_max_workers(config, workers, slack=-len(waiting_items), host_loads=host_loads):
        return None, ['backlog_sweep_max_workers']
    order = work_order_settings(config, host_loads=host_loads, workers=workers)
    if order is not None and fleet_live_count(workers) + len(waiting_items) >= order[1]:
        return None, ['backlog_sweep_target_workers']  # a ready issue is held here too, so the refill never passes one
    local_waiting = sum(1 for item in waiting_items if not item.placement)
    local_seat = local_host_block_reason(
        host, config, admission, extra_starts, host_loads=host_loads, local_waiting=local_waiting,
    ) is None
    if not local_seat and place_remote is None:
        return None, ['backlog_sweep_skip_load']
    repo, placement = unexhausted_repos[0], None
    chosen = (scan.get('sweep_agent'), scan.get('sweep_model'))
    if not all(chosen):
        builder = (scan.get('agent') or 'claude', scan.get('model') or '')
        chosen = choose_pick((pick_fn or pick_role)('architect-pm', avoid_family=_avoid_family(builder)), builder)
    if not chosen:
        return None, ['backlog_sweep_pick_blocked']
    cost = agent_start_cost(chosen[0]) + (0.0 if floor_wave else extra_cost)
    if check_budget and not start_fits_pass(cost, floor_wave=floor_wave):  # not start_allowed: the scan gets here at about 110 s (#2009)
        return None, ['backlog_sweep_budget=%s' % repo]
    if not local_seat:
        placed = place_remote(chosen[0], unexhausted_repos)
        if not placed:
            return None, ['backlog_sweep_skip_load']
        repo, placement = placed
    command = build_backlog_sweep_command(config, repo, chosen[0], chosen[1], supply, placement)
    if command is None:
        return None, ['backlog_sweep_kickoff_missing=%s' % repo]
    return RefillPlan(repo, command, placement, chosen[0], cost), []


def settle_backlog_sweep(
    config, state, now, repos, host, placement, result, persist_state=None,
    repo=None, baseline=None, notices=None,
):
    """Record the outcome of a refill start. Only exit 0 starts the 30 minute interval (#2613, #3259)."""
    code, reason = start_result_parts(result)
    succeeded = False
    if code == AGY_SIGNIN_HELD_EXIT:
        held_host, notify = agy_signin_held(reason)
        if notify and notices is not None:
            notices.append(Urgent(_agy_signin_line(held_host)))
        log_bits = ['backlog_sweep_agy_signin=%s' % (repo or 'architect-pm')]
    elif code == 0:
        succeeded = True
        target_repo = repo or (repos[0] if repos else '')
        state['issue_scan_backlog_sweep_at'] = now
        exhausted_map = state.get('issue_scan_backlog_sweep_exhausted')
        if isinstance(exhausted_map, dict):
            exhausted_map.pop(target_repo, None)
            if not exhausted_map:
                state.pop('issue_scan_backlog_sweep_exhausted', None)
        state['issue_scan_backlog_sweep_run'] = {
            'dispatch_id': getattr(result, 'dispatch_id', '') or '',
            'started_at': now,
            'repo': target_repo,
            'baseline': baseline,
        }
        count_worker_started()
        count_host_started(placement[0] if placement else host, config)
        log_bits = ['backlog_sweep_start=architect-pm']
    else:
        count_failed()
        log_bits = ['backlog_sweep_fail=architect-pm']
    state.pop('issue_scan_backlog_sweep_pending', None)
    state.pop('issue_scan_backlog_sweep_pending_at', None)
    if persist_state:
        persist_state()
    return log_bits, succeeded


def issue_scan_try_backlog_sweep(
    config, state, now, repos, supply, host, admission, extra_starts, workers,
    start_worker, persist_state, pick_fn=None, triage_started=False, place_remote=None,
    host_loads=None, list_needs_triage=None, list_backlog=None, unexhausted_repos=None,
):
    """Ready supply under the floor: start one architect-pm that promotes clear needs-triage issues, files the missing
    tickets of accepted specs and reports held issues whose hold looks finished (#2613, #2943, #3037, #3259).

    supply is None when a ready list could not be read. place_remote(agent, repos) finds (repo, (host, repo_id)) when
    this host has no seat, or None; without it only this host is used.
    Only a start that worked sets the interval, so a refused or failed one is due again on the next pass."""
    plan, skip_bits = prepare_backlog_sweep(
        config, state, now, repos, supply, host, admission, extra_starts, workers,
        pick_fn=pick_fn, triage_started=triage_started, place_remote=place_remote,
        host_loads=host_loads, list_needs_triage=list_needs_triage, list_backlog=list_backlog,
        persist_state=persist_state, unexhausted_repos=unexhausted_repos,
    )
    if plan is None:
        return skip_bits
    baseline = capture_refill_inputs_snapshot(
        config, [plan.repo], list_needs_triage=list_needs_triage, list_backlog=list_backlog,
    )
    if not start_fits_pass(plan.cost):
        return ['backlog_sweep_budget=%s' % plan.repo]
    state['issue_scan_backlog_sweep_pending'] = True
    state['issue_scan_backlog_sweep_pending_at'] = now
    if persist_state:
        persist_state()
    result = start_worker(plan.command)
    log_bits, _ok = settle_backlog_sweep(
        config, state, now, repos, host, plan.placement, result,
        persist_state=persist_state, repo=plan.repo, baseline=baseline,
    )
    return log_bits


_TRIAGE_INTERVAL_HOURS = 2
_TRIAGE_COOLDOWN_SECONDS = 1800
_TRIAGE_LABELS = ('needs-triage', 'ready-for-human')
_TRIAGE_COMMENT_MARKER = '<!-- fleet-triage -->'
_TRIAGE_BRIEF = Path(__file__).resolve().parent.parent / 'templates/agent-team/docs/agents/triage-worker-brief.md'


def _parse_iso_ts(value):
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        dt = datetime.datetime.fromisoformat(value.strip().replace('Z', '+00:00'))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        ts = dt.timestamp()
        return ts if math.isfinite(ts) else None
    except ValueError:
        return None


def _triage_attempt_entry(repo_attempts, number):
    """Return (at_epoch, baseline_ts) for a valid attempt entry, or None when missing or corrupt."""
    if not isinstance(repo_attempts, dict):
        return None
    entry = repo_attempts.get(str(number))
    if entry is None and number in repo_attempts:
        entry = repo_attempts.get(number)
    if not isinstance(entry, dict):
        return None
    at = entry.get('at')
    if isinstance(at, bool) or not isinstance(at, (int, float)):
        return None
    at_f = float(at)
    if not math.isfinite(at_f):
        return None
    baseline_ts = _parse_iso_ts(entry.get('updated_at'))
    if baseline_ts is None:
        return None
    return at_f, baseline_ts


def _comment_has_triage_marker(body):
    lines = str(body or '').rstrip().splitlines()
    return bool(lines) and lines[-1].strip() == _TRIAGE_COMMENT_MARKER


def _extract_triage_comments(activity):
    if not isinstance(activity, dict):
        return None
    raw = activity.get('comments')
    if isinstance(raw, dict):
        nodes = raw.get('nodes')
        if not isinstance(nodes, list):
            return None
        raw = nodes
    if not isinstance(raw, list) or any(not isinstance(c, dict) for c in raw):
        return None
    return raw


def fetch_triage_backlog(repo, run=subprocess.run):
    """Open needs-triage and ready-for-human issues as {number: updatedAt}, or None when gh fails."""
    seen = {}
    for label in _TRIAGE_LABELS:
        command = [
            'gh', 'issue', 'list', '--repo', repo, '--label', label, '--state', 'open',
            '--limit', '100', '--json', 'number,updatedAt',
        ]
        try:
            output = run(command, capture_output=True, text=True, timeout=30, check=True)
            seen.update((row['number'], row.get('updatedAt') or '') for row in json.loads(output.stdout))
        except (subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError):
            return None
    return seen


def fetch_triage_activity(repo, numbers, run=subprocess.run):
    """One GraphQL call per repo for issues whose updatedAt passed baseline (#3217).

    Returns {number: {'lastEditedAt': str|None, 'comments': [dict, ...]}} or None on failure.
    """
    nums = sorted({int(n) for n in numbers})
    if not nums:
        return {}
    parts = str(repo or '').split('/')
    if len(parts) != 2 or not parts[0] or not parts[1]:
        return None
    owner, name = parts
    fields = ' '.join(
        'i%d: issue(number: %d) { lastEditedAt comments(last: 100) { nodes { createdAt lastEditedAt body } } }' % (n, n)
        for n in nums
    )
    query = 'query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { %s } }' % fields
    command = ['gh', 'api', 'graphql', '-F', 'owner=%s' % owner, '-F', 'name=%s' % name, '-f', 'query=%s' % query]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        payload = json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, TypeError):
        return None
    if not isinstance(payload, dict):
        return None
    data = payload.get('data')
    repo_data = data.get('repository') if isinstance(data, dict) else None
    if not isinstance(repo_data, dict):
        return None
    errored_aliases = set()
    for err in payload.get('errors') or ():
        if isinstance(err, dict) and isinstance(err.get('path'), list) and len(err['path']) >= 2:
            if err['path'][0] == 'repository' and isinstance(err['path'][1], str):
                errored_aliases.add(err['path'][1])
    result = {}
    for n in nums:
        alias = 'i%d' % n
        if alias in errored_aliases:
            continue
        node = repo_data.get(alias)
        nodes = _extract_triage_comments(node)
        if nodes is None:
            continue
        result[n] = {'lastEditedAt': node.get('lastEditedAt'), 'comments': nodes}
    return result


def triage_issue_changed(baseline_ts, activity):
    """True when after baseline_ts the body was edited, any comment was edited, or an unmarked comment was created."""
    if isinstance(baseline_ts, str):
        baseline_ts = _parse_iso_ts(baseline_ts)
    if baseline_ts is None:
        return True
    body_edited = _parse_iso_ts(activity.get('lastEditedAt'))
    if body_edited is not None and body_edited > baseline_ts:
        return True
    comments = _extract_triage_comments(activity)
    if comments is None:
        return False
    for comment in comments:
        edited_at = _parse_iso_ts(comment.get('lastEditedAt'))
        if edited_at is not None and edited_at > baseline_ts:
            return True
        created_at = _parse_iso_ts(comment.get('createdAt'))
        if created_at is not None and created_at > baseline_ts and not _comment_has_triage_marker(comment.get('body')):
            return True
    return False


def _format_triage_brief(text, repo, issues=None):
    """Append the ## Batch section to the triage brief template without rewriting it."""
    base = text.rstrip('\n')
    if issues:
        items = '\n'.join('- #%d' % int(n) for n in sorted({int(n) for n in issues}))
        return '%s\n\n## Batch\nRepo: %s\n%s\n' % (base, repo, items)
    return '%s\n\n## Batch\nRepo: %s\nAll open `needs-triage` and `ready-for-human` issues of %s.\n' % (base, repo, repo)


@_guard_missing_kickoff(lambda *_a, **_kw: '#0|architect-pm')
def build_triage_command(config, repo, agent, model, issues=None):
    scan = config['issue_scan']
    root = _issue_scan_repo_root(config, repo)
    if not root:
        return None
    brief = _format_triage_brief(_TRIAGE_BRIEF.read_text(encoding='utf-8'), repo, issues)
    spec_path = _write_issue_scan_spec(_with_preamble(brief, 'architect-pm', repo=root))
    command = [
        'bash', _issue_scan_startup_script(config),
        '--run', scan['run'],
        '--spec', spec_path,
        '--title', '#0|architect-pm',
        '--agent', agent,
        '--model', model,
        '--name', 'triage-architect-pm',
        '--repo', local_repo_selector(root),
    ]
    return [part for part in command if part]


_FAIL_PM_BRIEF = Path(__file__).resolve().parent.parent / 'templates/agent-team/docs/agents/fail-to-pm-brief.md'
_FAIL_RECEIPT_RE = re.compile(r'^(?:Review|Verdict): FAIL head=([0-9a-f]{40})\b')
_FIX_LINE_RE = re.compile(r'^\s*[-*] \[ \]\s*(.*)$', re.M)
# A fix line that names only PR body or changelog items is paperwork: it goes straight to a builder (owner rule 2026-11-29).
# Builder, Tests, Readers and Decisions count only as the capitalized PR body header (`Builder:` line, `## Readers`),
# so "repair builder timeout logic" and "add tests: cover empty input" are real fixes.
_PAPERWORK_RE = re.compile(
    r'(?i:\bself-check\b|\bpr body\b|\bchangelog\b(?!-))'
    r'|##\s*(?:Builder|Tests|Readers|Decisions)\b'
    r'|\b(?:Builder|Tests|Readers|Decisions)(?::[`*]*\s*(?:$|(?i:line|section|field|header|output|none)\b|agent=)'
    r'|[`*]*\s+(?i:line|section|field|header)\b)'
)


def _fail_comments(pr_row):
    """(head, comment) for every counted Review or Verdict FAIL comment on the PR, edited ones included."""
    out = []
    for comment in rs.counted_receipt_comments(pr_row.get('comments')):
        match = _FAIL_RECEIPT_RE.match(rs.receipt_first_line(comment.get('body')))
        if match:
            out.append((match.group(1), comment))
    return out


def fail_pm_skip_reason(pr_row):
    """Why a FAIL at this head starts no architect-pm (#2506), else None."""
    head = pr_row.get('headRefOid') or ''
    fails = _fail_comments(pr_row)
    at_head = [c for h, c in fails if h == head]
    if len({h for h, _c in fails} | {head}) > 2:
        return 'third failed head, two-fail rule'
    lines = [(c.get('body') or '').split('\n') for c in at_head]
    if at_head and all(len(l) > 1 and l[1].startswith('Class: mechanical') for l in lines):
        return 'Class: mechanical, back to the builder'
    fixes = [f for c in at_head for f in _FIX_LINE_RE.findall(c.get('body') or '')]
    if fixes and all(_PAPERWORK_RE.search(f) for f in fixes):
        return 'paperwork only, back to the builder'
    return None


@_guard_missing_kickoff(lambda _config, _repo, _pr_row, issue, *_a, **_kw: '#%d|architect-pm' % issue)
def build_fail_pm_command(config, repo, pr_row, issue, agent, model):
    """worker-startup argv for one architect-pm on the PR's issue, brief from fail-to-pm-brief.md, or None without a repo root."""
    scan = config['issue_scan']
    root = _issue_scan_repo_root(config, repo)
    if not root:
        return None
    head = pr_row.get('headRefOid') or ''
    links = []
    for comment in rs.counted_receipt_comments(pr_row.get('comments')):
        first = rs.receipt_first_line(comment.get('body'))
        match = rs.HEAD_RECEIPT_RE.match(first)
        if match and match.group('label') in ('Review', 'Verdict') and match.group('head') == head:
            links.append('- %s' % (comment.get('url') or first))
    text = _FAIL_PM_BRIEF.read_text(encoding='utf-8')
    for key, value in (('{repo}', repo), ('{issue}', str(issue)), ('{pr}', str(pr_row['number'])),
                       ('{head}', head), ('{links}', '\n'.join(links) or '- none (the FAIL is the review status check)')):
        text = text.replace(key, value)
    command = [
        'bash', _issue_scan_startup_script(config),
        '--run', scan['run'],
        '--spec', _write_issue_scan_spec(_with_preamble(text, 'architect-pm', repo=root)),
        '--title', '#%d|architect-pm' % issue,
        '--agent', agent,
        '--model', model,
        '--name', 'fail-pm-%d' % pr_row['number'],
        '--repo', local_repo_selector(root),
    ]
    return [part for part in command if part]


def _fail_pm_remote_seat(spill_hosts, repo, config, workers, admit_fn, effective_loads):
    """True when at least one remote host can take a fail-pm start (#3229)."""
    for candidate in spill_hosts or ():
        if not _host_maps_repo(config, candidate, repo):
            continue
        receipt = admit_fn(candidate, config, workers)
        if not isinstance(receipt, dict) or not receipt.get('admitted'):
            continue
        base_occupied = receipt.get('occupied') or 0
        pending_here = pass_host_started(candidate, config)
        candidate_key = _host_start_key(candidate, config)
        if isinstance(effective_loads, dict) and candidate_key in effective_loads:
            hw = hardware_host_headroom(
                candidate_key, config, effective_loads, occupied=base_occupied, pending=pending_here,
            )
            if hw['breached'] or (hw['addable'] is not None and hw['addable'] <= 0):
                continue
        host_cap = receipt.get('cap')
        if host_cap is None:
            host_cap = (config.get('host_caps') or {}).get(candidate, 4)
        if base_occupied + pending_here < host_cap:
            return True
    return False


def start_fail_pm(config, repo, pr_row, workers, start_worker, pick_fn=None, can_start=True):
    """Start one architect-pm for a FAIL (#2506, #3229). Returns (digest line, started, terminal)."""
    head = pr_row.get('headRefOid') or ''
    number = pr_row['number']
    digest = 'FAIL: send to architect-pm: %s #%d %s' % (repo, number, head[:8])

    def refused(reason, terminal=False):
        return '%s (not started: %s)' % (digest, reason), False, terminal
    skip = fail_pm_skip_reason(pr_row)
    if skip and skip.endswith('back to the builder'):
        return 'FAIL: %s: %s #%d %s' % (skip, repo, number, head[:8]), False, True
    if skip:
        return refused(skip, terminal=True)
    issues = sorted({int(n) for n in _CLOSING_REF.findall(pr_row.get('body') or '')})
    if not issues:
        return refused('the PR closes no issue', terminal=True)
    # Only a live architect-pm on the issue blocks this start: the PR's own builder carries `#<issue>|<role>` too.
    pm_title = '#%d|architect-pm' % issues[0]
    if any(isinstance(w, dict) and str(w.get('_task_title') or '').startswith(pm_title) and worker_row_is_live(w)
           for w in workers or []):
        return refused('an architect-pm is already live on #%d' % issues[0], terminal=True)
    if can_start is not True:
        return refused(can_start or 'no free seat')
    scan = config.get('issue_scan') or {}
    builder = builder_pair(pr_row, workers) or (scan.get('agent') or 'claude', scan.get('model') or '')
    chosen = choose_pick((pick_fn or pick_role)('architect-pm', avoid_family=_avoid_family(builder)), builder)
    if not chosen:
        return refused('no architect-pm model free')
    command = build_fail_pm_command(config, repo, pr_row, issues[0], chosen[0], chosen[1])
    if command is None:
        return refused('no repo root')
    if not start_allowed(start_cost(command)):
        return refused('pass budget')
    result = start_worker(command)
    code, reason = start_result_parts(result)
    if code != 0:
        return refused(one_line_reason(reason or 'exit %d' % code))
    count_worker_started()
    return 'FAIL: architect-pm started %s for #%d' % (dispatch_id_from_start(result) or 'ctx_unknown', number), True, True


def work_order_supply_line(config, now, workers, supply, host=None, admission=None, waiting=(), host_loads=None):
    """`work order: N live, supply S[, host load L cap C]`, S the ready-for-agent issues this pass could start, or None when work_order is null or false.

    There is no fleet-wide count limit (#1757): starts follow each host's load and cap, so the line shows those, not N of T."""
    if work_order_settings(config, now, host_loads=host_loads, workers=workers) is None:
        return None
    real = real_live_count()
    asking = len({w.get('dispatchId') for w in workers or [] if isinstance(w, dict) and worker_row_is_live(w)} & set(waiting))
    if real is None:
        live = active_worker_count(workers)
        shown = worker_count.label(*worker_count_split(workers))
    else:
        live, shown, asking = real, str(real), min(asking, real)
    line = 'work order: %s live (%d working, %d waiting on coordinator), supply %d' % (shown, live - asking, asking, supply)
    if host and isinstance(admission, dict):
        load = admission.get('load_per_core')
        if load is None and _is_local_coordinator_host(host, config):
            load = coordinator_load_per_core()  # admit() reports it only on a breach
        cap = (config.get('host_caps') or {}).get(host, 4)
        line += ', %s load %s cap %s' % (host, '%.2f' % load if isinstance(load, (int, float)) else 'n/a', cap)
    return line


def fetch_ref_state(repo, number, run=subprocess.run):
    """OPEN or CLOSED for an issue or a PR (merged reads CLOSED), or None when gh fails. The REST issues route serves both."""
    try:
        proc = run(['gh', 'api', 'repos/%s/issues/%d' % (repo, number), '--jq', '.state'],
                   capture_output=True, text=True, timeout=30, check=False)
    except (subprocess.SubprocessError, OSError):
        return None
    state = proc.stdout.strip().upper() if proc.returncode == 0 else ''
    return state if state in ('OPEN', 'CLOSED') else None


# Fleet floor, fill ceiling and fleet ceiling when the config leaves a key out (owner 2026-12-19, #2695).
WORK_ORDER_DEFAULTS = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
HARDWARE_LOAD_PER_WORKER = 1.0
HARDWARE_MEM_GB_PER_WORKER = 2.0
_HIGH_MEM_PRESSURES = frozenset({'warn', 'high', 'critical', 'red'})
_WORK_ORDER_WARNED = set()


def _work_order_warn(message):
    """Print a work_order config fault to stderr once per process, since the limits are read many times a pass."""
    if message not in _WORK_ORDER_WARNED:
        _WORK_ORDER_WARNED.add(message)
        print('fleet-watch: work_order: ' + message, file=sys.stderr)


def _is_auto_value(raw):
    return isinstance(raw, str) and raw.strip().lower() == 'auto'


def work_order_is_auto(config):
    """(target_is_auto, max_is_auto) for ``work_order``.

    Omitted or ``"auto"`` ``target_workers`` / ``max_workers`` default to hardware-derived capacity when live
    host load data is available (#3184). Disabled ``work_order`` (null/false) returns (False, False)."""
    if not isinstance(config, dict):
        return True, True
    block = config.get('work_order', {})
    if block is None or block is False:
        return False, False
    if not isinstance(block, dict):
        return True, True
    def _is_pinned_int(val):
        return isinstance(val, int) and not isinstance(val, bool) and val >= 1
    return not _is_pinned_int(block.get('target_workers')), not _is_pinned_int(block.get('max_workers'))


def _parse_host_load_sample(sample):
    """Normalize a host load sample from ``worker-placement.read_loads`` or a dict into a uniform dict, or None."""
    if sample is None:
        return None
    if isinstance(sample, dict):
        load_1m = sample.get('load_1m', sample.get('load'))
        cores = sample.get('cores')
        free_gb = sample.get('free_gb', sample.get('mem_free_gb'))
        pressure = str(sample.get('mem_pressure') or '').strip().lower() or None
        try:
            load_val = float(load_1m) if load_1m is not None else None
        except (TypeError, ValueError):
            load_val = None
        try:
            cores_val = max(1, int(cores)) if cores is not None else None
        except (TypeError, ValueError):
            cores_val = None
        try:
            mem_val = float(free_gb) if free_gb is not None else None
        except (TypeError, ValueError):
            mem_val = None
        return {'load_1m': load_val, 'cores': cores_val, 'free_gb': mem_val, 'mem_pressure': pressure}
    if isinstance(sample, (tuple, list)) and len(sample) >= 2:
        try:
            load_val = float(sample[0]) if sample[0] is not None else None
            cores_val = max(1, int(sample[1])) if sample[1] is not None else None
            mem_val = float(sample[3]) if len(sample) >= 4 and sample[3] is not None else None
        except (TypeError, ValueError):
            return None
        return {'load_1m': load_val, 'cores': cores_val, 'free_gb': mem_val, 'mem_pressure': None}
    return None


def _host_occupied_count(host, config, workers, env_names=None):
    if not workers:
        return 0
    env_names = _resolve_env_names(workers, config, env_names)
    local_host = (config or {}).get('local_host')
    is_local = _is_local_coordinator_host(host, config)
    local_names = {'local', host}
    if is_local and isinstance(local_host, str) and local_host.strip():
        local_names.add(local_host.strip())
    count = 0
    for w in workers:
        if not isinstance(w, dict) or not worker_row_is_live(w):
            continue
        raw_host = projection_host_id(w)
        mapped = host_cap_name(raw_host, config, env_names)
        if (mapped in local_names) if is_local else (mapped == host):
            count += 1
    return count


def read_fleet_host_loads(config, host_loads=None, read_sensor=False):
    """Return explicit ``host_loads`` or the current pass snapshot.

    Reads worker-placement's load sensor only when ``read_sensor=True`` (once per pass in ``_main``), so tests
    and direct callers with no snapshot use fixed defaults and never run the real sensor (#3184)."""
    snap = pass_host_loads(host_loads)
    if snap is not None or not read_sensor:
        return snap
    try:
        placement = _sibling('worker_placement', 'worker-placement.py')
        sensor = placement.load_sensor_path(config or {})
        return placement.read_loads(sensor, timeout=15.0) if sensor.is_file() else None
    except Exception:
        return None


def hardware_host_headroom(host, config, host_loads=None, occupied=0, pending=0):
    """Compute live CPU load & memory pressure headroom for ``host``.

    ``occupied`` is the live count already reflected in the load snapshot; ``pending`` is the number of starts
    already made or queued on ``host`` during this pass since the snapshot and is subtracted from remaining
    CPU, memory, and cap headroom so a single pass never overloads one host (#3184)."""
    config = config or {}
    host = _host_start_key(host, config)
    pending = max(0, int(pending or 0))
    loads = read_fleet_host_loads(config, host_loads)
    if not isinstance(loads, dict) or host not in loads:
        return {'online': False, 'breached': False, 'reason': 'no_load_data', 'addable': None, 'total_cap': None,
                'load_1m': None, 'ceiling': None, 'free_gb': None}
    sample = _parse_host_load_sample(loads.get(host))
    if sample is None:
        return {'online': False, 'breached': True, 'reason': 'unreachable', 'addable': 0, 'total_cap': occupied + pending,
                'load_1m': None, 'ceiling': None, 'free_gb': None}
    load_1m = sample['load_1m']
    cores = sample['cores']
    free_gb = sample['free_gb']
    pressure = sample['mem_pressure']
    ceilings = config.get('host_load_ceilings') if isinstance(config.get('host_load_ceilings'), dict) else {}
    raw_ceiling = ceilings.get(host)
    if raw_ceiling is not None:
        ceiling = float(raw_ceiling)
    elif cores is not None:
        ceiling = max(1.0, cores * COORDINATOR_MAX_LOAD_PER_CORE)
    else:
        ceiling = None
    min_free_gb = float(config.get('min_free_gb', COORDINATOR_MIN_FREE_GB))
    load_breached = load_1m is not None and ceiling is not None and load_1m >= ceiling
    mem_breached = (free_gb is not None and free_gb < min_free_gb) or (pressure in _HIGH_MEM_PRESSURES)
    if load_breached or mem_breached:
        reason = 'load_ceiling' if load_breached else 'memory_pressure'
        return {'online': True, 'breached': True, 'reason': reason, 'addable': 0, 'total_cap': occupied + pending,
                'load_1m': load_1m, 'ceiling': ceiling, 'free_gb': free_gb}
    bounds = []
    if load_1m is not None and ceiling is not None:
        bounds.append(max(0, int((ceiling - load_1m) / HARDWARE_LOAD_PER_WORKER) - pending))
    if free_gb is not None:
        bounds.append(max(0, int((free_gb - min_free_gb) / HARDWARE_MEM_GB_PER_WORKER) - pending))
    host_caps = config.get('host_caps') if isinstance(config.get('host_caps'), dict) else {}
    if host in host_caps and isinstance(host_caps[host], int) and not isinstance(host_caps[host], bool):
        bounds.append(max(0, host_caps[host] - (occupied + pending)))
    if not bounds:
        return {'online': True, 'breached': False, 'reason': 'no_headroom_bounds', 'addable': None, 'total_cap': None,
                'load_1m': load_1m, 'ceiling': ceiling, 'free_gb': free_gb}
    addable = min(bounds)
    return {'online': True, 'breached': False, 'reason': '', 'addable': addable, 'total_cap': occupied + pending + addable,
            'load_1m': load_1m, 'ceiling': ceiling, 'free_gb': free_gb}


def hardware_fleet_capacity(config, host_loads=None, workers=None):
    """Dynamic fleet worker capacity derived from live online hosts' CPU load and memory headroom, or None."""
    config = config or {}
    loads = read_fleet_host_loads(config, host_loads)
    if not isinstance(loads, dict) or not loads:
        return None
    env_names = _resolve_env_names(workers, config, None)
    hosts = list(loads.keys())
    total = 0
    seen_data = False
    for host in hosts:
        occupied = _host_occupied_count(host, config, workers, env_names=env_names)
        info = hardware_host_headroom(host, config, loads, occupied=occupied)
        if info['total_cap'] is not None:
            total += info['total_cap']
            seen_data = True
    return total if seen_data else None


def work_order_limits(config, host_loads=None, workers=None):
    """(min_active, target_workers, max_workers), or None when the config sets `work_order` to null or false (#2695).

    Supports ``"auto"`` or omitted ``target_workers`` / ``max_workers`` to default to hardware-derived capacity
    from live host CPU load and memory pressure headroom when available (#3184). When live load data is absent,
    a missing block or key falls back to WORK_ORDER_DEFAULTS, kept between the explicit neighbours so a default
    never raises a ceiling the config set. A value that is not a positive integer (or ``"auto"``) is ignored with
    a warning. Explicit values out of order clamp down."""
    if not isinstance(config, dict):
        config = {}
    block = config.get('work_order', {})
    if block is None or block is False:
        return None
    if not isinstance(block, dict):
        _work_order_warn('block is not an object; using defaults')
        block = {}
    given = {}
    for key in WORK_ORDER_DEFAULTS:
        if key not in block:
            continue
        raw = block[key]
        if key in ('target_workers', 'max_workers') and _is_auto_value(raw):
            continue
        if isinstance(raw, bool) or not isinstance(raw, int) or raw < 1:
            _work_order_warn('%s=%r is not a positive integer; ignored' % (key, raw))
            continue
        given[key] = raw
    auto_max = 'max_workers' not in given
    auto_target = 'target_workers' not in given
    auto_cap = hardware_fleet_capacity(config, host_loads=host_loads, workers=workers) if (auto_max or auto_target) else None
    hw_max = auto_max and auto_cap is not None
    hw_target = auto_target and auto_cap is not None
    hw_active = hw_max or hw_target
    if 'max_workers' in given:
        high = given['max_workers']
    elif hw_max:
        high = auto_cap
    else:
        high = max(WORK_ORDER_DEFAULTS['max_workers'], given.get('target_workers', 0), given.get('min_active', 0))
    if 'target_workers' in given:
        target = given['target_workers']
        if target > high and not hw_max:
            _work_order_warn('target_workers %d is over max_workers %d; using %d' % (target, high, high))
            target = high
        elif target > high:
            target = high
    elif hw_target:
        target = min(auto_cap, high)
    else:
        target = min(max(WORK_ORDER_DEFAULTS['target_workers'], given.get('min_active', 0)), high)
    if 'min_active' in given:
        floor = given['min_active']
        if floor > target and not hw_active:
            _work_order_warn('min_active %d is over target_workers %d; using %d' % (floor, target, target))
            floor = target
    else:
        floor = WORK_ORDER_DEFAULTS['min_active'] if hw_active else min(WORK_ORDER_DEFAULTS['min_active'], target)
    return floor, target, high


def work_order_settings(config, now=None, host_loads=None, workers=None):
    """(min_active, target_workers) from work_order_limits, or None when work_order is null or false (#1281, #2695).

    Given `now`, keep_target_until_go_live raises min_active to target_workers before go_live_date (#1655)."""
    limits = work_order_limits(config, host_loads=host_loads, workers=workers)
    if limits is None:
        return None
    floor, target, _high = limits
    if now is not None and work_order_keeps_target(config, now):
        floor = target
    return floor, target


MAX_WORKERS_REASON = 'max_workers'


def work_order_max_workers(config, host_loads=None, workers=None):
    """The fleet wide ceiling on live workers from work_order_limits, or None when work_order is null or false (#1957, #2695)."""
    limits = work_order_limits(config, host_loads=host_loads, workers=workers)
    return None if limits is None else limits[2]


def fleet_live_count(workers):
    """Live workers in the inventory plus the workers this pass started, which the inventory snapshot cannot show."""
    return active_worker_count(workers) + (_PASS.worker_starts if _PASS is not None else 0)


def at_max_workers(config, workers, slack=0, host_loads=None):
    """True when the fleet holds work_order.max_workers live workers (plus `slack`); never with work_order null or false."""
    cap = work_order_max_workers(config, host_loads=host_loads, workers=workers)
    return cap is not None and fleet_live_count(workers) >= cap + slack


ISSUE_STARTS_PER_PASS = 10


def issue_starts_per_pass(config):
    """Ready issue starts one pass may make: work_order.max_starts_per_pass, default ISSUE_STARTS_PER_PASS (#2702)."""
    block = config.get('work_order')
    raw = block.get('max_starts_per_pass', ISSUE_STARTS_PER_PASS) if isinstance(block, dict) else ISSUE_STARTS_PER_PASS
    if isinstance(raw, bool) or not isinstance(raw, int) or raw < 1:
        _work_order_warn('max_starts_per_pass=%r is not a positive integer; ignored' % (raw,))
        return ISSUE_STARTS_PER_PASS
    return raw


BACKLOG_FLOOR = 15


def backlog_floor(config):
    """Fewest unblocked ready issues before the coordinator is told: work_order.backlog_floor, default BACKLOG_FLOOR (#2920).

    0 turns the alert and the refill off (#2943). None when the config sets `work_order` to null or false."""
    block = config.get('work_order', {}) if isinstance(config, dict) else {}
    if block is None or block is False:
        return None
    raw = block.get('backlog_floor', BACKLOG_FLOOR) if isinstance(block, dict) else BACKLOG_FLOOR
    if isinstance(raw, bool) or not isinstance(raw, int) or raw < 0:
        _work_order_warn('backlog_floor=%r is not zero or a positive integer; ignored' % (raw,))
        return BACKLOG_FLOOR
    return raw


def ready_supply(rows, blocked):
    """How many unblocked ready-for-agent issues can run side by side using the wave file/bundle conflict rules (#2920, #3259).

    blocked(repo, issue) answers for the blockers the body names; GitHub's own blocked-by link is read here."""
    off = ISSUE_HOLD_LABELS | MANUAL_DISPATCH_ROLE_LABELS | {'ready-for-human', ISSUE_CLAIM_LABEL}
    by_repo = collections.defaultdict(list)
    for repo, issue in rows:
        labels = _issue_label_names(issue)
        if ('ready-for-agent' in labels and not labels & off and not issue_bot_handoff_target(issue)
                and not issue_scan_blocked(issue) and not blocked(repo, issue)):
            by_repo[repo].append(issue)
    total = 0
    for issues in by_repo.values():
        keys = [_issue_conflict_key(row) for row in issues]
        n = len(issues)
        adj = [set() for _ in range(n)]
        for i in range(n):
            for j in range(i + 1, n):
                if _conflict_keys_meet(keys[i], keys[j]):
                    adj[i].add(j)
                    adj[j].add(i)
        remaining = set(range(n))
        while remaining:
            pick = min(remaining, key=lambda idx: (len(adj[idx] & remaining), issues[idx].get('number', idx)))
            total += 1
            remaining.discard(pick)
            remaining -= adj[pick]
    return total


def backlog_floor_line(config, supply):
    """The `backlog_floor_low` line when supply is under backlog_floor, else None. elon-tick prints the same line (#2920)."""
    floor = backlog_floor(config)
    if floor is None or supply >= floor:
        return None
    return ('backlog_floor_low: ready_supply=%d floor=%d across the scanned repos; audit every open issue now '
            '(elon-dispatch.md, Backlog supply floor)' % (supply, floor))


def work_order_keeps_target(config, now):
    """True when work_order.keep_target_until_go_live is on and today (Asia/Taipei) is before go_live_date (#1655).

    A missing or malformed go_live_date turns the switch off."""
    block = config.get('work_order') if isinstance(config, dict) else None
    if not isinstance(block, dict) or block.get('keep_target_until_go_live') is not True:
        return False
    go_live = str(config.get('go_live_date') or '')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', go_live):
        return False
    today = datetime.datetime.fromtimestamp(now, datetime.timezone(datetime.timedelta(hours=8))).strftime('%Y-%m-%d')
    return today < go_live


WORK_ORDER_STATUS_INTERVAL = 3600


def work_order_status_notice(config, state, now, workers, started, host_loads=None):
    """At most one line an hour while the switch holds the fleet at target: `work order: N of T live, started X` (#1655)."""
    if not started or not work_order_keeps_target(config, now):
        return None
    target = work_order_settings(config, host_loads=host_loads, workers=workers)[1]
    real = real_live_count()
    live = active_worker_count(workers) if real is None else real
    if live >= target:
        return None
    try:
        recent = now - float(state.get('work_order_status_at')) < WORK_ORDER_STATUS_INTERVAL
    except (TypeError, ValueError):
        recent = False
    if recent:
        return None
    state['work_order_status_at'] = now
    return 'work order: %d of %d live, started %d' % (live, target, started)


def worker_count_split(workers):
    """(live, unconfirmed) in progress dispatches, by the rule script/fleet-workers.py shares (#1942)."""
    return worker_count.tally(
        worker_count.bucket(worker_row_is_live(w), worker_liveness_verdict(w))
        for w in workers or [] if isinstance(w, dict)
    )


REAL_COUNT_TTL_SECONDS = 60
_REAL_COUNT_CACHE = {}


def real_live_count():
    """Workers really working, from `check-fleet-status.py --count` (a live agent with a recent screen change), or None
    when it cannot be read. Orca's own rows count a worker that sits idle or whose agent is gone (#2022), so every
    printed count uses this one. Admission and caps keep reading Orca's rows. FLEET_WATCH_REAL_COUNT_COMMAND replaces the command."""
    cached = _REAL_COUNT_CACHE.get('v')
    if cached and time.monotonic() - cached[0] < REAL_COUNT_TTL_SECONDS:
        return cached[1]
    command = shlex.split(os.environ.get('FLEET_WATCH_REAL_COUNT_COMMAND') or '') or [
        sys.executable, str(Path(__file__).with_name('check-fleet-status.py')), '--count']
    value = None
    try:
        proc = subprocess.run(command, capture_output=True, text=True, timeout=110, check=False)
        text = proc.stdout.strip() if isinstance(proc.stdout, str) else ''
        if proc.returncode == 0 and text.isdigit():
            value = int(text)
    except (subprocess.SubprocessError, OSError):
        pass
    _REAL_COUNT_CACHE['v'] = (time.monotonic(), value)
    return value


def active_worker_count(workers):
    return sum(1 for w in workers or [] if isinstance(w, dict) and worker_row_is_live(w))


def _is_building(worker):
    title = str(worker.get('_task_title') or worker.get('title') or '')
    return worker_row_is_live(worker) and not _worker_titled_verifier(worker) and 'triage' not in title


def work_order_no_work_notice(config, state, now, workers, ready_count, host_loads=None):
    """One line a day, before 19:00 Asia/Taipei, when nothing is building and no ready issue is left (#1281)."""
    if work_order_settings(config, host_loads=host_loads, workers=workers) is None or ready_count:
        return None
    if any(isinstance(w, dict) and _is_building(w) for w in workers or []):
        return None
    local = datetime.datetime.fromtimestamp(now, datetime.timezone(datetime.timedelta(hours=8)))
    day = local.strftime('%Y-%m-%d')
    if local.hour >= 19 or state.get('work_order_no_work_day') == day:
        return None
    state['work_order_no_work_day'] = day
    return 'work order: no work left, start the staging deploy and regression now'


def issue_scan_try_triage(
    config, state, now, repos, host, admission, extra_starts, workers,
    start_worker, list_backlog=None, pick_fn=None, persist_state=None, notices=None,
    host_loads=None, triage_activity=None,
):
    """Idle seats and no ready issue: start one architect-pm triage worker per repo for eligible issues (#3217).

    A new issue starts triage now. A changed issue starts now under the urgent work order, else after the interval,
    and skips the per-issue cooldown. An unchanged issue never starts triage and joins another issue's batch only
    after the cooldown."""
    log_bits = []
    scan = config.get('issue_scan') or {}
    order = work_order_settings(config, now, host_loads=host_loads, workers=workers)
    active = active_worker_count(workers)
    urgent = order is not None and active < order[0]
    keeping = work_order_keeps_target(config, now)
    raw_interval = scan.get('triage_interval_hours')
    interval = (float(raw_interval) if raw_interval is not None else _TRIAGE_INTERVAL_HOURS) * 3600
    raw_cooldown = scan.get('triage_cooldown_seconds')
    cooldown = float(raw_cooldown) if raw_cooldown is not None else _TRIAGE_COOLDOWN_SECONDS
    last_starts = state.get('issue_scan_triage_at')
    if not isinstance(last_starts, dict):
        last_starts = {}
        state['issue_scan_triage_at'] = last_starts
    used = 0
    for repo in repos:
        if not _issue_scan_has_slot(host, config, admission, extra_starts + used):
            log_bits.append('triage_skip_no_seat')
            break
        if at_max_workers(config, workers, host_loads=host_loads):
            log_bits.append('triage_max_workers')
            break
        backlog = (list_backlog or fetch_triage_backlog)(repo)
        if backlog is None:
            log_bits.append('triage_list_failed')
            continue
        attempts_all = state.get('issue_scan_triage_attempts')
        repo_attempts = attempts_all.get(repo) if isinstance(attempts_all, dict) else None
        if isinstance(backlog, dict):
            active_keys = {str(int(n)) for n in backlog}
            if isinstance(repo_attempts, dict):
                stale = [k for k in repo_attempts if str(k) not in active_keys]
                if stale:
                    for k in stale:
                        repo_attempts.pop(k, None)
                    if persist_state:
                        persist_state()
        if not backlog:
            log_bits.append('triage_skip_no_backlog')
            continue
        if live_start_title(['--title', _BACKLOG_SWEEP_TITLE], workers):
            log_bits.append('triage_skip_live')
            continue
        raw_last = last_starts.get(repo)
        repo_recent = None
        if not isinstance(raw_last, bool) and isinstance(raw_last, (int, float)) and math.isfinite(float(raw_last)):
            repo_recent = (now - float(raw_last)) < interval
        elif isinstance(raw_last, str):
            try:
                val = float(raw_last)
                if math.isfinite(val):
                    repo_recent = (now - val) < interval
            except ValueError:
                pass
        if isinstance(backlog, dict):
            new_issues = []
            changed_issues = []
            unchanged = []
            suspect = []
            for raw_num, updated_at in sorted(backlog.items(), key=lambda pair: int(pair[0])):
                num = int(raw_num)
                parsed = _triage_attempt_entry(repo_attempts, num)
                if parsed is None:
                    new_issues.append(num)
                    continue
                entry_at, baseline_ts = parsed
                current_ts = _parse_iso_ts(updated_at)
                if current_ts is not None and current_ts <= baseline_ts:
                    unchanged.append((num, entry_at))
                else:
                    suspect.append((num, entry_at, baseline_ts))
            activity_failed = False
            if suspect:
                activity = (triage_activity or fetch_triage_activity)(repo, [n for n, _, _ in suspect])
                if not isinstance(activity, dict):
                    activity_failed = True
                else:
                    for num, entry_at, baseline_ts in suspect:
                        info = activity.get(num) if num in activity else activity.get(str(num))
                        if _extract_triage_comments(info) is None:
                            activity_failed = True
                            continue
                        if triage_issue_changed(baseline_ts, info):
                            changed_issues.append((num, entry_at))
                        else:
                            unchanged.append((num, entry_at))
                if activity_failed:
                    log_bits.append('triage_activity_failed')
            changed_can_start = bool(changed_issues) and (
                urgent
                or (
                    not repo_recent
                    if repo_recent is not None
                    else any(now - entry_at >= interval for _, entry_at in changed_issues)
                )
            )
            if new_issues or changed_can_start:
                batch = sorted(
                    set(new_issues)
                    | {n for n, _ in changed_issues}
                    | {n for n, entry_at in unchanged if (now - entry_at) >= cooldown}
                )
            elif changed_issues:
                log_bits.append('triage_skip_recent')
                continue
            elif activity_failed:
                continue
            else:
                log_bits.append('triage_skip_unchanged')
                continue
        else:
            if repo_recent and not urgent:
                log_bits.append('triage_skip_recent')
                continue
            batch = None
        builder = (scan.get('agent') or 'claude', scan.get('model') or '')
        chosen = choose_pick((pick_fn or pick_role)('architect-pm', avoid_family=_avoid_family(builder)), builder)
        if not chosen:
            log_bits.append('triage_pick_blocked')
            continue
        command = build_triage_command(config, repo, chosen[0], chosen[1], issues=batch)
        if command is None:
            log_bits.append('triage_skip_root')
            continue
        if live_start_title(command, workers):
            log_bits.append('triage_skip_live')
            continue
        if not start_allowed(start_cost(command)):
            log_bits.append('triage_budget=%s' % repo)
            continue
        if start_worker(command) == 0:
            last_starts[repo] = now
            if isinstance(backlog, dict) and batch:
                attempts_all = state.get('issue_scan_triage_attempts')
                if not isinstance(attempts_all, dict):
                    attempts_all = {}
                    state['issue_scan_triage_attempts'] = attempts_all
                repo_attempts = attempts_all.get(repo)
                if not isinstance(repo_attempts, dict):
                    repo_attempts = {}
                    attempts_all[repo] = repo_attempts
                for num in batch:
                    repo_attempts.pop(num, None)
                    updated_val = backlog[num] if num in backlog else backlog.get(str(num))
                    repo_attempts[str(num)] = {'at': now, 'updated_at': str(updated_val or '')}
            used += 1
            log_bits.append('triage_start=%d' % (len(batch) if batch is not None else backlog))
            if urgent and not keeping and notices is not None:
                notices.append('work order: %d active, grill backlog' % active)
            count_worker_started()
            count_host_started(host, config)
        else:
            log_bits.append('triage_fail')
            count_failed()
        if persist_state:
            persist_state()
    return log_bits, used


USAGE_GATE_REFUSALS = []  # refusals seen this pass, drained by usage_gate_notices
USAGE_GATE_CALLS = [0]  # gate calls this pass


def usage_gate_settings():
    """(minutes of refusals, headroom points) before the coordinator hears of it, from usage-gate.config.json."""
    path = os.environ.get('USAGE_GATE_CONFIG') or str(Path(__file__).with_name('usage-gate.config.json'))
    try:
        data = json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        data = {}
    return float(data.get('notice_after_min', 30)), float(data.get('notice_headroom_points', 20))


def record_gate_refusal(provider, verdict, reason, age, headroom):
    """One fleet-watch.log line per refused provider per pass, and a record for the notice."""
    reason = re.sub(r'\s+', ' ', str(reason or 'unknown')).strip()
    entry = {'provider': provider, 'verdict': verdict, 'reason': reason, 'age': age, 'headroom': headroom}
    if any(all(seen[k] == entry[k] for k in ('provider', 'verdict', 'reason')) for seen in USAGE_GATE_REFUSALS):
        return
    USAGE_GATE_REFUSALS.append(entry)
    log_fleet_watch('usage_gate_refused provider=%s verdict=%s reason="%s" reading_age_min=%s' % (
        provider, verdict, reason, '-' if age is None else age))


def usage_gate_notices(state, now):
    """One notice when refusals last the configured minutes while headroom is over the configured points."""
    after_min, over = usage_gate_settings()
    refusals, calls = list(USAGE_GATE_REFUSALS), USAGE_GATE_CALLS[0]
    USAGE_GATE_REFUSALS.clear()
    USAGE_GATE_CALLS[0] = 0
    active = [r for r in refusals if isinstance(r['headroom'], (int, float)) and r['headroom'] > over]
    if not active:
        if calls:
            state.pop('usage_gate_refusal', None)
        return []
    entry = state.setdefault('usage_gate_refusal', {'since': now, 'notified': False})
    if entry['notified'] or now - entry['since'] < after_min * 60:
        return []
    entry['notified'] = True
    first = active[0]
    return [Urgent('usage gate has refused starts for %d minutes with %.0f points of headroom: %s %s, %s' % (
        (now - entry['since']) / 60, first['headroom'], first['provider'], first['verdict'], first['reason']))]


def default_issue_scan_gate(config, run=subprocess.run):
    scan = config.get('issue_scan') or {}
    agent = scan.get('agent') or 'claude'
    # Try the configured provider first; when a builder provider is blocked (for example a busy Grok slot
    # or an exhausted Antigravity pool), check the remaining builder providers so one full slot never halts
    # the rest of the issue scan in the same pass (#2374).
    fallbacks = [p for p in ('antigravity', 'claude', 'grok') if p != agent] if agent in ('grok', 'antigravity', 'claude') else []
    providers = [agent] + fallbacks
    first_refusal = None
    for idx, provider in enumerate(providers):
        command = _usage_gate_argv() + ['check', '--provider', provider, '--auto']
        model = scan.get('model') if idx == 0 else None
        if model:
            command += ['--model', model]
        USAGE_GATE_CALLS[0] += 1
        try:
            proc = run(command, capture_output=True, text=True, timeout=60)
        except (subprocess.SubprocessError, OSError):
            continue
        if proc.returncode == 0:
            return True
        if first_refusal is None:
            try:
                detail = json.loads(proc.stdout or '{}')
            except (ValueError, TypeError):
                detail = {}
            detail = detail if isinstance(detail, dict) else {}
            first_refusal = (
                detail.get('provider') or provider,
                detail.get('verdict') or 'error',
                detail.get('reason') or 'gate exit %s' % proc.returncode,
                detail.get('reading_age_min'),
                detail.get('headroom'),
            )
    if first_refusal is not None:
        record_gate_refusal(*first_refusal)
    return False


def default_issue_scan_start(command, run=subprocess.run):
    try:
        done = run(command, capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired:
        return BabysitStartResult(1, 'timed out after 180s')
    except (subprocess.SubprocessError, OSError) as exc:
        return BabysitStartResult(1, _start_reason(str(exc)))
    return BabysitStartResult(
        done.returncode,
        _start_reason(done.stderr, getattr(done, 'stdout', '') or ''),
        dispatch_id_from_text(getattr(done, 'stdout', None) or ''),
        terminal_from_text(getattr(done, 'stdout', None) or ''),
    )


def _issue_scan_has_slot(host, config, admission, extra_starts):
    caps = config.get('host_caps') or {}
    if host in caps:
        cap = caps[host]
    else:
        host_key = _host_start_key(host, config)
        if host_key in caps:
            cap = caps[host_key]
        elif isinstance(admission, dict) and admission.get('cap') is not None:
            cap = admission['cap']
        else:
            cap = 4
    occupied = admission.get('occupied')
    if occupied is None:
        occupied = 0
    return extra_starts + occupied < cap


_HEAD_CHECK_NAMES = ('checks', 'script-tests', 'script tests', 'shellcheck')
_BUILDER_LINE_RE = re.compile(
    r'^Builder: agent=([A-Za-z0-9._-]+) model=([A-Za-z0-9._:-]+)\s*$'
)
# "Builder: claude/sonnet (host)", the form some builders write instead (#1201).
_BUILDER_SLASH_RE = re.compile(r'^Builder:\s*([A-Za-z0-9._-]+)/([A-Za-z0-9._:-]+)(?:\s.*)?$')
_AGENT_ALIASES = {'agy': 'antigravity'}
BABYSIT_PASS_CAP = 2


def _is_head_check(check):
    name = (check.get('context') or check.get('name') or '').lower()
    if not name or name == 'review':
        return False
    if 'head-checks' in name:
        return True
    return name in _HEAD_CHECK_NAMES


def _check_conclusion(check):
    return (check.get('conclusion') or check.get('state') or '').upper()


def _check_status(check):
    return (check.get('status') or '').upper()


def head_checks_status(pr):
    """SUCCESS, FAILURE, or None when head-checks has not settled for this head."""
    head = pr.get('headRefOid') or ''
    kind = newest_checks_kind(pr.get('comments'), head)
    if kind == 'FAIL':
        return 'FAILURE'
    if kind == 'PASS':
        return 'SUCCESS'
    relevant = [
        check for check in (pr.get('statusCheckRollup') or [])
        if isinstance(check, dict) and _is_head_check(check)
    ]
    if not relevant:
        return None
    pending = False
    for check in relevant:
        conclusion = _check_conclusion(check)
        status = _check_status(check)
        if conclusion in ('FAILURE', 'ERROR', 'TIMED_OUT'):
            return 'FAILURE'
        if conclusion == 'SUCCESS' and status in ('', 'COMPLETED'):
            continue
        pending = True
    if pending:
        return None
    return 'SUCCESS'


_VERDICT_FOR_HEAD_RE = re.compile(
    r'^Verdict: (?:PASS\+NOTES|PASS|FAIL) head=(?P<head>[0-9a-f]{40})\b'
)


_VERDICT_ROLE_RE = re.compile(r' role=([a-z-]+)\r?$')


def uncovered_verdict_fails(pr):
    """{role: head} for each role whose newest Verdict, at any head, is a FAIL: ship.sh's per role rule (#2241, #2346).
    '' is the untagged qa role. An edited or minimized PASS does not count."""
    newest = {}
    for comment in pr.get('comments') or []:  # oldest first, as gh returns them
        if not isinstance(comment, dict):
            continue
        line = _receipt_first_line(comment.get('body'))
        match = _VERDICT_FOR_HEAD_RE.match(line)
        if not match:
            continue
        failed = line.startswith('Verdict: FAIL ')
        if not failed and rs.is_flagged_comment(comment):
            continue
        role = _VERDICT_ROLE_RE.search(line)
        newest[role.group(1) if role else ''] = (failed, match.group('head'))
    return {role: head for role, (failed, head) in newest.items() if failed}


def verdict_names_head(pr):
    """True when a Verdict line names this head, including an agent= model= suffix."""
    head = pr.get('headRefOid') or ''
    if not re.fullmatch(r'[0-9a-f]{40}', head):
        return False
    for comment in pr.get('comments') or []:
        if not isinstance(comment, dict):
            continue
        match = _VERDICT_FOR_HEAD_RE.match(_receipt_first_line(comment.get('body')))
        if match and match.group('head') == head:
            return True
    return False


def qa_verdict_names_head(pr):
    """True when an untagged (qa lane) Verdict line names this head: what a babysit verifier posts."""
    comments = [c for c in pr.get('comments') or [] if isinstance(c, dict)
                and not _VERDICT_ROLE_RE.search(_receipt_first_line(c.get('body')))]
    return verdict_names_head(dict(pr, comments=comments))


def verdict_posted_for_head(pr):
    """True when an untagged qa Verdict names this head and that lane has no FAIL left at another head (#2346). A role= Verdict never counts."""
    head = pr.get('headRefOid') or ''
    return qa_verdict_names_head(pr) and uncovered_verdict_fails(pr).get('', head) == head


def role_fail_notice(state, repo, pr_row):
    """One notice per head when a tagged role's FAIL is unanswered: babysit starts only qa verifiers."""
    head = pr_row.get('headRefOid') or ''
    roles = sorted(role for role in uncovered_verdict_fails(pr_row) if role)
    key = '%s#%s' % (repo, pr_row.get('number'))
    noted = state.setdefault('role_fail_noted', {})
    if not roles or noted.get(key) == head:
        return None
    noted[key] = head
    return Urgent('%s head %s: Verdict FAIL from %s is unanswered, ship.sh will refuse; '
                  'dispatch that role' % (key, head[:8], ', '.join(roles)))


def review_passed_at_head(pr):
    """True when the newest unedited Review receipt for this head is PASS and Review has not failed."""
    head = pr.get('headRefOid') or ''
    if not re.fullmatch(r'[0-9a-f]{40}', head) or review_failed_at_head(pr):
        return False
    valid_comments = [
        c for c in (pr.get('comments') or [])
        if isinstance(c, dict)
        and not (c.get('includesCreatedEdit') or c.get('isMinimized') or c.get('edited') or c.get('minimized'))
    ]
    return rs.newest_receipt_kind(valid_comments, 'Review', head) == 'PASS'


def cold_review_passed_at_head(pr):
    """True when review_passed_at_head holds and the PASS names a real model. Review: PASS model=none is not a cold review (#1730 follow-up)."""
    return review_passed_at_head(pr) and rs.cold_review_passed(pr.get('comments'), pr.get('headRefOid') or '')


def _pr_has_review_lane(pr):
    """True when this PR already carries a Review receipt comment or a review status check."""
    for comment in pr.get('comments') or []:
        if not isinstance(comment, dict):
            continue
        match = rs.HEAD_RECEIPT_RE.match(_receipt_first_line(comment.get('body')))
        if match and match.group('label') == 'Review':
            return True
    for check in pr.get('statusCheckRollup') or []:
        if isinstance(check, dict) and (check.get('context') or check.get('name') or '').lower() == 'review':
            return True
    return False


def fetch_actions_runners(repo):
    """Runner list for a repo from the Actions API, or None when the call fails."""
    try:
        proc = subprocess.run(
            ['gh', 'api', 'repos/%s/actions/runners' % repo],
            capture_output=True, text=True, timeout=30,
        )
        if proc.returncode != 0:
            return None
        return json.loads(proc.stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def has_online_review_runner(data):
    """True when the runner list holds an online runner carrying the review label."""
    runners = data.get('runners') if isinstance(data, dict) else None
    if not isinstance(runners, list):
        raise ValueError('no runner list')
    return any(
        isinstance(r, dict) and r.get('status') == 'online'
        and any(isinstance(l, dict) and l.get('name') == 'review' for l in r.get('labels') or [])
        for r in runners
    )


def prior_verdict_fail(pr):
    """(verified_head, findings_body) from the newest prior Verdict: FAIL on an earlier head, or None."""
    head = pr.get('headRefOid') or ''
    comments = sorted(
        [(idx, c) for idx, c in enumerate(pr.get('comments') or []) if isinstance(c, dict)],
        key=lambda pair: (pair[1].get('createdAt') or '', pair[0]), reverse=True,
    )
    for _, comment in comments:
        body = comment.get('body') or ''
        first = _receipt_first_line(body)
        match = _VERDICT_FOR_HEAD_RE.match(first)
        if not match:
            continue
        verdict_head = match.group('head')
        if verdict_head == head:
            continue
        if first.startswith('Verdict: FAIL '):
            rest = '\n'.join(body.splitlines()[1:]).strip()
            return verdict_head, rest[:4000]
        return None
    return None


def pr_file_paths(pr):
    paths = []
    for item in pr.get('files') or []:
        if isinstance(item, str) and item:
            paths.append(item)
        elif isinstance(item, dict):
            path = item.get('path') or item.get('filename') or ''
            if path:
                paths.append(path)
    return paths


def pr_owner_only_reason(pr, run=subprocess.run, repo_root=None):
    """Refuse text from check_owner_only_paths or missing Owner-approved receipt, None when clear, or 'error'."""
    paths = pr_file_paths(pr)
    if not paths:
        return None
    script = (
        'files=$BABYSIT_FILES\n'
        'refuse() { printf \'%s\\n\' "$*" >&2; exit 2; }\n'
        'die() { printf \'%s\\n\' "$*" >&2; exit 3; }\n'
        'field() { printf \'\\n\'; }\n'
        'verdict_carry() { return 1; }\n'
        'head=0000000000000000000000000000000000000000\n'
        'diff=\n'
        'info=\'{"comments":[]}\'\n'
        'source "$BABYSIT_PROTECTED"\n'
        'check_owner_only_paths\n'
    )
    env = os.environ.copy()
    env['BABYSIT_FILES'] = json.dumps(paths)
    env['BABYSIT_PROTECTED'] = str(Path(__file__).resolve().parent / 'lib' / 'protected-paths.sh')
    try:
        proc = run(
            ['bash', '-c', script],
            capture_output=True, text=True, timeout=20, env=env, check=False,
        )
    except (subprocess.SubprocessError, OSError):
        return 'error'
    if proc.returncode == 2:
        message = (proc.stderr or proc.stdout or '').strip()
        return message or 'owner-only path'
    if proc.returncode != 0:
        return 'error'
    head = (pr or {}).get('headRefOid') or ''
    base = (pr or {}).get('baseRefOid') or ''
    if (isinstance(repo_root, str) and repo_root and os.path.exists(os.path.join(repo_root, '.git'))
            and re.fullmatch(r'[0-9a-f]{40}', head) and re.fullmatch(r'[0-9a-f]{40}', base)):
        receipt_script = (
            'cd "$BABYSIT_ROOT" || exit 0\n'
            'files=$BABYSIT_FILES\n'
            'head=$BABYSIT_HEAD\n'
            'base=$BABYSIT_BASE\n'
            'pr=$BABYSIT_PR\n'
            'info=$(printf \'{"baseRefOid":"%s","comments":[]}\' "$base")\n'
            'field() { jq -r "$1" <<<"$info"; }\n'
            'refuse() { printf \'%s\\n\' "$*" >&2; exit 2; }\n'
            'die() { exit 0; }\n'
            'verdict_carry() { return 1; }\n'
            'source "$BABYSIT_PROTECTED"\n'
            'ensure_commit_in_store "$head" || exit 0\n'
            'ensure_commit_in_store "$base" || exit 0\n'
            'diff=$(git diff "$base..$head" -- docs/intent 2>/dev/null || true)\n'
            'intent_acceptance_receipt\n'
        )
        env['BABYSIT_ROOT'] = repo_root
        env['BABYSIT_HEAD'] = head
        env['BABYSIT_BASE'] = base
        env['BABYSIT_PR'] = str((pr or {}).get('number') or '')
        try:
            rproc = run(
                ['bash', '-c', receipt_script],
                capture_output=True, text=True, timeout=20, env=env, check=False,
            )
            if rproc.returncode == 2:
                message = (rproc.stderr or rproc.stdout or '').strip()
                return message or 'owner-only path'
        except (subprocess.SubprocessError, OSError):
            pass
    return None


def github_repo_from_url(url):
    """owner/name from a GitHub remote URL, or None."""
    text = (url or '').strip()
    if text.endswith('/'):
        text = text[:-1]
    rest = None
    for prefix in (
        'git@github.com:',
        'ssh://git@github.com/',
        'git://github.com/',
        'https://github.com/',
        'http://github.com/',
    ):
        if text.startswith(prefix):
            rest = text[len(prefix):]
            break
    if rest is None:
        return None
    if rest.endswith('.git'):
        rest = rest[:-4]
    owner, sep, name = rest.partition('/')
    if not sep or not owner or not name or '/' in name:
        return None
    return owner + '/' + name


def github_repo_from_origin(path, run=None):
    """owner/name from git remote.origin.url at path, or None when it cannot be read."""
    if not path or not os.path.isdir(path):
        return None
    if run is None:
        run = subprocess.run
    try:
        proc = run(
            ['git', '-C', path, 'config', '--get', 'remote.origin.url'],
            capture_output=True, text=True, timeout=10, check=False,
        )
    except (subprocess.SubprocessError, OSError):
        return None
    if proc.returncode != 0:
        return None
    return github_repo_from_url((proc.stdout or '').strip())


def iter_repo_root_paths(value):
    """Checkout paths from a list, a dict of paths, or one path string."""
    if isinstance(value, str) and value.strip():
        yield value.strip()
        return
    if isinstance(value, list):
        for item in value:
            yield from iter_repo_root_paths(item)
        return
    if isinstance(value, dict):
        for item in value.values():
            yield from iter_repo_root_paths(item)


def repos_from_roots(value, origin_of=None):
    """(owner/name list, owner/name -> path) from each repo_roots checkout."""
    origin_of = origin_of or github_repo_from_origin
    repos = []
    mapping = {}
    for path in iter_repo_root_paths(value):
        repo = origin_of(path)
        if not repo or repo in mapping:
            continue
        mapping[repo] = path
        repos.append(repo)
    return repos, mapping


def worker_checkout_path(worker):
    """Filesystem path of a worker checkout. A worktree id may be ``id::path``."""
    raw = worker_worktree_selector(worker)
    if not isinstance(raw, str) or not raw:
        workspace = ((worker or {}).get('projection') or {}).get('workspace')
        raw = workspace.get('path') if isinstance(workspace, dict) else ''
    if not isinstance(raw, str) or not raw:
        return ''
    if '::' in raw:
        raw = raw.split('::', 1)[1]
    return raw


def repo_for_worker(worker, config, origin_of=None):
    """GitHub repo of this worker: its checkout origin, else the longest matching repo_roots path."""
    path = worker_checkout_path(worker)
    if path:
        repo = (origin_of or github_repo_from_origin)(path)
        if repo:
            return repo
    roots = {}
    for block_name in ('issue_scan', 'babysit'):
        block = (config or {}).get(block_name) or {}
        candidate = block.get('repo_roots') or {}
        if isinstance(candidate, dict):
            roots.update(candidate)
    best_repo = None
    best_len = -1
    for repo, root in roots.items():
        if not isinstance(repo, str) or not isinstance(root, str) or not root:
            continue
        root_norm = root.rstrip('/')
        if path and (path == root_norm or path.startswith(root_norm + '/')):
            if len(root_norm) > best_len:
                best_repo = repo
                best_len = len(root_norm)
    return best_repo


# A mail watcher opens one of these per bot wake, from the coordinator's terminal. It is never the coordinator (#2359).
MAIL_WAKE_OBJECTIVE_PREFIX = 'mail-watch bot wakes:'

# The reply recorder's run. wrap-up creates it. It is never the coordinator.
# script/fleet-watch-record.py uses this same objective string.
RECORDER_SCRATCH_OBJECTIVE = 'fleet-watch recorder scratch'


def select_coordinator_run(runs):
    """Newest local run that has a coordinator terminal. Equal timestamps keep the earlier row.

    The recorder scratch run and mail-watch wake runs are skipped. A newer one must not become the coordinator.
    A `peer:` handle belongs to a coordinator on another host, and sends to it are forbidden here, so it is skipped (#2611).
    """
    best = None
    best_rank = None
    for index, run in enumerate(runs or []):
        if not isinstance(run, dict):
            continue
        objective = (run.get('objective') or '').strip()
        if objective == RECORDER_SCRATCH_OBJECTIVE or objective.startswith(MAIL_WAKE_OBJECTIVE_PREFIX):
            continue
        handle = run.get('coordinator_handle')
        rid = run.get('id')
        if not isinstance(handle, str) or not handle.strip():
            continue
        if handle.strip().startswith('peer:'):
            continue
        if not isinstance(rid, str) or not rid.strip():
            continue
        stamp = run.get('updated_at')
        stamp = stamp if isinstance(stamp, str) else ''
        rank = (stamp, -index)
        if best_rank is None or rank > best_rank:
            best_rank = rank
            best = run
    return best


def coordinator_terminal_from_show(shown, fallback_handle):
    """Coordinator terminal from a run-show result, else the run-list handle."""
    run = None
    if isinstance(shown, dict):
        nested = shown.get('run')
        run = nested if isinstance(nested, dict) else shown
    handle = run.get('coordinator_handle') if isinstance(run, dict) else None
    if isinstance(handle, str) and handle.strip():
        return handle.strip()
    if isinstance(fallback_handle, str) and fallback_handle.strip():
        return fallback_handle.strip()
    return ''


def read_coordinator_run(stale_runs=None):
    """('run', {id, terminal, waiter_pattern}), ('no-run', None), or ('unread', None).

    unread means Orca did not answer, or a terminal check failed for another reason. That is not an
    empty run list, so the caller keeps the loaded file. A run whose terminal Orca no longer has is
    dropped and the next local run is tried (#2611). No run left is no-run. The dropped runs are added to
    `stale_runs`, newest first, when the caller gives a list (#2997).
    """
    try:
        runs = []
        for page in list_pages('orchestration', 'run-list', '--full'):
            for run in page.get('runs') or []:
                if isinstance(run, dict):
                    runs.append(run)
    except (OrcaReadError, subprocess.SubprocessError, OSError, TypeError, ValueError, KeyError):
        return 'unread', None
    candidates = runs
    while True:
        chosen = select_coordinator_run(candidates)
        if chosen is None:
            return 'no-run', None
        try:
            rpc('terminal', 'show', '--terminal', chosen['coordinator_handle'].strip())
        except TerminalNotFound:
            candidates = [run for run in candidates if run is not chosen]
            if stale_runs is not None:
                stale_runs.append(chosen)
            continue
        except (OrcaReadError, subprocess.SubprocessError, OSError, TypeError, ValueError, KeyError):
            return 'unread', None
        break
    rid = chosen['id'].strip()
    terminal = chosen['coordinator_handle'].strip()
    try:
        shown = rpc('orchestration', 'run-show', '--id', rid, '--full')
    except (OrcaReadError, subprocess.SubprocessError, OSError, TypeError, ValueError, KeyError):
        shown = None
    if coordinator_terminal_from_show(shown, terminal) != terminal:
        return 'unread', None  # run-show names a terminal that was not checked (#2611)
    if isinstance(shown, dict):
        nested = shown.get('run') if isinstance(shown.get('run'), dict) else None
        shown_id = nested.get('id') if isinstance(nested, dict) else None
        if isinstance(shown_id, str) and shown_id.strip():
            rid = shown_id.strip()
    return 'run', {
        'id': rid,
        'terminal': terminal,
        'waiter_pattern': 'orchestration check --run %s' % rid,
    }


STALE_RUNS_CHECKED = 10  # newest Runs with a gone coordinator terminal whose workers one pass reads (#2997)


def stale_coordinator_parts(config, state, stale_runs):
    """Log parts for the Runs that lost their coordinator terminal and may still have live workers (#2997).

    Empty when every such Run has none. Alerts once per Run id, kept in state['stale_run_alerted']. It only reports:
    a rebind here could leave two coordinators on one Run. An unreadable worker list is reported and not alerted."""
    parts = []
    for run in stale_runs[:STALE_RUNS_CHECKED]:
        rid, terminal = run['id'].strip(), run['coordinator_handle'].strip()
        try:
            workers = deduplicate_workers(run_workers(rid))
            gone_remote_dispatch_notices(workers, {}, rpc)  # marks remote rows whose terminal is gone
            live = active_worker_count(workers)
        except SEND_ERRORS as error:
            print('fleet-watch: workers of stale run %s unavailable: %r' % (rid, error), file=sys.stderr)
            live = 'unread'
        if not live:
            continue
        parts.append('stale_run=%s terminal=%s live_workers=%s' % (rid, terminal, live))
        alerted = state.setdefault('stale_run_alerted', [])
        if live == 'unread' or rid in alerted:
            continue
        text = ('coordinator terminal %s of run %s is gone and %d worker(s) are still live; nothing watches them. '
                'Start a coordinator and take the run over by hand' % (terminal, rid, live))
        print('fleet-watch: ALERT ' + text, file=sys.stderr)
        log_fleet_watch('ALERT ' + text)
        command = (config.get('coordinator_watch') or {}).get('alert_command') or desktop_alert_command()
        if run_alert(command, text):
            alerted.append(rid)
    return parts


def _arm_fault_repo(config, key, armed):
    block = config.get(key)
    if not isinstance(block, dict) or not armed(block):
        return
    block.pop('issue_repo', None)
    block['issue_repo'] = FAULT_REPO


def bind_pass_config(config, read_run=None, origin_of=None):
    """Fill the pass from Orca and git. File runs, label_repo and issue_repo are ignored.

    issue_scan.enabled false is kept. The pass still checks and ships PRs, and starts no new issue or rework worker.

    Returns 'run', 'no-run', or 'unread'. unread leaves config unchanged. no-run keeps the runs whose
    coordinator terminal is gone in config['_stale_runs'] (#2997).
    """
    if not isinstance(config, dict):
        return 'unread'
    stale_runs = []
    status, run = read_run() if read_run else read_coordinator_run(stale_runs)
    if status == 'no-run':
        config['_stale_runs'] = stale_runs
    if status != 'run':
        return status
    config['runs'] = [{
        'id': run['id'],
        'terminal': run['terminal'],
        'waiter_pattern': run.get('waiter_pattern') or ('orchestration check --run %s' % run['id']),
    }]
    repos, mapping = repos_from_roots(config.get('repo_roots'), origin_of=origin_of)
    scan = config.get('issue_scan')
    if not isinstance(scan, dict):
        scan = {}
        file_enabled = True
    else:
        file_enabled = scan.get('enabled', True) is not False
    scan.pop('enabled', None)
    scan['enabled'] = file_enabled
    scan['run'] = run['id']
    scan['from_terminal'] = run['terminal']
    scan['repos'] = list(repos)
    scan['pr_repos'] = list(repos)
    scan['repo_roots'] = mapping
    config['issue_scan'] = scan
    babysit = config.get('babysit')
    if not isinstance(babysit, dict):
        babysit = {}
    babysit['run'] = run['id']
    babysit['from_terminal'] = run['terminal']
    babysit['repos'] = list(repos)
    babysit['repo_roots'] = dict(mapping)
    config['babysit'] = babysit
    watch = config.get('pr_watch')
    if not isinstance(watch, dict):
        watch = {}
    watch['repos'] = list(repos)
    config['pr_watch'] = watch
    stall = config.get('worker_stall')
    if not isinstance(stall, dict):
        stall = {}
    stall.pop('label_repo', None)
    stall['from_system'] = True
    config['worker_stall'] = stall
    _arm_fault_repo(
        config, 'backup',
        lambda block: isinstance(block.get('stamp'), str) and bool(block.get('stamp').strip()),
    )
    _arm_fault_repo(
        config, 'heavy_gate',
        lambda block: (
            (isinstance(block.get('hosts'), dict) and bool(block.get('hosts')))
            or (isinstance(block.get('slot_roots'), dict) and bool(block.get('slot_roots')))
        ),
    )
    _arm_fault_repo(
        config, 'wrap_up',
        lambda block: isinstance(block.get('hosts'), dict) and bool(block.get('hosts')),
    )
    log_fleet_watch('coordinator run %s terminal %s' % (run['id'], run['terminal']))
    return 'run'


def config_runs(config):
    runs = config.get('runs') if isinstance(config, dict) else None
    if not isinstance(runs, list) or not runs:
        return None
    return runs


def coordinator_config_path():
    override = os.environ.get('FLEET_WATCH_COORDINATOR_CONFIG')
    if override:
        return Path(override)
    return Path.home() / '.claude' / 'state' / 'fleet-watch-elon.json'


_STUB_FILL_KEYS = ('local_host', 'host_caps', 'host_load_ceilings', 'worker_placement')


def _read_json_object(path):
    try:
        loaded = json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None
    return loaded if isinstance(loaded, dict) else None


def _fill_missing_stub_keys(dest, source):
    if not isinstance(dest, dict) or not isinstance(source, dict):
        return
    for key in _STUB_FILL_KEYS:
        if key not in dest and key in source:
            dest[key] = source[key]


def _host_caps_present(config):
    caps = config.get('host_caps') if isinstance(config, dict) else None
    return isinstance(caps, dict) and bool(caps)


def resolve_pass_config(config, config_path):
    """Use the coordinator file when the scheduled stub has no runs.

    Fill local_host, host_caps, host_load_ceilings and worker_placement from the
    stub when the pass config lacks them, whichever file was --config.
    """
    stub_path = Path.home() / '.config' / 'fleet-watch' / 'config.json'
    try:
        given_is_stub = Path(config_path).resolve() == stub_path.resolve()
    except OSError:
        given_is_stub = False
    adopted = None
    pass_config = config
    if isinstance(config, dict) and not config_runs(config) and given_is_stub:
        loaded = _read_json_object(coordinator_config_path())
        if loaded is not None and config_runs(loaded):
            pass_config = loaded
            adopted = coordinator_config_path()
    source = config if given_is_stub and isinstance(config, dict) else _read_json_object(stub_path)
    _fill_missing_stub_keys(pass_config, source)
    if isinstance(pass_config, dict) and not _host_caps_present(pass_config):
        log_fleet_watch('pass_config_no_host_caps')
    return pass_config, adopted


def current_coordinator_handle(run_id):
    """Coordinator terminal Orca holds for this run now, or None when it cannot be read.

    The handle saved in the coordinator file goes stale when the coordinator terminal restarts.
    """
    try:
        for page in list_pages('orchestration', 'run-list', '--full'):
            for run in page['runs']:
                if isinstance(run, dict) and run.get('id') == run_id:
                    handle = run.get('coordinator_handle')
                    if isinstance(handle, str) and handle.strip():
                        return handle.strip()
                    return None
    except Exception:
        return None
    return None


def apply_active_run(config, pick=None, resolve_handle=None):
    """Copy runs[0] onto issue_scan, and refresh agent and model from the role pick.

    The sender terminal is the run's current coordinator handle; the saved one is the fallback.
    """
    scan = config.get('issue_scan') if isinstance(config, dict) else None
    runs = config_runs(config)
    if not isinstance(scan, dict) or not runs or not isinstance(runs[0], dict):
        return
    active = runs[0]
    run_id = active.get('id')
    terminal = active.get('terminal')
    if isinstance(run_id, str) and run_id.strip():
        scan['run'] = run_id.strip()
    if isinstance(terminal, str) and terminal.strip():
        scan['from_terminal'] = terminal.strip()
    if isinstance(run_id, str) and run_id.strip():
        current = (resolve_handle or current_coordinator_handle)(run_id.strip())
        if current:
            scan['from_terminal'] = current
            active['terminal'] = current
            if isinstance(config.get('babysit'), dict) and config['babysit'].get('from_terminal'):
                config['babysit']['from_terminal'] = current
    if not scan.get('enabled') or pick is None:
        # Builder provider picking moved to worker-startup.sh after placement (#2374).
        return
    data = pick('fullstack-dev')
    chosen = choose_pick(data)
    if chosen:
        scan['agent'], scan['model'] = chosen[0], chosen[1]
        scan.pop('rework_agent', None)
        scan.pop('rework_model', None)


def babysit_repos(config):
    block = config.get('babysit') or {}
    configured = block.get('repos')
    if configured:
        return [repo for repo in configured if isinstance(repo, str) and repo]
    seen = []
    scan = config.get('issue_scan') or {}
    watch = config.get('pr_watch') or {}
    for repo in list(scan.get('pr_repos') or []) + list(watch.get('repos') or []):
        if isinstance(repo, str) and repo and repo not in seen:
            seen.append(repo)
    if seen:
        return seen
    configured_scan = [repo for repo in (scan.get('repos') or []) if isinstance(repo, str) and repo]
    if configured_scan:
        return configured_scan
    # --babysit-only runs before bind_pass_config, so read the repos from the checkouts (#1394).
    return repos_from_roots(block.get('repo_roots') or scan.get('repo_roots') or config.get('repo_roots'))[0]


def babysit_settings(config):
    scan = config.get('issue_scan') or {}
    block = config.get('babysit') or {}
    startup = (block.get('startup') or scan.get('startup') or '').strip()
    if not startup:
        startup = str(Path(__file__).with_name('worker-startup.sh'))
    run_id = (block.get('run') or scan.get('run') or '').strip()
    from_terminal = (block.get('from_terminal') or scan.get('from_terminal') or '').strip()
    roots = block.get('repo_roots') or scan.get('repo_roots') or {}
    if not isinstance(roots, dict) or not roots:
        roots = repos_from_roots(config.get('repo_roots'))[1]
    return startup, run_id, from_terminal, roots


START_FINISH_BY = 140.0  # a start may begin only if it can end before this many seconds into the pass (#1820); not the issue start (#2009) or the backlog refill (#2943)
START_COST_AGY = 105.0  # an antigravity start that keeps worker-startup's 60 s sign in screen wait
START_COST_OTHER = 45.0  # any other start
ISSUE_START_WAVE = 6  # ready issue starts that run at the same time (#2702, #3184)
START_COST_SHARED = 15.0  # added to each start after the first in a wave: the wave lasts as long as its slowest start
START_TAIL = 25.0  # work after the last start (audit, issue scan, deliver, save, process exit) took 10 to 22 s in the #1820 live check
_PASS_BEGAN = None


def begin_pass_clock(now=None):
    """Start the start budget clock. main() calls it; with no call (tests, direct use) there is no budget."""
    global _PASS_BEGAN
    _PASS_BEGAN = time.time() if now is None else now
    del _DEADLINE_SKIPPED[:]


def end_pass_clock():
    global _PASS_BEGAN
    _PASS_BEGAN = None


def agent_start_cost(agent):
    return START_COST_AGY if _AGENT_ALIASES.get(agent, agent) == 'antigravity' else START_COST_OTHER


def start_cost(command):
    """Cost of a start command by its --agent. A command with no --agent (the ship script) is the cheap kind."""
    if isinstance(command, (list, tuple)) and '--agent' in command:
        index = command.index('--agent') + 1
        if index < len(command):
            return agent_start_cost(command[index])
    return START_COST_OTHER


def floor_wave_start_cost(command):
    """Cost for a floor-wave start: a command with no --agent may still pick Antigravity in worker-startup.sh (#3184)."""
    if isinstance(command, (list, tuple)) and '--agent' in command:
        index = command.index('--agent') + 1
        if index < len(command):
            return agent_start_cost(command[index])
    return START_COST_AGY


PASS_HARD_END = 250.0  # the pass stops new work here, ahead of the automation's 280 s precheck timeout (#1838)
PASS_KILL_LIMIT = 280.0  # automation precheck timeout that kills a running pass (#3184)
_DEADLINE_SKIPPED = []


def pass_deadline_reached():
    """True once the pass is PASS_HARD_END seconds old. Checked cooperatively at phase, babysit row and scan row
    boundaries, so a worker start already begun always finishes. With no clock (tests, direct use) never true."""
    return _PASS_BEGAN is not None and time.time() - _PASS_BEGAN >= PASS_HARD_END


def deadline_hit(log_bits, bit):
    """True at the deadline, and logs `bit` once."""
    if not pass_deadline_reached():
        return False
    if bit not in log_bits:
        log_bits.append(bit)
    return True


def run_phase(name, fn, skipped, catch=False):
    """Run one phase of main(), or return `skipped` once the deadline passed and record the phase as skipped.
    With `catch`, an exception in the phase is logged and the phase returns `skipped`, so the pass goes on."""
    if pass_deadline_reached():
        _DEADLINE_SKIPPED.append(name)
        return skipped
    pass_phase(name)
    if not catch:
        return fn()
    try:
        return fn()
    except Exception as error:
        log_fleet_watch('phase %s failed: %r' % (name, error))
        return skipped


def pass_deadline_line():
    return 'pass deadline %ds: skipped %s' % (PASS_HARD_END, ','.join(_DEADLINE_SKIPPED)) if _DEADLINE_SKIPPED else ''


def start_fits_pass(cost, floor_wave=False):
    """True while elapsed + cost + START_TAIL fits PASS_HARD_END, so a start and the work after it end by the hard
    end (#1820). Without the tail, two starts of about 100 s ended passes at 252 and 258 s. Verifier and fixer
    starts skip START_FINISH_BY (#1838) but not this. When ``floor_wave`` is True (under ``min_active`` and no wave
    started yet this pass), allow the first parallel wave while elapsed + cost + START_TAIL fits PASS_KILL_LIMIT
    (280 s) using its real start cost (#3184). With no clock (tests, direct use) True."""
    if _PASS_BEGAN is None:
        return True
    elapsed = time.time() - _PASS_BEGAN
    if elapsed + cost + START_TAIL <= PASS_HARD_END:
        return True
    return bool(floor_wave and elapsed + cost + START_TAIL <= PASS_KILL_LIMIT)


def start_allowed(cost):
    """True while elapsed + cost fits START_FINISH_BY. Each start site calls it once, after it picks the agent
    and before it writes any state. with_coordinator_handle does not call it: a start a site let through runs."""
    if _PASS_BEGAN is None:
        return True
    return time.time() - _PASS_BEGAN + cost <= START_FINISH_BY


SHIP_PER_PASS = 3  # ship starts one pass makes; a ready PR past it is held for the next pass (#2524)
BUDGET_SKIP_ALERT = 3  # the same PR held for budget on this many passes in a row prints a `fill gap:` line (#2108)


def budget_skip(state, kind, repo, number, head):
    """Record a start held for budget on a PR head. Returns the passes in a row it was held (#2108)."""
    entry = state.setdefault('budget_skips', {}).setdefault(kind, {}).get('%s#%s' % (repo, number))
    count = entry['count'] + 1 if entry and entry.get('head') == head else 1
    state['budget_skips'][kind]['%s#%s' % (repo, number)] = {'head': head, 'count': count}
    return count


def budget_skip_clear(state, kind, repo, number):
    (state.get('budget_skips') or {}).get(kind, {}).pop('%s#%s' % (repo, number), None)


def budget_carried(state, kind, repo, number, head):
    """True when the last pass held this PR head for budget: it goes ahead of other starts now (#2108)."""
    entry = ((state.get('budget_skips') or {}).get(kind) or {}).get('%s#%s' % (repo, number))
    return bool(entry) and entry.get('head') == head


def budget_gap_line(kind, repo, number, count):
    reason = {'ship': 'ship_budget', 'verifier': 'start_deadline'}[kind]
    return 'fill gap: %s#%s held for %s on %d passes in a row, elon starts it by hand' % (repo, number, reason, count)


@contextlib.contextmanager
def coordinator_handle_env(config):
    """Hold ORCA_TERMINAL_HANDLE at the coordinator's handle when the run has none. Overlapping starts take it once
    around all of them, so no thread removes it while another is starting (#2702)."""
    handle = babysit_settings(config)[2]
    if not handle or os.environ.get('ORCA_TERMINAL_HANDLE'):
        yield
        return
    os.environ['ORCA_TERMINAL_HANDLE'] = handle
    try:
        yield
    finally:
        os.environ.pop('ORCA_TERMINAL_HANDLE', None)


def run_start_wave(start, commands):
    """Run the starts at the same time. Returns one (result, error) per command, in order, once all have ended (#2702).

    Daemon threads, and a join the SIGTERM handler can interrupt, so a killed pass still exits at once."""
    results = [None] * len(commands)

    def run_one(index):
        try:
            results[index] = (start(commands[index]), None)
        except BaseException as error:  # handed back to the main thread, which raises it
            results[index] = (None, error)

    if len(commands) == 1:
        run_one(0)
        return results
    threads = [threading.Thread(target=run_one, args=(index,), daemon=True) for index in range(len(commands))]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    return results


def with_coordinator_handle(config, start):
    """Wrap a worker start so worker-startup sees the coordinator's ORCA_TERMINAL_HANDLE.

    The scheduled run has no coordinator terminal in its environment, and worker-startup refuses with
    "need --from" without one (#1640, #1655). The command stays free of --from (#1204): hand it over as the env.

    After an Orca restart the coordinator has a new terminal and the old one is fenced. A consumer_fenced start reads
    the handle from run-show once per wrapper and, when it changed, retries that start once with it (#2817)."""
    refresh = {'lock': threading.Lock(), 'tried': False, 'handle': ''}

    def fresh_handle(stale):
        with refresh['lock']:
            if not refresh['tried']:
                refresh['tried'] = True
                refresh['handle'] = refreshed_coordinator_handle(config, stale)
            return refresh['handle']

    def start_with_handle(command):
        with coordinator_handle_env(config):
            began = time.time()
            try:
                stale = os.environ.get('ORCA_TERMINAL_HANDLE') or babysit_settings(config)[2]
                result = start(command)
                if result == 0 or 'consumer_fenced' not in (getattr(result, 'reason', '') or ''):
                    return result
                handle = fresh_handle(stale)
                if not handle or handle == stale:
                    return result
                os.environ['ORCA_TERMINAL_HANDLE'] = handle
                return start(command)
            finally:
                if _PASS is not None:
                    _PASS.starts.append(time.time() - began)
    return start_with_handle


def refreshed_coordinator_handle(config, stale):
    """The run's coordinator handle from run-show, written over the stale one in config, or '' when it cannot be read
    or is unchanged (#2817)."""
    run_id = babysit_settings(config)[1]
    if not run_id:
        return ''
    try:
        handle = coordinator_terminal_from_show(rpc('orchestration', 'run-show', '--id', run_id, '--full'), '')
    except (OrcaReadError, subprocess.SubprocessError, OSError, TypeError, ValueError, KeyError):
        return ''
    if not handle or handle == stale:
        return ''
    for key in ('issue_scan', 'babysit'):
        block = config.get(key)
        if isinstance(block, dict) and block.get('from_terminal'):
            block['from_terminal'] = handle
    runs = config_runs(config)
    if runs and isinstance(runs[0], dict):
        runs[0]['terminal'] = handle
    return handle


def babysit_cap(config):
    raw = (config.get('babysit') or {}).get('per_pass_cap', BABYSIT_PASS_CAP)
    try:
        cap = int(raw)
    except (TypeError, ValueError):
        cap = BABYSIT_PASS_CAP
    return cap if cap > 0 else 0


def babysit_dispatch_repos(config):
    """Repos that have a checkout root and a coordinator run to start from."""
    _startup, run_id, from_terminal, roots = babysit_settings(config)
    if not run_id or not from_terminal:
        return []
    ready = []
    for repo in babysit_repos(config):
        root = roots.get(repo)
        if isinstance(root, str) and root:
            ready.append(repo)
    return ready


def babysit_record(state, repo, number):
    return ((state.get('babysit') or {}).get(repo) or {}).get(str(number)) or {}


def babysit_mark(state, repo, number, head, action):
    state.setdefault('babysit', {}).setdefault(repo, {})[str(number)] = {
        'head': head,
        'action': action,
    }


STARTUP_FAIL_DETAILS = ('agent_readiness', 'dispatch_input', 'process_exited')
STARTUP_FAIL_RE = re.compile(r'terminal_exited|agent_not_in_foreground|agent_readiness|dispatch_input')


def startup_failure_text(text):
    return bool(STARTUP_FAIL_RE.search(str(text or '')))


def worker_startup_failed(worker):
    """True when a failed dispatch died while the agent was starting (readiness or the first input)."""
    w = worker or {}
    if worker_inventory_status(w) != 'failed':
        return False
    proj = w.get('projection') or {}
    stage = proj.get('stage')
    detail = stage.get('detail') if isinstance(stage, dict) else ''
    if not detail and isinstance(w.get('stage'), str):
        detail = w['stage']
    evidence = proj.get('evidence') if isinstance(proj.get('evidence'), dict) else {}
    err = ' '.join(str(v) for v in (w.get('lastError'), proj.get('lastError'), evidence.get('lastError')) if v)
    return detail in STARTUP_FAIL_DETAILS or startup_failure_text(err)


def enrich_failed_worker_show(worker, state, rpc_call):
    """Copy stage and lastError from worker-show onto a failed own or follow-up row that carries neither (#1270).

    Remote and concise worker-list rows hold only the failed status. The one worker-show answer is cached
    in state so later passes reapply it without another call. Rows that are not ours are left alone."""
    w = worker or {}
    did = w.get('dispatchId')
    if not isinstance(did, str) or not did or worker_inventory_status(w) != 'failed':
        return
    proj = w.get('projection') if isinstance(w.get('projection'), dict) else {}
    stage = proj.get('stage')
    if w.get('lastError') or proj.get('lastError') or (isinstance(stage, dict) and stage.get('detail')):
        return
    if did not in (state.get('own_dispatches') or {}) and not _followup_parent(w):
        return
    checked = state.setdefault('show_checked', {})
    if not isinstance(checked, dict):
        checked = {}
        state['show_checked'] = checked
    found = checked.get(did)
    if not isinstance(found, dict):
        try:
            shown = rpc_call('orchestration', 'worker-show', '--dispatch', did)
        except SEND_ERRORS:
            return
        if isinstance(shown, dict) and isinstance(shown.get('worker'), dict):
            shown = shown['worker']
        if not isinstance(shown, dict):
            shown = {}
        shown_stage = shown.get('stage')
        if isinstance(shown_stage, dict):
            shown_stage = shown_stage.get('detail')
        found = {'stage': str(shown_stage or ''), 'lastError': str(shown.get('lastError') or '')}
        checked[did] = found
    if found.get('lastError'):
        w['lastError'] = found['lastError']
    if found.get('stage'):
        w['stage'] = found['stage']


def startup_retry_taken(state, key):
    """Claim the one startup retry for this park key. False when it was already used (#1221)."""
    bucket = state.setdefault('startup_retried', {})
    if not isinstance(bucket, dict):
        bucket = {}
        state['startup_retried'] = bucket
    if bucket.get(key):
        return False
    bucket[key] = True
    return True


def _verifier_row_dead(worker):
    """True when the dispatch ended or its agent is gone without succeeding."""
    kind = worker_settled_kind(worker)
    if kind:
        return kind != 'succeeded'
    status = worker_inventory_status(worker)
    if status in ('failed', 'stopped', 'cancelled', 'abandoned') or worker.get(GONE_REMOTE_KEY):
        return True
    return status != 'completed' and worker_liveness_verdict(worker) == 'exited'


def _verifier_dispatch_active(state, by_id, repo, number, head):
    """True when another recorded verifier dispatch for this PR head is still live or queued in the worker list."""
    for did, row in (state.get('own_dispatches') or {}).items():
        if not isinstance(row, dict) or row.get('startup_handled') or row.get('parked'):
            continue
        if (row.get('repo'), row.get('pr'), row.get('head')) != (repo, number, head):
            continue
        if _PASS is not None and did in _PASS.restarted_dispatches:
            return True
        worker = by_id.get(did)
        if worker is not None and not _verifier_row_dead(worker) and worker_settled_kind(worker) != 'succeeded':
            return True
    return False


def dead_verifier(state, workers, repo, number, head):
    """(dispatch id, worker row or None) of the verifier recorded for this head that was stopped, failed or
    is gone from the list, else ('', None). The caller checks that no Verdict is posted.

    An empty list proves nothing (the Orca read may have failed), so nothing in it counts as gone. A dispatch
    the stall pass restarted, still owes a restart or parked is its business. A done hold keeps the dispatch
    unreleased (#1849), except after a startup failure, where no worker_done is in play."""
    by_id = {w.get('dispatchId'): w for w in workers or []}
    if _verifier_dispatch_active(state, by_id, repo, number, head):
        return '', None
    for did, row in (state.get('own_dispatches') or {}).items():
        if not isinstance(row, dict) or row.get('startup_handled') or row.get('restarted') or row.get('parked'):
            continue
        if _dispatch_is_pending(state.get('stall_pending_start') or {}, did):
            continue
        if (row.get('repo'), row.get('pr'), row.get('head')) != (repo, number, head):
            continue
        if _retry_recorded(state, did):
            continue
        worker = by_id.get(did)
        if release_held(state, did) and not worker_startup_failed(worker):
            continue
        if by_id and (worker is None or _verifier_row_dead(worker)):
            return did, worker
    return '', None


def _projection_agent_model(worker):
    proj = worker.get('projection') or {}
    provider = proj.get('provider') if isinstance(proj, dict) else None
    if isinstance(provider, dict):
        agent = provider.get('id') or provider.get('name')
        model = provider.get('model')
        if agent and model:
            return str(agent), str(model)
    agent = worker.get('agent')
    model = worker.get('model')
    if agent and model:
        return str(agent), str(model)
    return None


def _launch_record_pair(dispatch_id):
    if not isinstance(dispatch_id, str) or not re.fullmatch(r'[A-Za-z0-9_-]+', dispatch_id):
        return None
    state_dir = os.environ.get('WORKER_STARTUP_STATE') or os.path.expanduser(
        os.path.join('~', '.local', 'state', 'worker-startup')
    )
    path = Path(state_dir) / 'launches' / ('%s.json' % dispatch_id)
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    agent, model = data.get('agent'), data.get('model')
    if isinstance(agent, str) and agent and isinstance(model, str) and model:
        return agent, model
    return None


def _worker_is_verifier(worker):
    proj = worker.get('projection') or {}
    role = proj.get('role') if isinstance(proj, dict) else ''
    if not role:
        role = worker.get('role') or ''
    return str(role).lower() in ('qa', 'qa-sdet', 'reviewer', 'verifier')


_VERIFY_TITLE_RE = re.compile(r'^qa-sdet\b.*?\bverify\b(.*)$', re.I)
_NEW_VERIFY_TITLE_RE = re.compile(r'^#(\d+)\|qa-sdet(?:\|(.*))?$')
_TITLE_PR_RE = re.compile(r'#(\d+)|\bPRs?\s+#?(\d+)', re.I)
_VERIFY_WORKTREE_RE = re.compile(r'^(?:verify|vd|v)-?(\d+)(?:-[a-z0-9]+)?$')
_VERIFIER_TITLE_KEYS = ('_task_title', 'task_title', 'display_name', 'title', 'name')
_SPEC_VERIFY_ROLE_RE = re.compile(r'(?:^Worker role:\s*qa-sdet\b|^##\s*Role\s*\n+qa-sdet\b)', re.I | re.M)
_SPEC_VERIFY_PR_RE = re.compile(r'\bverify\s+(?:PRs?\s+)?(?:[\w.-]+/[\w.-]+)?#?(\d{1,6})\b|\bRefs\s+[\w.-]+/[\w.-]+#(\d{1,6})\b', re.I)


_BARE_NUMBER_RE = re.compile(r'(?<![\w/#.-])(\d{1,6})[a-z]?(?![\w.-])')


def _title_prs(text):
    """PR numbers in a title segment: "#7", "PR 7", and bare numbers such as "verify 1263" or "verify 11321b" (#1271, #2132)."""
    prs = [int(a or b) for a, b in _TITLE_PR_RE.findall(text)]
    prs += [int(n) for n in _BARE_NUMBER_RE.findall(text)]
    return list(dict.fromkeys(prs))


def _verifier_text_prs(text):
    new_form = _NEW_VERIFY_TITLE_RE.match(text)
    if new_form:
        if (new_form.group(2) or '').strip() == 'standing':
            return []
        return list(dict.fromkeys([int(new_form.group(1))] + _title_prs(new_form.group(2) or '')))
    match = _VERIFY_TITLE_RE.match(text)
    if not match:
        return []
    return _title_prs(match.group(1))


def _verifier_spec_prs(worker):
    spec = str((worker or {}).get('_task_spec') or '')
    if not spec or not (_worker_titled_verifier(worker) or _SPEC_VERIFY_ROLE_RE.search(spec)):
        return []
    return list(dict.fromkeys(int(a or b) for a, b in _SPEC_VERIFY_PR_RE.findall(spec)))


def _launch_record_worktree(dispatch_id):
    """Worktree path that worker-startup.sh recorded for a dispatch, else ''."""
    if not isinstance(dispatch_id, str) or not re.fullmatch(r'[A-Za-z0-9_-]+', dispatch_id):
        return ''
    state_dir = os.environ.get('WORKER_STARTUP_STATE') or os.path.expanduser(
        os.path.join('~', '.local', 'state', 'worker-startup')
    )
    try:
        data = json.loads((Path(state_dir) / 'launches' / ('%s.json' % dispatch_id)).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return ''
    value = data.get('worktree') if isinstance(data, dict) else ''
    return value if isinstance(value, str) else ''


def _verifier_worktree_pr(worker):
    """PR number from a verifier worktree basename (verify-7, v7, verify-7-b), else None."""
    selector = worker_worktree_selector(worker)
    host_ws = (worker or {}).get('_host_workspace')
    for raw in (worker_checkout_path(worker), selector.split('::', 1)[-1] if isinstance(selector, str) else '',
                host_ws.split('::', 1)[-1] if isinstance(host_ws, str) else '',
                _launch_record_worktree(worker.get('dispatchId'))):
        base = os.path.basename(str(raw or '').rstrip('/'))
        found = _VERIFY_WORKTREE_RE.match(base)
        if found:
            return int(found.group(1))
    return None


def verifier_title_prs(worker):
    """PR numbers a verifier worker is on, from its task title ("qa-sdet - verify PR #7", "qa-sdet verify o/r#7",
    a batch "qa-sdet - verify PRs #7, #8 and o/r#9" or "#4|qa-sdet|verify PR 7", which names the issue and the PR),
    its task spec, or its worktree basename (verify-7, v7, verify-7-b), else an empty list.

    Real worker-list rows carry no role, PR number or branch, only a taskId; fetch_workers joins the task title.
    """
    prs = []
    for key in _VERIFIER_TITLE_KEYS:
        prs += _verifier_text_prs(str(worker.get(key) or '').strip())
    prs += _verifier_spec_prs(worker)
    from_tree = _verifier_worktree_pr(worker)
    if from_tree is not None:
        prs.append(from_tree)
    return list(dict.fromkeys(prs))


def _worker_titled_verifier(worker):
    if _worker_is_verifier(worker):
        return True
    for key in _VERIFIER_TITLE_KEYS:
        text = str(worker.get(key) or '').strip()
        if re.match(r'^(?:#\d+\|)?qa-sdet\b', text):
            return True
    if _SPEC_VERIFY_ROLE_RE.search(str((worker or {}).get('_task_spec') or '')):
        return True
    return False


def live_verifier_worker(pr, workers, state=None, repo=None):
    """The live verifier worker on this PR, hand dispatched or not, else None."""
    number = pr.get('number')
    head = pr.get('headRefName')
    head_oid = pr.get('headRefOid')
    for rec in ((state or {}).get('standing_verifiers') or {}).values():
        if isinstance(rec, dict) and number is not None and rec.get('current_pr') == number \
                and (repo is None or rec.get('repo') == repo):
            worker = _standing_worker(rec, workers)
            if worker is not None and worker_row_is_live(worker):
                return worker
    own = (state or {}).get('own_dispatches') or {}
    for worker in workers or []:
        if not isinstance(worker, dict) or not worker_row_is_live(worker):
            continue
        rec = own.get(worker.get('dispatchId')) if isinstance(own, dict) else None
        if (isinstance(rec, dict) and rec.get('kind') == 'verifier' and number is not None
                and rec.get('pr') == number and (repo is None or rec.get('repo') == repo)
                and (not head_oid or not rec.get('head') or rec.get('head') == head_oid)):
            return worker
        if number is not None and number in verifier_title_prs(worker):
            return worker
        if not _worker_titled_verifier(worker):
            continue
        if number is not None and worker_pr_number(worker) == number:
            return worker
        if head and worker_branch_name(worker) == head:
            return worker
    return None


def live_verifier_for_pr(pr, workers, state=None, repo=None):
    """True when a live verifier worker, hand dispatched or not, is already on this PR."""
    return live_verifier_worker(pr, workers, state, repo) is not None


IDLE_SEAT_QUIET_SECONDS = 20 * 60
IDLE_SEAT_GRACE_SECONDS = 15 * 60
IDLE_SEAT_STOP_QUIET_SECONDS = 5 * 60
IDLE_SEAT_TEXT = 'fleet-watch: you look idle. Read your inbox (orca orchestration check), finish, then send worker_done.'


def _idle_seat_ref(worker, repo_of, ref_state):
    """('owner/repo#n', closed) for the worker's PR, else its issue; closed is False when unknown."""
    number = worker_pr_number(worker) or _worker_issue_number(worker)
    try:
        repo = repo_of(worker)
    except SEND_ERRORS:
        repo = None
    if not repo or not number:
        return '', False
    try:
        closed = ref_state(repo, number) == 'CLOSED'
    except SEND_ERRORS:
        closed = False
    return '%s#%d' % (repo, number), closed


def idle_seat_pass(config, state, now, workers, term_times, messages, rpc_call, ref_state=None, repo_of=None):
    """Wake a worker idle at its prompt once, then free its seat when its work is closed (#1905).

    A worker whose output is quiet IDLE_SEAT_QUIET_SECONDS while its issue or PR is closed, or while a message
    to it is unread, gets one wake line. After IDLE_SEAT_GRACE_SECONDS, if the work is still closed and the
    output is quiet IDLE_SEAT_STOP_QUIET_SECONDS, it is stopped and released; otherwise elon hears it once and
    it is never stopped. Verifiers wait for their next PR and are left alone. Returns (notices, log_bits)."""
    ref_state = ref_state or fetch_ref_state
    repo_of = repo_of or (lambda w: repo_for_worker(w, config))
    notices, bits = [], []
    book = state.setdefault('idle_seat', {})
    live = {w.get('dispatchId'): w for w in workers or []
            if isinstance(w, dict) and w.get('dispatchId') and worker_row_is_live(w)}
    for did in list(book):
        if did not in live:
            book.pop(did, None)
    unread = set()
    for m in messages or []:
        if isinstance(m, dict) and not m.get('read') and not m.get('handled') and isinstance(m.get('to'), str):
            unread.add(m['to'])
    for did, w in live.items():
        if _worker_titled_verifier(w) or worker_liveness_verdict(w) == 'live':
            continue
        rec = book.get(did)
        if rec and rec.get('stopped'):
            continue
        handle = worker_terminal_handle(w)
        last = _normalize_terminal_time_ms((term_times or {}).get(handle)) if handle else None
        if last is None:
            continue
        quiet = now - last
        env = remote_environment(w) if worker_is_remote(w, config) else ''
        if rec is None:
            if quiet < IDLE_SEAT_QUIET_SECONDS:
                continue
            ref, closed = _idle_seat_ref(w, repo_of, ref_state)
            if not closed and handle not in unread:
                continue
            on_host = ('--environment', env) if env else ()
            try:
                rpc_call('terminal', 'send', *on_host, '--terminal', handle, '--text', IDLE_SEAT_TEXT, '--enter')
            except SEND_ERRORS as error:
                log_send_failed(handle, error)
                bits.append('idle_wake_fail=%s' % did)
                continue
            book[did] = {'woke_at': now, 'closed': closed}
            bits.append('idle_wake=%s' % did)
            continue
        woke = float(rec.get('woke_at') or now)
        # Output well after the wake line, and recent: back at work, so it fills a seat again.
        rec['busy'] = last > woke + 60 and quiet < IDLE_SEAT_STOP_QUIET_SECONDS
        if rec['busy'] or rec.get('reported') or now - woke < IDLE_SEAT_GRACE_SECONDS:
            continue
        ref, closed = _idle_seat_ref(w, repo_of, ref_state)
        if closed:
            if quiet < IDLE_SEAT_STOP_QUIET_SECONDS:
                continue
            code = stop_and_release_stalled(rpc_call, w, did, env)
            if code:
                bits.append('idle_stop_fail=%s:%s' % (did, code))
                continue
            rec['stopped'] = True
            bits.append('idle_stop=%s' % did)
            notices.append('worker %s stopped: idle at its prompt after a wake and %s is closed, so its seat is free' % (did, ref))
            continue
        rec['reported'] = True
        bits.append('idle_report=%s' % did)
        notices.append('worker %s idle at its prompt after a wake, %s still open: not stopped, check its inbox' % (did, ref or 'its work'))
    return notices, bits


UNREAD_NUDGE_IDLE_SECONDS = 300
UNREAD_NUDGE_REPEAT_SECONDS = 300
UNREAD_NUDGE_MAX = 2
UNREAD_NUDGE_TEXT = 'You have an unread orchestration message: run orca orchestration check'


def unread_nudge_pass(state, now, workers, term_times, messages, rpc_call):
    """Type a short nudge into an idle worker that has an unread message addressed to it.

    orchestration send only queues; an idle worker never sees it. Each message is nudged at most
    twice, 5 minutes apart. A terminal that is not writable is logged and not retried.
    """
    log_bits = []
    bucket = state.setdefault('unread_nudge', {})
    unread = {}
    for m in messages:
        if not isinstance(m, dict) or m.get('read') or m.get('handled') or not m.get('id'):
            continue
        to = m.get('to')
        if isinstance(to, str) and to:
            unread.setdefault(to, []).append(m['id'])
    live_ids = {i for ids in unread.values() for i in ids}
    for mid in list(bucket):
        if mid not in live_ids:
            bucket.pop(mid, None)
    for w in workers:
        if not holds_pass_terminal(w) or worker_liveness_verdict(w) == 'live':
            continue
        handle, last = worker_output_clock(w, term_times, state)
        ids = unread.get(handle)
        if not ids:
            continue
        # A handle its own host listed is only writable there.
        on_host = _env_args(w.get('_host') or '') if w.get('_host_terminal') else ()
        for mid in ids:
            row = bucket.get(mid) or {'count': 0, 'at': 0}
            if row['count'] >= UNREAD_NUDGE_MAX:
                continue
            if row['count'] == 0:
                if last is None or now - last < UNREAD_NUDGE_IDLE_SECONDS:
                    break
            elif now - row['at'] < UNREAD_NUDGE_REPEAT_SECONDS:
                continue
            try:
                rpc_call('terminal', 'send', '--terminal', handle, '--text', UNREAD_NUDGE_TEXT, '--enter', *on_host)
            except SEND_ERRORS as error:
                if 'terminal_not_writable' in str(error) or 'terminal_not_writable' in str(orchestration_failure_log_code(error)):
                    bucket[mid] = {'count': UNREAD_NUDGE_MAX, 'at': now}
                    log_bits.append('nudge_not_writable=%s' % handle)
                else:
                    log_send_failed(handle, error)
                break
            bucket[mid] = {'count': row['count'] + 1, 'at': now}
            note_remote_typing(state, w, now)
            log_bits.append('nudged=%s' % handle)
            break
    return log_bits


def verifier_idle_seconds(worker, term_times, now):
    handle = worker_terminal_handle(worker)
    if not handle or not term_times:
        return 0
    last = _normalize_terminal_time_ms(term_times.get(handle))
    if last is None:
        return 0
    return max(0, now - last)


def _verifier_head_bucket(state, repo):
    return state.setdefault('verifier_head', {}).setdefault(repo, {})


def release_closed_verifier(pr, workers, state, repo, release):
    """Release a live verifier on a merged or closed pull request. True when released."""
    worker = live_verifier_worker(pr, workers)
    if worker is None or release_held(state, worker.get('dispatchId')):
        return False
    release(worker)
    _verifier_head_bucket(state, repo).pop(str(pr.get('number')), None)
    return True


def release_idle_rework_verifier(pr, workers, state, repo, now, term_times, release):
    """Release a verifier that has waited out a rework for an hour. True when released."""
    worker = live_verifier_worker(pr, workers)
    if worker is None or not rework_needed_at_head(pr) or release_held(state, worker.get('dispatchId')):
        return False
    if verifier_idle_seconds(worker, term_times, now) < VERIFIER_REWORK_IDLE_SECONDS:
        return False
    release(worker)
    _verifier_head_bucket(state, repo).pop(str(pr.get('number')), None)
    return True


def route_rework_head(pr, workers, state, repo, now, term_times, release, notify):
    """Send a new green head to the live verifier, or release that verifier after an hour idle.

    Returns 'sticky', 'released', 'live', or 'none'.
    """
    worker = live_verifier_worker(pr, workers)
    if worker is None:
        return 'none'
    number = pr.get('number')
    head = pr.get('headRefOid') or ''
    bucket = _verifier_head_bucket(state, repo)
    tracked = bucket.get(str(number)) or ''
    idle = verifier_idle_seconds(worker, term_times, now)
    if tracked and tracked != head:
        if idle >= VERIFIER_REWORK_IDLE_SECONDS:
            if release_held(state, worker.get('dispatchId')):
                return 'live'
            release(worker)
            bucket.pop(str(number), None)
            return 'released'
        mail_worker(
            notify, worker,
            'Rework head %s is on %s#%s. Check only the prior FAIL items and git diff %s..%s (the diff since the last verified head).'
            % (head, repo, number, tracked, head),
        )
        bucket[str(number)] = head
        return 'sticky'
    if not tracked:
        bucket[str(number)] = head
        return 'recorded'
    return 'live'


def builder_pair_from_body(pr):
    """Builder agent and model from the last Builder line of the PR body, else None."""
    found = None
    for line in (pr.get('body') or '').splitlines():
        match = _BUILDER_LINE_RE.match(line.strip()) or _BUILDER_SLASH_RE.match(line.strip())
        if match:
            found = (_AGENT_ALIASES.get(match.group(1).lower(), match.group(1)), match.group(2))
    return found


def builder_pair(pr, workers=None):
    """Builder agent and model from the PR body, else the dispatch that owns the PR (#1940)."""
    found = builder_pair_from_body(pr)
    if found:
        return found
    number = pr.get('number')
    branch = pr.get('headRefName') or ''
    matches = []
    for worker in workers or []:
        if not isinstance(worker, dict):
            continue
        if number is not None and worker_pr_number(worker) == number:
            matches.append(worker)
        elif branch and worker_branch_name(worker) == branch:
            matches.append(worker)
    matches.sort(key=_worker_is_verifier)
    for worker in matches:
        pair = _projection_agent_model(worker)
        if pair:
            return pair
        pair = _launch_record_pair(worker.get('dispatchId') or worker.get('dispatch_id'))
        if pair:
            return pair
    return None


def _usage_gate_argv():
    cli = os.environ.get('USAGE_GATE_CLI') or str(Path(__file__).with_name('usage-gate.py'))
    if cli.endswith('.py'):
        return [sys.executable, cli]
    return [cli]


def pick_role(role, run=subprocess.run, avoid_family=None, tier=None, avoid_provider=None, sensitive=False, no_ui=False, host=None, skip_model=None):
    command = _usage_gate_argv() + ['pick', '--role', role, '--json', '--auto']
    if avoid_family:
        command += ['--avoid-family', avoid_family]
    if avoid_provider:
        command += ['--avoid-provider', avoid_provider]
    if tier:
        command += ['--tier', tier]
    if sensitive:
        command += ['--sensitive']
    if no_ui:
        command += ['--no-ui']
    if host:
        command += ['--host', host]
    if skip_model:
        command += ['--skip-model', skip_model]
    USAGE_GATE_CALLS[0] += 1
    try:
        proc = run(command, capture_output=True, text=True, timeout=60, check=False)
    except (subprocess.SubprocessError, OSError):
        return None
    try:
        data = json.loads(proc.stdout or '')
    except json.JSONDecodeError:
        return None
    if not isinstance(data, dict):
        return None
    rc = getattr(proc, 'returncode', 0)
    if rc != 0:
        data = dict(data, _returncode=rc)
        if data.get('selected'):
            data = dict(data, selected=None)
    if not data.get('selected'):
        for candidate in data.get('candidates') or []:
            if isinstance(candidate, dict) and candidate.get('verdict') in ('blocked', 'unknown'):
                headroom = candidate.get('headroom')
                record_gate_refusal(candidate.get('provider'), candidate['verdict'], candidate.get('reason'),
                                    candidate.get('reading_age_min'),
                                    candidate.get('last_headroom') if headroom is None else headroom)
    return data


def _remote_fleet_hosts(config):
    """Configured remote fleet hosts in placement order, excluding local_host and this machine."""
    if not isinstance(config, dict):
        return []
    local = str(config.get('local_host') or '').strip().lower()
    this_host = socket.gethostname().split('.')[0].lower()
    try:
        placement = _sibling('worker_placement', 'worker-placement.py')
        ordered = placement.placement_order(config)
    except Exception:
        host_caps = config.get('host_caps') or {}
        ordered = list(host_caps.keys()) if isinstance(host_caps, dict) else []
    seen = set()
    out = []
    for raw in ordered:
        if not isinstance(raw, str) or not raw.strip():
            continue
        name = raw.strip()
        key = name.lower()
        if key in ('', 'local', local, this_host) or key in seen:
            continue
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', name):
            continue
        seen.add(key)
        out.append(name)
    return out


def _candidate_headroom(picked, agent, model):
    if not isinstance(picked, dict):
        return None
    for item in [picked.get('selected'), *(picked.get('candidates') or ())]:
        if not isinstance(item, dict):
            continue
        prov = item.get('provider') or item.get('agent')
        if prov == agent and item.get('model') == model:
            hr = item.get('headroom')
            if not isinstance(hr, bool) and isinstance(hr, (int, float)) and math.isfinite(float(hr)):
                return float(hr)
    return None


def find_remote_agy_verifier(config, role, avoid_family, avoid_provider, no_ui, avoid, avoid_providers, pick_fn):
    """Find a remote fleet host with verifier headroom (before same-family fallback).

    Returns (agent, model, tag, picked, remote_host) or None.
    """
    remotes = _remote_fleet_hosts(config)
    if not remotes:
        return None
    try:
        agy_usable = _sibling('agy_signin_for_watch', 'agy-signin.py').usable
    except Exception:
        agy_usable = lambda _agent, _host, _cfg=None: True  # noqa: E731
    options = []
    for idx, rhost in enumerate(remotes):
        try:
            remote_picked = pick_fn(
                role,
                avoid_family=avoid_family,
                avoid_provider=avoid_provider,
                no_ui=no_ui,
                host=rhost,
            )
        except TypeError:
            return None
        chosen = choose_pick(remote_picked, avoid=avoid, avoid_providers=avoid_providers)
        if not chosen:
            continue
        agent, model, tag = chosen
        if tag == 'same-family-different-model' or agent in ('grok', 'cursor'):
            continue
        if agent == 'antigravity' and not agy_usable('antigravity', rhost, config):
            continue
        hr = _candidate_headroom(remote_picked, agent, model)
        if hr is not None and hr <= 0:
            continue
        rank = (
            0 if agent == 'claude' else 1,
            0 if hr is not None else 1,
            -(hr if hr is not None else 0.0),
            idx,
        )
        options.append((rank, agent, model, tag, remote_picked, rhost))
    if not options:
        return None
    _rank, agent, model, tag, remote_picked, rhost = min(options, key=lambda item: item[0])
    return agent, model, tag, remote_picked, rhost


def _exact_pair(agent, model, avoid):
    if not avoid:
        return False
    return agent.lower() == avoid[0].lower() and model.lower() == avoid[1].lower()


def _avoid_family(pair):
    if not pair:
        return None
    family = _sibling('usage_gate_family', 'usage-gate.py').model_family(pair[0], pair[1])
    return family if family in _AVOID_FAMILIES else None


def _builder_claude_model(model, avoid):
    """True when model is the builder's Claude model by name (claude-fable-5-2 is fable), from usage-gate.py's matcher."""
    if not avoid:
        return False
    return _sibling('usage_gate_family', 'usage-gate.py').same_claude_model(model, avoid[1])


def _same_agent_model(agent, model, avoid):
    """True for the builder pair, or for the same model family from the shared map."""
    if not avoid:
        return False
    if _exact_pair(agent, model, avoid):
        return True
    gate = _sibling('usage_gate_family', 'usage-gate.py')
    left = gate.model_family(agent, model)
    right = gate.model_family(avoid[0], avoid[1])
    return bool(left and right and left == right)


def choose_pick(data, avoid=None, avoid_providers=()):
    """First eligible pick. Same family is skipped unless it is the quota fallback, and the exact pair never wins.

    avoid_providers excludes providers already refused on this PR or issue (for example Grok).
    Returns (agent, model, tag). tag is same-family-different-model or ''.
    """
    if not isinstance(data, dict):
        return None
    skipped = {p.lower() for p in (avoid_providers or ()) if isinstance(p, str) and p}
    ordered = []
    selected = data.get('selected')
    if isinstance(selected, dict):
        ordered.append(selected)
    for candidate in data.get('candidates') or []:
        if isinstance(candidate, dict) and candidate not in ordered:
            ordered.append(candidate)
    fallback = None
    claude_allowed = False
    for candidate in ordered:
        agent = candidate.get('provider') or candidate.get('agent')
        model = candidate.get('model')
        if not isinstance(agent, str) or not agent or not isinstance(model, str) or not model:
            continue
        if agent.lower() in skipped:
            continue
        if agent.lower() == 'claude' and candidate.get('verdict') == 'allowed':
            claude_allowed = True
        if _exact_pair(agent, model, avoid) or (agent.lower() == 'claude' and _builder_claude_model(model, avoid)):
            continue
        if candidate.get('same_family_fallback'):
            if fallback is None:
                fallback = (agent, model)
            continue
        if candidate.get('eligible') is False:
            continue
        if _same_agent_model(agent, model, avoid):
            continue
        return agent, model, ''
    if fallback:
        return fallback[0], fallback[1], 'same-family-different-model'
    if skipped and claude_allowed and _avoid_family(avoid) == 'claude' and 'claude' not in skipped:
        for model in ('fable', 'opus', 'sonnet'):
            if not _builder_claude_model(model, avoid):
                return 'claude', model, 'same-family-different-model'
    return None


def pick_failure_reason(data, avoid=None):
    """Why choose_pick returned nothing. The pick_fail line carries this text."""
    if not isinstance(data, dict):
        return 'no-pick'
    rows = []
    selected = data.get('selected')
    if isinstance(selected, dict):
        rows.append(selected)
    for candidate in data.get('candidates') or []:
        if isinstance(candidate, dict) and candidate not in rows:
            rows.append(candidate)
    builder = False
    for candidate in rows:
        agent = candidate.get('provider') or candidate.get('agent')
        model = candidate.get('model')
        if isinstance(agent, str) and isinstance(model, str) and _same_agent_model(agent, model, avoid):
            builder = True
            continue
        reason = candidate.get('reason')
        if isinstance(reason, str) and reason.strip():
            return one_line_reason(reason)
    if builder:
        return 'builder'
    return 'no-pick'


def pr_open_now(repo, number, fetch):
    """'OPEN' when a fresh read of the open list still has this PR, 'closed' when it does not, '' when the read fails."""
    rows = fetch(repo)
    if rows is None:
        return ''
    for row in rows:
        if isinstance(row, dict) and row.get('number') == number and pr_open_for_dispatch(row):
            return 'OPEN'
    return 'closed'


def pr_open_for_dispatch(pr_row):
    """An open pull request with no merge or close time. Merged and closed rows are not dispatched."""
    if not isinstance(pr_row, dict):
        return False
    if str(pr_row.get('state') or '').upper() != 'OPEN':
        return False
    if pr_row.get('mergedAt') or pr_row.get('closedAt'):
        return False
    return True


def _babysit_closed(pr_row):
    if not isinstance(pr_row, dict):
        return False
    state_name = str(pr_row.get('state') or '').upper()
    return state_name in ('MERGED', 'CLOSED') or bool(pr_row.get('mergedAt') or pr_row.get('closedAt'))


def live_verifier_claims(workers):
    """PR numbers and branch names that live verifier workers name, the keys live_verifier_worker matches on."""
    numbers, branches = set(), set()
    for worker in workers or []:
        if not isinstance(worker, dict) or not worker_row_is_live(worker):
            continue
        numbers.update(verifier_title_prs(worker))
        if _worker_titled_verifier(worker):
            if worker_pr_number(worker) is not None:
                numbers.add(worker_pr_number(worker))
            if worker_branch_name(worker):
                branches.add(worker_branch_name(worker))
    return numbers, branches


UNKNOWN_BUILDER_REFUSALS = 3  # refusals on one head before one notice and a skip until the head changes (#1841)


def _unknown_builder_book(state, repo):
    return state.setdefault('babysit_unknown_builder', {}).setdefault(repo, {})


def unknown_builder_refused(state, repo, number, head):
    """Count one unknown builder refusal on this head. True on the refusal that parks it, once per head."""
    book = _unknown_builder_book(state, repo)
    entry = book.get(str(number))
    if not isinstance(entry, dict) or entry.get('head') != head:
        entry = book[str(number)] = {'head': head, 'refusals': 0}
    entry['refusals'] = int(entry.get('refusals') or 0) + 1
    return entry['refusals'] == UNKNOWN_BUILDER_REFUSALS


def unknown_builder_parked(state, repo, number, head):
    entry = ((state.get('babysit_unknown_builder') or {}).get(repo) or {}).get(str(number))
    return isinstance(entry, dict) and entry.get('head') == head \
        and int(entry.get('refusals') or 0) >= UNKNOWN_BUILDER_REFUSALS


def unknown_builder_clear(state, repo, number):
    ((state.get('babysit_unknown_builder') or {}).get(repo) or {}).pop(str(number), None)


def unknown_builder_prune(state, repo, open_numbers):
    """Drop records for PRs that are no longer open."""
    book = (state.get('babysit_unknown_builder') or {}).get(repo)
    if not isinstance(book, dict):
        return
    keep = {str(n) for n in open_numbers}
    for key in [k for k in book if k not in keep]:
        book.pop(key)


def _babysit_line(repo, number, head, action, detail=''):
    text = 'babysit %s#%s head=%s action=%s' % (repo, number, head, action)
    if detail:
        text += ' ' + detail
    return text


def pr_touches_no_package(pr_row, root):
    """True when the PR has changed files and none sits in a folder with a package.json."""
    paths = pr_file_paths(pr_row)
    if not paths:
        return False
    for path in paths:
        folder = Path(path).parent
        while True:
            if (Path(root) / folder / 'package.json').is_file():
                return False
            if folder == folder.parent:
                break
            folder = folder.parent
    return True


def pr_touches_ios(pr_row):
    """True when any changed file sits under ios/ (#2139): its verifier needs a booted simulator."""
    return any(path.startswith('ios/') for path in pr_file_paths(pr_row))


def pr_touches_android(pr_row):
    """True when any changed file sits under android/ (#2512): its verifier needs an Android device or emulator."""
    return any(path.startswith('android/') for path in pr_file_paths(pr_row))


_APP_DIR_RE = re.compile(r'(?:^|/)src/app/')
# Translation files under src/app/i18n/ are not a UI surface (#2504). A sibling .tsx still is.
_APP_I18N_RE = re.compile(r'(?:^|/)src/app/i18n(?:/|$)')
# ship.sh's closing reference (its secops check): #N, owner/repo#N or the issue URL.
_ANY_CLOSING_REF = re.compile(
    r'(?i)(?:^|[^A-Za-z0-9_])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):? +'
    r'(?:https://github\.com/(?P<url>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/issues/|(?P<slug>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#)'
    r'(?P<number>[0-9]+)')


def closing_issue_refs(repo, body):
    """Sorted (repo, number) for each closing reference in a PR body, as ship.sh reads them."""
    return sorted({(m.group('url') or m.group('slug') or repo, int(m.group('number')))
                   for m in _ANY_CLOSING_REF.finditer(body or '')})


# Secops lane (#2449). ship.sh asks for a secops-finops Verdict on a money path or a "Secops: required" line; the same
# definitions start that verifier next to the qa one.
_MONEY_PATHS_FILE = Path(__file__).with_name('lib') / 'money-paths.sh'
_MONEY_PATTERN_RE = re.compile(r"^REVIEW_MODEL_MONEY='([^']+)'", re.M)
_SECOPS_LINE_RE = re.compile(r'^Secops: required$', re.M)  # ship.sh: grep -x 'Secops: required', case and spaces exact
# ship.sh's secops Verdict first line, field for field: every field is mandatory, role last.
_SECOPS_VERDICT_RE = re.compile(
    r'Verdict: (?P<result>PASS\+NOTES|PASS|FAIL) head=(?P<head>[0-9a-f]{40}) verifier=(?P<verifier>[a-zA-Z0-9_-]+) '
    r'author=(?P<author>[a-zA-Z0-9_-]+) agent=[A-Za-z0-9._-]+ model=[A-Za-z0-9._:-]+ role=secops-finops')
SECOPS_ROLE = 'secops-finops'
SECOPS_REARM_SECONDS = 15 * 60  # a started secops verifier with no Verdict and no live worker is started again after this


def money_path_regex():
    """ship.sh's money path pattern, read from the one file both scripts source. None when it cannot be read."""
    try:
        found = _MONEY_PATTERN_RE.search(_MONEY_PATHS_FILE.read_text(encoding='utf-8'))
        return re.compile(found.group(1), re.I) if found else None
    except (OSError, UnicodeDecodeError, re.error):
        return None


def _secops_line(text):
    return bool(_SECOPS_LINE_RE.search((text or '').replace('\r', '')))


def secops_required_reason(repo, pr_row, issue_fetch=None):
    """Why this PR needs a secops-finops Verdict ('' when it does not, None when a linked issue cannot be read).

    A changed path on the money pattern (a renamed file's old name too), or a "Secops: required" line in a closing issue
    body. The PR body alone does not count: ship.sh does not read it."""
    pattern = money_path_regex()
    if pattern is None:
        # Fail closed and loud: ship.sh still gates the PR, so a missed start would only stall it.
        log_fleet_watch('secops: cannot read the money path pattern from %s, starting secops-finops for %s#%s'
                        % (_MONEY_PATHS_FILE, repo, pr_row.get('number')))
        return 'money path definition unreadable'
    for item in pr_row.get('files') or []:
        names = [item] if isinstance(item, str) else [
            item.get(key) for key in ('path', 'filename', 'previous_filename', 'previousPath')] if isinstance(item, dict) else []
        for path in names:
            if isinstance(path, str) and pattern.search(path):
                return 'money path %s' % path
    unread = False
    for issue_repo, number in closing_issue_refs(repo, pr_row.get('body')):
        issue = (issue_fetch or fetch_lint_issue)(issue_repo, number)
        if issue is None:
            unread = True
        elif _secops_line(issue.get('body')):
            return 'issue #%s says Secops: required' % number
    return None if unread else ''


def secops_verdict_at_head(pr):
    """True when a role=secops-finops Verdict names this head. A FAIL counts (the builder must push a new head);
    an edited or minimized PASS does not, and neither does a PASS whose verifier is its author, as in ship.sh."""
    head = pr.get('headRefOid') or ''
    for comment in pr.get('comments') or []:
        if not isinstance(comment, dict):
            continue
        line = _receipt_first_line(comment.get('body'))
        match = _SECOPS_VERDICT_RE.fullmatch(line)
        if not match or match.group('head') != head:
            continue
        if match.group('result') == 'FAIL':
            return True
        if match.group('verifier') != match.group('author') and not rs.is_flagged_comment(comment):
            return True
    return False


def live_secops_worker(pr, workers, state=None, repo=None):
    """The live secops-finops worker on this PR, else None. Found by its `#<pr>|secops-finops` title or its dispatch record."""
    number = pr.get('number')
    own = (state or {}).get('own_dispatches') or {}
    for worker in workers or []:
        if not isinstance(worker, dict) or not worker_row_is_live(worker):
            continue
        rec = own.get(worker.get('dispatchId')) if isinstance(own, dict) else None
        if (isinstance(rec, dict) and rec.get('kind') == 'secops' and rec.get('pr') == number
                and (repo is None or rec.get('repo') == repo)):
            return worker
        for key in _VERIFIER_TITLE_KEYS:
            found = re.match(r'^#(\d+)\|secops-finops\b', str(worker.get(key) or '').strip())
            if found and int(found.group(1)) == number:
                return worker
    return None


def build_secops_spec(repo, pr_row, builder, root, verdict_tag=''):
    """The brief of a secops-finops verifier: the security and money check of one PR head, posted as a role Verdict."""
    number, head = pr_row['number'], pr_row.get('headRefOid') or ''
    if builder:
        who = 'The builder is agent=%s model=%s. Use a different agent and model.' % builder
    else:
        who = 'The builder agent and model were not recorded.'
    if verdict_tag:
        who += ' No other family has quota. Tag the Verdict %s.' % verdict_tag
    text = (
        'Refs %s#%s\nType: verify\n\n'
        'Role: secops-finops. Review this open PR at head %s for security and money correctness. '
        'Post the Verdict with script/post-verdict.sh --role secops-finops --agent <your agent> --model <your model> '
        '(add --ship on a PASS or PASS+NOTES). %s\n\n'
        '## Acceptance\n'
        '- [ ] a role=secops-finops Verdict for head %s is posted\n\n'
        '## Out of scope\n'
        'Merging by hand, and the qa Verdict (a separate qa-sdet verifier posts it). Verdict format stays as it is.\n\n'
        '## Allowed files\n'
        'None (Verdict only, no file edits)\n\n'
        '## Verify\n'
        'GitHub Checks are green and Review is green at head %s. Read the diff for secrets, auth, tenancy and money handling.\n\n'
        '## Finish\n'
        'Self-review, run orca worktree set --worktree active --workspace-status in-review, then worker_done.\n'
    ) % (repo, number, head, who, head, head)
    return _write_issue_scan_spec(_with_preamble(text, SECOPS_ROLE, repo=root))


_PHONE_CHECK_RE = re.compile(r'390\s*[x×]\s*844|phone check', re.I)


def _path_needs_browser(path, is_ui):
    """True when this changed path makes the verifier need a browser host.

    Anything under src/app/i18n/ is a translation file, including a locales folder that pr-tier.py would call UI (#2504).
    """
    if _APP_I18N_RE.search(path):
        return False
    return bool(is_ui(path) or _APP_DIR_RE.search(path))


def pr_needs_browser(repo, pr_row):
    """True when a PR's verifier needs a browser host (#2345): a UI file changed, or a closing issue asks for a phone
    check in its body or a comment. An unknown or possibly cut off file list, or an unreadable issue, counts as True.
    Paths under src/app/i18n/ do not count (#2504)."""
    paths = pr_file_paths(pr_row)
    is_ui = _sibling('pr_tier', 'pr-tier.py').is_ui
    if not paths or len(paths) >= 100 or any(_path_needs_browser(path, is_ui) for path in paths):
        return True
    for issue_repo, number in closing_issue_refs(repo, pr_row.get('body')):
        issue = fetch_lint_issue(issue_repo, number)
        if issue is None:
            return True
        texts = [issue.get('body')] + [c.get('body') for c in issue.get('comments') or [] if isinstance(c, dict)]
        if any(_PHONE_CHECK_RE.search(text or '') for text in texts):
            return True
    return False


def build_babysit_spec(repo, pr_row, kind, builder, root, verdict_tag='', standing=False):
    number = pr_row['number']
    head = pr_row.get('headRefOid') or ''
    verify = checks_local_verify_text(root, 'bash script/checks-local.sh')
    setup_line = '\nSetup: none' if pr_touches_no_package(pr_row, root) else ''
    if kind == 'verifier' and pr_touches_ios(pr_row):
        setup_line += '\nSimulator: yes'  # worker-placement.py holds this start for an ios_hosts host (#2139)
    if kind == 'verifier' and pr_touches_android(pr_row):
        setup_line += '\nAndroid: yes'  # worker-placement.py holds this start for an android_hosts host (#2512)
    # Without this line every verifier needs a browser_hosts host. A standing verifier takes later PRs, so it keeps that rule.
    if kind == 'verifier' and not standing and not pr_needs_browser(repo, pr_row):
        setup_line += '\nBrowser: no'
    if kind == 'verifier':
        if builder:
            who = 'The builder is agent=%s model=%s. Use a different agent and model.' % builder
        else:
            who = 'The builder agent and model were not recorded.'
        if verdict_tag:
            who += ' No other family has quota. Tag the Verdict %s.' % verdict_tag
        prior_fail = prior_verdict_fail(pr_row)
        if prior_fail:
            last_head, findings = prior_fail
            scope_line = (
                'Re-verify after a fix: check only the prior FAIL items and the diff since the last verified head '
                '(git diff %s..%s).' % (last_head, head)
            )
            if findings:
                scope_line += '\n\nPrior FAIL items from head %s:\n%s' % (last_head, findings)
            verify = (
                'GitHub Checks are green and Review is green at head %s. Check only the prior FAIL items and git diff %s..%s.'
                % (head, last_head, head)
            )
        else:
            scope_line = ''
            verify = (
                'GitHub Checks are green at head %s. Review the diff and run the live checks this brief names.'
                % head
            )
        if checks_local_applies(root):
            verify += '\nbash script/checks-local.sh 2>&1 | tail -40'
        extra_scope = ('\n\n%s' % scope_line) if scope_line else ''
        text = (
            'Refs %s#%s%s\n\n'
            'Role: qa-sdet. Verify this open PR at head %s the way a user would, '
            'and post the Verdict with script/post-verdict.sh (add --ship on a PASS or PASS+NOTES: it runs ship.sh at once; put any SHIP REFUSED line in worker_done). %s%s\n\n'
            '## Acceptance\n'
            '- [ ] a Verdict for head %s is posted\n\n'
            '## Out of scope\n'
            'Merging by hand. post-verdict.sh --ship runs ship.sh after your PASS, and fleet-watch starts ship.sh for a ready head. Verdict format stays as it is.\n\n'
            '## Allowed files\n'
            'None (Verdict only, no file edits)\n\n'
            '## Verify\n'
            '%s\n\n'
            '## Finish\n'
            'Self-review, run orca worktree set --worktree active --workspace-status in-review, then worker_done.\n'
        ) % (repo, number, setup_line, head, who, extra_scope, head, verify)
        if standing:
            text = text.split('## Finish')[0] + (
                '## Finish\n'
                'You are a standing verifier. After you post the Verdict, stay at your idle prompt and do not send worker_done. '
                'fleet-watch sends the next PR as a prompt. When a prompt says it is your last PR, post the Verdict, run '
                'orca worktree set --worktree active --workspace-status completed, then send worker_done.\n'
            )
        return _write_issue_scan_spec(_with_preamble(text, 'qa-sdet', repo=root))
    else:
        text = (
            'Refs %s#%s%s\n\n'
            'Role: fullstack-dev. Fix this PR. head-checks failed at head %s.\n\n'
            '## Acceptance\n'
            '- [ ] head-checks pass for the new head\n\n'
            '## Out of scope\n'
            'Merging. fleet-watch starts ship.sh for a ready head. Files outside this PR.\n\n'
            '## Allowed files\n'
            '%s\n\n'
            'Grill approved: fleet-watch head-checks fix of PR #%s, issue Grill carries over\n\n'
            '## Verify\n'
            '%s\n\n'
            '## Finish\n'
            'Wait until gh pr checks <n> --watch --fail-fast (or gh run list --branch <branch> --limit 3) passes at the final head, run orca worktree set --worktree active --workspace-status in-review, then worker_done.\n'
        ) % (repo, number, setup_line, head, _allowed_file_lines(pr_row), number, verify)
        return _write_issue_scan_spec(_with_preamble(text, 'fullstack-dev', repo=root))


def tier0_audit_title(week):
    return 'tier 0 audit %s' % week


TIER0_AUDIT_PREFIX = 'tier 0 audit '
TIER0_SAME_FAMILY_NOTE = (
    '\n\nNo auditor of another model family is available. Tag each Audit comment with a second line '
    '`same-family-different-model` and do not ask the coordinator.')


def tier0_audit_pick(issue, pick_fn):
    """(agent, model, tag) for a tier 0 audit issue: an agent of another family than the PR builders (#1765).

    The builders are the `Builder: agent= model=` lines in the issue body. Without another family the pick is the
    same family and the tag is same-family-different-model. None when nothing can be picked."""
    pairs = []
    for line in (issue.get('body') or '').splitlines():
        match = _BUILDER_LINE_RE.match(line.strip())
        if match:
            pairs.append((_AGENT_ALIASES.get(match.group(1).lower(), match.group(1)), match.group(2)))
    by_family = {}
    for pair in pairs:
        family = _avoid_family(pair)
        if family:
            by_family.setdefault(family, pair)
    first = None
    for family, pair in by_family.items() or [(None, None)]:
        chosen = choose_pick(pick_fn('qa-sdet', avoid_family=family), pair)
        if not chosen:
            continue
        if _avoid_family(chosen[:2]) not in by_family:
            return chosen[0], chosen[1], ''
        first = first or (chosen[0], chosen[1], 'same-family-different-model')
    return first


def tier0_audit_find_issue(repo, title, run=subprocess.run):
    """Number of an issue (open or closed) with this exact title, 0 when there is none, None when gh fails."""
    try:
        out = run(['gh', 'issue', 'list', '--repo', repo, '--state', 'all', '--search',
                   '"%s" in:title' % title, '--json', 'number,title', '--limit', '20'],
                  capture_output=True, text=True, timeout=30, check=True)
        for row in json.loads(out.stdout):
            if row.get('title') == title:
                return row.get('number') or 0
        return 0
    except (subprocess.SubprocessError, OSError, ValueError, AttributeError):
        return None


def tier0_audit_issue_body(prs, repo):
    """Issue body for a qa-sdet verifier: the picked PRs, and one Audit comment per PR."""
    rows = '\n'.join(
        '- #%s `%s`' % (p['number'], (p.get('mergeCommit') or {}).get('oid') or 'unknown') for p in prs)
    builders = '\n'.join('Builder: agent=%s model=%s' % pair for pair in
                         dict.fromkeys(pair for pair in (builder_pair(p) for p in prs) if pair))
    rows += '\n\n' + builders if builders else ''
    return (
        'Role: qa-sdet. Tier 0 audit.\n\n'
        'These tier 0 PRs (test files and docs only) merged on Review PASS and green Checks with no verifier. '
        'Audit each one after the fact. Merge commits:\n\n%s\n\n'
        '## Acceptance\n'
        '- [ ] For each PR above, read the diff (`gh pr diff <n>`), check out its merge commit, and run the tests it added or changed.\n'
        '- [ ] Each PR gets one comment whose first line is exactly `Audit: PASS merged=<merge commit>` or '
        '`Audit: FAIL merged=<merge commit>`, then the findings and the exact command run. Never a `Verdict:` line.\n'
        '- [ ] PASS only when the tests prove real behavior (no tautology, nothing skipped) and changed docs match the code.\n\n'
        '## Out of scope\n'
        'Merging, reverting, editing code. A FAIL goes to the weekly report and the coordinator files an issue only for a real bug.\n\n'
        '## Allowed files\n'
        'None (Audit comments only, no file edits)\n\n'
        '## Verify\n'
        '`python3 ~/dotfiles/script/tier0-audit.py report --repo %s` lists each PR above as PASS or FAIL.\n'
    ) % (rows, repo)


def fetch_merged_prs(repo, now, days=7, run=None):
    """PRs merged in the last `days` days, or None when gh fails."""
    if run is None:
        run = subprocess.run
    since = time.strftime('%Y-%m-%d', time.gmtime(now - days * 86400))
    command = [
        'gh', 'pr', 'list', '--repo', repo, '--state', 'merged', '--search', 'merged:>=%s' % since, '--limit', '100',
        '--json', 'number,title,body,headRefName,files,mergedAt,mergeCommit',
    ]
    try:
        return json.loads(run(command, capture_output=True, text=True, timeout=30, check=True).stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def tier0_audit_pass(config, state, now, merged_fetch=None, find_issue=None, create_issue=None, rng=None,
                     persist_state=None, log_file=None):
    """Once a week per repo: file one issue listing 5 random tier 0 PRs merged in the past week (#1730).

    The PRs are new to the log (tier0-audit.tsv). No worker starts here: a qa-sdet picks the issue up like any other.
    The log rows are written before the issue and cut again when the issue is not created, so a row never lacks its issue.
    A week is marked done only after the issue exists or when there is nothing to audit; a failed fetch, lookup,
    log write or create leaves it open for the next pass."""
    lines, log_bits = [], []
    if (config.get('babysit') or {}).get('tier0_audit') is False:
        return lines, log_bits
    audit = _sibling('tier0_audit', 'tier0-audit.py')
    week = time.strftime('%G-W%V', time.gmtime(now))
    title = tier0_audit_title(week)
    done = state.setdefault('tier0_audit', {})
    find_issue = find_issue or tier0_audit_find_issue
    create_issue = create_issue or (lambda repo, name, body: main_red_create_issue(repo, name, body, labels=('ready-for-agent', 'role:qa')))
    path = log_file or audit.log_path()
    for repo in babysit_repos(config):
        if done.get(repo) == week:
            continue
        found = find_issue(repo, title)
        if found is None:
            lines.append('tier0-audit %s skip issue-lookup-failed' % repo)
            log_bits.append('tier0_audit_lookup_fail=%s' % repo)
            continue
        if found:
            done[repo] = week
            lines.append('tier0-audit %s skip issue-exists' % repo)
            continue
        prs = (merged_fetch or fetch_merged_prs)(repo, now)
        if prs is None:
            log_bits.append('tier0_audit_fetch_fail=%s' % repo)
            continue
        seen = {pr for _w, pr, _s in audit.read_log(path, repo, 0)}
        picks = audit.pick([p for p in prs if isinstance(p, dict) and p.get('number') not in seen], pr_tier, rng=rng)
        if not picks:
            done[repo] = week
            lines.append('tier0-audit %s skip no-tier-0-pr' % repo)
            continue
        size = os.path.getsize(path) if os.path.exists(path) else 0
        try:
            audit.append_log(path, week, repo, picks, now=now)
        except OSError as error:
            lines.append('tier0-audit %s skip log-not-written: %s' % (repo, error))
            log_bits.append('tier0_audit_log_fail=%s' % repo)
            continue
        number = create_issue(repo, title, tier0_audit_issue_body(picks, repo))
        if not number:
            try:
                os.truncate(path, size)
            except OSError:
                pass
            lines.append('tier0-audit %s skip issue-not-created' % repo)
            log_bits.append('tier0_audit_issue_fail=%s' % repo)
            continue
        done[repo] = week
        lines.append('tier0-audit %s issue #%s PRs %s' % (repo, number, ','.join('#%s' % p['number'] for p in picks)))
        log_bits.append('tier0_audit=%s:%d' % (repo, len(picks)))
        if persist_state:
            persist_state()
    return lines, log_bits


class BabysitStartResult(int):
    """A start exit code that also carries the failing command's last stderr line and dispatch id."""

    def __new__(cls, code, reason='', dispatch_id='', terminal=''):
        self = super().__new__(cls, code)
        self.reason = reason
        self.dispatch_id = dispatch_id or ''
        self.terminal = terminal or ''
        return self


BABYSIT_DEFERRED_EXITS = (3, 4)  # worker-startup.sh: usage gate refused, host placement refused
# worker-startup.sh with WORKER_STARTUP_AGY_SIGNIN=exit: the antigravity start hit the sign in screen and undid itself (#1832).
AGY_SIGNIN_ENV = 'WORKER_STARTUP_AGY_SIGNIN'
AGY_SIGNIN_HELD_EXIT = 10
_AGY_SIGNIN_LINE_RE = re.compile(r'agy-signin: host=(\S+) (notify|known)\s*$')


@contextlib.contextmanager
def agy_signin_exit_env():
    """An issue start only: set WORKER_STARTUP_AGY_SIGNIN=exit for the one start call, then put the variable back."""
    previous = os.environ.get(AGY_SIGNIN_ENV)
    os.environ[AGY_SIGNIN_ENV] = 'exit'
    try:
        yield
    finally:
        if previous is None:
            os.environ.pop(AGY_SIGNIN_ENV, None)
        else:
            os.environ[AGY_SIGNIN_ENV] = previous


@contextlib.contextmanager
def dotfiles_lane_env(scheduled):
    """Set FLEET_WATCH=1 and FLEET_WATCH_DOTFILES_LANE=scheduled only when a dotfiles start is in the wave or already started (#3185, #3259)."""
    if not scheduled:
        yield
        return
    prev_fw = os.environ.get('FLEET_WATCH')
    prev_lane = os.environ.get('FLEET_WATCH_DOTFILES_LANE')
    os.environ['FLEET_WATCH'] = '1'
    os.environ['FLEET_WATCH_DOTFILES_LANE'] = 'scheduled'
    try:
        yield
    finally:
        if prev_fw is None:
            os.environ.pop('FLEET_WATCH', None)
        else:
            os.environ['FLEET_WATCH'] = prev_fw
        if prev_lane is None:
            os.environ.pop('FLEET_WATCH_DOTFILES_LANE', None)
        else:
            os.environ['FLEET_WATCH_DOTFILES_LANE'] = prev_lane


def agy_signin_held(reason):
    """(host, notify) from the last line worker-startup printed before exit 10; host is '' when it did not print one."""
    found = _AGY_SIGNIN_LINE_RE.search(reason or '')
    return (found.group(1), found.group(2) == 'notify') if found else ('', False)


def _json_error_message(text):
    """First line of error.message in an Orca JSON object, or '' when it is not there."""
    text = text or ''
    start = text.find('{')
    if start < 0:
        return ''
    try:
        error = json.JSONDecoder().raw_decode(text[start:])[0].get('error')
    except (ValueError, AttributeError, json.JSONDecodeError):
        return ''
    message = error.get('message') if isinstance(error, dict) else None
    if not isinstance(message, str) or not message.strip():
        return ''
    lines = [line.strip() for line in message.splitlines() if line.strip()]
    return re.sub(r'[,;\s]+', ' ', lines[0]).strip()[:160] if lines else ''


def _start_reason(stderr, stdout=''):
    """First line of Orca's error.message. Stdout wins, then stderr, then the last plain line."""
    for text in (stdout, stderr):
        message = _json_error_message(text)
        if message:
            return message
    for text in (stderr, stdout):
        lines = [line.strip() for line in (text or '').splitlines() if line.strip()]
        if lines:
            return re.sub(r'[,;\s]+', ' ', lines[-1]).strip()[:160]
    return ''


def _mtime_value(raw):
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        return None
    return int(raw)


def config_mtime(config):
    return _mtime_value((config or {}).get('config_mtime'))


def park_id(kind, *parts):
    return '|'.join([kind, *[str(part) for part in parts]])


def park_is_active(state, key, config):
    """True when this start must not run. A changed config mtime or transient overlap drops the row and re-arms it."""
    parked = state.get('parked')
    if not isinstance(parked, dict):
        return False
    entry = parked.get(key)
    if not isinstance(entry, dict):
        return False
    if transient_overlap_refusal(entry.get('reason')):
        parked.pop(key, None)
        return False
    current = config_mtime(config)
    saved = _mtime_value(entry.get('config_mtime'))
    if current is not None and saved is not None and saved != current:
        parked.pop(key, None)
        return False
    return True


def park_failure(state, key, reason, config, **meta):
    """Record one parked start. False when that key is already parked or the refusal is transient overlap (#2742)."""
    if transient_overlap_refusal(reason):
        return False
    if park_is_active(state, key, config):
        return False
    record = {'reason': reason or '', 'config_mtime': config_mtime(config)}
    for name, value in meta.items():
        if value is None or value == '':
            continue
        record[name] = value
    state.setdefault('parked', {})[key] = record
    count_failed()
    count_parked()
    return True


def handoff_command(command):
    """The ready command of a handoff. worker-startup defaults --from to the coordinator's own terminal handle, so it is left out."""
    parts = [str(part) for part in command]
    while '--from' in parts:
        at = parts.index('--from')
        del parts[at:at + 2]
    return parts


def park_notice(kind, target, reason, command=None):
    """Urgent notice for a parked start. An Orca fence on fleet-watch's own terminal (#1170) is a handoff.

    The notice carries the ready command so the coordinator, which Orca does accept, can run it.
    """
    if command and reason and 'consumer_fenced' in reason:
        return Urgent('handoff %s %s: Orca refuses worker starts from fleet-watch, start it from the coordinator: %s'
                      % (kind, target, shlex.join(handoff_command(command))))
    text = 'parked %s %s' % (kind, target)
    if reason:
        text += ': ' + reason
    return Urgent(text)


def start_result_parts(result):
    if isinstance(result, int) and not isinstance(result, bool):
        return int(result), getattr(result, 'reason', '') or ''
    return 1, ''


def exception_start_failure(exc):
    """(reason, exit code) from an Orca or worker-startup failure. Exit code is None when there is none."""
    cause = exc.__cause__ if isinstance(getattr(exc, '__cause__', None), subprocess.CalledProcessError) else None
    if cause is None and isinstance(exc, subprocess.CalledProcessError):
        cause = exc
    if cause is not None:
        stdout = cause.stdout or ''
        stderr = cause.stderr or ''
        if isinstance(stdout, bytes):
            stdout = stdout.decode('utf-8', 'replace')
        if isinstance(stderr, bytes):
            stderr = stderr.decode('utf-8', 'replace')
        return _start_reason(stderr, stdout), cause.returncode
    return _start_reason(str(exc)), None


def _closed_numbers(rows):
    """Issue or PR numbers this list shows as not open. None means the list was not fetched."""
    if not isinstance(rows, list):
        return None
    closed, opened = set(), set()
    for row in rows:
        if not isinstance(row, dict):
            continue
        number = row.get('number')
        if isinstance(number, bool) or not isinstance(number, int):
            continue
        if str(row.get('state') or '').upper() == 'OPEN':
            opened.add(number)
        else:
            closed.add(number)
    return closed - opened


def _matches_pr(entry, repo, numbers):
    return isinstance(entry, dict) and entry.get('repo') == repo and entry.get('pr') in numbers


def _drop_closed_prs(state, repo, numbers):
    babysit = state.get('babysit')
    if isinstance(babysit, dict):
        repo_rows = babysit.get(repo)
        if isinstance(repo_rows, dict):
            for number in numbers:
                repo_rows.pop(str(number), None)
            if not repo_rows:
                babysit.pop(repo, None)
    parked = state.get('parked')
    if isinstance(parked, dict):
        for key, entry in list(parked.items()):
            if _matches_pr(entry, repo, numbers):
                parked.pop(key, None)
    refs = state.get('failed_refs')
    failed = state.get('failed')
    if isinstance(refs, dict) and isinstance(failed, list):
        drop = [did for did, ref in refs.items() if _matches_pr(ref, repo, numbers)]
        if drop:
            gone = set(drop)
            state['failed'] = [did for did in failed if did not in gone]
            for did in drop:
                refs.pop(did, None)
    stopped = state.get('stall_stopped')
    if isinstance(stopped, dict):
        for task, value in list(stopped.items()):
            if _matches_pr(value, repo, numbers):
                stopped.pop(task, None)


def _drop_closed_issues(state, repo, numbers):
    parked = state.get('parked')
    if not isinstance(parked, dict):
        return
    for key, entry in list(parked.items()):
        if isinstance(entry, dict) and entry.get('repo') == repo and entry.get('issue') in numbers:
            parked.pop(key, None)


def prune_closed_maps(state, prs_by_repo, issues_by_repo):
    """Drop parked, failed, stall_stopped and babysit rows for PRs and issues listed as not open.

    A repo whose list is None was not fetched, so its rows stay.
    """
    for repo, rows in (prs_by_repo or {}).items():
        numbers = _closed_numbers(rows)
        if numbers:
            _drop_closed_prs(state, repo, numbers)
    for repo, rows in (issues_by_repo or {}).items():
        numbers = _closed_numbers(rows)
        if numbers:
            _drop_closed_issues(state, repo, numbers)


def prune_closed_issues(state, fetch):
    """Ask `fetch(repo)` for closed issues and drop parked rows for the ones it lists."""
    repos = []
    for entry in (state.get('parked') or {}).values():
        if not isinstance(entry, dict) or not entry.get('issue'):
            continue
        repo = entry.get('repo')
        if repo and repo not in repos:
            repos.append(repo)
    if not repos or fetch is None:
        return
    for repo in repos:
        try:
            rows = fetch(repo)
        except (subprocess.SubprocessError, OSError, ValueError):
            continue
        prune_closed_maps(state, {}, {repo: rows})


def fetch_closed_issue_rows(repo, run=subprocess.run):
    command = [
        'gh', 'issue', 'list', '--repo', repo, '--state', 'closed', '--limit', '100',
        '--json', 'number,state',
    ]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        rows = json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, json.JSONDecodeError):
        return None
    return rows if isinstance(rows, list) else None


def _state_tracks_repo(state, repo):
    if repo in (state.get('babysit') or {}):
        return True
    for entry in (state.get('parked') or {}).values():
        if isinstance(entry, dict) and entry.get('repo') == repo and entry.get('pr'):
            return True
    for ref in (state.get('failed_refs') or {}).values():
        if isinstance(ref, dict) and ref.get('repo') == repo:
            return True
    for value in (state.get('stall_stopped') or {}).values():
        if isinstance(value, dict) and value.get('repo') == repo:
            return True
    return False


def remember_config_mtime(config, path):
    try:
        config['config_mtime'] = int(Path(path).stat().st_mtime_ns)
    except OSError:
        return


def default_babysit_start(command, run=subprocess.run):
    try:
        done = run(command, capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired:
        return BabysitStartResult(1, 'timed out after 180s')
    except (subprocess.SubprocessError, OSError) as exc:
        return BabysitStartResult(1, _start_reason(str(exc)))
    return BabysitStartResult(
        done.returncode,
        _start_reason(done.stderr, getattr(done, 'stdout', '') or ''),
        dispatch_id_from_text(getattr(done, 'stdout', None) or ''),
        terminal_from_text(getattr(done, 'stdout', None) or ''),
    )


def _babysit_command_title(_config, _repo, pr_row, kind, *_a, standing_host=None, **_kw):
    if kind == 'secops':
        return '#%s|%s' % (pr_row['number'], SECOPS_ROLE)
    if kind == 'verifier' and standing_host:
        return '#%s|qa-sdet|standing' % pr_row['number']
    if kind == 'verifier':
        return '#%s|qa-sdet' % pr_row['number']
    return '#%s|fullstack-dev' % pr_row['number']


@_guard_missing_kickoff(_babysit_command_title)
def build_babysit_command(config, repo, pr_row, kind, agent, model, builder, verdict_tag='', standing_host=None, on_host=None):
    startup, run_id, from_terminal, roots = babysit_settings(config)
    root = roots.get(repo)
    if not startup or not run_id or not from_terminal or not isinstance(root, str) or not root:
        return None
    if not agent or not model:
        return None
    if kind == 'secops':
        title = '#%s|%s' % (pr_row['number'], SECOPS_ROLE)
        name = 'secops-%s' % pr_row['number']
    elif kind == 'verifier' and standing_host:
        title = '#%s|qa-sdet|standing' % pr_row['number']
        name = 'verify-standing-%s' % re.sub(r'[^a-z0-9]+', '-', repo.lower()).strip('-')
    elif kind == 'verifier':
        title = '#%s|qa-sdet' % pr_row['number']
        name = 'verify-%s' % pr_row['number']
    else:
        title = '#%s|fullstack-dev' % pr_row['number']
        name = 'fix-%s' % pr_row['number']
    spec = (build_secops_spec(repo, pr_row, builder, root, verdict_tag) if kind == 'secops'
            else build_babysit_spec(repo, pr_row, kind, builder, root, verdict_tag, standing=bool(standing_host)))
    command = [
        'bash', startup,
        '--run', run_id,
        '--spec', spec,
        '--title', title,
        '--agent', agent,
        '--model', model,
        '--name', name,
        '--repo', local_repo_selector(root),
    ]
    target_host = standing_host or on_host
    if target_host:
        command += ['--on', target_host]
    branch = pr_row.get('headRefName') or ''
    if branch:
        command += ['--base-branch', pr_base_ref(root, branch)]
    if kind not in ('verifier', 'secops') and issue_scan_sensitive(pr_row):
        command.append('--sensitive')  # the fixer is a builder start: worker-startup re-picks and must do the same (#2287)
    return command


def _send_to_terminal(terminal, text):
    """Send text and enter to a terminal. True only when the send went through."""
    try:
        rpc('terminal', 'send', '--terminal', terminal, '--text', text, '--enter')
    except SEND_ERRORS as error:
        log_send_failed(terminal, error)
        return False
    return True


def _default_notify_worker(terminal, text):
    if not terminal or not text:
        return
    try:
        rpc('terminal', 'send', '--terminal', terminal, '--text', text, '--enter')
    except SEND_ERRORS as error:
        log_send_failed(terminal, error)


STANDING_DEFAULTS = {
    'enabled': False, 'hosts': [], 'agent': 'antigravity', 'model': 'gemini-4-neon-high',
    'max_prs': 5, 'wake_timeout_seconds': 90, 'max_context_percent': 70, 'max_turns': 120,
}
STANDING_BUSY_RE = re.compile(r'[⠁-⣿]|\b(?:Running|Thinking)\b|esc to interrupt', re.I)
STANDING_CTX_RE = re.compile(r'ctx:\s*(\d+)%')
STANDING_STOP_RE = re.compile(
    r'Context limit reached|Run /compact|Individual quota reached|usage limit reached|hit your usage limit'
    r'|There was a network issue connecting|\bSTOPPED\b', re.I)
STANDING_TURNS_RE = re.compile(r'\b(\d+)\s+turns?\b|\bturns?\s*[:=]\s*(\d+)', re.I)
STANDING_PROBE_DELAYS = (5, 10)
TRIAL_COLUMNS = (
    'timestamp', 'host', 'mode', 'dispatch_id', 'repo', 'pr', 'head', 'event',
    'prs_done', 'reason', 'duration_s', 'headroom_pct',
)


def standing_settings(config):
    """babysit.standing_verifier merged over its defaults. Disabled unless the config enables it."""
    cfg = dict(STANDING_DEFAULTS)
    block = (config.get('babysit') or {}).get('standing_verifier')
    if isinstance(block, dict):
        cfg.update({key: block[key] for key in STANDING_DEFAULTS if key in block})
    for key in ('max_prs', 'wake_timeout_seconds', 'max_context_percent', 'max_turns'):
        try:
            cfg[key] = int(cfg[key])
        except (TypeError, ValueError):
            cfg[key] = STANDING_DEFAULTS[key]
    hosts = cfg.get('hosts')
    cfg['hosts'] = [h for h in hosts if isinstance(h, str) and h and h != 'auto'] if isinstance(hosts, list) else []
    cfg['enabled'] = bool(cfg.get('enabled')) and bool(cfg['hosts'])
    return cfg


def trial_log_path():
    return Path(os.environ.get('STANDING_VERIFIER_TRIAL_LOG') or Path.home() / '.claude' / 'state' / 'verifier-trial.tsv')


def trial_event(event, mode, host='', now=None, **fields):
    """Append one row to the verifier trial log. A log failure never stops a pass."""
    row = dict.fromkeys(TRIAL_COLUMNS, '')
    row.update(fields)
    row.update(
        timestamp=datetime.datetime.fromtimestamp(now or time.time(), datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        host=host, mode=mode, event=event,
    )
    line = '\t'.join(re.sub(r'[\t\r\n]+', ' ', str(row[col])) for col in TRIAL_COLUMNS)
    path = trial_log_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fresh = not path.exists() or path.stat().st_size == 0
        with open(path, 'a') as handle:
            if fresh:
                handle.write('\t'.join(TRIAL_COLUMNS) + '\n')
            handle.write(line + '\n')
    except OSError:
        return


def read_trial_rows(path=None):
    path = Path(path) if path else trial_log_path()
    try:
        lines = path.read_text().splitlines()
    except OSError:
        return []
    rows = []
    for line in lines[1:]:
        parts = line.split('\t')
        if len(parts) == len(TRIAL_COLUMNS):
            rows.append(dict(zip(TRIAL_COLUMNS, parts)))
    return rows


def _to_float(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def trial_summary(rows):
    """Text report comparing standing and fresh verifiers from verifier-trial.tsv rows."""
    def count(mode, event):
        return sum(1 for r in rows if r['mode'] == mode and r['event'] == event)

    def mean(values):
        values = [v for v in values if v is not None]
        return sum(values) / len(values) if values else None

    def fmt(value, suffix=''):
        return 'n/a' if value is None else '%.1f%s' % (value, suffix)

    def rate(num, den):
        return 'n/a' if not den else '%.0f%% (%d/%d)' % (100.0 * num / den, num, den)

    out = []
    for mode in ('standing', 'fresh'):
        starts, fails = count(mode, 'start'), count(mode, 'start_fail')
        verdicts = [r for r in rows if r['mode'] == mode and r['event'] == 'verdict']
        latency = mean([_to_float(r['duration_s']) for r in verdicts])
        deltas = []
        seq = [r for r in rows if r['mode'] == mode and _to_float(r['headroom_pct']) is not None]
        for prev, cur in zip(seq, seq[1:]):
            if cur['event'] == 'verdict':
                deltas.append(_to_float(prev['headroom_pct']) - _to_float(cur['headroom_pct']))
        out.append('%s: starts=%d start_failure_rate=%s verdicts=%d verification_latency_s=%s headroom_delta_per_pr=%s' % (
            mode, starts, rate(fails, starts + fails), len(verdicts), fmt(latency), fmt(mean(deltas), ' pts')))
    wakes, fallbacks = count('standing', 'wake'), count('standing', 'wake_fallback')
    out.append('standing wake_failure_rate=%s' % rate(fallbacks, wakes + fallbacks))
    done = [_to_float(r['prs_done']) for r in rows if r['mode'] == 'standing' and r['event'] == 'retire']
    out.append('standing prs_per_dispatch=%s retirements=%d' % (fmt(mean(done)), len(done)))
    return '\n'.join(out)


def _terminal_in(data):
    if not isinstance(data, dict):
        return ''
    term = data.get('terminal')
    if isinstance(term, dict):
        term = term.get('handle')
    if isinstance(term, str) and term.strip():
        return term.strip()
    return _terminal_in(data.get('result'))


def terminal_from_text(text):
    raw = text if isinstance(text, str) else ''
    start = raw.find('{')
    while start >= 0:
        try:
            data, _end = json.JSONDecoder().raw_decode(raw[start:])
        except json.JSONDecodeError:
            start = raw.find('{', start + 1)
            continue
        found = _terminal_in(data)
        if found:
            return found
        start = raw.find('{', start + 1)
    return ''


class StandingIO:
    """Terminal reads, sends and sleeps for the standing verifier. Tests replace it."""

    def __init__(self, config):
        self.config = config

    def _env(self, host):
        return [] if _is_local_coordinator_host(host, self.config) else ['--environment', host]

    def read(self, terminal, host):
        """(screen text, lastOutputAt) of a terminal, or ('', None) when it cannot be read."""
        try:
            data = rpc('terminal', 'read', '--terminal', terminal, '--screen', *self._env(host))
        except SEND_ERRORS:
            return '', None
        data = data if isinstance(data, dict) else {}
        term = data.get('terminal') if isinstance(data.get('terminal'), dict) else {}
        tail = term.get('tail') or data.get('tail') or data.get('text') or ''
        text = '\n'.join(str(line) for line in tail) if isinstance(tail, list) else str(tail)
        return text, term.get('lastOutputAt') or data.get('lastOutputAt')

    def send(self, terminal, text, host):
        try:
            rpc('terminal', 'send', *self._env(host), '--terminal', terminal, '--text', text, '--enter')
        except SEND_ERRORS as error:
            log_send_failed(terminal, error)
            return False
        return True

    def resolve_terminal(self, dispatch_id, worktree_name, host):
        """Terminal handle of a remote standing verifier, whose worker-list row carries none (#1272), else ''."""
        try:
            shown = rpc('orchestration', 'worker-show', '--dispatch', dispatch_id, *self._env(host))
        except SEND_ERRORS:
            shown = None
        if isinstance(shown, dict) and isinstance(shown.get('worker'), dict):
            shown = shown['worker']
        found = worker_terminal_handle(shown) if isinstance(shown, dict) else ''
        if found:
            return found
        try:
            listed = rpc('terminal', 'list', *self._env(host))
        except SEND_ERRORS:
            return ''
        rows = listed.get('terminals') if isinstance(listed, dict) else None
        for row in rows if isinstance(rows, list) else []:
            if isinstance(row, dict) and worktree_name and worktree_name in json.dumps(row):
                handle = row.get('handle')
                if isinstance(handle, str) and handle:
                    return handle
        return ''

    def sleep(self, seconds):
        time.sleep(seconds)


def standing_low_context(text, cfg):
    """Reason a standing verifier's screen calls for retirement, else ''."""
    for match in STANDING_CTX_RE.finditer(text or ''):
        if int(match.group(1)) >= cfg['max_context_percent']:
            return 'ctx=%s%%' % match.group(1)
    if STANDING_STOP_RE.search(text or ''):
        return 'stopped_banner'
    for match in STANDING_TURNS_RE.finditer(text or ''):
        if int(match.group(1) or match.group(2)) >= cfg['max_turns']:
            return 'turns=%s' % (match.group(1) or match.group(2))
    return ''


def standing_records(state):
    records = state.get('standing_verifiers')
    if not isinstance(records, dict):
        records = {}
        state['standing_verifiers'] = records
    return records


def _standing_worker(rec, workers):
    for worker in workers or []:
        if isinstance(worker, dict) and worker.get('dispatchId') == rec.get('dispatch_id'):
            return worker
    return None


def _standing_terminal(rec, workers, io=None):
    if rec.get('terminal'):
        return rec['terminal']
    worker = _standing_worker(rec, workers)
    found = worker_terminal_handle(worker) if worker else ''
    if not found and io is not None and hasattr(io, 'resolve_terminal') and rec.get('dispatch_id'):
        slug = re.sub(r'[^a-z0-9]+', '-', str(rec.get('repo') or '').lower()).strip('-')
        found = io.resolve_terminal(rec['dispatch_id'], 'verify-standing-%s' % slug, rec.get('host') or '') or ''
        if found:
            rec['terminal'] = found
    return found


def standing_idle(rec, open_prs):
    """The standing verifier is free: its PR has a Verdict at the assigned head, or is no longer open."""
    if not rec.get('current_pr'):
        return True
    row = open_prs.get((rec.get('repo'), rec.get('current_pr')))
    if row is None:
        return True
    return qa_verdict_names_head(dict(row, headRefOid=rec.get('current_head') or ''))


def standing_retire(state, host, rec, reason, rows, release_worker, now, log_bits, event='retire'):
    """Stop and release a standing verifier, clear its record, and log the retirement."""
    did = rec.get('dispatch_id') or ''
    if did and release_held(state, did):
        log_bits.append('standing_retire_held=%s:%s' % (did, reason))
        return
    if did:
        row = row_for_dispatch(rows, did, '' if rec.get('local') else host)
        release_worker(row)
        # This pass still holds the pre-release list row, so a later live-verifier check would see it (#2132).
        _mark_worker_released(row)
    standing_records(state).pop(host, None)
    trial_event(
        event, 'standing', host, now, dispatch_id=did, repo=rec.get('repo', ''), prs_done=len(rec.get('prs_assigned') or []),
        reason=reason, duration_s=int(now - (rec.get('started_at') or now)),
    )
    log_bits.append('standing_retire=%s:%s' % (did, reason))


def standing_housekeeping(config, state, workers, open_prs, io, release_worker, now, log_bits):
    """Once per pass: record finished PRs, retire after the last one, and fail a wake that never took."""
    cfg = standing_settings(config)
    failed = set()
    for host, rec in list(standing_records(state).items()):
        if not isinstance(rec, dict):
            standing_records(state).pop(host, None)
            continue
        worker = _standing_worker(rec, workers)
        if workers and (worker is None or not worker_row_is_live(worker)):
            standing_retire(state, host, rec, 'gone', workers, release_worker, now, log_bits)
            continue
        if not rec.get('current_pr'):
            continue
        if standing_idle(rec, open_prs):
            trial_event(
                'verdict', 'standing', host, now, dispatch_id=rec.get('dispatch_id', ''), repo=rec.get('repo', ''),
                pr=rec['current_pr'], head=rec.get('current_head', ''), prs_done=len(rec.get('prs_assigned') or []),
                duration_s=int(now - (rec.get('assigned_at') or now)), headroom_pct=rec.get('headroom', ''),
            )
            rec['current_pr'] = None
            if len(rec.get('prs_assigned') or []) >= cfg['max_prs']:
                standing_retire(state, host, rec, 'max_prs', workers, release_worker, now, log_bits)
            continue
        if rec.get('wake_verified') is False and not rec.get('wake_checked') \
                and now - (rec.get('assigned_at') or now) >= cfg['wake_timeout_seconds']:
            rec['wake_checked'] = True
            text, last = io.read(_standing_terminal(rec, workers, io), host)
            if last == rec.get('assigned_last') and not STANDING_BUSY_RE.search(text or ''):
                failed.add((rec.get('repo'), rec.get('current_pr')))
                (state.get('babysit') or {}).get(rec.get('repo'), {}).pop(str(rec.get('current_pr')), None)
                standing_wake_fail(state, host, rec, 'timeout', workers, release_worker, now, log_bits)
            else:
                rec['wake_verified'] = True
    return failed


def standing_wake_fail(state, host, rec, reason, rows, release_worker, now, log_bits):
    did = rec.get('dispatch_id') or ''
    pr = rec.get('current_pr') or ''
    log_bits.append('standing_wake_fail=%s:%s#%s' % (did, rec.get('repo', ''), pr))
    trial_event(
        'wake_fallback', 'standing', host, now, dispatch_id=did, repo=rec.get('repo', ''), pr=pr,
        head=rec.get('current_head', ''), reason=reason,
    )
    standing_retire(state, host, rec, 'wake_fail', rows, release_worker, now, log_bits, event='retire')


def _pick_headroom(picked):
    selected = (picked or {}).get('selected') if isinstance(picked, dict) else None
    value = selected.get('headroom') if isinstance(selected, dict) else None
    return value if isinstance(value, (int, float)) else None


def trial_fresh_housekeeping(state, open_prs, now):
    """Log the Verdict for each fresh one-shot verifier started during the trial, once its PR has one."""
    bucket = state.get('fresh_verifiers')
    if not isinstance(bucket, dict):
        return
    for did, rec in list(bucket.items()):
        row = open_prs.get((rec.get('repo'), rec.get('pr')))
        if row is None or qa_verdict_names_head(dict(row, headRefOid=rec.get('head') or '')):
            trial_event(
                'verdict', 'fresh', now=now, dispatch_id=did, repo=rec.get('repo', ''), pr=rec.get('pr', ''),
                head=rec.get('head', ''), duration_s=int(now - (rec.get('started_at') or now)),
                headroom_pct='' if rec.get('headroom') is None else rec['headroom'],
            )
            bucket.pop(did, None)


def standing_prompt(repo, pr_row, builder, root, dispatch_id, final):
    number, head = pr_row['number'], pr_row.get('headRefOid') or ''
    who = ('The builder is agent=%s model=%s. Use a different family.' % builder) if builder else 'The builder was not recorded.'
    verify = 'GitHub Checks are green at head %s. Review the diff and run the live checks the PR names.' % head
    prior_fail = prior_verdict_fail(pr_row)
    if prior_fail:
        verify = 'Re-verify after a fix: check only the prior FAIL items and git diff %s..%s.' % (prior_fail[0], head)
    elif checks_local_applies(root):
        verify += ' Run: bash script/checks-local.sh 2>&1 | tail -40.'
    text = (
        'Next PR to verify. Refs %s#%s. headRefOid %s. %s First run: git fetch origin pull/%s/head && git checkout --detach %s. '
        '## Verify: %s Then post the Verdict: script/post-verdict.sh --verifier %s (add --ship on a PASS or PASS+NOTES). Stay at this prompt and do not send worker_done.'
    ) % (repo, number, head, who, number, head, verify, dispatch_id)
    if final:
        text += (' This is your last PR: after posting the Verdict run orca worktree set --worktree active '
                 '--workspace-status completed and send worker_done.')
    return text


def _standing_own_head(state, dispatch_id, repo, number, head):
    """Record the PR head a standing verifier is on, so its death is seen like a fresh one's (#1932)."""
    row = _own_row(state, dispatch_id)
    if row is not None:
        row.update(repo=repo, pr=number, head=head)


def standing_route(
    config, state, workers, repo, pr_row, builder, tag, open_prs, io, start_worker, release_worker,
    now, term_times, log_bits, headroom=None,
):
    """Send an eligible PR to an idle standing verifier, starting one when none exists.

    Returns 'assigned', 'started' or 'fallback' (the caller starts a fresh one-shot verifier).
    """
    cfg = standing_settings(config)
    if not cfg['enabled']:
        return 'fallback'
    number, head = pr_row['number'], pr_row.get('headRefOid') or ''
    key = '%s#%s@%s' % (repo, number, head)
    _startup, _run, _from, roots = babysit_settings(config)
    root = roots.get(repo) or ''
    records = standing_records(state)
    for host in cfg['hosts']:
        if not _agy_signin().usable(cfg['agent'], host, config):
            continue
        rec = records.get(host)
        if isinstance(rec, dict) and not standing_idle(rec, open_prs):
            continue
        if isinstance(rec, dict):
            terminal = _standing_terminal(rec, workers, io)
            text, pre_last = io.read(terminal, host)
            reason = standing_low_context(text, cfg)
            if len(rec.get('prs_assigned') or []) >= cfg['max_prs']:
                reason = reason or 'max_prs'
            if reason:
                standing_retire(state, host, rec, 'low_context' if reason != 'max_prs' else reason, workers, release_worker, now, log_bits)
                rec = None
            else:
                pre_last = pre_last if pre_last is not None else term_times.get(terminal)
                final = len(rec.get('prs_assigned') or []) + 1 >= cfg['max_prs']
                prompt = standing_prompt(repo, pr_row, builder, root, rec['dispatch_id'], final)
                alive = io.send(terminal, prompt, host) and _standing_wake(io, terminal, host, pre_last)
                if not alive:
                    rec.update(current_pr=number, current_head=head)
                    standing_wake_fail(state, host, rec, 'probe', workers, release_worker, now, log_bits)
                    return 'fallback'
                rec['prs_assigned'].append(key)
                _standing_own_head(state, rec['dispatch_id'], repo, number, head)
                _text, last = io.read(terminal, host)
                rec.update(
                    current_pr=number, current_head=head, repo=repo, assigned_at=now, wake_verified=True,
                    assigned_last=last, headroom=headroom if headroom is not None else '',
                )
                trial_event('wake', 'standing', host, now, dispatch_id=rec['dispatch_id'], repo=repo, pr=number, head=head,
                            prs_done=len(rec['prs_assigned']), headroom_pct=headroom if headroom is not None else '')
                return 'assigned'
        command = build_babysit_command(config, repo, pr_row, 'verifier', cfg['agent'], cfg['model'], builder, tag, standing_host=host)
        if command is None:
            return 'fallback'
        result = start_worker(command)
        code, reason = start_result_parts(result)
        if code != 0:
            trial_event('start_fail', 'standing', host, now, repo=repo, pr=number, head=head, reason=reason)
            log_bits.append('standing_start_fail=%s' % number)
            return 'fallback'
        did = dispatch_id_from_start(result)
        records[host] = {
            'dispatch_id': did, 'terminal': getattr(result, 'terminal', '') or '', 'repo': repo, 'host': host,
            'local': _is_local_coordinator_host(host, config), 'current_pr': number, 'current_head': head,
            'prs_assigned': [key], 'started_at': now, 'assigned_at': now, 'wake_verified': True,
            'headroom': headroom if headroom is not None else '',
        }
        trial_event('start', 'standing', host, now, dispatch_id=did, repo=repo, pr=number, head=head,
                    prs_done=1, headroom_pct=headroom if headroom is not None else '')
        remember_started_dispatch(state, result, 'verifier', repo)
        _standing_own_head(state, did, repo, number, head)
        count_host_started(host, config)
        return 'started'
    return 'fallback'


def _standing_wake(io, terminal, host, pre_last):
    """True when the terminal shows life after a send: output advanced or a busy marker, within 15 seconds."""
    for delay in STANDING_PROBE_DELAYS:
        io.sleep(delay)
        text, last = io.read(terminal, host)
        if last is not None and last != pre_last:
            return True
        if STANDING_BUSY_RE.search(text or ''):
            return True
    return False


def tier0_ship_pending(config, state, repo, pr_row):
    """True when a tier 0 PR with Review PASS at its head waits for the auto-ship, so no verifier starts.

    Once the auto-ship has tried this head and the PR is still open, or when fleet-watch does not auto-ship
    this repo, the old rule applies and a verifier starts. A UI sweep always gets its verifier (#2978)."""
    if pr_tier(pr_row) != 0 or not cold_review_passed_at_head(pr_row):
        return False
    return auto_ship_pending(config, state, repo, pr_row) and not ui_sweep(repo, pr_row)


def tier0_auto_ship_on(config, repo):
    """True when the issue scan auto-ships PRs of this repo."""
    scan = config.get('issue_scan') or {}
    return scan_handles_prs(scan) and repo in (scan.get('pr_repos') or scan.get('repos') or [])


def scan_handles_prs(scan):
    """True when the issue scan checks and ships PRs: enabled, or drained by an explicit false. A missing key is off."""
    return bool(scan.get('enabled')) or scan.get('enabled') is False


def auto_ship_pending(config, state, repo, pr_row):
    """True when fleet-watch auto-ships this repo and has not yet tried this head, or will retry it (#1730, #2259, #2346)."""
    head = pr_row.get('headRefOid') or ''
    if not tier0_auto_ship_on(config, repo):
        return False
    tried = ((state.get('issue_scan_ship') or {}).get(repo) or {}).get(head)
    retry = ((state.get('issue_scan_ship_retry') or {}).get(repo) or {}).get(str(pr_row.get('number'))) or {}
    # A changed gate fingerprint makes the issue scan ship again, so a fixed body or a new Countersign is pending too.
    return (not tried or (tried is not True and tried != ship_gate_fingerprint(pr_row))
            or (retry.get('head') == head and retry.get('tries', 0) < SHIP_RETRY_MAX))


def review_to_verifier_s(pr_row, head, now):
    """Seconds from the newest Review: PASS at this head to now, or None when no such comment is dated (#1321)."""
    stamps = []
    for comment in pr_row.get('comments') or []:
        if not isinstance(comment, dict) or not (comment.get('body') or '').startswith('Review: PASS head=' + head):
            continue
        try:
            stamps.append(datetime.datetime.fromisoformat(str(comment.get('createdAt')).replace('Z', '+00:00')).timestamp())
        except ValueError:
            continue
    return max(0, int(now - max(stamps))) if stamps else None


def live_builder_for_pr(workers, pr_row):
    """The live, unreleased, unsettled non-verifier worker matched by PR number or head branch, or None."""
    number = pr_row.get('number')
    branch = pr_row.get('headRefName')
    for worker in workers or []:
        if not isinstance(worker, dict) or _worker_is_verifier(worker):
            continue
        if worker_pr_number(worker) != number and not (branch and worker_branch_name(worker) == branch):
            continue
        if worker_terminal_released(worker) or worker_settled_kind(worker):
            continue
        return worker
    return None


def _worker_dispatch_id(worker):
    if not isinstance(worker, dict):
        return ''
    did = worker.get('dispatchId') or worker.get('dispatch_id') or ''
    return did.strip() if isinstance(did, str) else ''


_NON_BUILDER_ROLES = frozenset((
    'qa', 'qa-sdet', 'reviewer', 'verifier', 'secops', 'secops-finops', 'architect-pm',
))


def _worker_is_non_builder(worker):
    if _worker_is_verifier(worker):
        return True
    proj = worker.get('projection') or {}
    role = (proj.get('role') if isinstance(proj, dict) else '') or worker.get('role') or ''
    if str(role).lower() in _NON_BUILDER_ROLES:
        return True
    title = str(worker.get('_task_title') or worker.get('title') or '').strip()
    match = _NEW_TITLE_RE.match(title)
    return bool(match and match.group(2).lower() in _NON_BUILDER_ROLES)


def _worker_matches_pr_builder(worker, pr_row, closing_issues):
    if not isinstance(worker, dict) or _worker_is_non_builder(worker):
        return False
    number = pr_row.get('number')
    branch = pr_row.get('headRefName') or ''
    if number is not None and worker_pr_number(worker) == number:
        return True
    if branch and worker_branch_name(worker) == branch:
        return True
    if number is not None:
        names = {'rework-%s' % number, 'fix-%s' % number, 'rework #%s' % number, 'fix #%s' % number}
        proj = worker.get('projection') or {}
        if any((worker.get(k) or proj.get(k)) in names for k in ('name', 'title')):
            return True
    if closing_issues:
        title = str(worker.get('_task_title') or worker.get('title') or '').strip()
        match = _NEW_TITLE_RE.match(title)
        if match and match.group(1) in closing_issues:
            return True
    return False


def builder_dispatch_for_pr(workers, pr_row, allow_reopenable=True):
    """Best builder worker for pr_row: live first, then unreleased reopenable with a dispatchId (#2742)."""
    closing_issues = set(_CONFLICT_ISSUE_REF.findall(pr_row.get('body') or ''))
    reopenable = None
    for worker in workers or []:
        if not _worker_matches_pr_builder(worker, pr_row, closing_issues):
            continue
        if worker_terminal_released(worker) or worker_freed_by_terminal_exit(worker):
            continue
        status = worker_inventory_status(worker)
        if status in ('cancelled', 'abandoned'):
            continue
        if not worker_settled_kind(worker) and status not in _SETTLED_DISPATCH_STATUSES:
            return worker
        if allow_reopenable and reopenable is None and _worker_dispatch_id(worker):
            reopenable = worker
    return reopenable


def send_to_dispatch(dispatch_id, subject, body, config=None, rpc_call=None):
    """Send a wake handoff to a live or reopenable builder dispatch via Orca (#2742)."""
    did = dispatch_id.strip() if isinstance(dispatch_id, str) else ''
    if not did or not body:
        return False
    command = ['orchestration', 'send', '--to', 'dispatch:%s' % did]
    sender = ''
    if isinstance(config, dict):
        for block in ('issue_scan', 'babysit'):
            val = (config.get(block) or {}).get('from_terminal')
            if isinstance(val, str) and val.strip():
                sender = val.strip()
                break
        if not sender:
            sender = fleet_watch_sender(config_runs(config))
    if sender:
        command += ['--from', sender]
    command += ['--type', 'handoff', '--subject', subject or 'Rework needed', '--body', body]
    try:
        (rpc_call or rpc)(*command)
    except Exception as error:
        if not isinstance(error, SEND_ERRORS) and type(error).__name__ not in ('OrcaReadError', 'TerminalNotFound'):
            raise
        log_send_failed('dispatch:%s' % did, error)
        return False
    log_send_ok()
    return True


def body_gate_blocks_verifier(
    pr_row, workers, state, repo, dry_run, notify_worker, lines, head, log_bits=None,
    config=None, dispatch_send=None,
):
    """True when the PR body fails pr-body-gate and a builder can take the rework note (#1323, #1394, #2742).

    Prefers waking the live or reopenable builder dispatch when dispatch_send or config is supplied,
    falling back to terminal mail for an unsettled live builder. With no reachable builder the verifier proceeds.
    """
    number = pr_row.get('number')
    reason = _sibling('pr_body_gate', 'pr-body-gate.py').finish_block_reason(pr_row.get('body') or '')
    if reason and reason.startswith('PR body needs a'):
        reason = None  # a missing Builder line is not a verifier cost: builder_pair falls back to the dispatch record
    notes = state.setdefault('body_gate_notes', {})
    key = '%s#%s' % (repo, number)
    if not reason:
        notes.pop(key, None)
        return False
    sender = dispatch_send
    if sender is None and config is not None:
        sender = lambda did, subj, body: send_to_dispatch(did, subj, body, config=config, rpc_call=rpc)
    pool = workers
    if repo and config is not None:
        pool = [w for w in workers or [] if isinstance(w, dict)
                and (w.get('_repo') or repo_for_worker(w, config) or repo) == repo]
    builder = builder_dispatch_for_pr(pool, pr_row, allow_reopenable=(sender is not None))
    if builder is None:
        return False

    def blocked():
        lines.append(_babysit_line(repo, number, head, 'skip', 'body-gate'))
        if log_bits is not None:
            log_bits.append('body_gate=%s' % number)
        return True
    if dry_run or notes.get(key) == reason:
        return blocked()
    note_text = 'verifier not started: ' + reason
    sent = False
    did = _worker_dispatch_id(builder)
    if sender is not None and did:
        sent = bool(sender(did, 'PR body gate on %s #%s (%s)' % (repo, number, str(head or '')[:8]), note_text))
    if not sent and not worker_settled_kind(builder):
        sent = mail_worker(notify_worker, builder, note_text, allow_settled=False)
    if not sent:
        return False
    notes[key] = reason
    return blocked()


GROK_FALLBACK_TITLE = 'Grok verifier start failed or stalled'


def grok_fell_back(state, repo, number):
    return str(number) in (state.get('grok_fallback') or {}).get(repo, {})


def grok_fallback(state, repo, number, why, file_issue=None):
    """Remember that this PR's verifier no longer takes Grok, and file one issue for a real failure (ADR 0003).

    `why` None is a deferred start (no slot or host): the PR falls back, with no issue. An open issue with the
    same title is reused, and a failed create is tried again at the next failure."""
    state.setdefault('grok_fallback', {}).setdefault(repo, {})[str(number)] = why or 'deferred'
    if why:
        (file_issue or grok_fallback_issue)('%s#%s: %s' % (repo, number, why))


def grok_fallback_issue(detail, find=None, create=None):
    if (find or main_red_find_issue)(FAULT_REPO, GROK_FALLBACK_TITLE):
        return
    body = ('A Grok verifier failed: %s. That PR now gets the next verifier family (ADR 0003).\n\n'
            '## Acceptance\n- [ ] A Grok verifier starts and posts a Verdict (check the folder trust prompt first).'
            % one_line_reason(detail))
    # No labels: an issue scan must not start a builder on a provider fault.
    (create or main_red_create_issue)(FAULT_REPO, GROK_FALLBACK_TITLE, body, labels=())


def grok_fallback_prune(state, repo, open_numbers):
    book = (state.get('grok_fallback') or {}).get(repo)
    if isinstance(book, dict):
        for key in [k for k in book if k not in {str(n) for n in open_numbers}]:
            book.pop(key)


def issue_provider_refused_get(state, repo, number, updated):
    entry = (state.get('issue_scan_provider_refused') or {}).get(repo, {}).get(str(number))
    if not isinstance(entry, dict) or entry.get('updated') != (updated or ''):
        return set()
    return {str(p).lower() for p in (entry.get('providers') or ()) if isinstance(p, str) and p}


def issue_provider_refused_mark(state, repo, number, updated, provider):
    if not provider:
        return
    book = state.setdefault('issue_scan_provider_refused', {}).setdefault(repo, {})
    cur = issue_provider_refused_get(state, repo, number, updated)
    cur.add(provider.lower())
    book[str(number)] = {'updated': updated or '', 'providers': sorted(cur)}


def issue_provider_refused_clear(state, repo, number):
    book = (state.get('issue_scan_provider_refused') or {}).get(repo)
    if isinstance(book, dict):
        book.pop(str(number), None)


_REFUSED_PROVIDER_RE = re.compile(r'\bprovider=(grok)\b', re.I)


def refused_provider_from_start(start_agent, reason):
    """Return 'grok' when the start or worker-startup's refusal reason names that provider (#2374)."""
    if start_agent == 'grok':
        return start_agent
    match = _REFUSED_PROVIDER_RE.search(str(reason or ''))
    return match.group(1).lower() if match else None


REVIEW_RETRY_COOLDOWN_SECONDS = 20 * 60
REVIEW_RETRY_PER_PASS_CAP = 2
REVIEW_RUN_LOOKBACK_SECONDS = 6 * 3600
REVIEW_RUN_META_FETCH_CAP = 10
REVIEW_RUN_ACTIVE_STATUSES = frozenset(('in_progress', 'queued', 'waiting', 'pending', 'requested'))
_REVIEW_TIMING_RE = re.compile(r'\breview_timing\b[^\n]*\bpr=(\d+)\s+head=([0-9a-f]{7,40})\b([^\n]*)')
_REVIEW_TIMING_RESULT_RE = re.compile(r'\bresult=([A-Za-z0-9_-]+)')
_REVIEW_ENV_PR_RE = re.compile(r'\bPR:\s*(\d+)\b')
_REVIEW_ENV_HEAD_RE = re.compile(r'\bHEAD_SHA:\s*([0-9a-f]{40})\b')


def _review_retry_settings(config):
    cfg = (config.get('babysit') or {}) if isinstance(config, dict) else {}
    try:
        cooldown = int(cfg.get('review_retry_cooldown_seconds', REVIEW_RETRY_COOLDOWN_SECONDS))
    except (TypeError, ValueError):
        cooldown = REVIEW_RETRY_COOLDOWN_SECONDS
    try:
        cap = int(cfg.get('review_retry_per_pass_cap', REVIEW_RETRY_PER_PASS_CAP))
    except (TypeError, ValueError):
        cap = REVIEW_RETRY_PER_PASS_CAP
    return max(0, cooldown), max(0, cap)


def fetch_review_runs(repo, run=None):
    """Recent Review workflow runs for a repo, or None when gh fails."""
    if run is None:
        run = subprocess.run
    command = [
        'gh', 'run', 'list', '--repo', repo, '--workflow', 'Review', '--limit', '30',
        '--json', 'databaseId,workflowName,event,status,conclusion,headBranch,headSha,createdAt,attempt',
    ]
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        data = json.loads(output.stdout)
        return data if isinstance(data, list) else None
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def parse_review_run_meta(log_text):
    """Extract PR number, head SHA and timing result from a Review workflow log."""
    text = str(log_text or '')
    pr_num, head_sha, result = None, '', ''
    timing = _REVIEW_TIMING_RE.search(text)
    if timing:
        pr_num = int(timing.group(1))
        head_sha = timing.group(2).lower()
        res_match = _REVIEW_TIMING_RESULT_RE.search(timing.group(3))
        if res_match:
            result = res_match.group(1).lower()
    if pr_num is None:
        env_pr = _REVIEW_ENV_PR_RE.search(text)
        if env_pr:
            pr_num = int(env_pr.group(1))
    if not head_sha:
        env_head = _REVIEW_ENV_HEAD_RE.search(text)
        if env_head:
            head_sha = env_head.group(1).lower()
    if not result and ('result=no_reviewer' in text or 'cross-family reviewer unavailable' in text):
        result = 'no_reviewer'
    return {'pr': pr_num, 'head': head_sha, 'result': result}


def fetch_review_run_meta(repo, run_id, run=None):
    """Read PR metadata from a completed Review run log, or None when gh fails."""
    if run is None:
        run = subprocess.run
    command = ['gh', 'run', 'view', str(run_id), '--repo', repo, '--log']
    try:
        output = run(command, capture_output=True, text=True, timeout=30, check=True)
        return parse_review_run_meta(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def _review_run_matches_pr(run, meta, number, head, branch):
    """Return 'exact', 'other', or 'unknown' for whether a Review run belongs to (number, head, branch)."""
    if not isinstance(run, dict):
        return 'other'
    head_lc = str(head or '').lower()
    run_sha = str(run.get('headSha') or '').lower()
    run_branch = str(run.get('headBranch') or '')
    is_workflow_run = run.get('event') == 'workflow_run' or run_branch in ('main', 'master', '')

    def sha_matches(sha):
        return bool(sha and head_lc and (head_lc.startswith(sha) or sha.startswith(head_lc)))

    explicit_pr = run.get('pr') if run.get('pr') is not None else run.get('prNumber')
    pr_matched = False
    if explicit_pr is not None:
        try:
            if int(explicit_pr) != int(number):
                return 'other'
            pr_matched = True
        except (TypeError, ValueError):
            pass
    pull_requests = run.get('pull_requests')
    if not pr_matched and isinstance(pull_requests, list) and pull_requests:
        nums = []
        for p in pull_requests:
            if isinstance(p, dict) and p.get('number') is not None:
                try:
                    nums.append(int(p.get('number')))
                except (TypeError, ValueError):
                    continue
        if nums:
            if int(number) not in nums:
                return 'other'
            pr_matched = True
    if isinstance(meta, dict):
        meta_pr = meta.get('pr')
        meta_head = str(meta.get('head') or '').lower()
        if meta_pr is not None:
            try:
                if int(meta_pr) != int(number):
                    return 'other'
            except (TypeError, ValueError):
                return 'other'
            if meta_head and head_lc and not sha_matches(meta_head):
                return 'other'
            return 'exact'
        if meta_head and head_lc:
            return 'exact' if sha_matches(meta_head) else 'other'
    if pr_matched:
        if run_sha and head_lc and not is_workflow_run and run_sha != head_lc:
            return 'other'
        return 'exact'
    if head_lc and run_sha:
        if run_sha == head_lc:
            return 'exact'
        return 'unknown' if is_workflow_run else 'other'
    if branch and run_branch == branch:
        return 'exact'
    if is_workflow_run:
        return 'unknown'
    return 'other'


def _review_stage_over_budget(state, repo, pr_row, head, now):
    """True when the PR has waited past its Review stage budget at head."""
    entry = ((state.get('stage_budget') or {}).get(repo) or {}).get(str(pr_row.get('number'))) or {}
    size = entry.get('size') if entry.get('size') in STAGE_BUDGET_MINUTES else None
    if size is None:
        names = {
            str(lbl.get('name') or '') if isinstance(lbl, dict) else str(lbl)
            for lbl in (pr_row.get('labels') or [])
        }
        size = next((s for s in ('L', 'S') if 'size:' + s in names), 'M')
    budget = STAGE_BUDGET_MINUTES.get(size) or STAGE_BUDGET_MINUTES['M']
    if entry.get('head') == head and entry.get('round') and isinstance(entry.get('head_at'), (int, float)):
        started = float(entry['head_at'])
    else:
        started = _checks_green_at(pr_row, head)
    if started is None:
        return False
    return (now - started) > budget['Review'] * 60


def babysit_pass(
    config, state, workers=None, dry_run=False, persist_state=None,
    pr_fetch=None, start_worker=None, pick=None, owner_check=None,
    release_worker=None, notify_worker=None, now=None, term_times=None,
    closed_fetch=None, runner_fetch=None, standing_io=None, pr_state_fetch=None, file_issue=None,
    sibling_fetch=None, review_runs_fetch=None, review_run_meta_fetch=None, run_rerun=None,
):
    """One verifier or one fixer per open PR head. Drafts are skipped. Cap defaults to 2."""
    notices = []
    lines = []
    log_bits = []
    repos = babysit_repos(config)
    if not repos:
        return notices, lines, log_bits
    if start_worker is None:
        start_worker = default_babysit_start
    fenced = []
    real_start = start_worker

    handed_start = with_coordinator_handle(config, real_start)

    def start_worker(command):
        # Orca refuses every start from fleet-watch's terminal once it refuses one, so skip the doomed worktree setup.
        if fenced:
            return BabysitStartResult(1, fenced[0])
        result = handed_start(command)
        reason = getattr(result, 'reason', '') or ''
        if result != 0 and 'consumer_fenced' in reason:
            fenced.append(reason)
        return result
    if pick is None:
        pick = pick_role
    if owner_check is None:
        owner_check = pr_owner_only_reason
    if release_worker is None:
        release_worker = _release_row
    if notify_worker is None:
        notify_worker = _default_notify_worker
    if now is None:
        now = time.time()
    if term_times is None:
        term_times = {}
    if pr_fetch is None:
        pr_fetch = fetch_open_prs
    if closed_fetch is None:
        # The open list drops a pull request the moment it merges. The full list is how a live verifier is released.
        closed_fetch = fetch_prs if pr_fetch is fetch_open_prs else (lambda _repo: None)
    if runner_fetch is None:
        runner_fetch = fetch_actions_runners
    if review_runs_fetch is None:
        review_runs_fetch = fetch_review_runs if pr_fetch is fetch_open_prs else (lambda _repo: None)
    if review_run_meta_fetch is None:
        review_run_meta_fetch = fetch_review_run_meta if pr_fetch is fetch_open_prs else (lambda _repo, _run_id: None)
    if run_rerun is None:
        run_rerun = run_gh
    _startup, run_id, from_terminal, roots = babysit_settings(config)
    cap = babysit_cap(config)
    review_retry_cooldown, review_retry_cap = _review_retry_settings(config)
    started = 0
    review_retried = 0
    picks = {}
    grok_taken = False
    runner_state = {}
    review_runs_cache = {}
    review_meta_fetches = {}

    def repo_review_runs(repo_name):
        if repo_name not in review_runs_cache:
            try:
                runs = review_runs_fetch(repo_name)
            except Exception:
                runs = None
            review_runs_cache[repo_name] = runs if isinstance(runs, list) else None
            if isinstance(runs, list) and not dry_run:
                live_ids = {str(r.get('databaseId')) for r in runs if isinstance(r, dict) and r.get('databaseId')}
                meta_book = (state.get('review_run_meta') or {}).get(repo_name)
                if isinstance(meta_book, dict):
                    for key in [k for k in meta_book if k not in live_ids]:
                        del meta_book[key]
        return review_runs_cache[repo_name]

    def run_meta_for(repo_name, run_row):
        rid = str(run_row.get('databaseId') or '')
        if not rid:
            return None
        attempt = run_row.get('attempt')
        meta_book = (state.get('review_run_meta') or {}).get(repo_name) or {}
        cached = meta_book.get(rid)
        if isinstance(cached, dict) and cached.get('_attempt') == attempt:
            return cached
        if str(run_row.get('status') or '').lower() != 'completed':
            return None
        if str(run_row.get('conclusion') or '').lower() != 'failure':
            return None
        created = _iso_epoch(run_row.get('createdAt'))
        if created is not None and now - created > REVIEW_RUN_LOOKBACK_SECONDS:
            return None
        if review_meta_fetches.get(repo_name, 0) >= REVIEW_RUN_META_FETCH_CAP or pass_deadline_reached():
            return None
        review_meta_fetches[repo_name] = review_meta_fetches.get(repo_name, 0) + 1
        try:
            meta = review_run_meta_fetch(repo_name, rid)
        except Exception:
            meta = None
        if isinstance(meta, dict):
            stored = dict(meta)
            stored['_attempt'] = attempt
            if not dry_run:
                state.setdefault('review_run_meta', {}).setdefault(repo_name, {})[rid] = stored
            return stored
        return None

    def maybe_retry_review(repo_name, pr_row, head):
        """Rerun a stalled PR's failed/skipped Review run when a reviewer is eligible again.

        Returns True when this PR was handled (retried or explicitly skipped for retry state).
        Returns False to fall through to the ordinary `skip pending` line."""
        nonlocal review_retried
        number = pr_row.get('number')
        branch = pr_row.get('headRefName') or ''
        retry_book = (state.get('review_retry') or {}).get(repo_name) or {}
        last = retry_book.get(str(number)) or {}
        if last.get('head') == head and now - float(last.get('at') or 0) < review_retry_cooldown:
            lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-retry-cooldown'))
            log_bits.append('review_retry_cooldown=%s' % number)
            return True
        runs = repo_review_runs(repo_name)
        if runs is None:
            return False
        ordered = sorted(
            [r for r in runs if isinstance(r, dict) and r.get('databaseId')],
            key=lambda r: (_iso_epoch(r.get('createdAt')) or 0, int(r.get('databaseId') or 0)),
            reverse=True,
        )
        for run_row in ordered:
            if str(run_row.get('status') or '').lower() in REVIEW_RUN_ACTIVE_STATUSES:
                match = _review_run_matches_pr(run_row, None, number, head, branch)
                if match in ('exact', 'unknown'):
                    lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-run-active'))
                    log_bits.append('review_run_active=%s' % number)
                    return True
        latest_run, latest_meta = None, None
        for run_row in ordered:
            if str(run_row.get('status') or '').lower() in REVIEW_RUN_ACTIVE_STATUSES:
                continue
            match = _review_run_matches_pr(run_row, None, number, head, branch)
            meta = None
            if match == 'unknown' and str(run_row.get('conclusion') or '').lower() == 'failure':
                meta = run_meta_for(repo_name, run_row)
                match = _review_run_matches_pr(run_row, meta, number, head, branch)
            elif match == 'exact' and str(run_row.get('conclusion') or '').lower() == 'failure':
                if not (run_row.get('result') or run_row.get('reason')):
                    meta = run_meta_for(repo_name, run_row)
                    match = _review_run_matches_pr(run_row, meta, number, head, branch)
            if match == 'exact':
                latest_run, latest_meta = run_row, meta
                break
        if latest_run is None:
            if _review_stage_over_budget(state, repo_name, pr_row, head, now):
                lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-no-rerun-target'))
                log_bits.append('review_retry_no_run=%s' % number)
                return True
            return False
        conclusion = str(latest_run.get('conclusion') or '').lower()
        if str(latest_run.get('status') or '').lower() != 'completed' or conclusion not in ('failure', 'skipped'):
            return False
        result_tag = str((latest_meta or {}).get('result') or latest_run.get('result') or latest_run.get('reason') or '').lower()
        is_no_reviewer = result_tag == 'no_reviewer'
        over_budget = _review_stage_over_budget(state, repo_name, pr_row, head, now)
        if not is_no_reviewer and not over_budget:
            return False
        if review_retried >= review_retry_cap:
            lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-retry-cap'))
            log_bits.append('review_retry_cap=%s' % number)
            return True
        if pass_deadline_reached():
            lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-retry-deadline'))
            log_bits.append('review_retry_deadline=%s' % number)
            return True
        builder = builder_pair(pr_row, workers)
        avoid_fam = _avoid_family(builder) if builder else None
        picked = cached_pick('reviewer', avoid_fam)
        chosen = choose_pick(picked, avoid=builder)
        if not chosen:
            lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-no-reviewer'))
            log_bits.append('review_retry_no_reviewer=%s' % number)
            return True
        reason = 'no_reviewer' if is_no_reviewer else 'review_over_budget'
        target_id = str(latest_run.get('databaseId'))
        detail = 'run=%s reason=%s reviewer=%s/%s' % (target_id, reason, chosen[0], chosen[1])
        if dry_run:
            review_retried += 1
            lines.append(_babysit_line(repo_name, number, head, 'review-retry', detail))
            log_bits.append('review_retry=%s' % number)
            return True
        rc = run_rerun(['gh', 'run', 'rerun', target_id, '--repo', repo_name])
        entry = {'head': head, 'at': now, 'run_id': target_id, 'reason': reason, 'ok': rc == 0}
        state.setdefault('review_retry', {}).setdefault(repo_name, {})[str(number)] = entry
        if rc == 0:
            review_retried += 1
            lines.append(_babysit_line(repo_name, number, head, 'review-retry', detail))
            log_bits.append('review_retry=%s' % number)
        else:
            lines.append(_babysit_line(repo_name, number, head, 'skip', 'review-retry-failed'))
            log_bits.append('review_retry_fail=%s:%s' % (number, target_id))
        if persist_state:
            persist_state()
        return True

    def review_gate_open(pr_row, repo_name):
        """Review: PASS at head, or the repo has no online review runner (one API call per repo per pass)."""
        if review_passed_at_head(pr_row):
            return True
        if _pr_has_review_lane(pr_row):
            return False
        if repo_name not in runner_state:
            try:
                data = runner_fetch(repo_name)
                runner_state[repo_name] = 'online' if has_online_review_runner(data) else 'none'
            except Exception:
                runner_state[repo_name] = 'error'
            if runner_state[repo_name] == 'none':
                log_bits.append('review_gate_no_runner_%s' % repo_name)
            elif runner_state[repo_name] == 'error':
                log_bits.append('review_gate_runner_error_%s' % repo_name)
        return runner_state[repo_name] == 'none'

    sibling_rows = []

    def sibling_verifier_skip(pr_row, repo_name):
        """Skip detail when another Run of this coordinator has the verifier, or cannot be read, else ''."""
        if sibling_fetch is None:
            return ''
        if not sibling_rows:
            try:
                sibling_rows.append(sibling_fetch(config))
            except (OrcaReadError, subprocess.SubprocessError, OSError, TypeError, ValueError, KeyError):
                sibling_rows.append(None)
        if sibling_rows[0] is None:
            return 'verifier-runs-unread'
        return 'verifier-live-other-run' if live_verifier_for_pr(pr_row, sibling_rows[0], repo=repo_name) else ''

    def cached_pick(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None):
        key = (role, avoid_family or '', avoid_provider or '', bool(no_ui), host or '')
        if key not in picks:
            kwargs = {}
            if avoid_family:
                kwargs['avoid_family'] = avoid_family
            if avoid_provider:
                kwargs['avoid_provider'] = avoid_provider
            if no_ui:
                kwargs['no_ui'] = True
            if host:
                kwargs['host'] = host
            try:
                picks[key] = pick(role, **kwargs) if kwargs else pick(role)
            except TypeError:
                if 'host' in kwargs:
                    raise
                if 'no_ui' in kwargs:
                    kwargs.pop('no_ui')
                    try:
                        picks[key] = pick(role, **kwargs) if kwargs else pick(role)
                    except TypeError:
                        picks[key] = pick(role)
                else:
                    picks[key] = pick(role)
        return picks[key]

    def secops_lane(repo, pr_row, root, workers_now):
        """Start a secops-finops verifier beside the qa one when this PR needs that Verdict at its head (#2449).
        It shares the pass start counter with the qa lane, so both together stay within babysit.per_pass_cap."""
        nonlocal started
        number, head = pr_row.get('number'), pr_row.get('headRefOid') or ''
        if not run_id or not from_terminal or not root:
            return
        if live_secops_worker(pr_row, workers_now, state, repo):
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-live'))
            return
        mark_key = '%s#%s' % (repo, number)
        marked = (state.get('secops_started') or {}).get(mark_key) or {}
        if marked.get('head') == head and now - (marked.get('at') or 0) < SECOPS_REARM_SECONDS:
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-started'))
            return
        park_key = park_id('secops', repo, number, head)
        if park_is_active(state, park_key, config):
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-parked'))
            return
        reason = secops_required_reason(repo, pr_row)
        if reason is None:
            log_bits.append('secops_issue_unread=%s' % number)
            return
        if not reason:
            return
        builder = builder_pair(pr_row, workers_now)
        avoid_fam = _avoid_family(builder) if builder else None
        if not avoid_fam:
            # No usable Builder metadata: the required secops verifier still starts, on the default pick (no family to avoid).
            log_bits.append('secops_builder_unknown=%s' % number)
        avoid_providers = {'grok'}  # secops-finops never takes Grok or Cursor (usage-gate STRONG_NO_GROK)
        picked = cached_pick(SECOPS_ROLE, avoid_fam, 'grok', no_ui=True)
        chosen = choose_pick(picked, avoid=builder, avoid_providers=avoid_providers)
        if not chosen:
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-no-pick'))
            log_bits.append('secops_pick_fail=%s:%s' % (number, pick_failure_reason(picked, builder)))
            return
        agent, model, tag = chosen
        detail = 'agent=%s model=%s %s' % (agent, model, reason)
        if tag:
            detail = '%s %s' % (detail, tag)
        if started >= cap:
            lines.append(_babysit_line(repo, number, head, 'skip', 'cap'))
            log_bits.append('cap')
            count_refused('host_cap')
            return
        if dry_run:
            lines.append(_babysit_line(repo, number, head, 'secops', detail))
            started += 1
            return
        # Starts made earlier in this pass are not in the worker snapshot, so count them against the host cap.
        if at_max_workers(config, workers_now, slack=1 - started):
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-max-workers'))
            return
        if sibling_fetch is not None:
            if not sibling_rows:
                try:
                    sibling_rows.append(sibling_fetch(config))
                except (OrcaReadError, subprocess.SubprocessError, OSError, TypeError, ValueError, KeyError):
                    sibling_rows.append(None)
            if sibling_rows[0] is None or live_secops_worker(pr_row, sibling_rows[0], None, repo):
                lines.append(_babysit_line(repo, number, head, 'skip', 'secops-live-other-run'))
                return
        # The pass list can be minutes old, so read the open list again just before the start (#1706).
        live_state = pr_open_now(repo, number, pr_state_fetch or pr_fetch)
        if live_state != 'OPEN':
            lines.append(_babysit_line(repo, number, head, 'skip', 'not-open' if live_state else 'state-unknown'))
            return
        if not start_fits_pass(agent_start_cost(agent)):
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-deadline'))
            return
        command = build_babysit_command(config, repo, pr_row, 'secops', agent, model, builder, tag)
        if command is None:
            lines.append(_babysit_line(repo, number, head, 'skip', 'no-root'))
            return
        result = start_worker(command)
        code, why = start_result_parts(result)
        if code != 0:
            suffix = ':' + why if why else ''
            if code in BABYSIT_DEFERRED_EXITS:
                lines.append(_babysit_line(repo, number, head, 'skip', 'secops-start-deferred'))
                log_bits.append('secops_deferred=%s%s' % (number, suffix))
                return
            lines.append(_babysit_line(repo, number, head, 'skip', 'secops-start-failed'))
            log_bits.append('secops_start_fail=%s%s' % (number, suffix))
            if park_failure(state, park_key, why, config, repo=repo, pr=number, head=head):
                notices.append(park_notice('secops', '%s#%s' % (repo, number), why))
            if persist_state:
                persist_state()
            return
        remember_started_dispatch(state, result, 'secops', repo)
        own = _own_row(state, dispatch_id_from_start(result))
        if own is not None:
            own.update(repo=repo, pr=number, head=head, agent=agent, model=model)
            if builder and len(builder) == 2 and builder[0] and builder[1]:
                own['builder_agent'] = builder[0]
                own['builder_model'] = builder[1]
            avoid_fam = _avoid_family(builder)
            if avoid_fam:
                own['avoid_family'] = avoid_fam
        state.setdefault('secops_started', {})[mark_key] = {'head': head, 'at': now}
        started += 1
        count_worker_started()
        count_host_started('', config)
        lines.append(_babysit_line(repo, number, head, 'secops', detail))
        log_bits.append('secops=%s' % number)
        if persist_state:
            persist_state()

    # A closed PR gets per PR work only when a live verifier names it, so a pass does not walk every closed PR (#1841).
    verifier_numbers, verifier_branches = live_verifier_claims(workers)
    rows = []
    for index, repo in enumerate(repos):
        prs = pr_fetch(repo)
        fetch_failed = prs is None
        if fetch_failed:
            log_bits.append('fetch_fail')
            prs = []
        closed = []
        open_numbers = set()
        for pr_row in prs:
            if not isinstance(pr_row, dict):
                continue
            if pr_open_for_dispatch(pr_row):
                open_numbers.add(pr_row.get('number'))
                rows.append((index, pr_row.get('number') or 0, repo, pr_row))
            elif _babysit_closed(pr_row):
                closed.append(pr_row)
        if verifier_numbers - open_numbers or verifier_branches:
            closed_rows = closed_fetch(repo)
            if isinstance(closed_rows, list):
                closed += [r for r in closed_rows if isinstance(r, dict) and _babysit_closed(r)]
        released = set()
        for pr_row in closed:
            number = pr_row.get('number')
            if number in open_numbers or number in released:
                continue
            if number not in verifier_numbers and (pr_row.get('headRefName') or '') not in verifier_branches:
                continue
            if dry_run or not release_closed_verifier(pr_row, workers, state, repo, release_worker):
                continue
            released.add(number)
            lines.append(_babysit_line(repo, number or 0, pr_row.get('headRefOid') or '', 'skip', 'verifier-released'))
            if persist_state:
                persist_state()
        if not fetch_failed and not dry_run:
            unknown_builder_prune(state, repo, open_numbers)
            grok_fallback_prune(state, repo, open_numbers)
            retry_book = (state.get('review_retry') or {}).get(repo)
            if isinstance(retry_book, dict):
                open_keys = {str(n) for n in open_numbers}
                for key in [k for k in retry_book if k not in open_keys]:
                    del retry_book[key]
    # Tier 1 verifiers start before the rest (#1730).
    # A verifier held for the pass end last pass goes first, after tier 1 (#2108).
    rows.sort(key=lambda item: (
        0 if pr_tier(item[3]) == 1 else 1,
        0 if budget_carried(state, 'verifier', item[2], item[3].get('number'), item[3].get('headRefOid') or '') else 1,
        item[0], item[1]))

    standing_cfg = standing_settings(config)
    if standing_io is None:
        standing_io = StandingIO(config)
    open_prs = {(item[2], item[1]): item[3] for item in rows}
    standing_failed = set()
    if standing_cfg['enabled'] and not dry_run:
        standing_failed = standing_housekeeping(config, state, workers, open_prs, standing_io, release_worker, now, log_bits)
        trial_fresh_housekeeping(state, open_prs, now)
        if persist_state:
            persist_state()

    for _index, _number, repo, pr_row in rows:
        number = pr_row.get('number')
        if deadline_hit(log_bits, 'babysit_deadline=%s' % number):
            break
        head = pr_row.get('headRefOid') or ''
        if pr_row.get('isDraft'):
            lines.append(_babysit_line(repo, number, head, 'skip', 'draft'))
            continue
        needs_elon = (config.get('worker_stall') or {}).get('needs_elon_label', 'needs-elon')
        needs_redesign = (config.get('worker_stall') or {}).get('needs_redesign_label', 'needs-redesign')
        hold_label = next((lbl for lbl in (needs_redesign, needs_elon) if pr_has_label(pr_row, lbl)), None)
        if hold_label:
            lines.append(_babysit_line(repo, number, head, 'skip', hold_label))
            continue
        if not re.fullmatch(r'[0-9a-f]{40}', head):
            lines.append(_babysit_line(repo, number, head, 'skip', 'bad-head'))
            continue
        if unknown_builder_parked(state, repo, number, head) and _avoid_family(builder_pair(pr_row, workers)):
            # The Builder line (or a matching dispatch) turned up on the same head: lift the park (#1940).
            unknown_builder_clear(state, repo, number)
            log_bits.append('unknown_builder_cleared=%s' % number)
        if unknown_builder_parked(state, repo, number, head):
            lines.append(_babysit_line(repo, number, head, 'skip', 'unknown-builder-parked'))
            continue
        root = roots.get(repo) if isinstance(roots.get(repo), str) else ''
        repo_root = root if root and os.path.isdir(root) else None
        # Before the per head skip below: a tagged role can FAIL this head after its qa verifier started (#2346).
        if (not dry_run and any(role for role in uncovered_verdict_fails(pr_row) if role)
                and head_checks_status(pr_row) == 'SUCCESS'
                and not rework_needed_at_head(pr_row, None, repo, repo_root=repo_root)):
            stale_role = role_fail_notice(state, repo, pr_row)
            if stale_role:
                notices.append(stale_role)
                if persist_state:
                    persist_state()
        # Verify entry: green Checks and Review PASS at head. The secops verifier runs beside qa-sdet, never instead (#2449).
        # It sits before the per head record below, which skips a head whose qa verifier already started.
        if (head_checks_status(pr_row) == 'SUCCESS' and review_passed_at_head(pr_row)
                and not secops_verdict_at_head(pr_row)
                and not rework_needed_at_head(pr_row, None, repo, repo_root=repo_root)):
            secops_lane(repo, pr_row, root, workers)
        record = babysit_record(state, repo, number)
        reported = record.get('head') == head and record.get('action') == 'report'
        if record.get('head') == head and record.get('action') and not reported:
            failed_did, failed_row = '', None
            if (record.get('action') == 'verifier' and not dry_run and not verdict_posted_for_head(pr_row)
                    and not live_verifier_for_pr(pr_row, workers, state, repo)):
                failed_did, failed_row = dead_verifier(state, workers, repo, number, head)
            if failed_did:
                # The verifier died with no Verdict: release it, then start one fresh verifier. A second
                # death parks the PR (#1221, #1932).
                _own_row(state, failed_did)['startup_handled'] = True
                if failed_row is not None:
                    release_worker(row_for_dispatch(workers, failed_did))
                park_key = park_id('verifier', repo, number, head)
                # A dispatch that is itself a stall restart already was the one retry.
                if _own_row(state, failed_did).get('agent') == 'grok':
                    # The fresh verifier takes the next family and does not use up the one retry (ADR 0003).
                    grok_fallback(state, repo, number, 'verifier ended with no Verdict', file_issue)
                    state['babysit'][repo].pop(str(number), None)
                    log_bits.append('grok_fallback=%s' % number)
                elif not _own_row(state, failed_did).get('retry_of') and startup_retry_taken(state, park_key):
                    state['babysit'][repo].pop(str(number), None)
                    log_bits.append('verifier_startup_retry=%s' % number)
                else:
                    reason = ('verifier failed at startup twice' if worker_startup_failed(failed_row)
                              else 'verifier ended twice with no Verdict')
                    lines.append(_babysit_line(repo, number, head, 'skip', 'start-failed'))
                    if park_failure(state, park_key, reason, config, repo=repo, pr=number, head=head):
                        notices.append(park_notice('verifier', '%s#%s' % (repo, number), reason, None))
                    if persist_state:
                        persist_state()
                    continue
            else:
                lines.append(_babysit_line(repo, number, head, 'skip', 'already'))
                continue
        try:
            owner = owner_check(pr_row, repo_root=repo_root)
        except TypeError:
            owner = owner_check(pr_row)
        if owner == 'error':
            lines.append(_babysit_line(repo, number, head, 'skip', 'owner-check-error'))
            log_bits.append('owner_check_error=%s' % number)
            continue
        if owner and not reported:
            # Report once per head, then fall through: the Verdict is still needed, only ship waits for the owner.
            lines.append(_babysit_line(repo, number, head, 'report', owner))
            notices.append(Urgent(
                'owner-only path on %s#%s (%s); verify only, ship waits for the owner' % (repo, number, owner)
            ))
            log_bits.append('report=%s' % number)
            if not dry_run:
                babysit_mark(state, repo, number, head, 'report')
                if persist_state:
                    persist_state()
        status = head_checks_status(pr_row)
        needs_fix = rework_needed_at_head(pr_row, None, repo, repo_root=repo_root)
        ready = (
            status == 'SUCCESS'
            and not needs_fix
            and pr_row.get('mergeable') not in ('CONFLICTING', 'UNKNOWN')
            and pr_checks_all_success(pr_row)
            and pr_verdict_valid_for_head(pr_row, repo_root=repo_root)
        )
        if (status == 'SUCCESS' and not verdict_posted_for_head(pr_row) and not needs_fix
                and review_gate_open(pr_row, repo)):
            # ship.sh refuses an unanswered qa FAIL on every lane, so such a PR does not wait for the auto-ship (#2346).
            qa_fail = '' in uncovered_verdict_fails(pr_row)
            if not qa_fail and tier0_ship_pending(config, state, repo, pr_row):
                lines.append(_babysit_line(repo, number, head, 'skip', 'tier0-ship'))
                continue
            # A template-sync-pr.sh PR has no builder family, so it waits for the --mechanical auto-ship (#2804).
            if not qa_fail and template_sync_mechanical_ready(pr_row) and auto_ship_pending(config, state, repo, pr_row):
                lines.append(_babysit_line(repo, number, head, 'skip', 'template-sync-ship'))
                continue
            # A size:S PR never gets a verifier: it ships on a cold Review PASS and green Checks (#2259). A Review PASS
            # model=none is no review, so it waits for the builder to rerun pr-review.sh; stage_budget flags it if that stalls.
            # Like tier 0, a verifier starts once the auto-ship tried this head or when this repo is not auto-shipped.
            small_lane = '' if qa_fail else small_lane_no_verifier(repo, pr_row)
            if small_lane and auto_ship_pending(config, state, repo, pr_row):
                lines.append(_babysit_line(repo, number, head, 'skip',
                                           small_lane if cold_review_passed_at_head(pr_row) else small_lane + '-needs-cold-review'))
                continue
            kind, role = 'verifier', 'qa-sdet'
        elif needs_fix:
            if release_idle_rework_verifier(
                pr_row, workers, state, repo, now, term_times, release_worker,
            ):
                lines.append(_babysit_line(repo, number, head, 'skip', 'verifier-released'))
                if not dry_run and persist_state:
                    persist_state()
            else:
                lines.append(_babysit_line(repo, number, head, 'skip', 'needs-fix'))
            continue
        elif ready or (status == 'SUCCESS' and verdict_posted_for_head(pr_row)):
            detail = 'ready' if ready else 'has-verdict'
            lines.append(_babysit_line(repo, number, head, 'skip', detail))
            continue
        else:
            if (status == 'SUCCESS' and not review_passed_at_head(pr_row)
                    and not needs_fix and not verdict_posted_for_head(pr_row)
                    and maybe_retry_review(repo, pr_row, head)):
                continue
            lines.append(_babysit_line(repo, number, head, 'skip', 'pending'))
            continue
        if kind == 'verifier' and body_gate_blocks_verifier(
            pr_row, workers, state, repo, dry_run, notify_worker, lines, head, log_bits,
            config=None if dry_run else config,
        ):
            if not dry_run and persist_state:
                persist_state()
            continue
        if not run_id or not from_terminal or not root:
            lines.append(_babysit_line(repo, number, head, 'skip', 'no-root'))
            log_bits.append('skip_root=%s' % number)
            continue
        if kind == 'verifier' and live_verifier_for_pr(pr_row, workers, state, repo):
            route = route_rework_head(
                pr_row, workers, state, repo, now, term_times, release_worker, notify_worker,
            )
            detail = {'sticky': 'verifier-sticky', 'released': 'verifier-released'}.get(route, 'verifier-live')
            lines.append(_babysit_line(repo, number, head, 'skip', detail))
            if route in ('sticky', 'released', 'recorded') and not dry_run and persist_state:
                persist_state()
            continue
        other = sibling_verifier_skip(pr_row, repo) if kind == 'verifier' else ''
        if other:
            lines.append(_babysit_line(repo, number, head, 'skip', other))
            log_bits.append('%s=%s' % (other.replace('-', '_'), number))
            continue
        park_key = park_id('verifier', repo, number, head)
        if park_is_active(state, park_key, config):
            lines.append(_babysit_line(repo, number, head, 'skip', 'parked'))
            continue
        # A tier 1 verifier is outside the per pass cap (#1730).
        step = 0 if kind == 'verifier' and pr_tier(pr_row) == 1 else 1
        if started >= cap and step:
            lines.append(_babysit_line(repo, number, head, 'skip', 'cap'))
            log_bits.append('cap')
            count_refused('host_cap')
            continue
        builder = builder_pair(pr_row, workers)
        if builder and kind == 'verifier' and not builder_pair_from_body(pr_row):
            log_bits.append('builder_from_dispatch=%s:%s/%s' % (number, builder[0], builder[1]))
            if not dry_run:
                log_fleet_watch('%s#%s head %s: no Builder line in the PR body, builder taken from its dispatch: agent=%s model=%s'
                                % (repo, number, head[:8], builder[0], builder[1]))
        avoid = builder if kind == 'verifier' else None
        avoid_fam = _avoid_family(avoid) if avoid else None
        if kind == 'verifier' and not avoid_fam:
            lines.append(_babysit_line(repo, number, head, 'skip', 'unknown-builder-family'))
            log_bits.append('unknown_builder=%s' % number)
            count_refused('builder')
            if not dry_run and unknown_builder_refused(state, repo, number, head):
                notices.append(Urgent(
                    '%s#%s head %s: no builder agent and model, so no verifier family can be chosen; '
                    'skipped until the head changes (add a Builder: line to the PR body and push)' % (repo, number, head[:8])))
                if persist_state:
                    persist_state()
            continue
        # A PR whose Grok verifier was refused takes the next family without looping (ADR 0003, #2374).
        avoid_providers = set()
        if kind == 'verifier' and (grok_taken or grok_fell_back(state, repo, number)):
            avoid_providers.add('grok')
        avoid_prov = 'grok' if 'grok' in avoid_providers else None
        no_ui = kind == 'verifier' and not pr_needs_browser(repo, pr_row)
        remote_host = None
        picked = cached_pick(role, avoid_fam, avoid_prov, no_ui=no_ui)
        chosen = choose_pick(picked, avoid=avoid, avoid_providers=avoid_providers)
        if kind == 'verifier' and (not chosen or chosen[2] == 'same-family-different-model'):
            remote_hit = find_remote_agy_verifier(
                config, role, avoid_fam, avoid_prov, no_ui, avoid, avoid_providers, cached_pick
            )
            if remote_hit is not None:
                _ra, _rm, _rt, picked, remote_host = remote_hit
                chosen = (_ra, _rm, _rt)
                log_bits.append('remote_agy_host=%s:%s' % (number, remote_host))
        if not chosen:
            why = pick_failure_reason(picked, avoid)
            lines.append(_babysit_line(repo, number, head, 'skip', 'no-pick'))
            log_bits.append('pick_fail=%s:%s' % (number, why))
            count_refused('builder' if why == 'builder' else 'usage_gate')
            continue
        agent, model, tag = chosen
        detail = 'agent=%s model=%s' % (agent, model)
        if tag:
            detail = '%s %s' % (detail, tag)
        action = 'verifier' if kind == 'verifier' else 'fixer'
        if dry_run:
            grok_taken = grok_taken or (kind == 'verifier' and agent == 'grok')
            lines.append(_babysit_line(repo, number, head, action, detail))
            started += step
            continue
        if not start_fits_pass(agent_start_cost(agent)):
            lines.append(_babysit_line(repo, number, head, 'skip', 'deadline'))
            log_bits.append('start_deadline=%s' % number)
            held = budget_skip(state, 'verifier', repo, number, head)
            if held >= BUDGET_SKIP_ALERT:
                notices.append(budget_gap_line('verifier', repo, number, held))
            if persist_state:
                persist_state()
            continue
        budget_skip_clear(state, 'verifier', repo, number)
        if kind == 'verifier':
            # The pass list can be minutes old and may be cached, so read the open list again just before the start (#1706).
            live_state = pr_open_now(repo, number, pr_state_fetch or pr_fetch)
            if live_state != 'OPEN':
                lines.append(_babysit_line(repo, number, head, 'skip', 'not-open' if live_state else 'state-unknown'))
                log_bits.append('not_open=%s' % number)
                continue
        headroom = _pick_headroom(picked)
        if kind == 'verifier' and standing_cfg['enabled'] and agent == 'antigravity' \
                and not remote_host and (repo, number) not in standing_failed:
            routed = standing_route(
                config, state, workers, repo, pr_row, builder, tag, open_prs, standing_io, start_worker,
                release_worker, now, term_times, log_bits, headroom,
            )
            if routed in ('assigned', 'started'):
                babysit_mark(state, repo, number, head, action)
                started += step if routed == 'started' else 0
                if routed == 'started':
                    count_worker_started()
                else:
                    count_started()
                lines.append(_babysit_line(repo, number, head, action, detail + ' standing=' + routed))
                log_bits.append('standing_%s=%s' % (routed, number))
                if persist_state:
                    persist_state()
                continue
        # A verifier for a Review PASS head may take one seat over work_order.max_workers, so merges are not blocked (#1957).
        if kind == 'verifier' and at_max_workers(config, workers, slack=1 if review_passed_at_head(pr_row) else 0, host_loads=pass_host_loads()):
            lines.append(_babysit_line(repo, number, head, 'skip', 'max-workers'))
            log_bits.append('max_workers=%s' % number)
            count_refused(MAX_WORKERS_REASON)
            continue
        command = build_babysit_command(config, repo, pr_row, kind, agent, model, builder, tag, on_host=remote_host)
        if command is None:
            lines.append(_babysit_line(repo, number, head, 'skip', 'no-root'))
            continue
        # No start_allowed hold here: a verifier starts on Review PASS within the usage gate and host caps (owner 2026-11-25, #1838).
        # start_fits_pass above still holds a start that would end past PASS_HARD_END (#1820).
        started_worker = start_worker(command)
        code, reason = start_result_parts(started_worker)
        # An Orca fence on fleet-watch's own terminal (#1170) is not a provider fault: it parks and hands off as before.
        grok_verifier = kind == 'verifier' and agent == 'grok' and 'consumer_fenced' not in (reason or '')
        if (code != 0 and code not in BABYSIT_DEFERRED_EXITS and not grok_verifier
                and startup_failure_text(reason) and startup_retry_taken(state, park_key)):
            log_bits.append('startup_retry=%s' % number)
            started_worker = start_worker(command)
            code, reason = start_result_parts(started_worker)
        if code != 0:
            suffix = ':' + reason if reason else ''
            if grok_verifier:
                # No park: the next pass starts this PR on the next family. A deferred start files no issue.
                grok_fallback(state, repo, number, None if code in BABYSIT_DEFERRED_EXITS else reason or 'start failed',
                              file_issue)
                lines.append(_babysit_line(repo, number, head, 'skip', 'grok-fallback'))
                log_bits.append('grok_fallback=%s%s' % (number, suffix))
                if persist_state:
                    persist_state()
                continue
            if code in BABYSIT_DEFERRED_EXITS:
                # The usage gate or host placement said wait. That is not a failed start, so the next pass retries.
                lines.append(_babysit_line(repo, number, head, 'skip', 'start-deferred'))
                log_bits.append('start_deferred=%s%s' % (number, suffix))
                continue
            lines.append(_babysit_line(repo, number, head, 'skip', 'start-failed'))
            log_bits.append('start_fail=%s%s' % (number, suffix))
            if standing_cfg['enabled'] and action == 'verifier':
                trial_event('start_fail', 'fresh', now=now, repo=repo, pr=number, head=head, reason=reason)
            if park_failure(state, park_key, reason, config, repo=repo, pr=number, head=head):
                notices.append(handoff_notice(state, now, 'verifier', repo, number, reason, command, head))
            continue
        # The cached pick was read before this start, so the rest of the pass counts the Grok slot as taken.
        grok_taken = grok_taken or (kind == 'verifier' and agent == 'grok')
        babysit_mark(state, repo, number, head, action)
        if action == 'verifier':
            remember_started_dispatch(state, started_worker, 'verifier', repo)
            own = _own_row(state, dispatch_id_from_start(started_worker))
            if own is not None:
                own.update(repo=repo, pr=number, head=head, agent=agent, model=model)
                if builder and len(builder) == 2 and builder[0] and builder[1]:
                    own['builder_agent'] = builder[0]
                    own['builder_model'] = builder[1]
                avoid_fam = _avoid_family(builder)
                if avoid_fam:
                    own['avoid_family'] = avoid_fam
            _verifier_head_bucket(state, repo)[str(number)] = head
            if standing_cfg['enabled']:
                did = dispatch_id_from_start(started_worker)
                state.setdefault('fresh_verifiers', {})[did or '%s#%s@%s' % (repo, number, head)] = {
                    'repo': repo, 'pr': number, 'head': head, 'started_at': now, 'headroom': headroom,
                }
                trial_event('start', 'fresh', now=now, dispatch_id=did, repo=repo, pr=number, head=head,
                            headroom_pct='' if headroom is None else headroom)
        started += step
        count_worker_started()
        count_host_started(remote_host or '', config)
        gap = review_to_verifier_s(pr_row, head, now) if action == 'verifier' else None
        lines.append(_babysit_line(repo, number, head, action, detail if gap is None else '%s review_to_verifier_s=%d' % (detail, gap)))
        log_bits.append('%s=%s' % (action, number))
        if gap is not None:
            log_bits.append('review_to_verifier_s=%d' % gap)
        if persist_state:
            persist_state()
    return notices, lines, log_bits


FAILURE_STREAK_PASSES = 3


def failure_streak_notices(state, key, failing, text):
    """One notice when `key` fails for 3 passes in a row; none again until a pass clears it."""
    streaks = state.setdefault('failure_streaks', {})
    if not failing:
        streaks.pop(key, None)
        return []
    entry = streaks.setdefault(key, {'passes': 0, 'notified': False})
    entry['passes'] += 1
    if entry['passes'] >= FAILURE_STREAK_PASSES and not entry['notified']:
        entry['notified'] = True
        return [Urgent('%s (%d passes in a row)' % (text, entry['passes']))]
    return []


ISSUE_DEFER_ESCALATE_PASSES = 3  # owner 2026-11-24 (#1778): the same deferral reason for 3 passes goes to elon
ISSUE_DEFER_GAP_SECONDS = 1800  # a longer gap between two deferrals starts the pass count over
PR_UNOWNED_SECONDS = 3600  # a PR with no live owner worker and no progress this long goes to elon


def _is_dotfiles_repo(repo):
    return str(repo).rsplit('/', 1)[-1] == 'dotfiles'


def note_scan_stop(state, now, reason):
    """The issue scan stopped before it could look at every ready issue (#2260)."""
    state['issue_scan_stop'] = {'reason': re.sub(r'[,;\s]+', ' ', str(reason or 'unknown')).strip()[:80] or 'unknown', 'at': now}


def skip_reason_text(reason):
    """One clean line of at most 80 characters (#2260). A brief_lint reason keeps up to 160, so elon-tick's W5 line
    names every missing part, never a cut one (#2310)."""
    text = re.sub(r'[,;\s]+', ' ', str(reason or 'unknown')).strip()
    return text[:160 if text.startswith('brief_lint') else 80] or 'unknown'


def note_issue_skip(state, now, repo, number, reason):
    """Record why the scan did not start a ready issue, for elon-tick to print (#2260).

    Its own key: no pass count, no notice, no log bit, no dotfiles hold. Nothing in fleet-watch reads it."""
    reason = skip_reason_text(reason)
    book = state.setdefault('issue_scan_skips', {}).setdefault(repo, {})
    for key in [k for k, e in book.items() if now - float(e.get('at', 0)) > ISSUE_DEFER_GAP_SECONDS]:
        book.pop(key)
    book[str(number)] = {'reason': reason, 'at': now}


def native_blocker_labels(issue, repo):
    """Names of the open issues GitHub's own blocked-by link lists, or [] when it names none."""
    nodes = issue.get('blockedBy')
    nodes = nodes.get('nodes') if isinstance(nodes, dict) else None
    out = []
    for node in nodes or []:
        if isinstance(node, dict) and (node.get('state') or '').upper() in ('', 'OPEN') and node.get('number'):
            ref_repo = (node.get('repository') or {}).get('nameWithOwner') or repo
            out.append(_blocker_label((ref_repo, int(node['number'])), repo))
    return out


def defer_issue(state, now, repo, number, reason, deferred, notices, log_bits, persist_state=None):
    """Record that a ready issue was not started this pass (#1778).

    Counts consecutive passes with the same reason and escalates to elon on the third. A dotfiles
    issue is also written to state['dotfiles_deferred'], which worker-startup reads so that a
    dotfiles issue that cannot start does not hold back other repos."""
    reason = skip_reason_text(reason)
    deferred.append(reason)
    log_bits.append('issue_deferred=%d:%s' % (number, reason))
    note_issue_skip(state, now, repo, number, reason)
    book = state.setdefault('issue_scan_deferred', {})
    repo_book = book.setdefault(repo, {})
    for key in [k for k, e in repo_book.items() if now - float(e.get('at', 0)) > ISSUE_DEFER_GAP_SECONDS]:
        repo_book.pop(key)
    entry = repo_book.get(str(number))
    if entry and entry.get('reason') == reason:
        if entry.get('at') != now:
            entry['passes'] = int(entry.get('passes', 1)) + 1
        entry['at'] = now
    else:
        entry = repo_book[str(number)] = {'reason': reason, 'passes': 1, 'at': now}
    # Waiting at max_workers or target_workers is the ceiling working, not a stuck start, so it never escalates (#1957, #2454).
    if entry['passes'] >= ISSUE_DEFER_ESCALATE_PASSES and not entry.get('notified') and reason not in (MAX_WORKERS_REASON, 'target_workers'):
        entry['notified'] = True
        notices.append(Urgent('%s #%d deferred %d passes in a row (%s): elon resolves it this wake' % (
            repo, number, entry['passes'], reason)))
    if _is_dotfiles_repo(repo):
        state.setdefault('dotfiles_deferred', {})[str(number)] = now
    if persist_state:
        persist_state()


def clear_issue_deferral(state, repo, number):
    state.get('issue_scan_deferred', {}).get(repo, {}).pop(str(number), None)
    state.get('issue_scan_skips', {}).get(repo, {}).pop(str(number), None)
    state.get('dotfiles_deferred', {}).pop(str(number), None)


def pr_has_owner_worker(workers, pr_row):
    """A live non verifier worker on the PR: its number or branch, or a `#<issue>|` title for an issue the PR closes or refs (#1778)."""
    number = pr_row.get('number')
    body = pr_row.get('body') or ''
    branch = pr_row.get('headRefName') or ''
    issues = set(re.findall(r'(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\s*:?\s+(?:[\w.-]+/[\w.-]+)?#(\d+)', body, re.I))
    issues |= set(re.findall(r'(?<!\d)(\d{2,})(?!\d)', branch))
    for w in workers or ():
        if not isinstance(w, dict) or not worker_row_is_live(w) or _worker_titled_verifier(w):
            continue
        title = str(w.get('_task_title') or w.get('title') or '')
        match = re.match(r'#(\d+)\|', title)
        if match and (match.group(1) in issues or match.group(1) == str(number)):
            return True
    return pr_has_live_fix_worker([w for w in workers or () if isinstance(w, dict) and not _worker_titled_verifier(w)], pr_row)


def pr_unowned_notice(state, now, repo, pr_row, workers):
    """An Urgent line once per head for a PR with no live owner worker and no progress for 60 minutes, else None (#1778)."""
    updated = _iso_epoch(pr_row.get('updatedAt'))
    if updated is None or now - updated < PR_UNOWNED_SECONDS:
        return None
    if pr_has_owner_worker(workers, pr_row):
        return None
    head = pr_row.get('headRefOid') or ''
    noted = state.setdefault('issue_scan_pr_unowned', {}).setdefault(repo, {})
    key = str(pr_row['number'])
    if noted.get(key) == head:
        return None
    noted[key] = head
    return Urgent('%s #%d has no live owner worker and no progress for %d minutes: elon resolves it this wake' % (
        repo, pr_row['number'], int((now - updated) // 60)))


STALE_IN_PROGRESS_SECONDS = 30 * 60  # non-tracking status:進行中 with no live worker and no open PR (#3272)
STALE_IN_PROGRESS_REPEAT_SECONDS = 30 * 60


def stale_in_progress_notices(
    state, now, repo, claimed_issues, workers, live_term_issues, pending_numbers, pr_list_fn, restarted_numbers, log_bits,
):
    """Digest lines for non-tracking status:進行中 issues idle >30m with no live worker and no open PR (#3272)."""
    book = state.setdefault('issue_scan_stale_in_progress', {}).setdefault(repo, {})
    seen = book.setdefault('seen', {})
    last_active = book.setdefault('last_active', {})
    notified = book.setdefault('notified', {})
    current_keys = set()
    notices = []
    pending_set = set(pending_numbers or ())
    restarted_set = set(restarted_numbers or ())
    prs_loaded = False
    prs = None

    for claimed in claimed_issues or ():
        if not isinstance(claimed, dict):
            continue
        number = claimed.get('number')
        if not isinstance(number, int) or isinstance(number, bool):
            continue
        key = str(number)
        if number in restarted_set:
            continue
        if 'tracking' in _issue_label_names(claimed):
            continue
        current_keys.add(key)
        is_live = (
            issue_has_live_dispatch(workers, number)
            or number in (live_term_issues or ())
            or number in pending_set
        )
        if is_live:
            last_active[key] = now
            seen.pop(key, None)
            notified.pop(key, None)
            continue
        updated = _iso_epoch(claimed.get('updatedAt'))
        active_at = last_active.get(key)
        if updated is not None:
            idle_since = max(updated, float(active_at)) if active_at is not None else updated
        elif active_at is not None:
            idle_since = float(active_at)
        else:
            idle_since = float(seen.setdefault(key, now))
        age = now - idle_since
        if age < STALE_IN_PROGRESS_SECONDS:
            continue
        if not prs_loaded:
            prs = pr_list_fn()
            prs_loaded = True
        if prs is None:
            continue
        if open_pr_for_issue(prs, number) is not None:
            seen.pop(key, None)
            notified.pop(key, None)
            continue
        log_bits.append('issue_stale_in_progress=%d' % number)
        prev = notified.get(key)
        if prev is None or now - float(prev) >= STALE_IN_PROGRESS_REPEAT_SECONDS:
            notified[key] = now
            notices.append(
                'stale %s %s #%d: no live worker and no open PR for %d minutes'
                % (ISSUE_CLAIM_LABEL, repo, number, int(age // 60))
            )

    for store in (seen, last_active, notified):
        for old_key in [k for k in store if k not in current_keys]:
            store.pop(old_key, None)
    return notices


HANDOFF_ESCALATE_SECONDS = 15 * 60  # an open handoff with no matching worker this long goes to elon as an escalation (#2242)
HANDOFF_REPEAT_SECONDS = 30 * 60  # and again every 30 minutes until its worker starts or its PR closes


def handoff_notice(state, now, kind, repo, number, reason, command, head=''):
    """park_notice for a parked start. A handoff (an Orca fenced start, #1170) also stays open in
    state['open_handoffs'] until a matching worker is seen (#2242). head is the PR head of a verifier or rework start."""
    notice = park_notice(kind, '%s#%s' % (repo, number), reason, command)
    if str(notice).startswith('handoff '):
        book = state.setdefault('open_handoffs', {})
        key = '%s|%s#%s' % (kind, repo, number)
        entry = book.get(key)
        if not isinstance(entry, dict) or (head and entry.get('head') and entry['head'] != head):
            entry = {'kind': kind, 'repo': repo, 'number': int(number), 'since': now}  # a new head opens a new handoff
        entry['line'] = str(notice)
        entry['command'] = handoff_command(command)
        if head:
            entry['head'] = head
        book[key] = entry
    return notice


def handoff_queue_path(state_path):
    """The handoff queue beside the state file, read by script/handoff-runner.sh from the coordinator terminal (#2243)."""
    return Path(os.environ.get('HANDOFF_QUEUE_FILE') or Path(state_path).with_name('handoff-queue.jsonl'))


HANDOFF_REQUEUE_SECONDS = 300  # an open handoff is queued again this long after its last write (the runner drops refusals)


def enqueue_handoffs(state, path, now):
    """Append each open handoff whose command is not queued yet (a new one, or a new head) as one JSON line (#2243).
    The runner drops a start that was deferred or failed, so a handoff still open HANDOFF_REQUEUE_SECONDS after its
    last write is queued again; it stops when the handoff settles (live worker, closed PR or issue, moved head).

    Append only: the runner claims the file by renaming it, and keeps the last line per key, so a new head replaces the
    older command. Returns the keys written. A failed write leaves them unqueued for the next pass."""
    book = state.get('open_handoffs')
    if not isinstance(book, dict):
        return []
    fresh = [(key, entry) for key, entry in book.items()
             if isinstance(entry, dict) and entry.get('command')
             and (entry.get('queued') != entry['command']
                  or now - float(entry.get('queued_at') or 0) >= HANDOFF_REQUEUE_SECONDS)]
    if not fresh:
        return []
    lines = ''.join(json.dumps({'key': key, 'kind': entry.get('kind'), 'repo': entry.get('repo'),
                                'number': entry.get('number'), 'command': entry['command'], 'queued_at': now},
                               sort_keys=True) + '\n' for key, entry in fresh)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, 'a', encoding='utf-8') as handle:
            handle.write(lines)
    except OSError as error:
        print('fleet-watch: handoff queue not written: %s' % (error,), file=sys.stderr)
        return []
    for _key, entry in fresh:
        entry['queued'], entry['queued_at'] = list(entry['command']), now
    return [key for key, _entry in fresh]


def _handoff_settled(entry, workers, state, pr_row, closed_issues):
    """True when the handoff's worker is live (the duplicate refusal's match, #1960), its PR or issue is closed, the PR head
    moved on, or a verifier's Verdict is posted for the head.
    pr_row is the PR's row, False when the PR is known not open, None when unknown."""
    kind, repo, number = entry.get('kind'), entry.get('repo'), entry.get('number')
    if kind == 'issue':
        return issue_has_live_dispatch(workers, number) or number in (closed_issues or ())
    if pr_row is False:
        return True
    if pr_row is None:
        return False
    if str(pr_row.get('state') or 'OPEN').upper() != 'OPEN':
        return True
    if entry.get('head') and pr_row.get('headRefOid') and pr_row['headRefOid'] != entry['head']:
        return True  # the head moved on: the handoff's command is for an old head
    if kind == 'verifier' and verdict_posted_for_head(pr_row):
        return True  # a verifier ran between two passes and posted its Verdict
    if kind == 'verifier':
        return live_verifier_for_pr(pr_row, workers, state, repo)
    return pr_has_owner_worker(workers, pr_row)


def open_handoff_pass(state, now, workers, pr_of, closed_issues_of, escalate):
    """Each open handoff with no matching worker: a digest line with its age every pass, one escalation at
    15 minutes, then one every 30 minutes (#2242). A settled handoff leaves the book.

    pr_of(repo, number) is the PR row, False when it is not open, None when unknown. closed_issues_of(repo) is a set
    of closed issue numbers. escalate(text) sends one escalation and returns True when it was sent; a failed send
    falls back to an Urgent line. Returns the notices."""
    book = state.get('open_handoffs')
    if not isinstance(book, dict):
        return []
    notices = []
    closed = {}
    for key in list(book):
        entry = book[key]
        if not isinstance(entry, dict) or not entry.get('repo'):
            book.pop(key)
            continue
        repo = entry['repo']
        pr_row = None
        if entry.get('kind') == 'issue':
            if repo not in closed:
                closed[repo] = closed_issues_of(repo) or set()
        else:
            pr_row = pr_of(repo, entry.get('number'))
        if _handoff_settled(entry, workers, state, pr_row, closed.get(repo)):
            book.pop(key)
            continue
        since = entry.get('since')
        since = float(now if isinstance(since, bool) or not isinstance(since, (int, float)) else since)
        if since >= now:
            continue  # this pass printed the handoff line itself
        minutes = int((now - since) // 60)
        line = '%s (open %d min, no worker yet)' % (entry.get('line') or 'handoff %s' % key, minutes)
        notices.append(Relisted(line, 'open_handoff|' + key))
        last = entry.get('escalated_at')
        if now - since >= HANDOFF_ESCALATE_SECONDS and (last is None or now - float(last) >= HANDOFF_REPEAT_SECONDS):
            entry['escalated_at'] = now
            if not escalate(line):
                notices.append(Urgent(line))
    return notices


def handoff_escalation_sender(config, rpc_call=None, subject='handoff waiting for a start'):
    """escalate(text) for open_handoff_pass and stage_budget_pass: one `orchestration send --type escalation` to the
    configured run."""
    def escalate(text):
        runs = config_runs(config)
        run_id = (runs[0].get('id') or '') if runs else ''
        sender = terminal_handle_for_configured_run(config, run_id)
        if not run_id or not sender:
            return False
        try:
            (rpc_call or rpc)('orchestration', 'send', '--to', 'run:%s' % run_id, '--run', run_id, '--from', sender,
                              '--type', 'escalation', '--subject', subject, '--body', text)
        except SEND_ERRORS as error:
            log_send_failed('run:%s' % run_id, error)
            return False
        log_send_ok()
        return True
    return escalate


# Stage budgets in minutes per size (#2244, owner decision 2026-12-01). An issue with no size label is M.
STAGE_BUDGET_MINUTES = {
    'S': {'Build': 15, 'Review': 5, 'Verify': 7, 'Merge': 3, 'Total': 30},
    'M': {'Build': 25, 'Review': 6, 'Verify': 10, 'Merge': 4, 'Total': 45},
    'L': {'Build': 35, 'Review': 8, 'Verify': 12, 'Merge': 5, 'Total': 60},
}
_STAGES = ('Build', 'Review', 'Verify', 'Merge')


def _receipt_at(pr, label, head):
    """Epoch of the newest PASS receipt of label at head, else None."""
    comments = [c for c in (pr.get('comments') or []) if isinstance(c, dict)]
    if rs.newest_receipt_kind(comments, label, head) != 'PASS':
        return None
    return _iso_epoch((rs.newest_comment_receipt(comments, label, head) or {}).get('createdAt'))


def _checks_green_at(pr, head):
    """When the head checks went green: the Checks PASS receipt, else the last head check to complete. None if unknown."""
    at = _receipt_at(pr, 'Checks', head)
    if at is not None:
        return at
    done = [_iso_epoch(c.get('completedAt')) for c in pr.get('statusCheckRollup') or []
            if isinstance(c, dict) and _is_head_check(c)]
    done = [d for d in done if d is not None]
    return max(done) if done else None


def builder_started_at(pr_row, started_rows):
    """Earliest logged start of a builder dispatch titled `#<issue>|` for an issue the PR closes, else None."""
    issues = set(_CLOSING_REF.findall(pr_row.get('body') or ''))
    starts = []
    for row in (started_rows or {}).values():
        title = str(row.get('title') or '')
        match = _NEW_TITLE_RE.match(title)
        if match and match.group(1) in issues and not _worker_titled_verifier({'_task_title': title}) \
                and isinstance(row.get('started'), (int, float)):
            starts.append(float(row['started']))
    return min(starts) if starts else None


def pr_stage_clock(entry, pr, now):
    """(stage, started) for an open PR from its receipts at the current head, updating entry's head and round.

    Build runs from builder dispatch to checks green; Review to Review PASS; Verify to Verdict PASS; Merge to merged.
    A new head after the PR reached Review is a rework round: Review restarts at the head's first sighting and Verify at
    its Review PASS, while the Total keeps its start."""
    head = pr.get('headRefOid') or ''
    if entry.get('head') != head:
        if entry.get('head') and entry.get('reached') in ('Review', 'Verify', 'Merge'):
            entry['round'] = int(entry.get('round') or 0) + 1
        entry['head'], entry['head_at'], entry['reached'] = head, now, 'Build'
    verdict_at = _receipt_at(pr, 'Verdict', head)
    review_at = _receipt_at(pr, 'Review', head) if review_passed_at_head(pr) else None
    if verdict_at is not None:
        stage, started = 'Merge', verdict_at
    elif review_at is not None:
        stage, started = 'Verify', review_at
    elif entry.get('round'):
        stage, started = 'Review', entry['head_at']
    else:
        green_at = _checks_green_at(pr, head) if head_checks_status(pr) == 'SUCCESS' else None
        stage, started = ('Review', green_at) if green_at is not None else ('Build', entry['start'])
    if _STAGES.index(stage) > _STAGES.index(entry.get('reached') or 'Build'):
        entry['reached'] = stage
    return stage, started


def _stage_cause(stage, pr, entry, workers, repo):
    """The likely cause named in an escalation."""
    if head_checks_status(pr) == 'FAILURE':
        return 'Checks FAIL'
    if stage == 'Verify':
        return 'verifier running long' if live_verifier_for_pr(pr, workers, repo=repo) else 'no verifier start'
    if stage == 'Review':
        return 'rework round %d' % entry['round'] if entry.get('round') else 'no reviewer'
    if stage == 'Merge':
        return 'not shipped after Verdict PASS'
    return 'checks not green'


def pr_owner_handle(workers, pr_row):
    """The terminal of a live non verifier worker that owns the PR (pr_has_owner_worker's match), else ''."""
    for w in workers or ():
        if isinstance(w, dict) and worker_terminal_handle(w) and pr_has_owner_worker([w], pr_row):
            return worker_terminal_handle(w)
    return ''


def stage_budget_pass(state, now, repo, prs, workers, size_of, nudge, escalate, started_rows=None):
    """Track each open PR's stage against its size budget (#2244).

    First pass a stage (or the Total) is over its budget: one nudge to the owner worker. At twice the budget: one
    escalation to the coordinator naming the likely cause; a failed send falls back to an Urgent line. Every PR over
    budget gets one digest line per pass. prs is the repo's open PR list; None (not fetched) keeps the state as is.
    Returns notices."""
    if not isinstance(prs, list):
        return []
    book = state.setdefault('stage_budget', {}).setdefault(repo, {})
    open_rows = {str(r.get('number')): r for r in prs if isinstance(r, dict) and r.get('number')
                 and str(r.get('state') or 'OPEN').upper() == 'OPEN'}
    for key in [k for k in book if k not in open_rows]:
        del book[key]  # merged or closed
    notices = []
    for key, pr in open_rows.items():
        if pass_deadline_reached():
            break
        if pr.get('isDraft') or pr_has_label(pr, 'needs-elon'):
            continue
        entry = book.setdefault(key, {})
        start = builder_started_at(pr, started_rows)
        created = _iso_epoch(pr.get('createdAt'))
        candidates = [t for t in (entry.get('start'), start, created) if isinstance(t, (int, float))]
        if not candidates:
            continue
        entry['start'] = min(candidates)  # a later worker for the same issue never moves the Total start
        size = entry.get('size')
        if size not in STAGE_BUDGET_MINUTES:
            size = size_of(repo, pr)
            if size in STAGE_BUDGET_MINUTES:
                entry['size'] = size  # unknown is never cached
        budget = STAGE_BUDGET_MINUTES.get(size) or STAGE_BUDGET_MINUTES['M']
        stage, started = pr_stage_clock(entry, pr, now)
        head = entry['head']
        sent = entry.setdefault('sent', {})
        over = []
        for name, since, sent_key in ((stage, started, '%s|%s' % (stage, head if stage != 'Build' else '')),
                                      ('Total', entry['start'], 'Total')):
            minutes = int((now - since) // 60)
            limit = budget[name]
            if minutes <= limit:
                continue
            over.append('%s %d of %d min' % (name, minutes, limit))
            if minutes >= 2 * limit and sent.get(sent_key) != 'escalated':
                sent[sent_key] = 'escalated'
                text = 'stage budget: %s #%s %s %d min, twice its %d min budget (size %s): %s' % (
                    repo, key, name, minutes, limit, size or 'M', _stage_cause(stage, pr, entry, workers, repo))
                if not escalate(text):
                    notices.append(Urgent(text))
            elif not sent.get(sent_key):
                sent[sent_key] = 'nudged'
                handle = pr_owner_handle(workers, pr)
                if handle:
                    nudge(handle, 'fleet-watch: %s #%s is over its %s budget: %d of %d min (size %s). Finish this stage '
                                  'or say what blocks it.' % (repo, key, name, minutes, limit, size or 'M'))
        if over:
            notices.append(Relisted('over budget %s #%s (size %s, %s): %s' % (
                repo, key, size or 'M?', stage, '; '.join(over)), 'stage_budget|%s#%s' % (repo, key)))
    return notices


def stage_budget_nudger(rpc_call=None):
    """nudge(handle, text) for stage_budget_pass: one terminal send to the owner worker. Returns whether it went out."""
    def nudge(handle, text):
        try:
            (rpc_call or rpc)('terminal', 'send', '--terminal', handle, '--text', text, '--enter')
        except SEND_ERRORS as error:
            log_send_failed(handle, error)
            return False
        return True
    return nudge


# Log bits of a ready issue this pass left unstarted.
_READY_LEFT_BITS = ('issue_start_fail=', 'issue_start_budget=', 'issue_start_deferred=', 'issue_start_agy_signin=',
                    'issue_route_blocked=', 'issue_scan_deadline_ready', 'issue_parked=')


def under_floor_notice(config, workers, log_bits, deferred, now=None, host_loads=None):
    """`under floor: N of M active (min_active)` when live workers are below min_active while ready work existed (#2454)."""
    order = work_order_settings(config, now=now, host_loads=host_loads, workers=workers)
    if order is None:
        return None
    min_active = order[0]
    started = sum(1 for bit in log_bits if bit.startswith(('issue_start=', 'rework_start=')))
    pass_starts = (_PASS.worker_starts if _PASS is not None else 0)
    live = active_worker_count(workers) + max(started, pass_starts)
    if live >= min_active:
        return None
    has_work = bool(deferred) or any(
        bit.startswith(('issue_start=', 'rework_start=', 'rework_fail_builder=', 'rework_fail_digest=',
                        'rework_fail=', 'rework_deferred=') + _READY_LEFT_BITS)
        for bit in log_bits
    )
    if not has_work:
        return None
    return 'under floor: %d of %d active (min_active)' % (live, min_active)


def fill_gap_notice(config, now, workers, log_bits, deferred, host_loads=None):
    """`fill gap: L of T live, K ready not started (reasons)` when starts were refused below target_workers, else None (#1778)."""
    order = work_order_settings(config, host_loads=host_loads, workers=workers)
    if order is None or not deferred:
        return None
    cap = work_order_max_workers(config, host_loads=host_loads, workers=workers)
    if cap is not None and MAX_WORKERS_REASON in deferred:
        return 'fill gap: %d of %d live, %d ready issue(s) not started (%s), at max_workers %d' % (
            fleet_live_count(workers), order[1], len(deferred), _deferred_reasons(deferred), cap)
    started = sum(1 for bit in log_bits if bit.startswith(('issue_start=', 'rework_start=')))
    pass_starts = (_PASS.worker_starts if _PASS is not None else 0)
    live = active_worker_count(workers) + max(started, pass_starts)
    if live >= order[1]:
        return None
    return 'fill gap: %d of %d live, %d ready issue(s) not started (%s), elon tops up by hand' % (
        live, order[1], len(deferred), _deferred_reasons(deferred))


# GitHub accepts a colon after the closing keyword (Closes: #5). _CLOSING_REF does not.
_CONFLICT_ISSUE_REF = re.compile(r'(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?\s+#(\d+)\b')


def _conflict_issue_builder(worker, repo, config, issues):
    """A live builder whose task title is `#<issue>|role` for an issue this PR closes."""
    if not isinstance(worker, dict) or not issues:
        return False
    if (worker.get('_repo') or repo_for_worker(worker, config)) != repo:
        return False
    if _worker_is_verifier(worker) or worker_terminal_released(worker) or worker_settled_kind(worker):
        return False
    handle = worker_terminal_handle(worker)
    if not handle:
        return False
    match = _NEW_TITLE_RE.match(str(worker.get('_task_title') or worker.get('title') or '').strip())
    if not match or match.group(1) not in issues:
        return False
    return match.group(2).lower() not in ('architect-pm', 'qa', 'qa-sdet', 'reviewer', 'verifier')


def alert_conflicting_prs(state, repo, prs, workers, config, notify_worker, notices, persist_state=None):
    """One `CONFLICTING:` digest line per head, and one reminder to each live issue builder (#2569).

    The same head on a later pass does not emit or mail again. A send that fails is retried next pass
    without a second line. A builder that shows up later still gets the one reminder for that head.
    """
    root = state.get('conflicting_pr_alert')
    if not isinstance(root, dict):
        root = {}
    book = root.get(repo)
    if not isinstance(book, dict):
        book = {}
    send = notify_worker or _send_to_terminal
    seen = set()
    changed = False
    for pr_row in prs or []:
        if not pr_open_for_dispatch(pr_row) or not pr_reports_merge_conflict(pr_row):
            continue
        head = pr_row.get('headRefOid') or ''
        number = pr_row.get('number')
        if not isinstance(head, str) or not head or number is None:
            continue
        seen.add(head)
        entry = book.get(head)
        if not isinstance(entry, dict):
            entry = {}
        line = 'CONFLICTING: %s #%s %s needs merge with origin/main' % (repo, number, head[:8])
        if not entry.get('line'):
            notices.append(line)
            entry['line'] = True
            changed = True
        sent = entry.get('sent')
        if not isinstance(sent, list):
            sent = []
        issues = set(_CONFLICT_ISSUE_REF.findall(pr_row.get('body') or ''))
        for worker in workers or []:
            if not _conflict_issue_builder(worker, repo, config, issues):
                continue
            handle = worker_terminal_handle(worker)
            if handle in sent:
                continue
            if not send(handle, line):
                continue
            sent.append(handle)
            changed = True
        if sent:
            entry['sent'] = sent
        book[head] = entry
    for head in list(book):
        if head not in seen:
            book.pop(head, None)
            changed = True
    if book:
        root[repo] = book
        state['conflicting_pr_alert'] = root
    elif isinstance(state.get('conflicting_pr_alert'), dict):
        state['conflicting_pr_alert'].pop(repo, None)
        if not state['conflicting_pr_alert']:
            state.pop('conflicting_pr_alert', None)
    if changed and persist_state:
        persist_state()


def _deferred_reasons(deferred):
    reasons = {}
    for reason in deferred:
        reasons[reason] = reasons.get(reason, 0) + 1
    return ', '.join('%s x%d' % (r, n) for r, n in sorted(reasons.items()))


def free_slots_line(config, workers, log_bits, host_loads=None):
    """`free slots: N under target T (...)` while hosts can still take workers under target_workers, else None (#2920).

    Per host counts come from the inventory at pass start, so the workers this pass started come off the total.
    A host that admits nothing has no free slot, and a scan that could start nothing prints no line."""
    loads = pass_host_loads(host_loads)
    order = work_order_settings(config, host_loads=loads, workers=workers)
    if order is None or any(bit.startswith(('issue_scan_off', 'issue_scan_inventory_failed', 'issue_scan_gate='))
                            for bit in log_bits):
        return None
    free = {}
    for host in config.get('host_caps') or {}:
        receipt = admit(host, config, workers)
        cap = receipt.get('cap')
        occupied = receipt.get('occupied') or 0
        room = (config['host_caps'][host] if cap is None else cap) - occupied
        host_key = _host_start_key(host, config)
        if isinstance(loads, dict) and host_key in loads:
            hw = hardware_host_headroom(host_key, config, loads, occupied=occupied, pending=pass_host_started(host_key, config))
            if hw['breached']:
                room = 0
            elif hw['addable'] is not None:
                room = min(room, hw['addable'])
        if receipt.get('admitted') and room > 0:
            free[host] = room
    started = _PASS.worker_starts if _PASS is not None else 0
    total = min(sum(free.values()), order[1] - active_worker_count(workers)) - started
    if total <= 0:
        return None
    return 'free slots: %d under target %d (at pass start: %s; started since: %d), backfill now in queue order' % (
        total, order[1], ', '.join('%s %d' % pair for pair in free.items()), started)


# Log bits of a pass that could not read the queue. It proves neither health nor starvation.
_SCAN_BLIND_BITS = ('issue_scan_off', 'github_budget_read_only', 'issue_scan_inventory_failed', 'issue_scan_gate=',
                    'issue_scan_list_failed', 'issue_scan_deadline')


def _starvation_causes(log_bits, prefixes, deferred):
    """The matching log bits without their issue numbers, plus the deferral reasons, each with its count."""
    bits = [re.sub(r'=\d+', '', bit) for bit in log_bits if bit.startswith(prefixes)]
    return _deferred_reasons(bits + list(deferred)) or 'no start was tried'


def starvation_notice(config, state, workers, log_bits, deferred, floor, slots, host_loads=None):
    """One URGENT line from the second starved pass in a row on, naming what blocks the fleet, else None (#3273).

    floor and slots are the under-floor and free-slots lines of this pass. Starved means ready issues wait while the
    fleet is under min_active with free slots, or ready supply is under backlog_floor, a repo still has work to refill
    from, and no architect-pm is live. A fleet at target_workers has no seat for a refill and is not starved."""
    faults = []
    if floor and slots and (deferred or any(bit.startswith(_READY_LEFT_BITS) for bit in log_bits)):
        faults.append('%s with free slots and ready issues waiting, blocked by: %s' % (
            floor, _starvation_causes(log_bits, _READY_LEFT_BITS, deferred)))
    supply = next((bit.partition('=')[2] for bit in log_bits if bit.startswith('backlog_floor_low=')), None)
    exhausted = state.get('issue_scan_backlog_sweep_exhausted') or {}
    refillable = any(_issue_scan_repo_root(config, repo) and repo not in exhausted
                     for repo in (config.get('issue_scan') or {}).get('repos') or ())
    pm_working = any(bit.startswith(('backlog_sweep_start=', 'triage_start=')) for bit in log_bits) or any(
        isinstance(w, dict) and str(w.get('_task_title') or w.get('title') or '').endswith('|architect-pm')
        and worker_row_is_live(w) for w in workers or ())
    order = work_order_settings(config, host_loads=host_loads, workers=workers)
    full = order is not None and fleet_live_count(workers) >= order[1]
    if supply is not None and refillable and not pm_working and not full:
        faults.append('ready supply %s of %d and no architect-pm live, refill blocked by: %s' % (
            supply, backlog_floor(config), _starvation_causes(log_bits, ('backlog_sweep_',), ())))
    if faults:
        state['issue_scan_starved_passes'] = int(state.get('issue_scan_starved_passes') or 0) + 1
    elif not any(bit.startswith(_SCAN_BLIND_BITS) for bit in log_bits):
        state.pop('issue_scan_starved_passes', None)
    if not faults or state['issue_scan_starved_passes'] < 2:
        return None
    return Urgent('URGENT fleet starved, 2 or more passes in a row: %s' % '; '.join(faults))


def issue_scan_pass(config, state, now, workers, *args, **kwargs):
    """The pass of `_issue_scan_pass`, plus fill-gap, under-floor and free-slot lines when starts fell short (#1778, #2454, #2920),
    and an URGENT line when it stays starved (#3273)."""
    deferred = []
    effective_loads = pass_host_loads(kwargs.get('host_loads'))
    if effective_loads is not None:
        kwargs = dict(kwargs, host_loads=effective_loads)
    notices, log_bits = _issue_scan_pass(config, state, now, workers, *args, deferred=deferred, **kwargs)
    floor = under_floor_notice(config, workers, log_bits, deferred, now=now, host_loads=effective_loads)
    if floor:
        notices.append(floor)
    gap = fill_gap_notice(config, now, workers, log_bits, deferred, host_loads=effective_loads)
    if gap:
        notices.append(gap)
    slots = free_slots_line(config, workers, log_bits, host_loads=effective_loads)
    if slots:
        notices.append(slots)
    starved = starvation_notice(config, state, workers, log_bits, deferred, floor, slots, host_loads=effective_loads)
    if starved:
        notices.append(starved)
    if kwargs.get('persist_state'):
        kwargs['persist_state']()
    return notices, log_bits


def unblock_refusal(row, repo, issue_state, blocker_states):
    """Why a `blocked` issue keeps its label, or None when every blocker its body names is closed (#2610)."""
    labels = _issue_label_names(row)
    held = sorted(labels & ((ISSUE_HOLD_LABELS - {'blocked'}) | {ISSUE_CLAIM_LABEL}))
    if held:
        return 'label %s' % ' '.join(held)
    if not issue_blocker_refs(row, repo):
        return 'no blocker number'
    if not all(_ISSUE_REF_RE.search(text) for text in _blocked_by_texts(row)):
        return 'blocker line without a number'
    if issue_scan_blocked(row):
        return 'GitHub blocked-by link open'
    open_refs, unknown = issue_open_blockers(row, repo, issue_state, blocker_states)
    if open_refs:
        return 'open %s' % ' '.join(_blocker_label(ref, repo) for ref in open_refs)
    if unknown:
        return 'unreadable %s' % ' '.join(_blocker_label(ref, repo) for ref in unknown)
    gate = issue_human_gate(row)
    if gate:
        return 'blocker line needs a person: %s' % gate
    verdict, parts = lint_issue_body(row.get('body') or '', labels=(labels - {'blocked'}) | {'ready-for-agent'})
    if verdict != 'clean':
        return ('lint %s %s' % (verdict, '; '.join(parts))).strip()
    return None


# Refusals only an edit of the issue can clear. A lint tool error is not one: the body may be fine.
_UNBLOCK_BODY_REFUSALS = ('no blocker number', 'blocker line without a number', 'lint fail')


def unblock_refusal_notice(book, repo, row, refusal):
    """One line for a refusal the unblock step can never clear by itself, once per issue body, else None (#2943).

    book maps an issue number to the hash of the body already reported."""
    if not refusal.startswith(_UNBLOCK_BODY_REFUSALS):
        return None
    key = str(row['number'])
    body_hash = hashlib.sha256((row.get('body') or '').encode('utf-8')).hexdigest()
    if book.get(key) == body_hash:
        return None
    book[key] = body_hash
    return 'unblock refused %s #%s: %s. It stays blocked until the issue is fixed' % (repo, key, skip_reason_text(refusal))


def unblock_issues(repos, list_blocked, issue_state, blocker_states, act, log_bits, state=None, notices=None):
    """Swap `blocked` for `ready-for-agent` on each issue whose named blockers are all closed (#2610).

    A refusal only an issue edit can clear goes to notices, once per body (#2943)."""
    books = {} if state is None else state.setdefault('issue_unblock_refused', {})
    notices = [] if notices is None else notices
    for repo in repos:
        if deadline_hit(log_bits, 'issue_scan_deadline'):
            return
        rows = list_blocked(repo)
        if rows is None:
            log_bits.append('issue_unblock_list_failed=%s' % repo)
            continue
        listed = {str(row['number']) for row in rows}
        book = books[repo] = {key: seen for key, seen in (books.get(repo) or {}).items() if key in listed}
        for row in rows:
            if deadline_hit(log_bits, 'issue_scan_deadline'):
                return
            number = row['number']
            refusal = unblock_refusal(row, repo, issue_state, blocker_states)
            if refusal:
                log_bits.append('issue_unblock_skip=%d:%s' % (number, skip_reason_text(refusal)))
                notice = unblock_refusal_notice(book, repo, row, refusal)
                if notice:
                    notices.append(notice)
                continue
            if act(['gh', 'issue', 'edit', str(number), '--repo', repo,
                    '--remove-label', 'blocked', '--add-label', 'ready-for-agent']) != 0:
                log_bits.append('issue_unblock_fail=%d' % number)
                continue
            log_bits.append('issue_unblocked=%d' % number)
            names = ', '.join(_blocker_label(ref, repo) for ref in issue_blocker_refs(row, repo))
            text = 'fleet-watch: every named blocker is closed (%s), so `blocked` is off and `ready-for-agent` is on.' % names
            if act(['gh', 'issue', 'comment', str(number), '--repo', repo, '--body', text]) != 0:
                log_bits.append('issue_unblock_comment_fail=%d' % number)


IssueStart = collections.namedtuple(
    'IssueStart', 'repo row command placement start_agent cost fix_pr kind', defaults=(None, 'issue'),
)


def _issue_scan_pass(
    config, state, now, workers, list_issues=None, pr_fetch=None,
    gate_check=None, admit_fn=None, start_worker=None,
    inventory_ok=True, persist_state=None, act=None,
    start_detached=None, checks_lock_live=None, workflow_watch_prior=None,
    babysit_repos=None, repo_id_lookup=None, pick_fn=None, list_backlog=None, red_gates=None,
    issue_state=None,
    deferred=None, list_claimed=None, notify_worker=None, fetch_issue=None, list_blocked=None,
    rate_limit_check=None, github_read_only=False, terminal_titles=None, host_loads=None,
    triage_activity=None, messages=None, read_full=None, list_needs_triage=None,
):
    """Start every eligible ready issue the host caps and the usage gate allow, and one rework worker per new failing review head."""
    notices = []
    log_bits = []
    deferred = [] if deferred is None else deferred
    ships_this_pass = 0  # ship starts this pass, capped at SHIP_PER_PASS (#2524)
    babysit_owned = set(babysit_repos or ())
    scan = config.get('issue_scan') or {}
    # Explicit false drains: no new issue or rework worker, while PR checks and ship still run.
    explicit_off = scan.get('enabled') is False
    if not scan_handles_prs(scan):
        note_scan_stop(state, now, 'issue_scan_off')
        return notices, ['issue_scan_off']
    if explicit_off and not (scan.get('pr_repos') or scan.get('repos')):
        note_scan_stop(state, now, 'issue_scan_off')
        return notices, ['issue_scan_off']

    if rate_limit_check is not None:
        gh_remaining = rate_limit_check()
        record_github_rate_limit(state, now, gh_remaining)
        if github_budget_read_only(gh_remaining):
            github_read_only = True
    if github_read_only:
        print(GITHUB_BUDGET_LOG, file=sys.stderr)
        notices.append(GITHUB_BUDGET_LOG)
        note_scan_stop(state, now, 'github_rate_limit')
        return notices, ['github_budget_read_only=1']

    if not inventory_ok:
        log_bits.append('issue_scan_inventory_failed')
        note_scan_stop(state, now, 'inventory_failed')
        return notices, log_bits

    if gate_check is None:
        gate_check = default_issue_scan_gate
    if admit_fn is None:
        admit_fn = admit
    if start_worker is None:
        start_worker = default_issue_scan_start
    start_worker = with_coordinator_handle(config, start_worker)
    if act is None:
        act = run_gh
    if start_detached is None:
        start_detached = default_detached_start

    host = scan.get('host') or 'local'
    effective_loads = pass_host_loads(host_loads)
    seen_refusals = len(USAGE_GATE_REFUSALS)
    if not gate_check(config):
        fresh = USAGE_GATE_REFUSALS[seen_refusals:]
        reason = one_line_reason(fresh[-1].get('reason') if fresh else 'unknown')
        count_refused('usage_gate')
        note_scan_stop(state, now, 'usage_gate: %s' % reason)
        return notices, ['issue_scan_gate=%s' % reason]
    state.pop('issue_scan_stop', None)  # an old stop never shadows this pass's per issue reasons (#2260)
    admission = admit_fn(host, config, workers)
    refused = not admission.get('admitted')
    reason = re.sub(r'[,;\s]+', ' ', str(admission.get('reason') or 'unknown')).strip()
    notices += failure_streak_notices(
        state, 'issue_scan_refused', refused, 'issue scan refused on %s: %s' % (host, reason))
    # Hosts a ready issue or rework may spill to when the local host is busy or full (#2012, #3239).
    spill_hosts = [h for h in (config.get('host_caps') or {}) if not _is_local_coordinator_host(h, config) and h != host]
    remote_hosts = []
    local_refusal_counted = False
    if refused:
        log_bits = ['issue_scan_load', 'issue_scan_refused=%s' % reason]
        remote_hosts = list(spill_hosts)

    def count_local_refusal_once():
        nonlocal local_refusal_counted
        if refused and not local_refusal_counted:
            count_refused(refusal_token(reason))
            local_refusal_counted = True

    extra_starts = 0
    lookup = repo_id_lookup or default_repo_id_lookup
    # The workers inventory is a snapshot from before this pass, so count this pass's starts per host.
    pass_starts = {}
    host_key = _host_start_key(host, config)

    def local_block_reason(local_waiting=0):
        """None when the local host can take one more start, else the refusal reason token (#3239, #3259)."""
        if refused:
            return refusal_token(reason)
        return local_host_block_reason(
            host, config, admission, extra_starts, host_loads=effective_loads, local_waiting=local_waiting,
        )

    remote_admit_cache = {}
    host_maps_repo_cache = {}
    remote_repo_id_cache = {}

    def cached_admit_remote(candidate):
        if candidate not in remote_admit_cache:
            remote_admit_cache[candidate] = admit_fn(candidate, config, workers)
        return remote_admit_cache[candidate]

    def cached_host_maps_repo(candidate, target_repo):
        key = (candidate, target_repo)
        if key not in host_maps_repo_cache:
            host_maps_repo_cache[key] = _host_maps_repo(config, candidate, target_repo)
        return host_maps_repo_cache[key]

    def cached_repo_id_lookup(candidate, target_repo):
        key = (candidate, target_repo)
        if key not in remote_repo_id_cache:
            remote_repo_id_cache[key] = lookup(candidate, target_repo)
        return remote_repo_id_cache[key]

    def host_has_room(candidate, waiting_there=0, pending_refusals=None):
        """True when a remote host admits one more start under its cap and hardware headroom. Logs why not."""
        def record_refusal(tok):
            if pending_refusals is not None:
                pending_refusals.append(tok)
            else:
                count_refused(tok)

        receipt = cached_admit_remote(candidate)
        if not receipt.get('admitted'):
            why = re.sub(r'[,;\s]+', ' ', str(receipt.get('reason') or 'unknown')).strip()
            log_bits.append('issue_scan_refused_%s=%s' % (candidate, why))
            record_refusal(refusal_token(why))
            return False
        base_occupied = receipt.get('occupied') or 0
        pending_here = max(pass_starts.get(candidate, 0), pass_host_started(candidate, config)) + waiting_there
        occupied_now = base_occupied + pending_here
        candidate_key = _host_start_key(candidate, config)
        if isinstance(effective_loads, dict) and candidate_key in effective_loads:
            hw = hardware_host_headroom(candidate_key, config, effective_loads, occupied=base_occupied, pending=pending_here)
            if hw['breached'] or (hw['addable'] is not None and hw['addable'] <= 0):
                why = hw['reason'] or 'load_ceiling'
                log_bits.append('issue_scan_refused_%s=%s' % (candidate, why))
                record_refusal(why)
                return False
        host_cap = receipt.get('cap')
        if host_cap is None:
            host_cap = config.get('host_caps', {}).get(candidate, 4)
        if occupied_now >= host_cap:
            log_bits.append('issue_scan_full_%s' % candidate)
            record_refusal('host_cap')
            return False
        return True

    def place_on_remote(target_repo, start_agent=None, waiting_items=(), exclude_hosts=()):
        """Pick the first remote host with room and a repo mapping. Returns (placement, unmapped, agy_out, refusals)."""
        unmapped = agy_out = 0
        pending_refusals = []
        excluded = set(exclude_hosts or ())
        for candidate in (remote_hosts or spill_hosts):
            if candidate in excluded:
                continue
            waiting_there = sum(1 for item in waiting_items if item.placement and item.placement[0] == candidate)
            if not host_has_room(candidate, waiting_there, pending_refusals=pending_refusals):
                continue
            if start_agent and not _agy_signin().usable(start_agent, candidate, config):
                log_bits.append('issue_scan_agy_%s' % candidate)
                agy_out += 1
                continue
            if not cached_host_maps_repo(candidate, target_repo):
                log_bits.append('issue_scan_no_repo_%s' % candidate)
                unmapped += 1
                continue
            repo_id = cached_repo_id_lookup(candidate, target_repo)
            if not repo_id:
                log_bits.append('issue_scan_no_repo_%s' % candidate)
                unmapped += 1
                continue
            log_bits.append('issue_scan_placed=%s' % candidate)
            return (candidate, repo_id), unmapped, agy_out, pending_refusals
        return None, unmapped, agy_out, pending_refusals

    repos = scan.get('repos') or []
    ready_issues_cache = {}
    ready_issues_pr_failed = set()

    def ready_issues_for(target_repo):
        if target_repo in ready_issues_cache:
            return ready_issues_cache[target_repo]
        if target_repo in ready_issues_pr_failed:
            return None
        fetched = (list_issues or fetch_ready_issues)(target_repo)
        if fetched is None:
            ready_issues_pr_failed.add(target_repo)
            return None
        ready_issues_cache[target_repo] = fetched
        return fetched

    def pr_has_planned_fix_round(target_repo, pr_row):
        """True when a ready-for-agent issue for ``pr_row`` already carries `## Fix round` (#3239)."""
        if explicit_off or target_repo not in repos:
            return False
        rows = ready_issues_for(target_repo)
        if not rows:
            return False
        return any(
            fix_round_ready_issue(issue_row) and open_pr_for_issue([pr_row], issue_row['number']) is not None
            for issue_row in rows
        )
    if pr_fetch is None:
        pr_fetch = fetch_prs
    pr_repos = scan.get('pr_repos') or repos
    needs_elon = (config.get('worker_stall') or {}).get('needs_elon_label', 'needs-elon')
    needs_redesign = (config.get('worker_stall') or {}).get('needs_redesign_label', 'needs-redesign')
    ship_heads = state.setdefault('issue_scan_ship', {})
    rework_heads = state.setdefault('issue_scan_rework', {})
    rework_pending = state.setdefault('issue_scan_rework_pending', {})
    rework_rounds = state.setdefault('issue_scan_rework_rounds', {})
    rework_escalated = state.setdefault('issue_scan_rework_escalated', {})
    if workflow_watch_prior is None:
        workflow_watch_prior = state.get('workflow_watch') or {}

    listed = {}
    for repo in pr_repos:
        if deadline_hit(log_bits, 'issue_scan_deadline'):
            break
        prs = pr_fetch(repo)
        listed[repo] = prs
        if prs is None:
            continue
        alert_conflicting_prs(
            state, repo, prs, workers, config, notify_worker, notices, persist_state)
        root = _issue_scan_repo_root(config, repo)
        shipped = ship_heads.setdefault(repo, {})
        ship_retries = state.setdefault('issue_scan_ship_retry', {}).setdefault(repo, {})
        seen = rework_heads.setdefault(repo, {})
        pending = rework_pending.setdefault(repo, {})
        rounds = rework_rounds.setdefault(repo, {})
        escalated = rework_escalated.setdefault(repo, {})
        fail_noted = state.setdefault('issue_scan_fail_noted', {}).setdefault(repo, {})
        fail_mailed = state.setdefault('issue_scan_fail_mailed', {}).setdefault(repo, {})
        rework_woken = state.setdefault('issue_scan_rework_woken', {}).setdefault(repo, {})
        body_gate_woken = state.setdefault('issue_scan_body_gate_woken', {}).setdefault(repo, {})
        for pr_row in prs:
            if deadline_hit(log_bits, 'issue_scan_deadline'):
                break
            if not pr_open_for_dispatch(pr_row) or pr_row.get('isDraft'):
                continue
            if pr_has_label(pr_row, needs_elon) or pr_has_label(pr_row, needs_redesign):
                continue
            head = pr_row.get('headRefOid') or ''
            if not head:
                continue
            pr_num = pr_row['number']
            unowned = pr_unowned_notice(state, now, repo, pr_row, workers)
            if unowned:
                notices.append(unowned)
                log_bits.append('pr_unowned=%d' % pr_num)
                if persist_state:
                    persist_state()
            needs_head_checks = (
                bool(root)
                and not checks_receipt_at_head(pr_row)
                and not checks_pass_at_head(pr_row)
                and not checks_skipped_at_head(pr_row)
                and not review_failed_at_head(pr_row)
                and not pr_checks_all_success(pr_row)
            )
            if needs_head_checks:
                held = red_gate_hold(pr_row, lambda repo=repo: (red_gates or fetch_red_gate_numbers)(repo))
                if held:
                    needs_head_checks = False
                    log_bits.append('head_checks_red_gate=%s#%d' % (head[:8], held))
            if needs_head_checks and checks_infra_runs(pr_row) > head_checks_infra_cap(config):
                needs_head_checks = False
                capped = state.setdefault('head_checks_infra_capped', {}).setdefault(repo, {})
                if not capped.get(head):
                    capped[head] = True
                    notices.append('head checks INFRA on %s#%s at %s, rerun cap %d reached, no more reruns' % (
                        repo, pr_num, head[:8], head_checks_infra_cap(config)))
                    if persist_state:
                        persist_state()
            if needs_head_checks and refused:
                log_bits.append('head_checks_held=%s' % head[:8])
            elif needs_head_checks:
                hc_key = park_id('head_checks', repo, pr_num, head)
                if park_is_active(state, hc_key, config):
                    log_bits.append('head_checks_parked=%s' % head[:8])
                elif not head_checks_lock_live(root, lock_live=checks_lock_live):
                    command = build_head_checks_command(config, repo, pr_row)
                    if command:
                        code, reason = start_result_parts(start_detached(command))
                        if code == 0:
                            log_bits.append('head_checks_start=%s' % head[:8])
                            count_started()
                            if persist_state:
                                persist_state()
                        else:
                            if park_failure(state, hc_key, reason, config, repo=repo, pr=pr_num, head=head):
                                notices.append(park_notice('head checks', '%s#%s' % (repo, pr_num), reason))
                            if persist_state:
                                persist_state()
                            suffix = ':%s' % reason if reason else ''
                            log_bits.append('head_checks_fail=%s%s' % (head[:8], suffix))
            if repo in babysit_owned:
                owner_reason = pr_owner_only_reason(
                    pr_row, repo_root=root if root and os.path.isdir(root) else None,
                )
                if owner_reason and owner_reason != 'error':
                    log_bits.append('babysit_owner_skip=%d' % pr_num)
                    continue
            pr_class = classify_open_pr(pr_row, workflow_watch_prior, repo, repo_root=root)
            if pr_class == 'ready':
                gate = ship_gate_fingerprint(pr_row)
                if shipped.get(head) is True:
                    shipped[head] = gate  # recorded before #2346: adopt it, so a deploy does not re-ship every head
                    if persist_state:
                        persist_state()
                if shipped.get(head) == gate and not ship_retry_due(ship_retries, pr_num, head, now):
                    continue
                # The verifier ships right after its PASS (#1679). This fallback waits 15 minutes for it.
                if verdict_age_seconds(pr_row, now) < SHIP_FALLBACK_AFTER:
                    log_bits.append('ship_wait=%d' % pr_num)
                    continue
                command = build_ship_command(repo, pr_row, root)
                # A ship held last pass goes first: it uses the hard end, not the 140 s start line (#2108).
                # After the first ship of a pass, the next ones (up to SHIP_PER_PASS) need only fit the hard end (#2524).
                carried = budget_carried(state, 'ship', repo, pr_num, head)
                if ships_this_pass >= SHIP_PER_PASS:
                    fits = False
                elif carried or ships_this_pass:
                    fits = start_fits_pass(start_cost(command))
                else:
                    fits = start_allowed(start_cost(command))
                if not fits:
                    log_bits.append('ship_budget=%d' % pr_num)
                    held = budget_skip(state, 'ship', repo, pr_num, head)
                    if held >= BUDGET_SKIP_ALERT:
                        notices.append(budget_gap_line('ship', repo, pr_num, held))
                    if persist_state:
                        persist_state()
                    continue
                budget_skip_clear(state, 'ship', repo, pr_num)
                ships_this_pass += 1
                shipped[head] = gate
                if persist_state:
                    persist_state()
                code, reason = start_result_parts(start_worker(command))
                retry = ship_retries.get(str(pr_num)) or {}
                tries = (retry.get('tries', 0) if retry.get('head') == head else 0) + 1
                if ship_failure_transient(code, reason):
                    ship_retries[str(pr_num)] = {'head': head, 'tries': tries, 'at': now}
                else:
                    ship_retries.pop(str(pr_num), None)
                if persist_state:
                    persist_state()
                if code == 0:
                    notices.append('ship %s #%d %s' % (repo, pr_num, head[:8]))
                    log_bits.append('ship_start=%s' % head[:8])
                    count_started()
                else:
                    # A gate refusal waits for a new head or gate fingerprint. A transient one retries up to
                    # SHIP_RETRY_MAX times, SHIP_RETRY_AFTER apart, so the loop is bounded.
                    left = SHIP_RETRY_MAX - tries if str(pr_num) in ship_retries else 0
                    refusal = 'ship refused %s #%d %s: %s%s' % (
                        repo, pr_num, head[:8], reason or 'exit %d' % code,
                        ' (retry in %dm, %d left)' % (SHIP_RETRY_AFTER // 60, left) if left > 0 else '')
                    # A refused --mechanical ship has no verifier to fall back on, so the coordinator must act (#2804).
                    mechanical = '--mechanical' in command and not left
                    notices.append(Urgent(refusal + '; template-sync PR, land it by hand') if mechanical else refusal)
                    log_bits.append('ship_fail=%d' % pr_num)
                    count_failed()
                continue
            if pr_class != 'needs_fix':
                bg_comment = body_gate_comment_excerpt(pr_row)
                if bg_comment and not body_gate_woken.get(head):
                    repo_workers = [w for w in workers or [] if isinstance(w, dict)
                                    and (w.get('_repo') or repo_for_worker(w, config)) == repo]
                    builder = builder_dispatch_for_pr(repo_workers, pr_row)
                    builder_did = _worker_dispatch_id(builder)
                    if builder_did:
                        subject = 'PR body gate on %s #%d (%s)' % (repo, pr_num, head[:8])
                        body = 'PR body gate needs rework on %s #%d at head %s:\n%s' % (
                            repo, pr_num, head[:8], bg_comment)
                        if send_to_dispatch(builder_did, subject, body, config=config, rpc_call=rpc):
                            body_gate_woken[head] = builder_did
                            log_bits.append('rework_wake_dispatch=%d:%s' % (pr_num, builder_did))
                            notices.append('body-gate wake %s #%d %s -> dispatch:%s' % (
                                repo, pr_num, head[:8], builder_did))
                            if persist_state:
                                persist_state()
                continue
            if (checks_fail_is_host_fault(pr_row)
                    and not pr_has_conflict(pr_row, repo_root=root)
                    and not pr_has_unresolved_threads(pr_row)
                    and not review_failed_at_head(pr_row)):
                noticed = state.setdefault('checks_rerun_noticed', {}).setdefault(repo, {})
                if not noticed.get(head):
                    noticed[head] = True
                    rerun = build_head_checks_command(config, repo, pr_row)
                    notices.append(Urgent('rerun checks %s#%d at %s: host fault, the code was not judged, not a rework%s' % (
                        repo, pr_num, head[:8], (': ' + shlex.join(rerun)) if rerun else '')))
                    if persist_state:
                        persist_state()
                log_bits.append('checks_rerun_only=%d' % pr_num)
                continue
            if review_failed_at_head(pr_row):
                # When architect-pm already wrote `## Fix round` and labeled the issue ready-for-agent,
                # leave the fix-round builder start to the normal issue loop below (#3239).
                if pr_has_planned_fix_round(repo, pr_row):
                    log_bits.append('fix_round_planned=%d' % pr_num)
                    continue
                # Prefer waking the existing live or reopenable builder dispatch via orchestration send (#2742),
                # falling back to terminal mail for an unsettled live builder (#2252).
                # Only a builder in this repo: PR numbers repeat across repos, and an unknown repo falls to the digest.
                repo_workers = [w for w in workers or [] if isinstance(w, dict)
                                and (w.get('_repo') or repo_for_worker(w, config)) == repo]
                builder = builder_dispatch_for_pr(repo_workers, pr_row)
                mailed = False
                if builder is not None:
                    if not fail_mailed.get(head):
                        text = 'Review FAIL at head %s. Fix it on this PR, push, and rerun the review:\n%s' % (
                            head[:8], rework_failure_excerpt(pr_row))
                        did = _worker_dispatch_id(builder)
                        sent = False
                        if did:
                            subject = 'Review FAIL on %s #%d (%s)' % (repo, pr_num, head[:8])
                            sent = send_to_dispatch(did, subject, text, config=config, rpc_call=rpc)
                            if sent:
                                log_bits.append('rework_wake_dispatch=%d:%s' % (pr_num, did))
                        if not sent and not worker_settled_kind(builder) and worker_terminal_handle(builder):
                            sent = bool((notify_worker or _send_to_terminal)(worker_terminal_handle(builder), text))
                        if sent:
                            fail_mailed[head] = True
                            if persist_state:
                                persist_state()
                    mailed = bool(fail_mailed.get(head))
                if mailed:
                    log_bits.append('rework_fail_builder=%d' % pr_num)
                # A FAIL goes to architect-pm for redesign first, never to an automatic builder (#1209).
                # fleet-watch starts that PM itself, once per head (#2506), a mailed builder or not. Transient
                # refusals leave fail_noted unset so a later pass retries (#3229), while keeping the digest line.
                # A mailed builder already holds a FAIL no PM was due for (skipped, or no closing issue), so no line then.
                if not fail_noted.get(head):
                    local_blocked = refused or not _issue_scan_has_slot(host, config, admission, extra_starts)
                    if explicit_off:
                        can_start = 'issue scan drained'
                    elif at_max_workers(config, workers, host_loads=effective_loads):
                        can_start = MAX_WORKERS_REASON
                    elif local_blocked and not _fail_pm_remote_seat(
                        spill_hosts, repo, config, workers, admit_fn, effective_loads,
                    ):
                        if refused:
                            can_start = 'host refused: %s' % one_line_reason(admission.get('reason') or 'unknown')
                        else:
                            can_start = 'host_cap'
                    else:
                        can_start = True
                    line, started, terminal = start_fail_pm(
                        config, repo, pr_row, workers, start_worker, pick_fn=pick_fn, can_start=can_start)
                    if not (mailed and not started and (fail_pm_skip_reason(pr_row)
                                                         or not _CLOSING_REF.findall(pr_row.get('body') or ''))):
                        notices.append(line)
                    if started or terminal:
                        fail_noted[head] = True
                        if persist_state:
                            persist_state()
                    if started:
                        if not local_blocked:
                            extra_starts += 1
                            count_host_started(host, config)
                        log_bits.append('fail_pm_start=%d' % pr_num)
                if not mailed:
                    log_bits.append('rework_fail_digest=%d' % pr_num)
                continue
            if seen.get(head) or pending.get(head):
                continue
            pr_key = str(pr_num)
            if escalated.get(pr_key):
                continue
            park_key = park_id('rework', repo, pr_num, head, int(rounds.get(pr_key, 0)) + 1)
            parked = park_is_active(state, park_key, config)
            has_live_fix = pr_has_live_fix_worker(workers, pr_row)
            if not has_live_fix and rounds.get(pr_key, 0) >= 2:
                if act(['gh', 'pr', 'edit', str(pr_num), '--repo', repo, '--add-label', needs_redesign]) != 0:
                    log_bits.append('rework_cap_label_fail=%d' % pr_num)
                escalated[pr_key] = True
                notices.append(Urgent('%s #%d needs redesign' % (repo, pr_num)))
                log_bits.append('rework_cap=%d' % pr_num)
                if persist_state:
                    persist_state()
                continue
            if explicit_off:
                log_bits.append('rework_drained=%d' % pr_num)
                continue
            if parked:
                log_bits.append('rework_parked=%d' % pr_num)
                continue
            # Prefer waking the existing live or reopenable builder dispatch before spawning a new rework worker (#2742).
            repo_workers = [w for w in workers or [] if isinstance(w, dict)
                            and (w.get('_repo') or repo_for_worker(w, config)) == repo]
            builder = builder_dispatch_for_pr(repo_workers, pr_row)
            builder_did = _worker_dispatch_id(builder)
            if builder_did and not rework_woken.get(head) and rounds.get(pr_key, 0) < 2:
                excerpt = rework_failure_excerpt(pr_row)
                subject = 'Rework needed on %s #%d (%s)' % (repo, pr_num, head[:8])
                body = 'Rework needed on %s #%d at head %s. Fix it on this PR, push, and rerun checks:\n%s' % (
                    repo, pr_num, head[:8], excerpt)
                if send_to_dispatch(builder_did, subject, body, config=config, rpc_call=rpc):
                    rework_woken[head] = builder_did
                    seen[head] = True
                    conflict_only = (
                        pr_has_conflict(pr_row, repo_root=root)
                        and not pr_has_unresolved_threads(pr_row)
                        and not review_failed_at_head(pr_row)
                        and not pr_red_check_in_diff(pr_row, workflow_watch_prior, repo)
                    )
                    if not conflict_only:
                        rounds[pr_key] = rounds.get(pr_key, 0) + 1
                    log_bits.append('rework_wake_dispatch=%d:%s' % (pr_num, builder_did))
                    notices.append('rework wake %s #%d %s -> dispatch:%s' % (repo, pr_num, head[:8], builder_did))
                    if persist_state:
                        persist_state()
                    continue
            if has_live_fix:
                log_bits.append('rework_live=%d' % pr_num)
                continue
            if at_max_workers(config, workers, host_loads=effective_loads):
                log_bits.append('rework_max_workers=%d' % pr_num)
                count_refused(MAX_WORKERS_REASON)
                continue
            rework_placement = None
            local_why = local_block_reason()
            if local_why is not None:
                if spill_hosts:
                    rework_placement, _rw_unmapped, _rw_agy, rw_refusals = place_on_remote(repo)
                    if rework_placement is None:
                        count_local_refusal_once()
                        for tok in rw_refusals:
                            count_refused(tok)
                        if not refused and not rw_refusals:
                            count_refused(local_why)
                        continue
                else:
                    if refused:
                        count_local_refusal_once()
                    else:
                        count_refused(local_why)
                    continue
            strong_rework = rework_needs_strong(repo, pr_row, int(rounds.get(pr_key, 0)))
            if strong_rework:
                log_bits.append('rework_strong=%d' % pr_num)
            command = build_rework_start_command(
                config, repo, pr_row, strong=strong_rework, placement=rework_placement,
            )
            if command is None:
                log_bits.append('rework_skip=%d' % pr_num)
                continue
            if live_start_title(command, workers):
                log_bits.append('rework_live=%d' % pr_num)
                continue
            if not start_allowed(start_cost(command)):
                log_bits.append('rework_budget=%d' % pr_num)
                continue
            pending[head] = True
            if persist_state:
                persist_state()
            tried_rework_hosts = set()
            while True:
                started_worker = start_worker(command)
                code, reason = start_result_parts(started_worker)
                if code != 0 and pr_branch_checked_out_refusal(reason) and spill_hosts:
                    tried_rework_hosts.add(rework_placement[0] if rework_placement else host)
                    next_placement, *_ = place_on_remote(repo, exclude_hosts=tried_rework_hosts)
                    if next_placement is None:
                        break
                    next_cmd = _command_for_remote_pr_host(command, repo, next_placement[0])
                    if '--pr' not in next_cmd:
                        if '--base-branch' in next_cmd:
                            idx = next_cmd.index('--base-branch')
                            del next_cmd[idx:idx + 2]
                        next_cmd += ['--pr', str(pr_num)]
                    if not start_allowed(start_cost(next_cmd)):
                        break
                    rework_placement = next_placement
                    command = next_cmd
                    continue
                break
            if code in BABYSIT_DEFERRED_EXITS or (code != 0 and (
                    refusal_token(reason) == 'usage_gate' or start_gate_refusal(reason)
                    or transient_overlap_refusal(reason))):
                pending.pop(head, None)
                if persist_state:
                    persist_state()
                suffix = ':%s' % reason if reason else ''
                log_bits.append('rework_deferred=%d%s' % (pr_num, suffix))
                continue
            if code == 0:
                remember_started_dispatch(state, started_worker, 'rework', repo)
                seen[head] = True
                pending.pop(head, None)
                conflict_only = (
                    pr_has_conflict(pr_row, repo_root=root)
                    and not pr_has_unresolved_threads(pr_row)
                    and not review_failed_at_head(pr_row)
                    and not pr_red_check_in_diff(pr_row, workflow_watch_prior, repo)
                )
                if not conflict_only:
                    rounds[pr_key] = rounds.get(pr_key, 0) + 1
                if rework_placement:
                    pass_starts[rework_placement[0]] = pass_starts.get(rework_placement[0], 0) + 1
                    count_host_started(rework_placement[0], config)
                else:
                    extra_starts += 1
                    count_host_started(host, config)
                notices.append('rework %s #%d %s' % (repo, pr_num, head[:8]))
                log_bits.append('rework_start=%s' % head[:8])
                count_worker_started()
                if persist_state:
                    persist_state()
            else:
                pending.pop(head, None)
                if park_failure(state, park_key, reason, config, repo=repo, pr=pr_num, head=head):
                    notices.append(handoff_notice(state, now, 'rework', repo, pr_num, reason, command, head))
                if persist_state:
                    persist_state()
                suffix = ':%s' % reason if reason else ''
                log_bits.append('rework_fail=%d%s' % (pr_num, suffix))

    prune_closed_maps(state, listed, {})

    if explicit_off:
        note_scan_stop(state, now, 'issue_scan_off')
        log_bits.append('issue_scan_off')
        return notices, log_bits

    if list_claimed is None:
        # A caller that injects the ready list (tests) gets no claimed list unless it injects one too.
        list_claimed = fetch_claimed_issues if list_issues is None else (lambda _repo: [])
    if list_blocked is None:
        # Same rule for the blocked list (#2610).
        list_blocked = fetch_blocked_issues if list_issues is None else (lambda _repo: [])
    if fetch_issue is None:
        # Same rule for the lint sweep: an injected ready list gets a sweep whose fetch fails (#2310).
        fetch_issue = fetch_lint_issue if list_issues is None else (lambda _repo, _number: None)
    if list_issues is None:
        list_issues = fetch_ready_issues
    if issue_state is None:
        # A Blocked by ref may be a PR, which `gh issue view` refuses (#2027).
        issue_state = fetch_ref_state
    blocker_states = {}
    pre_unblock_len = len(log_bits)
    unblock_issues(repos, list_blocked, issue_state, blocker_states, act, log_bits, state, notices)
    if any(bit.startswith('issue_unblocked=') for bit in log_bits[pre_unblock_len:]):
        ready_issues_cache.clear()

    started = state.setdefault('issue_scan_started', {})
    issue_pending = state.setdefault('issue_scan_pending', {})
    pending_at = state.setdefault('issue_scan_pending_at', {})
    for pending_repo, numbers in issue_pending.items():
        stamps = pending_at.setdefault(pending_repo, {})
        for number in list(numbers):
            # An entry with no time ages from the pass that first sees it.
            if now - float(stamps.setdefault(str(number), now)) >= ISSUE_PENDING_STALE_SECONDS:
                numbers.remove(number)
                stamps.pop(str(number))
                log_bits.append('issue_pending_drop=%d' % number)
                if not issue_has_live_dispatch(workers, number):
                    log_bits.append('issue_pending_cleared=%d' % number)
    sweep_heal_bits = heal_backlog_sweep_pending(state, now, workers)
    log_bits.extend(sweep_heal_bits)
    if (any(issue_pending.values()) or state.get('issue_scan_backlog_sweep_pending') or sweep_heal_bits
            or any(bit.startswith('issue_pending_drop=') for bit in log_bits)):
        if persist_state:
            persist_state()

    def issue_already_claimed(repo, number):
        return number in issue_pending.get(repo, [])

    def note_ineligible(repo, row):
        # A hold label means not ready by design and records nothing. Any other ineligible ready issue says why (#2260).
        labels = _issue_label_names(row)
        if 'ready-for-agent' not in labels or labels & ISSUE_HOLD_LABELS or ISSUE_CLAIM_LABEL in labels:
            return
        native = native_blocker_labels(row, repo)
        if native or issue_scan_blocked(row):
            reason = 'blocked by %s' % (' '.join(native) or 'an open issue')
        else:
            reason = 'brief_lint: missing Acceptance'
        note_issue_skip(state, now, repo, row['number'], reason)

    def leave_to_coordinator(repo, row):
        # Before the body lint, so a walk issue gets no lint comment and no relabel (#3045).
        number = row['number']
        log_bits.append('issue_hand_dispatch=%d' % number)
        note_issue_skip(state, now, repo, number, MANUAL_DISPATCH_SKIP)
        if _is_dotfiles_repo(repo):
            # worker-startup reads this, so the walk does not hold back other repos' starts.
            state.setdefault('dotfiles_deferred', {})[str(number)] = now
        if (issue_live_ref(workers, row) is not None or issue_scan_blocked(row)
                or any(issue_open_blockers(row, repo, issue_state, blocker_states))):
            return
        told = state.setdefault('issue_hand_dispatch_told', {}).setdefault(repo, {})
        for key in [k for k, at in told.items() if now - float(at) >= MANUAL_DISPATCH_REPEAT_SECONDS]:
            told.pop(key)
        if str(number) not in told:
            told[str(number)] = now
            notices.append(Relisted(hand_dispatch_line(repo, number), 'hand_dispatch|%s#%d' % (repo, number)))

    def handoff_to_bot(repo, row):
        # R10 (#3180): skip retired one-shot worker dispatch and emit a clear handoff notice to bot:sales-agent.
        number = row['number']
        target = issue_bot_handoff_target(row) or 'bot:sales-agent'
        log_bits.append('issue_bot_handoff=%d:%s' % (number, target))
        note_issue_skip(state, now, repo, number, BOT_HANDOFF_SKIP)
        if _is_dotfiles_repo(repo):
            state.setdefault('dotfiles_deferred', {})[str(number)] = now
        if (issue_live_ref(workers, row) is not None or issue_scan_blocked(row)
                or any(issue_open_blockers(row, repo, issue_state, blocker_states))):
            return
        told = state.setdefault('issue_bot_handoff_told', {}).setdefault(repo, {})
        for key in [k for k, at in told.items() if now - float(at) >= BOT_HANDOFF_REPEAT_SECONDS]:
            told.pop(key)
        if str(number) not in told:
            told[str(number)] = now
            notices.append(Relisted(bot_handoff_line(repo, number, target), 'bot_handoff|%s#%d' % (repo, number)))

    started_at = state.setdefault('issue_scan_started_at', {})

    def started_is_stale(repo, number):
        # A start this recent may not show in the worker inventory or the label yet, so it still blocks (#1216).
        # An entry from before #1811 has no time and counts as stale.
        at = started_at.get(repo, {}).get(str(number))
        return at is None or now - float(at) >= ISSUE_RESTART_GRACE_SECONDS

    def restart_started(repo, number, why):
        # A started issue with no live worker and no open PR starts again (#1811).
        started[repo].remove(number)
        started_at.get(repo, {}).pop(str(number), None)
        log_bits.append('issue_restart=%d:%s' % (number, why))
        notices.append('issue %s #%d restarted: no open PR and no live worker' % (repo, number))
        if persist_state:
            persist_state()

    candidates = []
    fix_round_prs = {}  # (repo, issue_number) -> open PR dict for a due fix round (#3239)
    ready_queue_count = 0
    list_failed = False
    body_lint = {}  # (repo, number) -> this pass's settle_body_lint outcome, read again by the start path (#2310)
    ready_numbers = {}  # repo -> numbers on this pass's ready list, for the lint sweep
    ready_rows = []  # every (repo, row) listed this pass, for the backlog floor (#2920)
    claimed_by_repo = {}  # repo -> open status:進行中 issues for cross-pass overlap exclusion (#3184)
    live_term_issues = live_terminal_issue_numbers(workers, terminal_titles)
    for repo in repos:
        if deadline_hit(log_bits, 'issue_scan_deadline'):
            note_scan_stop(state, now, 'deadline')
            break
        issues = ready_issues_cache.pop(repo) if repo in ready_issues_cache else list_issues(repo)
        if issues is None:
            log_bits.append('issue_scan_list_failed')
            list_failed = True
            continue
        claimed_by_repo[repo] = list_claimed(repo) or []
        ready_queue_count += len(issues)
        ready_rows += [(repo, row) for row in issues]
        for row in issues:
            labels = _issue_label_names(row)
            if ISSUE_CLAIM_LABEL in labels:
                ready_queue_count -= 1
                log_bits.append('issue_claimed=%d' % row['number'])
                note_issue_skip(state, now, repo, row['number'], 'claimed_label')
                continue
            if issue_needs_hand_dispatch(row):
                ready_queue_count -= 1
                leave_to_coordinator(repo, row)
                continue
            if issue_needs_bot_handoff(row):
                ready_queue_count -= 1
                handoff_to_bot(repo, row)
                continue
            if 'ready-for-agent' in labels and not labels & ISSUE_HOLD_LABELS:
                # One body lint per issue per pass, before eligibility: a bad body never starts uncommented (#2310).
                outcome = body_lint[(repo, row['number'])] = settle_body_lint(state, now, repo, row, act, lint_issue_body)
                if outcome.hold:
                    defer_issue(state, now, repo, row['number'], outcome.hold, deferred, notices, log_bits, persist_state)
                    continue
                held = (state.get('issue_scan_skips', {}).get(repo, {}).get(str(row['number'])) or {}).get('reason') or ''
                if held.startswith(('brief_lint_comment_failed', 'brief_lint_tool_failed')):
                    clear_issue_deferral(state, repo, row['number'])
            live_ref = issue_live_ref(workers, row)
            if live_ref is None:
                for ref_num in [row['number']] + sorted(issue_bundle_numbers(row) - {row['number']}):
                    if ref_num in live_term_issues:
                        live_ref = ref_num
                        break
            if live_ref is not None:
                log_bits.append('issue_live=%d' % row['number'] + ('' if live_ref == row['number'] else ':ref=%d' % live_ref))
                if live_ref != row['number'] and issue_scan_eligible(row) and not at_max_workers(config, workers, host_loads=effective_loads):
                    deferred.append('live_ref')  # only the fill gap line: a bundle waiting is not a stuck start (#2104)
                continue
            if not issue_scan_eligible(row):
                note_ineligible(repo, row)
                continue
            if issue_already_claimed(repo, row['number']):
                note_issue_skip(state, now, repo, row['number'], 'claimed')
                continue
            if repo not in listed:
                listed[repo] = pr_fetch(repo)
            open_pr = open_pr_for_issue(listed[repo], row['number'])
            fix_round_pr = None
            if open_pr is not None:
                fix_round_pr, skip_token, skip_reason = classify_fix_round_pr(
                    open_pr, row, repo, workers, state, config, needs_elon, needs_redesign,
                )
                if fix_round_pr is None:
                    log_bits.append('%s=%d' % (skip_token, row['number']))
                    note_issue_skip(state, now, repo, row['number'], skip_reason)
                    continue
            restart = (not fix_round_pr) and (row['number'] in started.get(repo, []))
            if restart and listed[repo] is None:
                # An unreadable PR list could hide the PR this start opened, so it still blocks.
                log_bits.append('issue_restart_skipped=%d:pr_list' % row['number'])
                note_issue_skip(state, now, repo, row['number'], 'pr_list_unreadable')
                continue
            if restart and not started_is_stale(repo, row['number']):
                note_issue_skip(state, now, repo, row['number'], 'starting')
                continue
            open_blockers, unknown_blockers = issue_open_blockers(row, repo, issue_state, blocker_states)
            if open_blockers or unknown_blockers:
                # Not startable, so it leaves the ready count (#1788).
                ready_queue_count -= 1
                if open_blockers:
                    names = ','.join(_blocker_label(ref, repo) for ref in open_blockers)
                    log_bits.append('issue_blocked=%d:by=%s' % (row['number'], names))
                    note_issue_skip(state, now, repo, row['number'], 'blocked by %s' % names)
                if unknown_blockers:
                    names = ','.join(_blocker_label(ref, repo) for ref in unknown_blockers)
                    log_bits.append('issue_blocker_unknown=%d:by=%s' % (row['number'], names))
                    if not open_blockers:
                        note_issue_skip(state, now, repo, row['number'], 'blocker unreadable %s' % names)
                continue
            updated = row.get('updatedAt') or ''
            park_key = park_id('issue', repo, row['number'], updated)
            if park_is_active(state, park_key, config):
                log_bits.append('issue_parked=%d' % row['number'])
                park_why = (state.get('parked', {}).get(park_key) or {}).get('reason')
                note_issue_skip(state, now, repo, row['number'], 'parked %s' % park_why if park_why else 'parked')
                continue
            if overlap_hold(state, repo, row, listed[repo]):
                # check-issue-overlap refused this brief against these PRs: no start time until either changes (#2062).
                defer_issue(state, now, repo, row['number'], 'overlap_held', deferred, notices, log_bits, persist_state)
                continue
            overlap_blocker = cross_pass_overlap_blocker(repo, row, claimed_by_repo.get(repo, []), listed.get(repo), config)
            if overlap_blocker is not None:
                log_bits.append('issue_start_overlap=%d' % overlap_blocker)
                note_issue_skip(state, now, repo, row['number'], 'overlap #%d' % overlap_blocker)
                defer_issue(state, now, repo, row['number'], 'overlap_held', deferred, notices, log_bits, persist_state)
                continue
            if restart:
                restart_started(repo, row['number'], 'ready')
            if fix_round_pr is not None:
                fix_round_prs[(repo, row['number'])] = fix_round_pr
            candidates.append((repo, row))
        listed_numbers = ready_numbers[repo] = {r['number'] for r in issues}
        restarted_orphans = set()
        if started.get(repo):
            for claimed in claimed_by_repo[repo]:
                number = claimed.get('number')
                if number not in started[repo] or number in listed_numbers or not started_is_stale(repo, number):
                    continue
                if issue_has_live_dispatch(workers, number) or number in issue_pending.get(repo, []):
                    continue
                if repo not in listed:
                    listed[repo] = pr_fetch(repo)
                if listed[repo] is None:
                    log_bits.append('issue_restart_skipped=%d:pr_list' % number)
                    continue
                if open_pr_for_issue(listed[repo], number):
                    continue
                # The claim took ready-for-agent off, so put it back: the next pass lists and starts the issue (#1811).
                # A failed edit keeps the issue in started, so a later pass tries again.
                if act(['gh', 'issue', 'edit', str(number), '--repo', repo,
                        '--add-label', 'ready-for-agent', '--remove-label', ISSUE_CLAIM_LABEL]) == 0:
                    restart_started(repo, number, 'orphaned')
                    restarted_orphans.add(number)
        if claimed_by_repo[repo] or (state.get('issue_scan_stale_in_progress') or {}).get(repo):
            def _repo_prs(r=repo):
                if r not in listed:
                    listed[r] = pr_fetch(r)
                return listed[r]

            repo_workers = [
                w for w in workers or ()
                if isinstance(w, dict) and (w.get('_repo') or repo_for_worker(w, config) or repo).lower() == repo.lower()
            ]
            stale_notices = stale_in_progress_notices(
                state, now, repo, claimed_by_repo[repo], repo_workers, live_term_issues,
                issue_pending.get(repo, []), _repo_prs, restarted_orphans, log_bits,
            )
            if stale_notices:
                notices.extend(stale_notices)
                if persist_state:
                    persist_state()

    # Lint sweep (#2310): a queued body fix whose issue was not linted at ready time this pass (relabeled, held or claimed)
    # is fetched once, so a body fixed or closed outside ready-for-agent still leaves the queue.
    for repo in ready_numbers:
        for key in list((state.get('issue_scan_lint_fix') or {}).get(repo) or {}):
            if (repo, int(key)) in body_lint or deadline_hit(log_bits, 'issue_scan_deadline'):
                continue
            entry = state['issue_scan_lint_fix'][repo][key]
            if entry.get('parts') and all(part.startswith('size:L slicing') for part in entry['parts']):
                # A label problem, not a body one: off the ready list it is settled. A ready pass queues it again (#2434).
                state['issue_scan_lint_fix'][repo].pop(key)
                continue
            fetched = fetch_issue(repo, int(key))
            if not isinstance(fetched, dict):
                log_bits.append('lint_sweep_fetch_fail=%s' % key)
                continue
            fetched = dict(fetched, number=int(key))
            same = hashlib.sha256((fetched.get('body') or '').encode('utf-8')).hexdigest() == entry.get('hash')
            if same and str(fetched.get('state') or 'OPEN').upper() != 'CLOSED':
                continue
            outcome = settle_body_lint(state, now, repo, fetched, act, lint_issue_body)
            log_bits.append('lint_sweep=%s:%s%s' % (key, outcome.verdict, ':hold' if outcome.hold else ''))
            if persist_state:
                persist_state()

    supply_line = None if list_failed else work_order_supply_line(
        config, now, workers, len(candidates), host, admission, waiting_on_coordinator(state, workers),
        host_loads=effective_loads,
    )
    if supply_line:
        notices.append(supply_line)
    ready_count = None
    if repos and all(repo in ready_numbers for repo in repos):  # a list that failed or was cut off by the deadline proves nothing
        ready_count = ready_supply(ready_rows, lambda repo, row: any(issue_open_blockers(row, repo, issue_state, blocker_states)))
        low = backlog_floor_line(config, ready_count)
        if low:
            notices.append(low)
            log_bits.append('backlog_floor_low=%d' % ready_count)

    if refused and not remote_hosts:
        # Local admission refused and no other host exists: every ready issue is deferred, and elon hears the gap (#1778).
        if candidates:
            count_local_refusal_once()
        for repo, row in candidates:
            defer_issue(state, now, repo, row['number'], refusal_token(reason) or 'host_cap', deferred, notices, log_bits, persist_state)
        return notices, log_bits

    attempts = 0
    reconcile_backlog_sweep_result(
        config, state, now, repos, workers, messages=messages, read_full=read_full,
        list_needs_triage=list_needs_triage, list_backlog=list_backlog, persist_state=persist_state,
    )
    rooted_repos = [r for r in repos if _issue_scan_repo_root(config, r)]
    refill_unexhausted_repos = backlog_sweep_unexhausted_repos(
        config, state, rooted_repos, list_needs_triage=list_needs_triage, list_backlog=list_backlog,
        persist_state=persist_state,
    )

    def place_refill(agent, rooted, waiting_items=()):
        pending_refusals = []
        for candidate in spill_hosts:
            waiting_there = sum(1 for item in waiting_items if item.placement and item.placement[0] == candidate)
            if not host_has_room(candidate, waiting_there, pending_refusals=pending_refusals) or not _agy_signin().usable(agent, candidate, config):
                continue
            for repo in rooted:
                repo_id = cached_repo_id_lookup(candidate, repo) if cached_host_maps_repo(candidate, repo) else None
                if repo_id:
                    return repo, (candidate, repo_id)
        for tok in pending_refusals:
            count_refused(tok)
        return None

    def try_refill(triage_started=False):
        """One backlog refill when it did not already run in a wave (#2943, #3259). True when it started."""
        supply, place_remote = ready_count, place_refill if spill_hosts else None
        if backlog_floor(config) is None:  # work_order null or false keeps the old trigger: nothing startable, this host only
            if candidates or remote_hosts:
                return False
            supply, place_remote = None if list_failed else ready_queue_count, None
        if attempts and not gate_check(config):
            log_bits.append('backlog_sweep_gate')
            return False
        bits = issue_scan_try_backlog_sweep(
            config, state, now, repos, supply, host, admission, extra_starts, workers,
            start_worker, persist_state, pick_fn, triage_started, place_remote,
            host_loads=effective_loads, list_needs_triage=list_needs_triage, list_backlog=list_backlog,
            unexhausted_repos=refill_unexhausted_repos,
        )
        log_bits.extend(bits)
        return any(bit.startswith('backlog_sweep_start=') for bit in bits)

    if not candidates and remote_hosts:
        if not try_refill():
            log_bits.append('issue_scan_none')
        return notices, log_bits
    if not candidates:
        triage_bits, triage_used = ([], 0) if list_failed else issue_scan_try_triage(
            config, state, now, repos, host, admission, extra_starts, workers,
            start_worker, list_backlog, pick_fn, persist_state, notices,
            host_loads=effective_loads, triage_activity=triage_activity,
        )
        log_bits.extend(triage_bits)
        no_work = None if list_failed else work_order_no_work_notice(
            config, state, now, workers, ready_queue_count, host_loads=effective_loads,
        )
        if no_work:
            notices.append(no_work)
        extra_starts += triage_used
        if not try_refill(triage_started=triage_used > 0):
            log_bits.append('issue_scan_none')
        return notices, log_bits

    candidates = order_candidates_multilane(candidates, config, repos)
    if at_max_workers(config, workers, host_loads=effective_loads):
        count_refused(MAX_WORKERS_REASON)
        for repo, row in candidates:
            defer_issue(state, now, repo, row['number'], MAX_WORKERS_REASON, deferred, notices, log_bits, persist_state)
        return notices, log_bits
    if not spill_hosts and not _issue_scan_has_slot(host, config, admission, extra_starts):
        count_refused('host_cap')
        for repo, row in candidates:
            defer_issue(state, now, repo, row['number'], 'host_cap', deferred, notices, log_bits, persist_state)
        return notices, log_bits
    if not spill_hosts and isinstance(effective_loads, dict) and host_key in effective_loads:
        local_hw = hardware_host_headroom(
            host_key, config, effective_loads,
            occupied=(admission.get('occupied') or 0), pending=max(extra_starts, pass_host_started(host_key, config)),
        )
        if local_hw['breached'] or (local_hw['addable'] is not None and local_hw['addable'] <= 0):
            why = local_hw['reason'] or 'load_ceiling'
            count_refused(why)
            log_bits.append('issue_scan_refused_%s=%s' % (host, why))
            for repo, row in candidates:
                defer_issue(state, now, repo, row['number'], why, deferred, notices, log_bits, persist_state)
            return notices, log_bits

    per_pass = issue_starts_per_pass(config)
    # Starts prepared but not yet run. Every count below includes them, so a wave never goes over a cap.
    waiting = []
    dotfiles_started_this_pass = False
    refill_wave_tried = False
    refill_started_in_wave = False
    refill_interval = scan.get('backlog_sweep_interval_seconds', _BACKLOG_SWEEP_INTERVAL)
    refill_live = any(
        isinstance(w, dict) and str(w.get('_task_title') or '').startswith(_BACKLOG_SWEEP_TITLE) and worker_row_is_live(w)
        for w in workers or []
    )

    def refill_can_join_wave():
        floor = backlog_floor(config)
        return (
            not refill_wave_tried
            and not refill_started_in_wave
            and bool(refill_unexhausted_repos)
            and not refill_live
            and floor is not None
            and ready_count is not None
            and ready_count < floor
            and not any((state.get('issue_scan_pending') or {}).values())
            and not state.get('issue_scan_backlog_sweep_pending')
            and issue_scan_backlog_sweep_due(state, now, refill_interval)
        )

    def under_floor_first_wave():
        order = work_order_settings(config, now=now, host_loads=effective_loads, workers=workers)
        return order is not None and attempts == 0 and active_worker_count(workers) < order[0]

    def hold_for_budget(repo, row):
        log_bits.append('issue_start_budget=%d' % row['number'])
        note_issue_skip(state, now, repo, row['number'], 'start_budget')

    def at_target():
        # target_workers is the issue-scan fill ceiling; stop before max_workers (#2454).
        # Count babysit starts from _PASS.worker_starts so the ceiling includes verifiers started earlier this pass.
        order = work_order_settings(config, host_loads=effective_loads, workers=workers)
        if order is None:
            return False
        tally = sum(1 for bit in log_bits if bit.startswith(('issue_start=', 'rework_start=', 'backlog_sweep_start=')))
        pass_total = _PASS.worker_starts if _PASS is not None else 0
        return active_worker_count(workers) + max(tally, pass_total) + len(waiting) >= order[1]

    def local_is_full():
        local_waiting = sum(1 for item in waiting if not item.placement)
        return not remote_hosts and local_block_reason(local_waiting) is not None

    def must_run_first(repo, row):
        """True when the waiting starts have to finish before this issue is looked at."""
        labelled = issue_scan_route(row)
        picks_here = labelled is not None and not is_builder_scan_role(labelled[0])
        wave_cap = ISSUE_START_WAVE - 1 if refill_can_join_wave() else ISSUE_START_WAVE
        issue_waiting = sum(1 for item in waiting if item.kind == 'issue')
        return (len(waiting) >= wave_cap or attempts + issue_waiting >= per_pass
                or at_max_workers(config, workers, slack=-len(waiting), host_loads=effective_loads) or at_target()
                # Flush waiting starts immediately if no additional start can fit alongside them (#3272).
                or (not under_floor_first_wave()
                    and not start_fits_pass(START_COST_OTHER + START_COST_SHARED, floor_wave=False))
                # With no remote hosts, flush a full local wave first so a failed start frees its seat in this pass.
                or (not spill_hosts and local_is_full() and any(not item.placement for item in waiting))
                # This pick reads the live Grok workers, which a waiting start may still add to.
                or (picks_here and any(start_may_take_grok(item.command) for item in waiting))
                or any(item.kind == 'issue' and issue_starts_conflict(repo, row, item.repo, item.row) for item in waiting))

    def settle(item, started_worker):
        # Record what one start did. Runs on the main thread, one start at a time.
        nonlocal extra_starts, dotfiles_started_this_pass
        repo, row, command, placement, start_agent, _cost, fix_pr, _kind = item
        code, reason = start_result_parts(started_worker)
        pending_list = issue_pending.setdefault(repo, [])
        if row['number'] in pending_list:
            pending_list.remove(row['number'])
        pending_at.get(repo, {}).pop(str(row['number']), None)
        fix_head = (fix_pr.get('headRefOid') or '') if fix_pr else ''
        suffix = ':%s' % reason if reason else ''
        if code == AGY_SIGNIN_HELD_EXIT:
            # The antigravity start was signed out and worker-startup undid it: the host is marked, the dispatch stopped and
            # released, the labels back, the worktree gone. Nothing here changes, so the next pass starts the issue on claude (#1832).
            held_host, notify = agy_signin_held(reason)
            log_bits.append('issue_start_agy_signin=%d' % row['number'])
            if notify:
                notices.append(Urgent(
                    _agy_signin_line(held_host)))
            if persist_state:
                persist_state()
            return
        delivered = start_delivered_refusal(reason) if code != 0 else None
        if delivered:
            # Refused as already delivered: elon closes the issue or starts it with --allow-delivered (#1811).
            log_bits.append('issue_start_delivered=%d' % row['number'])
            defer_issue(state, now, repo, row['number'], delivered, deferred, notices, log_bits, persist_state)
            return
        if code in BABYSIT_DEFERRED_EXITS or (code != 0 and (
                refusal_token(reason) == 'usage_gate' or start_gate_refusal(reason)
                or transient_overlap_refusal(reason))):
            refused_prov = refused_provider_from_start(start_agent, reason)
            if refused_prov and 'consumer_fenced' not in (reason or ''):
                issue_provider_refused_mark(state, repo, row['number'], row.get('updatedAt') or '', refused_prov)
            if persist_state:
                persist_state()
            log_bits.append('issue_start_deferred=%d%s' % (row['number'], suffix))
            if 'overlaps other work in flight' in str(reason or '').lower():
                state.setdefault('issue_scan_overlap', {}).setdefault(repo, {})[str(row['number'])] = {
                    'fp': overlap_fingerprint(row, listed.get(repo)), 'passes': 0}
                if persist_state:
                    persist_state()
            defer_issue(state, now, repo, row['number'], reason or 'start_deferred', deferred, notices, log_bits, persist_state)
            return
        if code == 0:
            issue_provider_refused_clear(state, repo, row['number'])
            state.get('issue_scan_overlap', {}).get(repo, {}).pop(str(row['number']), None)
            clear_issue_deferral(state, repo, row['number'])
            remember_started_dispatch(state, started_worker, 'issue', repo)
            if _is_dotfiles_repo(repo):
                dotfiles_started_this_pass = True
            if placement:
                pass_starts[placement[0]] = pass_starts.get(placement[0], 0) + 1
                count_host_started(placement[0], config)
            else:
                extra_starts += 1
                count_host_started(host, config)
            if fix_pr:
                if fix_head:
                    rework_heads.setdefault(repo, {})[fix_head] = True
                pr_key = str(fix_pr['number'])
                repo_rounds = rework_rounds.setdefault(repo, {})
                repo_rounds[pr_key] = repo_rounds.get(pr_key, 0) + 1
            repo_started = started.setdefault(repo, [])
            if row['number'] not in repo_started:
                repo_started.append(row['number'])
            started_at.setdefault(repo, {})[str(row['number'])] = now
            act(['gh', 'issue', 'edit', str(row['number']), '--repo', repo, '--remove-label', 'ready-for-agent'])
            notices.append('issue %s #%d' % (repo, row['number']))
            log_bits.append('issue_start=%d' % row['number'])
            count_worker_started()
            if persist_state:
                persist_state()
        else:
            updated = row.get('updatedAt') or ''
            park_key = park_id('issue', repo, row['number'], updated)
            if park_failure(state, park_key, reason, config, repo=repo, issue=row['number']):
                notices.append(handoff_notice(state, now, 'issue', repo, row['number'], reason, command))
            act([
                'gh', 'issue', 'edit', str(row['number']), '--repo', repo,
                '--add-label', 'needs-triage', '--remove-label', 'ready-for-agent',
            ])
            if persist_state:
                persist_state()
            log_bits.append('issue_start_fail=%d%s' % (row['number'], suffix))

    def flush():
        """Run the waiting starts at the same time, then record each result in queue order (#2702, #3259)."""
        nonlocal attempts, extra_starts, refill_wave_tried, refill_started_in_wave
        floor_wave = under_floor_first_wave()
        if (
            refill_can_join_wave()
            and len(waiting) < ISSUE_START_WAVE
            and not any(bit.startswith(('issue_scan_gate=', 'backlog_sweep_gate')) for bit in log_bits)
        ):
            refill_wave_tried = True
            gate_ok = True
            if attempts or waiting:
                if not gate_check(config):
                    log_bits.append('backlog_sweep_gate')
                    gate_ok = False
            if gate_ok:
                plan, _skip = prepare_backlog_sweep(
                    config, state, now, repos, ready_count, host, admission, extra_starts, workers,
                    pick_fn=pick_fn, triage_started=False,
                    place_remote=(lambda a, r: place_refill(a, r, waiting_items=waiting)) if spill_hosts else None,
                    host_loads=effective_loads, waiting_items=waiting,
                    check_budget=True, extra_cost=(START_COST_SHARED if waiting else 0.0),
                    floor_wave=floor_wave,
                    list_needs_triage=list_needs_triage, list_backlog=list_backlog,
                    persist_state=persist_state, unexhausted_repos=refill_unexhausted_repos,
                )
                if plan is not None:
                    grok_conflict = False
                    if start_may_take_grok(plan.command):
                        # If a waiting builder has no explicit --agent, push Grok off it so the refill keeps its wave slot.
                        updated_waiting = []
                        for item in waiting:
                            if start_may_take_grok(item.command):
                                if '--agent' in item.command:
                                    grok_conflict = True
                                    break
                                updated_waiting.append(item._replace(command=list(item.command) + ['--avoid-provider', 'grok']))
                            else:
                                updated_waiting.append(item)
                        if not grok_conflict:
                            waiting[:] = updated_waiting
                    if not grok_conflict:
                        waiting.append(IssueStart(
                            plan.repo, None, plan.command, plan.placement, plan.agent, plan.cost, None, 'refill',
                        ))
                        refill_started_in_wave = True
        wave, waiting[:] = list(waiting), []
        refill_baseline = None
        for item in wave:
            if item.kind == 'refill':
                # Capture the single-repo snapshot before the final pass-budget check so slow gh calls count in elapsed time.
                refill_baseline = capture_refill_inputs_snapshot(
                    config, [item.repo], list_needs_triage=list_needs_triage, list_backlog=list_backlog,
                )
                break
        ready = []
        for item in wave:
            # Preparing the later starts of the wave took time, so check again.
            if item.kind == 'refill':
                check_cost = agent_start_cost(item.start_agent) if floor_wave else item.cost
                if start_fits_pass(check_cost, floor_wave=floor_wave):
                    ready.append(item)
                else:
                    log_bits.append('backlog_sweep_budget=%s' % item.repo)
            else:
                check_cost = floor_wave_start_cost(item.command) if floor_wave else item.cost
                if start_fits_pass(check_cost, floor_wave=floor_wave):
                    ready.append(item)
                else:
                    hold_for_budget(item.repo, item.row)
        if not ready:
            return
        attempts += sum(1 for item in ready if item.kind == 'issue')
        for item in ready:
            if item.kind == 'refill':
                state['issue_scan_backlog_sweep_pending'] = True
                state['issue_scan_backlog_sweep_pending_at'] = now
            else:
                issue_pending.setdefault(item.repo, []).append(item.row['number'])
                pending_at.setdefault(item.repo, {})[str(item.row['number'])] = now
        if persist_state:
            persist_state()
        tried_by_issue = {}
        batch = ready
        while batch:
            has_local = any(not item.placement for item in batch)
            has_remote = any(item.placement for item in batch)
            if has_local and has_remote:
                batch = [
                    item._replace(command=list(item.command) + ['--local-only'])
                    if not item.placement and '--local-only' not in item.command and '--on' not in item.command
                    else item
                    for item in batch
                ]
            dotfiles_scheduled = dotfiles_started_this_pass or any(
                item.kind == 'issue' and _is_dotfiles_repo(item.repo) for item in batch
            )
            with agy_signin_exit_env(), coordinator_handle_env(config), dotfiles_lane_env(dotfiles_scheduled):
                results = run_start_wave(lambda command: start_worker(command), [item.command for item in batch])
            retry_batch = []
            errors = []
            for idx, (item, (result, error)) in enumerate(zip(batch, results)):
                if error is not None:
                    if item.kind == 'refill':
                        state.pop('issue_scan_backlog_sweep_pending', None)
                        state.pop('issue_scan_backlog_sweep_pending_at', None)
                    errors.append(error)
                    continue
                if item.kind == 'refill':
                    sweep_bits, ok = settle_backlog_sweep(
                        config, state, now, repos, host, item.placement, result,
                        persist_state=persist_state, repo=item.repo, baseline=refill_baseline,
                        notices=notices,
                    )
                    log_bits.extend(sweep_bits)
                    if ok:
                        if item.placement:
                            pass_starts[item.placement[0]] = pass_starts.get(item.placement[0], 0) + 1
                        else:
                            extra_starts += 1
                    continue
                code, reason = start_result_parts(result)
                if item.fix_pr and code != 0 and pr_branch_checked_out_refusal(reason) and spill_hosts:
                    key = (item.repo, item.row['number'])
                    tried = tried_by_issue.setdefault(key, set())
                    tried.add(item.placement[0] if item.placement else host)
                    next_placement, *_ = place_on_remote(
                        item.repo, start_agent=item.start_agent,
                        waiting_items=batch[idx + 1:] + retry_batch, exclude_hosts=tried,
                    )
                    if next_placement is not None:
                        next_command = _command_for_remote_pr_host(item.command, item.repo, next_placement[0])
                        if start_fits_pass(start_cost(next_command)):
                            retry_batch.append(item._replace(command=next_command, placement=next_placement))
                            continue
                settle(item, result)
            if errors:
                raise errors[0]
            batch = retry_batch

    for index, (repo, row) in enumerate(candidates):
        if waiting and must_run_first(repo, row):
            flush()
        if deadline_hit(log_bits, 'issue_scan_deadline'):
            # Ready issues were fetched and this one was not started: proof for under_floor_notice that work existed.
            # The pre-fetch deadline and issue_scan_gate= prove nothing, so they stay out of that check.
            log_bits.append('issue_scan_deadline_ready')
            note_scan_stop(state, now, 'deadline')
            break
        placement = None

        def defer_rest(reason, first=index):
            for rest_repo, rest_row in candidates[first:]:
                defer_issue(state, now, rest_repo, rest_row['number'], reason, deferred, notices, log_bits, persist_state)

        if at_max_workers(config, workers, host_loads=effective_loads):
            count_refused(MAX_WORKERS_REASON)
            defer_rest(MAX_WORKERS_REASON)
            break
        if at_target():
            defer_rest('target_workers')
            break
        if attempts >= per_pass:
            for rest_repo, rest_row in candidates[index:]:
                hold_for_budget(rest_repo, rest_row)
            break
        # Check pass time budget BEFORE shelling out to pick_fn, place_on_remote, or brief-lint (#3272).
        floor_wave = under_floor_first_wave()
        if not start_fits_pass(START_COST_OTHER, floor_wave=floor_wave):
            for rest_repo, rest_row in candidates[index:]:
                hold_for_budget(rest_repo, rest_row)
            break
        # The local cap is full when local admission passed but this pass's starts and the occupied seats reach it (#2012).
        local_full = local_is_full()
        if local_full and not spill_hosts:
            count_refused('host_cap')
            defer_rest('host_cap')
            break
        # Builders leave provider picking to worker-startup.sh after placement (#2374).
        # Non-builder role labels (pm, qa, ops, secops, growth, support) keep their current pick path.
        route = None
        labelled = issue_scan_route(row)
        if labelled is not None and (str(labelled[0]).startswith('bot:') or labelled[1] == 'sales-marketing'):
            handoff_to_bot(repo, row)
            continue
        is_builder_issue = labelled is None or is_builder_scan_role(labelled[0])
        refused_providers = issue_provider_refused_get(state, repo, row['number'], row.get('updatedAt') or '')
        if not is_builder_issue:
            picker = pick_fn or pick_role
            avoid_prov = 'grok' if 'grok' in refused_providers else None

            def _call_pick(role_name, tier_name=None, avoid_provider=None):
                kwargs = {'tier': tier_name}
                if avoid_provider:
                    kwargs['avoid_provider'] = avoid_provider
                try:
                    return picker(role_name, **kwargs)
                except TypeError:
                    return picker(role_name, tier=tier_name)

            if labelled[1] == 'qa-sdet' and (row.get('title') or '').startswith(TIER0_AUDIT_PREFIX):
                chosen = tier0_audit_pick(row, picker)
            elif labelled[1] == 'release-manager' and dotfiles_code_paths(repo, issue_scan_allowed_paths(row)):
                # A role:ops unit that changes dotfiles code takes the code build chain, not the role's Sonnet (#2703).
                chosen = choose_pick(
                    picker('fullstack-dev', tier=labelled[2], sensitive=True,
                           **({'avoid_provider': avoid_prov} if avoid_prov else {})),
                    avoid_providers=refused_providers,
                )
            else:
                chosen = choose_pick(
                    _call_pick(labelled[1], tier_name=labelled[2], avoid_provider=avoid_prov),
                    avoid_providers=refused_providers,
                )
            if not chosen:
                log_bits.append('issue_route_blocked=%d:%s' % (row['number'], labelled[1]))
                note_issue_skip(state, now, repo, row['number'], 'no_route %s' % labelled[1])
                continue
            route = (labelled[0], chosen[0], chosen[1], chosen[2])
        start_agent = route[1] if route else None
        if route:
            planned_agent = route[1]
        else:
            planned_role = labelled[0] if labelled and is_builder_scan_role(labelled[0]) else (scan.get('role') or 'builder')
            planned_agent = None if is_builder_scan_role(planned_role) else (scan.get('agent') or 'claude')
        if floor_wave:
            pre_cost = agent_start_cost(planned_agent) if planned_agent else START_COST_AGY
        else:
            pre_cost = (agent_start_cost(planned_agent) if planned_agent else START_COST_OTHER) + (START_COST_SHARED if waiting else 0.0)
        if not start_fits_pass(pre_cost, floor_wave=floor_wave):
            hold_for_budget(repo, row)
            continue
        if remote_hosts or local_full:
            placement, unmapped, agy_out, cand_refusals = place_on_remote(
                repo, start_agent=start_agent, waiting_items=waiting,
            )
            if not placement:
                count_local_refusal_once()
                for tok in cand_refusals:
                    count_refused(tok)
                # A repo no free host maps defers only this issue: the rest of the queue still starts (#1778).
                # When every host was refused or full, nothing else fits either.
                if unmapped:
                    if not refused and not cand_refusals:
                        count_refused('placement')
                    defer_issue(state, now, repo, row['number'], 'placement', deferred, notices, log_bits, persist_state)
                    continue
                # Hosts signed out of agy refuse only antigravity starts: a later issue on another agent may still start.
                if agy_out:
                    if not refused and not cand_refusals:
                        count_refused('agy_signin')
                    defer_issue(state, now, repo, row['number'], 'agy_signin', deferred, notices, log_bits, persist_state)
                    continue
                if not refused and not cand_refusals:
                    count_refused('host_cap')
                defer_rest('host_cap')
                break
        builder_avoid_prov = None
        if is_builder_issue:
            builder_avoid_prov = 'grok' if 'grok' in refused_providers else None
        fix_pr = fix_round_prs.get((repo, row['number']))
        try:
            command = build_issue_start_command(
                config, repo, row, placement, route,
                **({'avoid_provider': builder_avoid_prov} if builder_avoid_prov else {}),
                **({'pr_number': fix_pr['number']} if fix_pr else {}),
            )
        except _missing_kickoff_error() as error:
            log_bits.append('issue_start_kickoff_missing=%d' % row['number'])
            note_issue_skip(state, now, repo, row['number'], 'missing_kickoff: %s' % one_line_reason(str(error)))
            defer_issue(state, now, repo, row['number'], 'missing_kickoff', deferred, notices, log_bits, persist_state)
            continue
        if command and any(start_may_take_grok(item.command) for item in waiting) and start_may_take_grok(command):
            command += ['--avoid-provider', 'grok']  # two overlapping picks could both take the last Grok slot
        if command is None:
            log_bits.append('issue_scan_skip')
            note_issue_skip(state, now, repo, row['number'], 'no_checkout')
            continue
        if live_start_title(command, workers, terminal_titles=terminal_titles):
            log_bits.append('issue_live=%d' % row['number'])
            note_issue_skip(state, now, repo, row['number'], 'live_title')
            continue
        spec_path = command[command.index('--spec') + 1]
        missing = brief_lint_missing(spec_path)
        if missing:
            # No second lint and no comment here: the ready-time outcome of this pass decides (#2310).
            outcome = body_lint.get((repo, row['number']))
            if outcome is not None and outcome.verdict == 'fail':
                reason_text = 'brief_lint: missing %s' % ' and '.join(missing)
                relabeled = relabel_for_lint(outcome, act, repo, row['number'])
                log_bits.append(('issue_needs_triage=%d' if relabeled else 'issue_lint_relabel_fail=%d') % row['number'])
                note_issue_skip(state, now, repo, row['number'], reason_text)
                if relabeled:
                    notices.append('brief-lint demoted %s #%d to needs-triage: %s' % (repo, row['number'], reason_text))
            else:
                # The body is clean, so the failing brief came from an Acceptance comment: that comment needs the fix.
                defer_issue(state, now, repo, row['number'], 'brief_lint: start brief missing %s' % ' and '.join(missing),
                            deferred, notices, log_bits, persist_state)
            continue
        if attempts or waiting:
            seen_gate = len(USAGE_GATE_REFUSALS)
            if not gate_check(config):
                fresh = USAGE_GATE_REFUSALS[seen_gate:]
                gate_reason = one_line_reason(fresh[-1].get('reason') if fresh else 'unknown')
                count_refused('usage_gate')
                log_bits.append('issue_scan_gate=%s' % gate_reason)
                for rest_repo, rest_row in candidates[index:]:
                    note_issue_skip(state, now, rest_repo, rest_row['number'], 'usage_gate: %s' % gate_reason)
                break
        # PASS_HARD_END, not START_FINISH_BY: the notice, PR and scan steps before this use about 110 s, so no start
        # fit 140 s and the fleet filled at 0 or 1 per pass (#2009). Supply made the same change (#1889).
        floor_wave = under_floor_first_wave()
        cost = floor_wave_start_cost(command) if floor_wave else start_cost(command) + (START_COST_SHARED if waiting else 0.0)
        if not start_fits_pass(cost, floor_wave=floor_wave):
            hold_for_budget(repo, row)
            if not start_fits_pass(START_COST_OTHER, floor_wave=floor_wave):
                for rest_repo, rest_row in candidates[index + 1:]:
                    hold_for_budget(rest_repo, rest_row)
                break
            continue
        waiting.append(IssueStart(repo, row, command, placement, start_agent, cost, fix_pr))
    if waiting:
        flush()
    if not refill_started_in_wave and not any(bit.startswith(('issue_scan_gate=', 'backlog_sweep_gate')) for bit in log_bits):
        try_refill()
    return notices, log_bits


_FAILED_CHECK_CONCLUSIONS = frozenset(('failure', 'timed_out', 'action_required', 'startup_failure'))
_CANCELLED_CHECKS_WORKFLOW = 'Checks'


def _check_is_active(check):
    status = str(check.get('status') or '').lower()
    conclusion = str(check.get('conclusion') or '').lower()
    if status in REVIEW_RUN_ACTIVE_STATUSES:
        return True
    if status and status != 'completed':
        return True
    return not status and not conclusion


def _cancelled_checks_target(pr):
    """Run id of the newest Checks run at head when it ended cancelled and none is active or successful."""
    head = (pr.get('headRefOid') or '').strip()
    if not head:
        return None
    by_run = {}
    for check in pr.get('statusCheckRollup') or []:
        if not isinstance(check, dict):
            continue
        if (check.get('workflowName') or '') != _CANCELLED_CHECKS_WORKFLOW:
            continue
        check_head = (check.get('headSha') or '').strip()
        if check_head and check_head != head:
            continue
        run_id = _workflow_run_id_from_check(check)
        if run_id:
            by_run.setdefault(run_id, []).append(check)
    if not by_run:
        return None
    newest_key = None
    newest_id = None
    newest_cancelled = False
    for run_id, checks in by_run.items():
        if any(_check_is_active(c) for c in checks):
            return None
        conclusions = {str(c.get('conclusion') or '').lower() for c in checks}
        if 'success' in conclusions and conclusions <= {'success', 'neutral', 'skipped'}:
            return None
        failed = bool(conclusions & _FAILED_CHECK_CONCLUSIONS)
        cancelled = not failed and 'cancelled' in conclusions
        ts = max(
            max(_iso_epoch(c.get('completedAt')) or 0, _iso_epoch(c.get('startedAt')) or 0)
            for c in checks
        )
        order = (ts, int(run_id))
        if newest_key is None or order > newest_key:
            newest_key = order
            newest_id = run_id
            newest_cancelled = cancelled
    return newest_id if newest_cancelled else None


def cancelled_checks_pass(config, state, now, fetch=None, runs_fetch=None, act=None):
    """Rerun a cancelled Checks run at an open non-draft PR head once per head (#3238).

    Cancels active Checks runs for older commits on the same branch first, shares workflow_head_rerun
    with workflow_notices, leaves ci_hangs runs to ci_hang_pass, and sends one notice when the rerun
    ends cancelled too.
    """
    fetch = fetch or fetch_prs
    runs_fetch = runs_fetch or fetch_branch_runs
    act = act or run_gh
    repos = list((config.get('pr_watch') or {}).get('repos') or []) or babysit_repos(config)
    if not repos:
        return [], []
    spent = state.setdefault('workflow_head_rerun', {})
    notified = state.setdefault('cancelled_checks_notified', {})
    notices, log_bits = [], []
    for repo in repos:
        prs = fetch(repo)
        if not isinstance(prs, list):
            continue
        ci_hangs = (state.get('ci_hangs') or {}).get(repo) or {}
        spent_heads = spent.setdefault(repo, {})
        notified_heads = notified.setdefault(repo, {})
        reran_this_pass = set()
        for pr in prs:
            if not isinstance(pr, dict) or pr.get('state') != 'OPEN' or pr.get('isDraft'):
                continue
            head = (pr.get('headRefOid') or '').strip()
            run_id = _cancelled_checks_target(pr)
            if not head or not run_id:
                continue
            if ci_hangs.get(run_id):
                continue
            number = pr.get('number')
            if head in spent_heads:
                if head not in reran_this_pass and head not in notified_heads:
                    notified_heads[head] = run_id
                    notices.append(Urgent(
                        '%s #%s run %s (head %s): Checks cancelled again after one rerun; inspect and rerun by hand.'
                        % (repo, number, run_id, head[:12])))
                    log_bits.append('cancelled_again=%s' % run_id)
                continue
            branch = (pr.get('headRefName') or '').strip()
            if branch:
                branch_runs = runs_fetch(repo, branch)
                if not isinstance(branch_runs, list):
                    continue
                head_active = False
                older_active = []
                for run in branch_runs:
                    if not isinstance(run, dict) or (run.get('workflowName') or '') != _CANCELLED_CHECKS_WORKFLOW:
                        continue
                    run_branch = (run.get('headBranch') or '').strip()
                    if run_branch and run_branch != branch:
                        continue
                    if str(run.get('status') or '').lower() not in REVIEW_RUN_ACTIVE_STATUSES:
                        continue
                    run_head = (run.get('headSha') or '').strip()
                    old_id = str(run.get('databaseId') or '').strip()
                    if run_head == head:
                        head_active = True
                        break
                    if run_head and old_id and old_id != run_id:
                        older_active.append(old_id)
                if head_active:
                    continue
                for old_id in older_active:
                    if act(['gh', 'run', 'cancel', old_id, '--repo', repo]) == 0:
                        log_bits.append('cancelled_old=%s' % old_id)
            if act(['gh', 'run', 'rerun', run_id, '--repo', repo]) == 0:
                spent_heads[head] = run_id
                reran_this_pass.add(head)
                log_bits.append('cancelled_rerun=%s' % run_id)
            else:
                log_bits.append('cancelled_rerun_failed=%s' % run_id)
    return notices, log_bits


def workflow_notices(config, state, now, fetch=None, act=None):
    """Rerun one failed workflow once per head. Never open a failed-twice issue.

    A head that is still red on a later pass is rework input via workflow_watch.
    Red checks on main stay with main_red_notices. A repo whose fetch failed keeps its state.
    """
    if fetch is None:
        fetch = fetch_failed_runs
    if act is None:
        act = run_gh
    watch = config.get('pr_watch') or {}
    if not watch.get('repos'):
        return []
    workflows = watch.get('workflows') or []
    workflow_filter = set(workflows) if workflows else None
    handled = state.setdefault('workflow_watch', {})
    spent = state.setdefault('workflow_head_rerun', {})
    for repo in watch['repos']:
        runs = fetch(repo)
        if runs is None:
            continue
        old = handled.get(repo, {})
        spent_heads = spent.setdefault(repo, {})
        done = {}
        fresh = []
        for run in runs:
            created = calendar.timegm(time.strptime(run['createdAt'], '%Y-%m-%dT%H:%M:%SZ'))
            if workflow_filter is not None and run['workflowName'] not in workflow_filter:
                continue
            if now - created > RUN_WINDOW:
                continue
            key = str(run['databaseId'])
            head = run.get('headSha') or ''
            step = old.get(key)
            already = step in ('rerun', 'issue') or run['attempt'] >= 2 or (head and head in spent_heads)
            if already:
                done[key] = 'issue' if step == 'issue' else 'rerun'
                if head and head not in spent_heads:
                    spent_heads[head] = key
                continue
            fresh.append(run)
        for run in fresh:
            key = str(run['databaseId'])
            head = run.get('headSha') or ''
            if head and head in spent_heads:
                done[key] = 'rerun'
                continue
            act(['gh', 'run', 'rerun', key, '--repo', repo, '--failed'])
            done[key] = 'rerun'
            if head:
                spent_heads[head] = key
        handled[repo] = done
    return []


MAIN_RED_TITLE_PREFIX = 'main red: '
RED_GATE_TITLE_PREFIX = 'red gate: '  # red-gate.py files these; the issue scan starts their fixer first (#1746)


def main_red_failing_step(repo, run_id, run=subprocess.run):
    """'job / step' of the first failed step of a run, '' when gh cannot say."""
    try:
        out = run(['gh', 'run', 'view', str(run_id), '--repo', repo, '--json', 'jobs'],
                  capture_output=True, text=True, timeout=30, check=True)
        for job in json.loads(out.stdout).get('jobs') or []:
            for step in job.get('steps') or []:
                if step.get('conclusion') == 'failure':
                    return '%s / %s' % (job.get('name'), step.get('name'))
    except (subprocess.SubprocessError, OSError, ValueError, AttributeError):
        pass
    return ''


def main_red_find_issue(repo, title, run=subprocess.run):
    """Number of an open issue with this exact title, else None."""
    try:
        out = run(['gh', 'issue', 'list', '--repo', repo, '--state', 'open', '--search',
                   '"%s" in:title' % title, '--json', 'number,title', '--limit', '20'],
                  capture_output=True, text=True, timeout=30, check=True)
        for row in json.loads(out.stdout):
            if row.get('title') == title:
                return row.get('number')
    except (subprocess.SubprocessError, OSError, ValueError, AttributeError):
        pass
    return None


def main_red_create_issue(repo, title, body, run=subprocess.run, labels=('P1', 'ready-for-agent')):
    """Number of the new issue, None when gh fails."""
    try:
        out = run(['gh', 'issue', 'create', '--repo', repo, '--title', title, '--body', body,
                   *[arg for label in labels for arg in ('--label', label)]],
                  capture_output=True, text=True, timeout=30, check=True)
        return int(out.stdout.strip().rsplit('/', 1)[-1])
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def main_red_issue_body(run_id, url, step):
    return (
        'Checks on main failed in run %s: %s\n\nFailing step: %s\n\n'
        '## Acceptance\n'
        '- [ ] Checks on main is green again; the fix names the failing step above.\n'
        '- [ ] The PR body has the line `Fixes main: %s`.\n'
        '- [ ] bash script/checks-local.sh exits 0.\n\n'
        '## Out of scope\n'
        'Other failures and unrelated cleanup.\n\n'
        '## Allowed files\n'
        '- script/\n'
        '- .github/\n\n'
        'Grill approved: main-red auto-file rule (coordinator)\n'
    ) % (run_id, url, step or 'unknown (read the run log)', run_id)


def main_red_url_is_github(url):
    """True only for a run URL on github.com. Anything else is fixture or foreign data, never filed (#1737)."""
    try:
        return (urllib.parse.urlparse(str(url or '')).hostname or '').lower() == 'github.com'
    except ValueError:
        return False


def main_red_notices(config, state, now, fetch=None, find_issue=None, create_issue=None, failing_step=None):
    """Tell the coordinator once per run id when the latest Checks run on main is not success.

    Once per run id it also files or reuses a P1 issue 'main red: <run id>' that the issue scan starts ahead of
    the queue (#1677). A failed create is retried on the next pass."""
    if fetch is None:
        fetch = fetch_main_checks_run
    find_issue = find_issue or main_red_find_issue
    create_issue = create_issue or main_red_create_issue
    failing_step = failing_step or main_red_failing_step
    notices = []
    told = state.setdefault('main_red', {})
    filed = state.setdefault('main_red_issue', {})
    for repo in (config.get('pr_watch') or {}).get('repos') or []:
        run = fetch(repo)
        if run is None:
            continue
        run_id = str(run.get('databaseId') or '')
        if not run_id or run.get('conclusion') == 'success':
            told.pop(repo, None)
            filed.pop(repo, None)
            continue
        number = None
        if filed.get(repo) != run_id and main_red_url_is_github(run.get('url')):
            title = '%s%s' % (MAIN_RED_TITLE_PREFIX, run_id)
            number = find_issue(repo, title)
            if number is None:
                number = create_issue(repo, title, main_red_issue_body(
                    run_id, run.get('url'), failing_step(repo, run_id)))
            if number is not None:
                filed[repo] = run_id
        if told.get(repo) != run_id:
            told[repo] = run_id
            where = ', fixer issue #%s' % number if number is not None else ', fixer issue not filed'
            notices.append(Urgent(f"{repo}: Checks on main is {run.get('conclusion')}, ship.sh refuses until fixed: {run.get('url')}{where}"))
    return notices


def backup_age_seconds(config, now, stamp_time=os.path.getmtime):
    """Age of backup stamp file in seconds, or None when missing/unconfigured."""
    backup = config.get('backup')
    if not backup or 'stamp' not in backup:
        return None
    try:
        return now - stamp_time(backup['stamp'])
    except OSError:
        return None


def backup_notices(config, state, now, stamp_time=os.path.getmtime, act=None, backup_issue_exists=None):
    """Open one issue per outage when the last good backup is over 30 minutes old."""
    if act is None:
        act = run_gh
    if backup_issue_exists is None:
        backup_issue_exists = open_backup_issue_exists
    backup = config.get('backup')
    if not backup:
        return []
    age = backup_age_seconds(config, now, stamp_time)
    if age is None:
        age = BACKUP_LIMIT + 1
    if age <= BACKUP_LIMIT:
        state.pop('backup_issue', None)
        return []
    if state.get('backup_issue'):
        return []
    exists = backup_issue_exists(backup['issue_repo'])
    if exists is None:
        return []
    if exists:
        state['backup_issue'] = True
        return []
    title = AGENT_STATE_BACKUP_STALE_TITLE
    if act(['gh', 'issue', 'create', '--repo', backup['issue_repo'], '--title', title,
            '--body', 'Read the sync log on the coordinator. `scan.sh` may have refused a file.']):
        return [f'{title}, issue not opened']
    state['backup_issue'] = True
    return [title]


def usage_notices(config, run=subprocess.run):
    hosts = config.get('usage_hosts')
    if not hosts:
        return []
    command = [sys.executable, str(Path(__file__).with_name('usage-gate.py')), 'publish']
    for host in hosts:
        command += ['--host', host]
    code = run(command, capture_output=True, timeout=240).returncode
    return [f'usage reading not published: exit {code}'] if code else []


def ssh_reachable(name):
    """True when a quick ssh to the coordinator succeeds."""
    command = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=6', name, 'true']
    try:
        return subprocess.run(command, capture_output=True, timeout=10).returncode == 0
    except (subprocess.SubprocessError, OSError):
        return False


def run_alert(command, text):
    """Run the private alert command with the text as its last argument."""
    if not command:
        return True
    try:
        return subprocess.run(list(command) + [text], capture_output=True, timeout=30).returncode == 0
    except (subprocess.SubprocessError, OSError):
        return False


def desktop_alert_command():
    """A macOS notification on this computer that shows its last argument; empty elsewhere, where the log is the alert."""
    if sys.platform != 'darwin':
        return []
    return ['osascript', '-e', 'on run argv', '-e', 'display notification (item 1 of argv) with title "fleet-watch"',
            '-e', 'end run']


def this_host():
    return subprocess.run(['hostname', '-s'], capture_output=True, text=True, timeout=5).stdout.strip()


def parse_coordinator_name(text):
    """The name on the first `coordinator <name>` line, or None."""
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == 'coordinator':
            return parts[1]
    return None


_REMOTE_READ_FAILED = object()


def coordinator_name_local(state_dir):
    try:
        text = (Path(state_dir) / 'coordinator.conf').read_text()
    except OSError:
        return None
    return parse_coordinator_name(text)


def read_coordinator_name_from_remote(state_dir):
    try:
        fetch = subprocess.run(['git', '-C', str(state_dir), 'fetch', '-q', 'origin'],
                               capture_output=True, timeout=10)
        if fetch.returncode != 0:
            return _REMOTE_READ_FAILED
        show = subprocess.run(['git', '-C', str(state_dir), 'show', 'origin/main:coordinator.conf'],
                              capture_output=True, text=True, timeout=10)
        if show.returncode != 0:
            return _REMOTE_READ_FAILED
        return parse_coordinator_name(show.stdout)
    except (subprocess.SubprocessError, OSError):
        return _REMOTE_READ_FAILED


def coordinator_name_from_state_dir(state_dir):
    """Prefer origin/main coordinator.conf; fall back to the local file only on git failure."""
    remote = read_coordinator_name_from_remote(state_dir)
    if remote is _REMOTE_READ_FAILED:
        return coordinator_name_local(state_dir)
    return remote


def coordinator_notices(config, state, now, reachable=ssh_reachable, alert=run_alert, host=None,
                        name_reader=coordinator_name_from_state_dir):
    """Alert only: tell the owner a coordinator is offline. Runs on a backup host."""
    watch = config.get('coordinator_watch')
    if not watch:
        return []
    name = name_reader(watch['state_dir'])
    if not name or name.lower() == (host or this_host()).lower():
        state.pop('coordinator_watch', None)
        return []
    command = watch.get('alert_command') or []
    timer = state.get('coordinator_watch')
    if timer and timer.get('host') != name:
        timer = None
    if reachable(name):
        state.pop('coordinator_watch', None)
        if timer and timer['alerted']:
            text = 'coordinator %s back' % name
            alert(command, text)
            return [text]
        return []
    timer = state['coordinator_watch'] = timer or {'host': name, 'since': now, 'alerted': False}
    if timer['alerted'] or now - timer['since'] < watch.get('offline_minutes', 10) * 60:
        return []
    text = 'coordinator %s offline for %d minutes; failover is manual, ask the owner' % (name, (now - timer['since']) // 60)
    if not alert(command, text):
        return [text]
    timer['alerted'] = True
    return [text]


def acquire_pass_lock(state_path):
    """Hold an exclusive lock beside the state file for the life of the process, or return None when another pass has it.

    The loop, the 5 minute automation and a manual run all load state at their start. Without the lock two of them
    see no record for a PR head and each start a verifier (#1706). The OS drops the lock when the process dies.
    """
    import fcntl
    state_path = Path(state_path)
    state_path.parent.mkdir(parents=True, exist_ok=True)
    handle = open(str(state_path) + '.lock', 'w')
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


def save_state(path, state):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(state))
    temporary.replace(path)


DRAIN_LOG_DEFAULT = os.path.expanduser('~/.claude/state/coordinator-drain.log')


def owning_lead(author):
    """The lead terminal in the owner record for an author dispatch, or None."""
    if not author or not re.fullmatch(r'[A-Za-z0-9_-]+', author):
        return None
    owners = os.environ.get('WORKER_DONE_OWNER_DIR') or os.path.expanduser('~/.claude/state/dispatch-owners')
    try:
        lines = (Path(owners) / author).read_text().splitlines()
    except OSError:
        return None
    return lines[0].strip() or None if lines else None


def digest_routes(runs):
    """(run:<id>, sender terminal) for each untyped run. The sender is the identity fleet watch already uses."""
    routes = []
    for run in runs or []:
        if not isinstance(run, dict) or run.get('typed'):
            continue
        rid = run.get('id')
        term = run.get('terminal')
        if not isinstance(rid, str) or not rid.strip():
            continue
        if not isinstance(term, str) or not term.strip():
            continue
        routes.append(('run:' + rid.strip(), term.strip()))
    return routes


def fleet_watch_sender(runs):
    """Sender terminal fleet watch already passes as --from on worker-start."""
    for run in runs or []:
        if not isinstance(run, dict):
            continue
        term = run.get('terminal')
        if isinstance(term, str) and term.strip():
            return term.strip()
    return ''


def migrate_notice_addresses(state, runs):
    """Digests used to be keyed by the run terminal. They are now keyed by run:<id>."""
    terminal_to_address = {sender: address for address, sender in digest_routes(runs)}
    queue = state.get('notice_queue')
    if isinstance(queue, dict):
        for term, address in terminal_to_address.items():
            if term not in queue:
                continue
            items = queue.pop(term)
            dest = queue.setdefault(address, [])
            if not isinstance(items, list):
                continue
            for item in items:
                if isinstance(item, dict):
                    item.setdefault('sender', term)
                    dest.append(item)
    sent_at = state.get('notice_sent_at')
    if isinstance(sent_at, dict):
        for term, address in terminal_to_address.items():
            if term in sent_at and address not in sent_at:
                sent_at[address] = sent_at.pop(term)


def queue_notice(queue, address, text, urgent, now, sender, key=None):
    items = queue.setdefault(address, [])
    if key:
        items[:] = [item for item in items if not (isinstance(item, dict) and item.get('key') == key)]
    for item in items:
        if item.get('text') == text:
            item['urgent'] = item.get('urgent') or urgent
            if sender and not item.get('sender'):
                item['sender'] = sender
            return
    item = {'text': text, 'urgent': urgent, 'queued_at': now, 'sender': sender}
    if key:
        item['key'] = key
    items.append(item)


def notice_expired(item, now):
    queued_at = item.get('queued_at') if isinstance(item, dict) else None
    if isinstance(queued_at, bool) or not isinstance(queued_at, (int, float)):
        if isinstance(item, dict):
            item['queued_at'] = now
        return False
    return now - float(queued_at) >= NOTICE_MAX_AGE_SECONDS


def drop_expired_notices(items, now, address):
    kept = []
    for item in items:
        if not isinstance(item, dict):
            continue
        if notice_expired(item, now):
            print('fleet-watch: giving up notice %r after 24 hours, missing %s' % (item.get('text'), address), file=sys.stderr)
            continue
        kept.append(item)
    return kept


def notice_sender(items):
    for item in items:
        sender = item.get('sender') if isinstance(item, dict) else None
        if isinstance(sender, str) and sender.strip():
            return sender.strip()
    return ''


def log_send_ok():
    count_sent()
    n = _PASS.sent if _PASS is not None else 1
    log_fleet_watch('sent=%d' % n)


def log_send_failed(address, error):
    count_send_failed()
    line = 'fleet-watch: send failed for %s: %s' % (address, orchestration_failure_log_code(error))
    print(line, file=sys.stderr)
    log_fleet_watch(line)


def _spawn_oserror(error):
    """The OSError when the orca process never ran (bare, or anywhere in rpc's cause chain), else None.
    A timeout may have landed, so it is not one."""
    seen = 0
    while error is not None and seen < 5:
        if isinstance(error, OSError):
            return error
        error, seen = error.__cause__, seen + 1
    return None


def send_once_more_on_oserror(rpc_call, address, *command):
    """Run one send; when the orca process could not start, log a retry line and try once more (#1843)."""
    try:
        return rpc_call(*command)
    except SEND_ERRORS as error:
        cause = _spawn_oserror(error)
        if cause is None:
            raise
        line = 'fleet-watch: send retry for %s after %s' % (address, type(cause).__name__)
        print(line, file=sys.stderr)
        log_fleet_watch(line)
    return rpc_call(*command)


def send_digest(rpc_call, address, sender, body):
    """Address run:<id> or a lead. --from is fleet watch's sender, not a copy of the receiver."""
    command = ['orchestration', 'send', '--to', address]
    if sender:
        command += ['--from', sender]
    command += ['--subject', 'fleet-watch digest', '--body', body]
    send_once_more_on_oserror(rpc_call, address, *command)


def flush_queue(state, now, rpc_call, fallback_sender=''):
    """One orchestration send per address: at once when urgent, else at most every DIGEST_SECONDS.

    A queued item with no sender goes out --from fallback_sender (config), since a scheduled pass has no
    ORCA_TERMINAL_HANDLE and Orca then refuses with no_active_sender_terminal (#1843)."""
    queue = state.setdefault('notice_queue', {})
    sent_at = state.setdefault('notice_sent_at', {})
    for address in list(queue):
        items = queue[address]
        if not items:
            del queue[address]
            continue
        items = drop_expired_notices(items, now, address)
        if not items:
            del queue[address]
            continue
        queue[address] = items
        if not any(item.get('urgent') for item in items) and address in sent_at and now - sent_at[address] < DIGEST_SECONDS:
            continue
        try:
            send_digest(rpc_call, address, notice_sender(items) or fallback_sender, '\n'.join(item['text'] for item in items))
        except SEND_ERRORS as error:
            log_send_failed(address, error)
            continue
        log_send_ok()
        sent_at[address] = now
        del queue[address]


def drain_notices(config, path=None, keep=False):
    """One digest line counting lead stops coordinator-drain.sh dropped since the last pass, per lead."""
    path = Path(path or os.environ.get('COORDINATOR_DRAIN_STATE') or DRAIN_LOG_DEFAULT)
    claimed = path.with_name(path.name + '.claimed')
    try:
        if path.exists():
            with open(claimed, 'a') as out, open(path) as source:
                out.write(source.read())
            path.unlink()
        handles = claimed.read_text().split()
    except OSError:
        return []
    if not keep:
        claimed.unlink(missing_ok=True)
    counts = {}
    for handle in handles:
        counts[handle] = counts.get(handle, 0) + 1
    if not counts:
        return []
    names = {lead['terminal']: lead['name'] for lead in config.get('leads', [])}
    return ['lead stops dropped from the coordinator inbox: ' + ', '.join('%s %d' % (names.get(h, h), n) for h, n in counts.items())]


def deliver_typed_notices(typed_runs, state, new_notices, rpc_call, now):
    """Runs with ``typed``: true receive notices via terminal send (legacy path)."""
    if not typed_runs:
        return
    delivery = state.setdefault('typed_notice_delivery', {})
    if not new_notices and not delivery:
        return
    terminals = [run['terminal'] for run in typed_runs]
    texts = [str(notice) for notice in new_notices]
    failed = set()
    for line in dict.fromkeys(texts + list(delivery)):
        entry = delivery.setdefault(line, {'sent': [], 'since': now})
        since = entry.get('since')
        if isinstance(since, bool) or not isinstance(since, (int, float)):
            entry['since'] = now
            since = now
        for term in terminals:
            if term in entry['sent'] or term in failed:
                continue
            try:
                send_once_more_on_oserror(rpc_call, term, 'terminal', 'send', '--terminal', term, '--text', line, '--enter')
                entry['sent'].append(term)
                log_send_ok()
            except SEND_ERRORS as error:
                log_send_failed(term, error)
                failed.add(term)
        missing = [term for term in terminals if term not in entry['sent']]
        expired = now - since >= NOTICE_MAX_AGE_SECONDS
        if missing and expired:
            print('fleet-watch: giving up notice %r after 24 hours, missing %s' % (line, ', '.join(missing)), file=sys.stderr)
        if not missing or expired:
            del delivery[line]


def deliver_notices(config, state, new_notices, rpc_call=rpc, now=None, owner_of=owning_lead):
    """Queue notices per run and send what is due. Typed runs still get terminal send."""
    now = time.time() if now is None else now
    runs = config.get('runs', [])
    routes = digest_routes(runs)
    typed_runs = [run for run in runs if isinstance(run, dict) and run.get('typed')]
    sender = fleet_watch_sender(runs) or babysit_settings(config)[2]
    migrate_notice_addresses(state, runs)
    queue = state.setdefault('notice_queue', {})
    live = {address for address, _sender in routes}
    live.update(run['terminal'] for run in typed_runs if run.get('terminal'))
    live.update(lead['terminal'] for lead in config.get('leads', []) if lead.get('terminal'))
    for notice in new_notices:
        targets, urgent = list(routes), isinstance(notice, Urgent)
        if isinstance(notice, Verdict):
            lead = owner_of(notice.author)
            if lead:
                targets, urgent = [(lead, sender)], True
        text = str(notice)
        for address, from_terminal in targets:
            live.add(address)
            queue_notice(queue, address, text, urgent, now, from_terminal, getattr(notice, 'key', None))
    for address in list(queue):
        if address not in live:
            print('fleet-watch: dropping %d notice(s) for %s, not in runs' % (len(queue[address]), address), file=sys.stderr)
            del queue[address]
    flush_queue(state, now, rpc_call, sender)
    deliver_typed_notices(typed_runs, state, new_notices, rpc_call, now)


def coordinator_stage(config, state, state_path):
    """First step of a pass. Saves state at once, and ends a pass on a host without Orca."""
    notices = coordinator_notices(config, state, time.time())
    if not config.get('coordinator_watch'):
        return notices, False
    save_state(state_path, state)
    if config.get('runs'):
        return notices, False
    if notices:
        print('fleet-watch: ' + '; '.join(notices))
    return notices, True


def _message_payload(message):
    value = message.get('payload') if isinstance(message, dict) else None
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            return {}
    return value if isinstance(value, dict) else {}


def _message_outcome(message, payload, worker=None):
    for source in (message, payload):
        if not isinstance(source, dict):
            continue
        outcome = source.get('outcome')
        if isinstance(outcome, str) and outcome.strip():
            return outcome.strip().lower()
    # The concise inbox view omits outcome, so the matched worker row settles it (#1858).
    settled = worker_settled_kind(worker)
    return settled if settled in ('succeeded', 'failed') else ''


_NEW_TITLE_RE = re.compile(r'^#(\d+)\|([a-z][a-z-]*)(?:\|.*)?$', re.I)


def _builder_role(worker):
    title = str(worker.get('_task_title') or worker.get('title') or '').strip()
    new_form = _NEW_TITLE_RE.match(title)
    if new_form:
        return new_form.group(2).lower()
    if ' - ' in title:
        return title.split(' - ', 1)[0].strip().lower()
    proj = worker.get('projection') or {}
    return str((proj.get('role') if isinstance(proj, dict) else '') or worker.get('role') or '').strip().lower()


def fetch_pr_body(repo, number, run=subprocess.run):
    try:
        output = run(
            ['gh', 'pr', 'view', str(number), '--repo', repo, '--json', 'body'],
            capture_output=True, text=True, timeout=30, check=True,
        )
        data = json.loads(output.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    body = data.get('body')
    return body if isinstance(body, str) else ''


def _mark_worker_released(worker):
    """The seat drops on the next admit once Orca has released the terminal."""
    worker['released'] = True
    worker['terminalState'] = 'released'
    evidence = worker.get('evidence')
    if isinstance(evidence, dict):
        evidence['released'] = True
    projection = worker.get('projection')
    if isinstance(projection, dict):
        projection['released'] = True


def remote_environment(worker):
    """Environment id or name to pass as --environment for a remote worker row."""
    server = (worker or {}).get('server')
    if isinstance(server, str) and server.strip():
        return server.strip()
    if isinstance(server, dict):
        for key in ('environmentId', 'name', 'id'):
            value = server.get(key)
            if isinstance(value, str) and value.strip():
                return value.strip()
    host = projection_host_id(worker)
    return '' if host == 'local' else host


def worker_is_remote(worker, config):
    if _remote_server_row(worker):
        return True
    return projection_host_id(worker) != 'local' and not worker_on_local_machine(worker, config, {})


def worker_is_settled_remote(worker):
    """A remote row whose dispatch has settled. It holds no seat on the remote host."""
    w = worker or {}
    return bool(_remote_server_row(w)
                and (worker_settled_kind(w) is not None or worker_inventory_status(w) == 'completed')
                and w.get('pushed') is not False)


_REJECTED_DONE_BODIES = (
    'Orca rejected this worker_done: worker_done references unknown dispatch',
    'Orca rejected this worker_done: worker_done references unknown task',
)
_REJECTED_DONE_CODES = ('unknown_dispatch', 'unknown_task')


def worker_done_rejected(message):
    """True for the copy of a relayed worker_done that the coordinator's Orca rejected as unknown_dispatch or unknown_task (#1228, #1269).

    The full inbox view carries _orcaLifecycleRejection in the payload; the concise view keeps only ids,
    so the rejection shows only in the body Orca writes.
    """
    if not isinstance(message, dict) or message.get('type') != 'worker_done':
        return False
    rejection = _message_payload(message).get('_orcaLifecycleRejection')
    if isinstance(rejection, dict):
        return rejection.get('code') in _REJECTED_DONE_CODES
    return str(message.get('body') or '').startswith(_REJECTED_DONE_BODIES)


def _shown_remote_worker(dispatch, rpc_call):
    """Row for a dispatch missing from worker-list, read from worker-show. None when it cannot be read."""
    try:
        shown = rpc_call('orchestration', 'worker-show', '--dispatch', dispatch)
    except SEND_ERRORS:
        return None
    if isinstance(shown, dict) and isinstance(shown.get('worker'), dict):
        shown = shown['worker']
    if not isinstance(shown, dict) or not shown:
        return None
    row = dict(shown)
    row['dispatchId'] = dispatch
    if 'workerState' not in row and row.get('state'):
        row['workerState'] = row['state']
    if 'dispatchStatus' not in row and row.get('status'):
        row['dispatchStatus'] = row['status']
    return row


# A worker_done whose body names ~/agent-state/... counts only once that path is on the coordinator (#1849).
# The path may be written ~/..., $HOME/... or with a home folder (/Users/<name>/..., /home/<name>/...).
_AGENT_STATE_PATH_RE = re.compile(r'(?:~|\$HOME|/(?:Users|home)/[^/\s]+)/agent-state/([^\s`\'"(),;<>]+)')
_HEX_SHA_RE = re.compile(r'\b[0-9a-f]{7,40}\b')
_TRUNCATED_SUFFIX = '(truncated; --full)'
_ORIGINAL_BODY = 'Original body:'
AGENT_STATE_DIR = os.path.expanduser('~/agent-state')


def _agent_state_sha_exists(sha):
    try:
        proc = subprocess.run(['git', '-C', AGENT_STATE_DIR, 'cat-file', '-e', sha + '^{commit}'],
                              capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return proc.returncode == 0


def _done_text(message):
    """The worker's own done text. A rejected remote copy keeps it after "Original body:" in both inbox views."""
    body = str(message.get('body') or '')
    if body.startswith('Orca rejected this worker_done') and _ORIGINAL_BODY in body:
        body = body.split(_ORIGINAL_BODY, 1)[1]
    extra = _message_payload(message).get('body')
    return body + ('\n' + extra if isinstance(extra, str) else '')


def agent_state_hold(message, path_exists=None, sha_exists=None):
    """Why this worker_done does not count yet, or '' when it does.

    It holds when the body names an ~/agent-state path that is missing on this machine, unless the body
    also names a commit sha that exists in ~/agent-state.
    """
    path_exists = path_exists or os.path.exists
    text = _done_text(message)
    missing = []
    for match in _AGENT_STATE_PATH_RE.finditer(text):
        rel = match.group(1).rstrip('.:')
        if not rel or any(c in rel for c in '*{}…'):
            continue
        name = '~/agent-state/' + rel
        if not path_exists(os.path.join(AGENT_STATE_DIR, rel)) and name not in missing:
            missing.append(name)
    if not missing:
        return ''
    sha_exists = sha_exists or _agent_state_sha_exists
    if any(sha_exists(sha) for sha in list(dict.fromkeys(_HEX_SHA_RE.findall(text)))[:10]):
        return ''
    more = ' (and %d more)' % (len(missing) - 1) if len(missing) > 1 else ''
    return 'it names %s%s, which is not on the coordinator' % (missing[0], more)


def release_held(state, dispatch):
    """The one release gate: True while the dispatch's last worker_done names an agent-state path that is missing."""
    holds = state.get('done_hold')
    return isinstance(holds, dict) and dispatch in holds


def update_done_holds(state, messages, workers, now, read_full=None, path_exists=None, sha_exists=None):
    """Set or clear state['done_hold'][dispatch] from each dispatch's newest worker_done. Runs once per pass.

    Only a dispatch with a release still ahead is judged, so old mail raises no hold. The inbox lists the
    newest message first. Its concise view cuts a body at 200 characters, so a cut body is read once from
    read_full (message id to full body); a body that cannot be read holds with no notice until a later pass.
    """
    holds = state.get('done_hold')
    if not isinstance(holds, dict):
        holds = state['done_hold'] = {}
    texts = state.get('done_hold_text')
    if not isinstance(texts, dict):
        texts = state['done_hold_text'] = {}
    rows = {w.get('dispatchId'): w for w in workers or [] if isinstance(w, dict) and w.get('dispatchId')}
    finished = set(state.get('auto_released') or ()) | set(state.get('remote_reconciled') or ())
    newest = {}
    for message in messages or []:
        if not isinstance(message, dict) or message.get('type') != 'worker_done':
            continue
        dispatch = _message_payload(message).get('dispatchId')
        if not isinstance(dispatch, str) or not dispatch or dispatch in newest or dispatch in finished:
            continue
        # A rejected remote copy still has a reconcile release ahead, even when its row reads as released.
        rejected = worker_done_rejected(message)
        row = rows.get(dispatch)
        if row is not None and worker_terminal_released(row) and not rejected:
            continue
        if row is None and not rejected:
            continue
        newest[dispatch] = message
    full = {}

    def full_body(message_id):
        if 'read' not in full:
            try:
                full['read'] = read_full() if read_full else None
            except SEND_ERRORS:
                full['read'] = None
        return (full['read'] or {}).get(message_id)

    present = {m.get('id') for m in messages or [] if isinstance(m, dict)}
    for message_id in list(texts):
        if message_id not in present:
            del texts[message_id]
    for dispatch, message in newest.items():
        message_id = message.get('id')
        body = str(message.get('body') or '')
        unread = False
        if body.endswith(_TRUNCATED_SUFFIX):
            if message_id not in texts:
                text = full_body(message_id)
                if isinstance(text, str):
                    texts[message_id] = text if 'agent-state' in text else ''
            if message_id in texts:
                message = dict(message, body=texts[message_id])
            else:
                unread = True
        reason = 'its full body could not be read' if unread else agent_state_hold(message, path_exists, sha_exists)
        if not reason:
            holds.pop(dispatch, None)
            continue
        old = holds.get(dispatch) if isinstance(holds.get(dispatch), dict) else {}
        holds[dispatch] = dict(old, reason=reason, message_id=message_id, since=old.get('since', now), unread=unread)
    for dispatch in list(holds):
        if dispatch not in newest:
            del holds[dispatch]
    return holds


def send_done_hold_notices(state, workers, config, now, rpc_call):
    """Tell each held worker once why its worker_done does not count; return the coordinator's notice lines.

    A notice is latched only on a confirmed send: a terminal handle, --environment for a remote row, and no
    send error. Otherwise it is tried again next pass, and the coordinator hears once per message id.
    A hold with no passing resend after one stall window is reported once; fleet-watch never releases it.
    """
    holds = state.get('done_hold')
    if not isinstance(holds, dict) or not holds:
        return []
    notified = state.setdefault('done_hold_notified', [])
    undelivered = state.setdefault('done_hold_undelivered', [])
    rows = {w.get('dispatchId'): w for w in workers or [] if isinstance(w, dict) and w.get('dispatchId')}
    stall_limit = stall_idle_limit_seconds(config)
    lines = []
    for dispatch, hold in sorted(holds.items()):
        if not isinstance(hold, dict) or hold.get('unread'):
            continue
        message_id = hold.get('message_id')
        if message_id not in notified:
            row = rows.get(dispatch) or {}
            term = worker_terminal_handle(row)
            remote = bool(row) and worker_is_remote(row, config)
            environment = remote_environment(row) if remote else ''
            sent = False
            if term and (environment or not remote):
                text = ('Your worker_done for %s does not count yet: %s. Push it to agent-state (or name the '
                        'agent-state commit sha) and send worker_done again.' % (dispatch, hold.get('reason')))
                try:
                    rpc_call('terminal', 'send', '--terminal', term, '--text', text, '--enter',
                             *(('--environment', environment) if environment else ()))
                    sent = True
                except SEND_ERRORS as error:
                    log_send_failed(term, error)
            if sent:
                notified.append(message_id)
            elif message_id not in undelivered:
                undelivered.append(message_id)
                lines.append('hold on %s: notice not delivered (%s)' % (dispatch, hold.get('reason')))
        if not hold.get('overdue') and stall_limit > 0 and now - float(hold.get('since') or now) >= stall_limit:
            hold['overdue'] = True
            lines.append(Urgent('hold on %s: no passing worker_done after one stall window (%s); fleet-watch '
                                'will not release it' % (dispatch, hold.get('reason'))))
    del notified[:-500]
    del undelivered[:-500]
    return lines


def reconcile_remote_completions(config, state, workers, messages, rpc_call, now=None, pauses_path=None):
    """Turn a settled remote worker into the worker_done the coordinator server rejected (#1220, #1228).

    The remote host accepts worker_done, but the coordinator reconciles the relayed mail against local
    dispatches only and answers unknown_dispatch (inside Orca, so not fixable here). The rejected copy is
    not an accepted worker_done, so a settled remote row with no accepted one gets one synthesized here,
    once per dispatch. A task with no PR, or a failed one, is released at once and announced in one line.
    A succeeded PR task is left to release_green_successes.
    Returns the notice lines.
    """
    done = state.setdefault('remote_reconciled', [])
    if not isinstance(done, list):
        done = []
        state['remote_reconciled'] = done
    seen = set(done)
    arrived, rejected = set(), set()
    for message in messages or []:
        if isinstance(message, dict) and message.get('type') == 'worker_done':
            dispatch = _message_payload(message).get('dispatchId')
            if isinstance(dispatch, str):
                (rejected if worker_done_rejected(message) else arrived).add(dispatch)
    notices = []
    candidates = list(workers or [])
    listed = {w.get('dispatchId') for w in candidates if isinstance(w, dict)}
    newly_shown = []
    for dispatch in sorted(rejected - listed - seen):
        shown = _shown_remote_worker(dispatch, rpc_call)
        if shown is not None:
            _set_row_host(shown, config, state)
            candidates.append(shown)
            newly_shown.append(shown)
            if isinstance(workers, list) and worker_is_remote(shown, config):
                workers.append(shown)
    if newly_shown:
        limit_res = claude_model_limit_detect(
            config, newly_shown, state=state, now=now, rpc_call=rpc_call, pauses_path=pauses_path,
        )
        if isinstance(limit_res, dict):
            notices += limit_res.get('notices') or []
    auto_released = set(state.get('auto_released') or ())
    present = {m.get('id') for m in messages or [] if isinstance(m, dict)}
    for worker in candidates:
        if not isinstance(worker, dict) or not worker_is_remote(worker, config):
            continue
        settled = worker_settled_kind(worker)
        if settled is None and worker_inventory_status(worker) != 'completed':
            continue
        dispatch = worker.get('dispatchId')
        if not isinstance(dispatch, str) or not dispatch or release_held(state, dispatch):
            continue
        limit_deferred = state.get('claude_model_limit_deferred')
        if isinstance(limit_deferred, dict) and dispatch in limit_deferred:
            continue
        limit_handled = state.get('claude_model_limit_handled')
        if (isinstance(limit_handled, dict) and isinstance(limit_handled.get(dispatch), dict)
                and limit_handled[dispatch].get('restarted')):
            continue
        outcome = 'succeeded' if settled in (None, 'succeeded') else 'failed'
        synthesized = {
            'id': 'remote-reconciled:' + dispatch,
            'type': 'worker_done',
            'payload': {'dispatchId': dispatch, 'outcome': outcome, 'synthesized': True},
        }
        if dispatch in seen:
            if (dispatch not in arrived and outcome == 'succeeded' and worker_pr_number(worker)
                    and dispatch not in auto_released and not worker_terminal_released(worker)
                    and synthesized['id'] not in present):
                messages.append(synthesized)
                present.add(synthesized['id'])
            continue
        seen.add(dispatch)
        done.append(dispatch)
        if dispatch in arrived:
            continue
        messages.append(synthesized)
        present.add(synthesized['id'])
        if outcome == 'succeeded' and worker_pr_number(worker):
            continue
        if '_host' not in worker:
            _set_row_host(worker, config, state)
        release_worker(rpc_call, worker)
        if dispatch in rejected:
            notices.append('remote worker %s finished %s; its rejected worker_done is settled '
                           'and released, no hand release needed' % (dispatch, outcome))
        else:
            notices.append('remote worker %s finished %s' % (dispatch, outcome))
    return notices


# release_worker results that count as released for the auto_released and followup_released books (#1958).
RELEASE_BOOKED = ('closed', 'kept:no_handle')


def release_green_successes(messages, workers, config, state, release, pr_of, set_status=None):
    """Release a worker once when worker_done succeeded and its PR checks are green.

    The in-memory row is marked released so this pass stops counting the seat. When the PR has
    already merged, the card moves to completed; an open PR leaves it in in-review (#1842).
    """
    released_ids = state.setdefault('auto_released', [])
    if not isinstance(released_ids, list):
        released_ids = []
        state['auto_released'] = released_ids
    seen = set(released_ids)
    by_dispatch = {}
    for worker in workers or []:
        if not isinstance(worker, dict):
            continue
        dispatch = worker.get('dispatchId') or worker.get('dispatch_id')
        if isinstance(dispatch, str) and dispatch:
            by_dispatch[dispatch] = worker
    done = []
    for message in messages or []:
        if not isinstance(message, dict) or message.get('type') != 'worker_done' or worker_done_rejected(message):
            continue
        payload = _message_payload(message)
        dispatch = payload.get('dispatchId') or payload.get('dispatch_id') or ''
        if not isinstance(dispatch, str) or not dispatch or dispatch in seen or release_held(state, dispatch):
            continue
        worker = by_dispatch.get(dispatch)
        if _message_outcome(message, payload, worker) != 'succeeded':
            continue
        if worker is None or worker_terminal_released(worker):
            continue
        number = worker_pr_number(worker)
        repo = repo_for_worker(worker, config)
        if not number or not repo:
            continue
        pr_row = pr_of(repo, number)
        if not isinstance(pr_row, dict) or not pr_checks_all_success(pr_row):
            continue
        if release(worker) not in RELEASE_BOOKED:
            continue
        if set_status is not None and (pr_row.get('state') or '').upper() == 'MERGED':
            set_status(worker, 'completed')
        released_ids.append(dispatch)
        seen.add(dispatch)
        done.append(dispatch)
    return done


def _followup_parent(worker):
    w = worker or {}
    proj = w.get('projection') if isinstance(w.get('projection'), dict) else {}
    for source in (w, proj):
        for key in ('follow_up_of_dispatch_id', 'followUpOfDispatchId'):
            value = source.get(key)
            if isinstance(value, str) and value:
                return value
    return ''


def release_dead_followups(workers, state, release):
    """Release a "New messages" follow-up that failed on the dead terminal of a worker that already succeeded (#1221).

    Orca opens it when mail reaches a worker as it finishes. The parent's work is done, so there is nothing to retry.
    """
    released = state.setdefault('followup_released', [])
    if not isinstance(released, list):
        released = []
        state['followup_released'] = released
    by_dispatch = {w.get('dispatchId'): w for w in workers or [] if isinstance(w, dict)}
    done = []
    for worker in workers or []:
        if not isinstance(worker, dict):
            continue
        dispatch = worker.get('dispatchId')
        parent = by_dispatch.get(_followup_parent(worker))
        if not dispatch or dispatch in released or parent is None:
            continue
        if worker_inventory_status(worker) != 'failed' or worker_terminal_released(worker):
            continue
        if not (worker_startup_failed(worker) or worker_liveness_verdict(worker) == 'exited'):
            continue
        if worker_settled_kind(parent) != 'succeeded' and worker_inventory_status(parent) != 'completed':
            continue
        if release(worker) not in RELEASE_BOOKED:
            continue
        released.append(dispatch)
        done.append(dispatch)
    return done


_WORKER_ISSUE_TITLE_RE = re.compile(
    r'^(?!rework\b)(?:[a-z0-9-]+)\s+-\s+#([0-9]+)\b|\bissue-([0-9]+)\b', re.I
)


def _worker_issue_number(worker):
    w = worker or {}
    for key in ('_task_title', 'title', 'name'):
        text = w.get(key)
        if not isinstance(text, str) or not text:
            continue
        new_form = _NEW_TITLE_RE.match(text.strip())
        if new_form:
            # A rework, fix or verify worker also carries "#<PR>|role": its name tells it apart from an issue builder.
            if re.match(r'^(rework|fix|verify)-', str(w.get('name') or '')):
                continue
            if new_form.group(1) != '0':
                return int(new_form.group(1))
            continue
        match = _WORKER_ISSUE_TITLE_RE.search(text.strip())
        if match:
            return int(match.group(1) or match.group(2))
    return None


_NEEDS_OWNER_RE = re.compile(r'needs[ -]owner', re.I)


def answered_owner_asks(messages, workers, state, config, run=subprocess.run):
    """Notice lines for "needs owner" issues in a PM worker_done that the owner already answered (#1298).

    Runs script/owner-decisions.sh for each #N in the message. Exit 0 means a recorded answer: the line
    tells the coordinator "already answered" so it applies the answer instead of asking. Any other exit
    stays silent (the coordinator's own check still runs). Each (message, issue) is told once.
    """
    lines = []
    told = state.setdefault('owner_answered', [])
    if not isinstance(told, list):
        told = []
        state['owner_answered'] = told
    by_dispatch = {}
    for worker in workers or []:
        if isinstance(worker, dict):
            dispatch = worker.get('dispatchId') or worker.get('dispatch_id')
            if isinstance(dispatch, str) and dispatch:
                by_dispatch[dispatch] = worker
    script = str(Path(__file__).resolve().parent / 'owner-decisions.sh')
    for message in messages or []:
        if not isinstance(message, dict) or message.get('type') != 'worker_done' or worker_done_rejected(message):
            continue
        message_id = message.get('id')
        if not isinstance(message_id, str) or not message_id:
            continue
        payload = _message_payload(message)
        text = ' '.join(str(v) for v in (message.get('subject'), message.get('body'), payload.get('body')) if v)
        if not _NEEDS_OWNER_RE.search(text):
            continue
        dispatch = payload.get('dispatchId') or payload.get('dispatch_id') or ''
        worker = by_dispatch.get(dispatch)
        if worker is None or _builder_role(worker) != 'architect-pm':
            continue
        repo = repo_for_worker(worker, config)
        if not repo:
            continue
        for number in sorted({int(n) for n in re.findall(r'(?:^|[^A-Za-z0-9/])#(\d+)', text)}):
            key = '%s:%s' % (message_id, number)
            if key in told:
                continue
            try:
                result = run([script, repo, str(number)], capture_output=True, text=True, timeout=60)
            except (subprocess.SubprocessError, OSError):
                continue
            if result.returncode != 0:
                continue
            told.append(key)
            first = (result.stdout.strip().splitlines() or [''])[0][:160]
            lines.append('already answered: %s#%s has a recorded owner answer, apply it and do not ask the owner (%s)'
                         % (repo, number, first))
    return lines


def fetch_pr_diff(repo, number, run=subprocess.run):
    """The PR diff, or None when it cannot be read (the Readers: rule then stays off)."""
    try:
        output = run(['gh', 'pr', 'diff', str(number), '--repo', repo],
                     capture_output=True, text=True, timeout=60, check=True)
    except (subprocess.SubprocessError, OSError):
        return None
    return output.stdout


def _dispatch_asked(messages, dispatch, worker):
    """True when the inbox holds an ask (question or escalation) from this dispatch or its terminal. False only when
    there is none and the inbox was not cut at its limit; None (unknown) otherwise (#1882)."""
    handle = worker_terminal_handle(worker)
    for m in messages:
        if not isinstance(m, dict) or m.get('type') not in ASK_TYPES:
            continue
        if _message_payload(m).get('dispatchId') == dispatch or (handle and m.get('from') == handle):
            return True
    return False if len(messages) < INBOX_LIMIT else None


def _perf_conf_dir(config, repo, worker):
    """Checkout whose head-checks.conf names the repo's perf paths: the configured root, else the worker's
    checkout. '' (rule off) when neither is on this host, so fleet-watch's own cwd is never read (#2070)."""
    roots = [((config or {}).get(block) or {}).get('repo_roots') or {} for block in ('issue_scan', 'babysit')]
    for path in [r.get(repo) for r in roots if isinstance(r, dict)] + [worker_checkout_path(worker)]:
        if isinstance(path, str) and path and Path(path).is_dir():
            return path
    return ''


def bounce_builder_dones(messages, workers, body_of, notify, state, config, diff_of=None):
    """Tell a builder its worker_done does not count when the PR body fails the finish gate.

    diff_of(repo, number) gives the PR diff for the Readers: rule, and the dispatch's ask record turns on the
    Decisions: rule (#1882)."""
    lines = []
    bounced = state.setdefault('bounced_done', [])
    if not isinstance(bounced, list):
        bounced = []
        state['bounced_done'] = bounced
    seen = set(bounced)
    by_dispatch = {}
    for worker in workers or []:
        if not isinstance(worker, dict):
            continue
        dispatch = worker.get('dispatchId') or worker.get('dispatch_id')
        if isinstance(dispatch, str) and dispatch:
            by_dispatch[dispatch] = worker
    gate = _sibling('pr_body_gate', 'pr-body-gate.py')
    for message in messages or []:
        if not isinstance(message, dict) or message.get('type') != 'worker_done' or worker_done_rejected(message):
            continue
        message_id = message.get('id')
        if not isinstance(message_id, str) or not message_id or message_id in seen:
            continue
        payload = _message_payload(message)
        dispatch = payload.get('dispatchId') or payload.get('dispatch_id') or ''
        if not isinstance(dispatch, str) or dispatch not in by_dispatch:
            continue
        worker = by_dispatch[dispatch]
        if _message_outcome(message, payload, worker) in ('failed', 'failure'):
            continue
        role = _builder_role(worker)
        if role in ('qa', 'qa-sdet', 'reviewer', 'verifier') or _worker_is_verifier(worker):
            continue
        number = worker_pr_number(worker)
        repo = repo_for_worker(worker, config)
        if not number or not repo:
            continue
        body = body_of(repo, number)
        if body is None:
            continue
        reason = gate.finish_block_reason(
            body, issue=_worker_issue_number(worker), diff=diff_of(repo, number) if diff_of else None,
            asked=_dispatch_asked(messages, dispatch, worker), repo_dir=_perf_conf_dir(config, repo, worker))
        if not reason:
            continue
        mail_worker(notify, worker, 'worker_done bounced: ' + reason, allow_settled=True)
        bounced.append(message_id)
        seen.add(message_id)
        lines.append('bounce %s#%s %s' % (repo, number, reason))
    return lines


def relay_done_board(messages, workers, config, state, board_of, set_status, pr_of):
    """Move the card of a worker that sent worker_done but left its board column alone.

    in-review while its PR is open, completed when it has no PR or the PR is closed (#1842).
    A card already in in-review, completed or archived is left as the worker set it.
    board_of returns None when the board cannot be read (retried next pass), 'absent' when it has no card.
    """
    handled = state.setdefault('board_done', [])
    if not isinstance(handled, list):
        handled = state['board_done'] = []
    bounced = set(state.get('bounced_done') or [])
    by_dispatch = {w.get('dispatchId'): w for w in workers or [] if isinstance(w, dict) and w.get('dispatchId')}
    moved = []
    for message in messages or []:
        if not isinstance(message, dict) or message.get('type') != 'worker_done' or worker_done_rejected(message):
            continue
        message_id = message.get('id')
        if not isinstance(message_id, str) or not message_id or message_id in handled or message_id in bounced:
            continue
        payload = _message_payload(message)
        dispatch = payload.get('dispatchId') or payload.get('dispatch_id') or ''
        worker = by_dispatch.get(dispatch)
        if _message_outcome(message, payload, worker) in ('failed', 'failure'):
            continue
        # A held worker_done does not count, so the card stays until a passing resend (#1849).
        if worker is None or release_held(state, dispatch):
            continue
        current = board_of(worker)
        if current is None:
            continue
        target = None
        # 'absent': the board list read fine but has no card for this checkout, so there is nothing to move.
        if current not in ('in-review', 'completed', 'archived', 'absent'):
            number = worker_pr_number(worker)
            if number:
                repo = repo_for_worker(worker, config)
                row = pr_of(repo, number) if repo else None
                if not isinstance(row, dict):
                    continue
                target = 'in-review' if (row.get('state') or 'OPEN').upper() == 'OPEN' else 'completed'
            else:
                target = 'completed'
            if not set_status(worker, target):
                continue
            moved.append('%s:%s' % (dispatch, target))
        handled.append(message_id)
    del handled[:-200]
    return moved


def _agy_signin():
    return _sibling('agy_signin', 'agy-signin.py')


def _agy_signin_line(host):
    """The one coordinator line for a host signed out of agy (#1967)."""
    return Urgent('agy-signin: host=%s is not signed in to agy, skipping it for antigravity for 6 hours. '
                  'Sign in there with script/agy-signin-host.sh %s (not over ssh).' % (host, host))


def agy_signin_notices(config, workers, read=None, now=None, env_names=None):
    """Read the screen of each running antigravity worker. A sign-in screen marks its host agy-unavailable for 6 hours.

    One digest line per host per 6 hours. The line asks the coordinator for the one owner push (#1240).
    A plain `agy -p` probe over ssh cannot tell, so the worker screen is the check.
    """
    agy = _agy_signin()
    notices = []
    seen = set()
    for w in workers or []:
        if not isinstance(w, dict) or worker_agent_id(w) not in ('antigravity', 'agy'):
            continue
        if worker_settled_kind(w) is not None or worker_terminal_released(w):
            continue
        terminal = worker_terminal_handle(w)
        if not terminal:
            continue
        remote = worker_is_remote(w, config)
        env = remote_environment(w) if remote else ''
        if remote and env_names is None:
            env_names = environment_name_by_id()
        # The mark is keyed by host name, the key placement reads, never the environment id (#1967).
        host = host_cap_name(env, config, env_names) if remote else (config.get('local_host') or 'local')
        if not host or host in seen:
            continue
        try:
            if read is not None:
                screen = read(terminal, env)
            else:
                screen = json.dumps(rpc('terminal', 'read', '--terminal', terminal, '--screen',
                                        *(['--environment', env] if remote else [])))
        except SEND_ERRORS:
            continue
        if not agy.is_sign_in_screen(screen):
            continue
        seen.add(host)
        try:
            due = agy.mark(host, now=now, config=config)
        except OSError as error:
            print('fleet-watch: agy-unavailable record failed: %s' % (repr(error),), file=sys.stderr)
            continue
        if due:
            notices.append(_agy_signin_line(host))
    return notices


def _transcript_text_lines(value, lines):
    """Every string in a transcript value, one entry per line, so the block shape does not matter."""
    if isinstance(value, str):
        lines.extend(value.splitlines())
    elif isinstance(value, dict):
        for v in value.values():
            _transcript_text_lines(v, lines)
    elif isinstance(value, list):
        for v in value:
            _transcript_text_lines(v, lines)
    return lines


def remote_grok_lines(dispatch_id, environment):
    """Lines of a remote worker's transcript, read page by page through worker-read. Tool output is left out, since
    a file it reads can quote the banner. No RPC is issued once the pass deadline has passed (#2616)."""
    lines = []
    cursor = ''
    for _ in range(REMOTE_READ_MAX_PAGES):
        if pass_deadline_reached():
            break
        args = ['orchestration', 'worker-read', '--dispatch', dispatch_id, '--limit', str(REMOTE_READ_PAGE)]
        if environment:
            args += ['--environment', environment]
        if cursor:
            args += ['--cursor', cursor]
        result = rpc(*args)
        transcript = result.get('transcript') if isinstance(result, dict) else None
        transcript = transcript if isinstance(transcript, dict) else {}
        messages = [m for m in (transcript.get('messages') or []) if isinstance(m, dict)]
        for message in messages:
            if message.get('role') != 'tool':
                _transcript_text_lines(message.get('blocks') or [], lines)
        cursor = transcript.get('nextCursor') or ''
        if not cursor or not messages:
            break
    return lines


def remote_own_agent(state, dispatch_id, environment):
    """Agent of a fleet-watch dispatch whose own row has none (rework and issue starts pick it in worker-startup,
    #2616). worker-read's provider is asked once per dispatch and kept on the row, so a dispatch is never probed
    again. '' when unknown, or when the pass deadline has passed before the read."""
    row = _own_row(state or {}, dispatch_id or '')
    if row is None:
        return ''
    if row.get('agent') or row.get('agent_probed') or pass_deadline_reached():
        return row.get('agent') or ''
    args = ['orchestration', 'worker-read', '--dispatch', dispatch_id, '--limit', str(REMOTE_READ_PAGE)]
    if environment:
        args += ['--environment', environment]
    result = rpc(*args)  # a failed read raises and is tried again on the next pass
    provider = result.get('provider') if isinstance(result, dict) else None
    row['agent_probed'] = True
    if isinstance(provider, str) and provider:
        row['agent'] = provider
    return row.get('agent') or ''


def grok_weekly_limit_watch(config, workers, read=None, now=None, state=None):
    """Read the screen of each Grok worker that has a terminal handle, released or not. Grok's weekly limit screen
    blocks Grok in the usage gate for a week, so no more Grok starts are wasted and the coordinator need not mark it
    (#2262). A worker that dies at once is released before the next pass, so a released row is still read, and a
    read that fails is skipped (#2335). A worker on a paired remote host has no agent or terminal in worker-list, so
    a row with neither that fleet-watch started (state['own_dispatches']) is checked for agent grok and its
    transcript is read through worker-read (#2616). Returns the reset time when a block was recorded, else None."""
    agy = _agy_signin()
    gate = _sibling('usage_gate_family', 'usage-gate.py')
    for w in workers or []:
        if not isinstance(w, dict):
            continue
        terminal = worker_terminal_handle(w)
        own_remote = not worker_agent_id(w) and not terminal and _own_row(state or {}, w.get('dispatchId') or '') is not None
        if not own_remote and (worker_agent_id(w) != 'grok' or not terminal):
            continue
        if gate.grok_blocked_until(now) is not None:
            return None  # already blocked: a screen still showing the limit must not push the reset later
        try:
            if own_remote:
                env = remote_environment(w)
                if remote_own_agent(state, w.get('dispatchId') or '', env) != 'grok':
                    continue
                text = '\n'.join(remote_grok_lines(w.get('dispatchId') or '', env))
            else:
                env = remote_environment(w) if worker_is_remote(w, config) else ''
                if read is not None:
                    screen = read(terminal, env)
                else:
                    screen = json.dumps(rpc('terminal', 'read', '--terminal', terminal, '--screen',
                                            *(['--environment', env] if env else [])))
                text = '\n'.join(agy.screen_lines(screen))
        except SEND_ERRORS:
            continue
        until = gate.record_grok_exhausted(text, now=now, weekly_only=True)
        if until:
            log_fleet_watch('grok_weekly_limit dispatch=%s blocked_until=%d' % (w.get('dispatchId') or '', until))
            return until
    return None


CLAUDE_MODEL_LIMIT_FALLBACK_SECONDS = 2 * 3600
_CLAUDE_ANSI_RE = re.compile(r'\x1b\[[0-9;]*[A-Za-z]')
_CLAUDE_LIMIT_PREFIX = r'(?:[^\w"\'`+\-|│]{0,6}|(?:api\s+)?error(?:\s+\d+)?:\s*(?:\d{3}\s+)?|claude(?:\s+(?:code|ai))?:\s*)'
_CLAUDE_MODEL_LIMIT_RE = re.compile(
    r'^' + _CLAUDE_LIMIT_PREFIX
    + r"you(?:'ve|\u2019ve| have)?\s+hit\s+your\s+"
    + r'(?:(?:claude\s+)?(?:(?P<model>fable|opus|sonnet|haiku)\s+)?(?:weekly\s+|usage\s+)?'
    + r'|(?:weekly\s+|usage\s+)(?:claude\s+)?(?P<model_after>fable|opus|sonnet|haiku)\s+)?limit\b'
    + r'|^' + _CLAUDE_LIMIT_PREFIX + r'(?:claude(?:\s+(?:code|ai))?\s+)?usage[_\s-]?limit[_\s-]?reached\b'
    + r'|^(?:(?:api\s+)?error(?:\s+\d+)?:\s*(?:\d{3}\s+)?|api\s+error\s+\d{3}\s+)?'
    + r'\{[^\n]*"(?:code|type|error|reason)"\s*:\s*"usage[_\s-]?limit[_\s-]?reached"'
    + r'|^' + _CLAUDE_LIMIT_PREFIX + r'(?:claude(?:\s+(?:code|ai))?\s+)?'
    + r'(?:(?P<weekly_model>fable|opus|sonnet|haiku)\s+)?weekly\s+limit'
    + r'(?:\s+(?:reached|exceeded|hit))?(?:\s*[·•\u2219.,:;!\-\u2013\u2014]|\s+resets?\b|\s*$)',
    re.I,
)
_CLAUDE_PIPE_EPOCH_RE = re.compile(r'usage[_\s-]?limit[_\s-]?reached\s*\|\s*(\d{10,13})\b', re.I)
_CLAUDE_WEEKLY_WARNING_RE = re.compile(
    r'^\s*[^\w"\'`+\-|│]{0,6}(?:claude(?:\s+code)?\s+)?'
    r'(?:(?:fable|opus|sonnet|haiku)\s+)?weekly\s+limit\s*[:\-]\s*[1-9]\d*\s*%\s*left\b',
    re.I,
)
_CLAUDE_JSON_ERROR_LINE_RE = re.compile(r'^(?:(?:api\s+)?error\b[^{]{0,20})?\{', re.I)
_CLAUDE_LIMIT_MAX_BANNER_LINE = 220
_CLAUDE_LIMIT_NOISE_LINE_RE = re.compile(
    r'^\s*(?:FAIL:|FAILED\b|File\s+"|def\s+|assert\s+|AssertionError:|SyntaxError:|'
    r'IndentationError:|Traceback\b|E\s{2,}|@@|[+-]\s|\d+\s*[|│]|[│|]|'
    r'(?:grep|printf|echo)\s|self\.assert|expect\(|Expected\b|Actual\b)',
    re.I,
)
_CLAUDE_RESET_KEY_RE = re.compile(
    r'"?resets_?[Aa]t"?\s*[:=]\s*'
    r'(?:"([^"]+)"|(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)|(\d+(?:\.\d+)?))'
)
_CLAUDE_RESET_ISO_RE = re.compile(
    r'\bresets?\s+(?:at\s+)?(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)',
    re.I,
)
_CLAUDE_RESET_IN_RE = re.compile(r'\bresets?\s+in\s+(?:(\d+)\s*d\s*)?(?:(\d+)\s*h\s*)?(?:(\d+)\s*m\b)?', re.I)
_CLAUDE_RESET_DATE_TIME_RE = re.compile(
    r'\bresets?\s+(?:at\s+)?'
    r'(?P<month>jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
    r'jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)'
    r'\.?\s+(?P<day>\d{1,2})'
    r'(?:\s*,\s*(?P<year>\d{4}))?'
    r'(?:\s*(?:,|at)\s*|\s+)'
    r'(?P<hour>\d{1,2})(?::(?P<minute>\d{2}))?\s*(?P<ampm>am|pm)?'
    r'(?:\s*\((?P<tz>[^)]+)\))?',
    re.I,
)
_CLAUDE_RESET_TIME_ONLY_RE = re.compile(
    r'\bresets?\s+(?:at\s+)?'
    r'(?P<hour>\d{1,2})(?::(?P<minute>\d{2}))?\s*(?P<ampm>am|pm)'
    r'(?:\s*\((?P<tz>[^)]+)\))?',
    re.I,
)
_CLAUDE_RESET_24H_ONLY_RE = re.compile(
    r'\bresets?\s+(?:at\s+)?'
    r'(?P<hour>\d{1,2}):(?P<minute>\d{2})'
    r'(?:\s*\((?P<tz>[^)]+)\))?',
    re.I,
)
_MONTH_MAP = {
    'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
    'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
}
_KNOWN_PICK_ROLES = frozenset((
    'elon', 'architect-pm', 'secops-finops', 'fullstack-dev', 'fullstack-dev-sensitive',
    'fullstack-dev-strong', 'fullstack-dev-small', 'fullstack-dev-debug', 'tech-lead',
    'qa-sdet', 'release-manager', 'sales-marketing', 'ux-uat', 'muggle', 'support-csm',
    'reviewer', 'reviewer_strong',
))
_SPEC_WORKER_ROLE_RE = re.compile(r'^(?:Worker role|Role):\s*([A-Za-z0-9_-]+)\b', re.I | re.M)


def _runtime_pauses_path():
    """Runtime pauses file path matching usage-gate.py (overridable via USAGE_GATE_RUNTIME_PAUSES)."""
    env = os.environ.get('USAGE_GATE_RUNTIME_PAUSES')
    if env is not None:
        return os.path.expanduser(env) if env else ''
    return os.path.join(
        os.environ.get('XDG_STATE_HOME') or os.path.expanduser('~/.local/state'),
        'agent-team', 'usage-gate-runtime-pauses.json',
    )


def _claude_limit_screen_lines(raw):
    """Extract stripped, ANSI-cleaned lines from plain text or an `orca terminal read --json` payload."""
    if not isinstance(raw, str) or not raw.strip():
        return []
    text = raw
    try:
        doc = json.loads(raw)
    except ValueError:
        doc = None
    if isinstance(doc, dict):
        result = doc.get('result') if isinstance(doc.get('result'), dict) else doc
        term = result.get('terminal')
        tail = term.get('tail') if isinstance(term, dict) else None
        if isinstance(tail, list):
            text = '\n'.join(str(line) for line in tail)
        elif isinstance(term, dict) and isinstance(term.get('screen'), str):
            text = term['screen']
        elif isinstance(term, str):
            text = term
    lines = [_CLAUDE_ANSI_RE.sub('', line).strip() for line in text.splitlines()]
    return [line for line in lines if line][-30:]


def _parse_tz_spec(tz_name):
    """Resolve an IANA timezone name or +/-HH:MM offset, else None."""
    if not isinstance(tz_name, str) or not tz_name.strip():
        return datetime.datetime.now().astimezone().tzinfo
    name = tz_name.strip()
    upper = name.upper()
    if upper in ('Z', 'UTC', 'GMT', 'ETC/UTC'):
        return datetime.timezone.utc
    offset = re.fullmatch(r'([+-])(\d{2}):?(\d{2})', name)
    if offset:
        sign = 1 if offset.group(1) == '+' else -1
        hours, mins = int(offset.group(2)), int(offset.group(3))
        if hours <= 23 and mins <= 59:
            return datetime.timezone(datetime.timedelta(seconds=sign * (hours * 3600 + mins * 60)))
        return None
    if ZoneInfo is None:
        return None
    try:
        return ZoneInfo(name)
    except (ZoneInfoNotFoundError, KeyError, ValueError):
        return None


def _parse_clock_hm(hour_s, minute_s, ampm_s):
    """Validate and convert (hour, minute, am/pm) into 24-hour (hour, minute), or (None, None)."""
    try:
        hour = int(hour_s)
        minute = int(minute_s) if minute_s is not None else 0
    except (TypeError, ValueError):
        return None, None
    if minute < 0 or minute > 59:
        return None, None
    if ampm_s:
        if hour < 1 or hour > 12:
            return None, None
        low = ampm_s.lower()
        if low == 'am':
            hour = 0 if hour == 12 else hour
        elif low == 'pm':
            hour = 12 if hour == 12 else hour + 12
        else:
            return None, None
        return hour, minute
    if minute_s is None or hour < 0 or hour > 23:
        return None, None
    return hour, minute


def _utc_iso(ts):
    return datetime.datetime.fromtimestamp(int(round(ts)), tz=datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def _parse_iso_future(raw, now):
    text = (raw or '').strip()
    if not text:
        return None
    try:
        dt = datetime.datetime.fromisoformat(text.replace('Z', '+00:00'))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.datetime.now().astimezone().tzinfo)
    ts = dt.timestamp()
    if not math.isfinite(ts) or ts <= now:
        return None
    if dt.utcoffset() == datetime.timedelta(0) and text.endswith('Z'):
        return _utc_iso(ts), ts
    return dt.isoformat(timespec='seconds'), ts


def _parse_reset_in_text(text, now):
    """Parse a future reset timestamp from text into (iso_str, epoch_ts), or None."""
    key_match = _CLAUDE_RESET_KEY_RE.search(text)
    if key_match:
        raw_str = key_match.group(1) or key_match.group(2)
        raw_num = key_match.group(3)
        if raw_str:
            parsed = _parse_iso_future(raw_str, now)
            if parsed is not None:
                return parsed
        elif raw_num:
            try:
                val = float(raw_num)
            except ValueError:
                val = None
            if val is not None and math.isfinite(val):
                if val > 1e12:
                    val /= 1000.0
                if val > now:
                    return _utc_iso(val), val

    iso_match = _CLAUDE_RESET_ISO_RE.search(text)
    if iso_match:
        parsed = _parse_iso_future(iso_match.group(1), now)
        if parsed is not None:
            return parsed

    pipe_match = _CLAUDE_PIPE_EPOCH_RE.search(text)
    if pipe_match:
        try:
            val = float(pipe_match.group(1))
        except ValueError:
            val = None
        if val is not None and math.isfinite(val):
            if val > 1e12:
                val /= 1000.0
            if val > now:
                return _utc_iso(val), val

    in_match = _CLAUDE_RESET_IN_RE.search(text)
    if in_match and any(in_match.groups()):
        days, hours, minutes = (int(g or 0) for g in in_match.groups())
        delta = days * 86400 + hours * 3600 + minutes * 60
        if delta > 0:
            ts = now + delta
            return _utc_iso(ts), ts

    dt_match = _CLAUDE_RESET_DATE_TIME_RE.search(text)
    if dt_match:
        month = _MONTH_MAP.get(dt_match.group('month').lower()[:3])
        day = int(dt_match.group('day'))
        hour, minute = _parse_clock_hm(dt_match.group('hour'), dt_match.group('minute'), dt_match.group('ampm'))
        tz = _parse_tz_spec(dt_match.group('tz'))
        if month and hour is not None and tz is not None:
            now_dt = datetime.datetime.fromtimestamp(now, tz=tz)
            years = [int(dt_match.group('year'))] if dt_match.group('year') else [now_dt.year, now_dt.year + 1]
            for year in years:
                try:
                    cand = datetime.datetime(year, month, day, hour, minute, 0, tzinfo=tz)
                except ValueError:
                    continue
                ts = cand.timestamp()
                if math.isfinite(ts) and ts > now:
                    return cand.isoformat(timespec='seconds'), ts

    for pattern in (_CLAUDE_RESET_TIME_ONLY_RE, _CLAUDE_RESET_24H_ONLY_RE):
        tm_match = pattern.search(text)
        if not tm_match:
            continue
        ampm = tm_match.group('ampm') if 'ampm' in tm_match.groupdict() else None
        hour, minute = _parse_clock_hm(tm_match.group('hour'), tm_match.group('minute'), ampm)
        tz = _parse_tz_spec(tm_match.group('tz'))
        if hour is None or tz is None:
            continue
        now_dt = datetime.datetime.fromtimestamp(now, tz=tz)
        for day_offset in (0, 1):
            target_date = now_dt.date() + datetime.timedelta(days=day_offset)
            cand = datetime.datetime(target_date.year, target_date.month, target_date.day, hour, minute, 0, tzinfo=tz)
            ts = cand.timestamp()
            if math.isfinite(ts) and ts > now:
                return cand.isoformat(timespec='seconds'), ts
    return None


def parse_claude_reset_iso(text, now=None):
    """Parse a Claude reset timestamp into (until_iso, until_ts, parsed_from_text).

    Falls back to now + CLAUDE_MODEL_LIMIT_FALLBACK_SECONDS (+2h) when missing, unparseable, or not in the future.
    """
    now = time.time() if now is None else float(now)
    if isinstance(text, str) and text.strip():
        parsed = _parse_reset_in_text(text, now)
        if parsed is not None:
            return parsed[0], parsed[1], True
    fallback_ts = now + CLAUDE_MODEL_LIMIT_FALLBACK_SECONDS
    return _utc_iso(fallback_ts), fallback_ts, False


def _canonical_claude_limit_marker(match_text):
    low = (match_text or '').lower()
    if 'usage' in low:
        return 'usageLimitReached'
    if 'weekly' in low:
        return 'Weekly limit'
    return "You've hit your limit"


def detect_claude_model_quota_limit(text, worker_model=None, now=None):
    """Detect a Claude per-model quota limit in terminal text (#3219).

    Returns None when no Claude quota limit marker is found or no Claude sub-model can be resolved.
    """
    now = time.time() if now is None else float(now)
    lines = _claude_limit_screen_lines(text)
    if not lines:
        return None
    gate = _sibling('usage_gate_family', 'usage-gate.py')
    matched_idx = None
    matched_line = None
    matched = None
    for idx in range(len(lines) - 1, -1, -1):
        line = lines[idx]
        if _CLAUDE_LIMIT_NOISE_LINE_RE.match(line) or _CLAUDE_WEEKLY_WARNING_RE.match(line):
            continue
        found = _CLAUDE_MODEL_LIMIT_RE.search(line)
        if not found:
            continue
        if not _CLAUDE_JSON_ERROR_LINE_RE.match(line) and len(line) > _CLAUDE_LIMIT_MAX_BANNER_LINE:
            continue
        matched_idx = idx
        matched_line = line
        matched = found
        break
    if matched is None:
        return None
    explicit_model = matched.group('model') or matched.group('model_after') or matched.group('weekly_model')
    model = gate.claude_model(explicit_model) if explicit_model else None
    if model is None:
        model = gate.claude_model(worker_model)
    if model is None:
        return None
    parsed = _parse_reset_in_text(matched_line, now)
    if parsed is None:
        parsed = _parse_reset_in_text('\n'.join(lines[matched_idx:matched_idx + 4]), now)
    if parsed is not None:
        until_iso, until_ts, reset_parsed = parsed[0], parsed[1], True
    else:
        until_ts = now + CLAUDE_MODEL_LIMIT_FALLBACK_SECONDS
        until_iso, reset_parsed = _utc_iso(until_ts), False
    return {
        'provider': 'claude/%s' % model,
        'model': model,
        'until': until_iso,
        'until_ts': until_ts,
        'reset_parsed': reset_parsed,
        'marker': _canonical_claude_limit_marker(matched.group(0)),
    }


@contextlib.contextmanager
def _runtime_pauses_lock(target):
    """Advisory exclusive lock around read-modify-write of the runtime pauses file."""
    parent = os.path.dirname(target) or '.'
    os.makedirs(parent, mode=0o700, exist_ok=True)
    lock_path = target + '.lock'
    handle = None
    try:
        import fcntl
    except ImportError:  # pragma: no cover
        yield
        return
    try:
        handle = open(lock_path, 'a+', encoding='utf-8')
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        yield
    finally:
        if handle is not None:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            handle.close()


def write_claude_model_runtime_pause(model, until_iso, reason, now=None, path=None):
    """Atomically record a fleet-scoped `claude/<model>` pause in the runtime pauses file (#3219).

    Never overwrites corrupt JSON so usage-gate.py continues failing closed. Never shortens an
    existing longer active pause for the same model, and preserves unrelated pauses.
    Returns {'ok': bool, 'written': bool, 'path': str, 'entry': dict | None, 'error': str | None}.
    """
    now = time.time() if now is None else float(now)
    target = _runtime_pauses_path() if path is None else str(path)
    if not target:
        return {'ok': False, 'written': False, 'path': '', 'entry': None, 'error': 'runtime pauses path disabled'}
    gate = _sibling('usage_gate_family', 'usage-gate.py')
    norm_model = gate.claude_model(model)
    if not norm_model:
        return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': 'unknown claude model'}
    new_ts = gate.epoch(until_iso)
    if new_ts is None or not math.isfinite(new_ts) or new_ts <= now:
        return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': 'until must be a future ISO timestamp'}
    provider = 'claude/%s' % norm_model
    try:
        with _runtime_pauses_lock(target):
            existing_pauses = []
            try:
                with open(target, encoding='utf-8') as fh:
                    doc = json.load(fh)
            except FileNotFoundError:
                doc = None
            except (OSError, ValueError) as exc:
                log_fleet_watch('claude_model_pause_corrupt path=%s err=%s' % (target, type(exc).__name__))
                return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': 'corrupt runtime pause file'}
            if doc is not None:
                if isinstance(doc, dict):
                    raw_list = doc.get('pauses', [])
                    if not isinstance(raw_list, list):
                        log_fleet_watch('claude_model_pause_corrupt path=%s err=bad_pauses_type' % target)
                        return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': 'corrupt runtime pause file'}
                    existing_pauses = [item for item in raw_list if isinstance(item, dict)]
                elif isinstance(doc, list):
                    existing_pauses = [item for item in doc if isinstance(item, dict)]
                else:
                    log_fleet_watch('claude_model_pause_corrupt path=%s err=bad_root' % target)
                    return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': 'corrupt runtime pause file'}

            other_pauses = []
            best_ts = new_ts
            best_until = until_iso
            covered_fleet_entry = None
            for item in existing_pauses:
                if item.get('provider') != provider:
                    other_pauses.append(item)
                    continue
                scope = item.get('scope')
                is_fleet = isinstance(scope, str) and scope.strip().lower() == 'fleet'
                prev_ts = gate.epoch(item.get('until'))
                if prev_ts is None or not math.isfinite(prev_ts) or prev_ts <= now:
                    continue
                if prev_ts > best_ts:
                    best_ts = prev_ts
                    best_until = item.get('until')
                    covered_fleet_entry = item if is_fleet else None
                elif prev_ts == best_ts and is_fleet:
                    covered_fleet_entry = item

            if covered_fleet_entry is not None:
                return {'ok': True, 'written': False, 'path': target, 'entry': covered_fleet_entry, 'error': None}

            entry = {
                'provider': provider,
                'scope': 'fleet',
                'until': best_until,
                'reason': reason,
                'source': 'fleet-watch',
            }
            new_pauses = other_pauses + [entry]
            parent = os.path.dirname(target) or '.'
            os.makedirs(parent, mode=0o700, exist_ok=True)
            fd, tmp_path = tempfile.mkstemp(dir=parent, prefix='.usage-gate-runtime-pauses.')
            try:
                with os.fdopen(fd, 'w', encoding='utf-8') as fh:
                    json.dump({'schema': 1, 'pauses': new_pauses}, fh, indent=2)
                    fh.write('\n')
                os.chmod(tmp_path, 0o600)
                os.replace(tmp_path, target)
            except OSError as exc:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
                return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': str(exc)}
            return {'ok': True, 'written': True, 'path': target, 'entry': entry, 'error': None}
    except OSError as exc:
        log_fleet_watch('claude_model_pause_lock_failed path=%s err=%s' % (target, type(exc).__name__))
        return {'ok': False, 'written': False, 'path': target, 'entry': None, 'error': str(exc)}


def _worker_failed_or_stopped(w):
    """True when a worker row is failed or stopped (never True for live or succeeded workers)."""
    if not isinstance(w, dict):
        return False
    settled = worker_settled_kind(w)
    if settled == 'succeeded':
        return False
    if settled in ('failed', 'stopped'):
        return True
    status = worker_inventory_status(w)
    return status in ('failed', 'stopped')


def _worker_claude_identity(w, state=None):
    """Return (is_claude, raw_model_or_none) for a worker row. Accepts both 'claude' and 'claude/<model>'."""
    did = w.get('dispatchId') or ''
    own = _own_row(state or {}, did) or {}
    raw_agent = (worker_agent_id(w) or own.get('agent') or '').strip()
    agent_head, _sep, agent_model = raw_agent.partition('/')
    agent = agent_head.strip().lower()
    model = (
        worker_model_id(w)
        or str(w.get('model') or '').strip()
        or str(own.get('model') or '').strip()
        or agent_model.strip()
    )
    if not agent or not model:
        pair = _launch_record_pair(did)
        if pair:
            p_head, _p_sep, p_model = pair[0].strip().partition('/')
            if not agent:
                agent = p_head.strip().lower()
            if not model:
                model = pair[1].strip() or p_model.strip()
    if agent:
        if agent != 'claude':
            return False, None
        return True, model or None
    gate = _sibling('usage_gate_family', 'usage-gate.py')
    if model and gate.claude_model(model):
        return True, model
    return False, None


def _worker_pick_role(w, own_row=None):
    """Resolve the usage-gate.py pick --role name for a failed worker."""
    role = _builder_role(w)
    if role in ('', 'worker', 'builder'):
        spec_text = str(w.get('_task_spec') or '')
        spec_match = _SPEC_WORKER_ROLE_RE.search(spec_text)
        if spec_match:
            role = spec_match.group(1).strip().lower()
    if role in ('qa', 'verifier'):
        return 'qa-sdet'
    if role == 'secops':
        return 'secops-finops'
    if role in _KNOWN_PICK_ROLES:
        return role
    kind = (own_row or {}).get('kind')
    if kind == 'verifier':
        return 'qa-sdet'
    if kind == 'secops':
        return 'secops-finops'
    return 'fullstack-dev'


def _claude_limit_candidate_allowed(cand, norm_paused, gate, avoid_family=None, other_family_only=False):
    if not isinstance(cand, dict):
        return False
    agent = cand.get('provider') or cand.get('agent')
    model = cand.get('model')
    if not isinstance(agent, str) or not agent or not isinstance(model, str) or not model:
        return False
    if agent.lower() == 'claude' and norm_paused and gate.claude_model(model) == norm_paused:
        return False
    verdict = cand.get('verdict')
    if verdict == 'blocked':
        return False
    if other_family_only:
        fam = gate.model_family(agent, model)
        if not avoid_family or not fam or fam == avoid_family:
            return False
        if cand.get('same_family_fallback') or cand.get('eligible') is False:
            return False
        return verdict is None or verdict == 'allowed'
    if cand.get('same_family_fallback'):
        return (verdict == 'allowed') if 'verdict' in cand else (cand.get('eligible') is not False)
    return cand.get('eligible') is not False


def _claude_limit_filter_pick_data(data, norm_paused, gate, avoid_family=None, other_family_only=False):
    selected = data.get('selected')
    filtered_selected = (
        selected
        if _claude_limit_candidate_allowed(selected, norm_paused, gate, avoid_family, other_family_only)
        else None
    )
    filtered_candidates = [
        c for c in (data.get('candidates') or [])
        if _claude_limit_candidate_allowed(c, norm_paused, gate, avoid_family, other_family_only)
    ]
    return dict(data, selected=filtered_selected, candidates=filtered_candidates)


def _pick_backup_for_claude_limit(
    paused_model, role, pick_fn, avoid_family=None, host=None, builder=None, require_builder_check=False,
):
    """Pick a backup (agent, model) via usage-gate.py pick, never reusing claude/<paused_model>.

    When require_builder_check is True (kind: verifier rows), uses choose_pick(data, avoid=builder)
    so the backup never runs on the builder's model (short name or full id). A verifier row with no
    saved builder may start a backup only when avoid_family is known and the backup is from another
    family; otherwise returns ('unknown_builder', None).

    Returns ('ok', (agent, model)), ('blocked', None) when all backups are genuinely blocked/paused
    (usage-gate.py pick exit 3), ('unknown_builder', None), or ('transient', reason) on timeout/
    unreadable output/exit 4/exception.
    """
    gate = _sibling('usage_gate_family', 'usage-gate.py')
    norm_paused = gate.claude_model(paused_model)
    kwargs = {'skip_model': norm_paused}
    if avoid_family:
        kwargs['avoid_family'] = avoid_family
    if host:
        kwargs['host'] = host
    try:
        data = pick_fn(role, **kwargs)
    except TypeError:
        try:
            fallback_kw = {k: v for k, v in kwargs.items() if k != 'skip_model'}
            data = pick_fn(role, **fallback_kw) if fallback_kw else pick_fn(role)
        except Exception:
            return 'transient', 'pick_error'
    except Exception:
        return 'transient', 'pick_error'
    if not isinstance(data, dict):
        return 'transient', 'pick_unavailable'
    rc = data.get('_returncode', 0)
    if isinstance(rc, int) and rc not in (0, 3):
        return 'transient', 'pick_rc_%d' % rc
    if rc == 3:
        return 'blocked', None
    selected = data.get('selected')
    if not isinstance(selected, dict):
        return 'blocked', None
    if require_builder_check:
        if builder:
            filtered = _claude_limit_filter_pick_data(data, norm_paused, gate)
            chosen = choose_pick(filtered, avoid=builder)
            if not chosen:
                return 'blocked', None
            return 'ok', (chosen[0], chosen[1])
        if not avoid_family:
            return 'unknown_builder', None
        filtered = _claude_limit_filter_pick_data(
            data, norm_paused, gate, avoid_family=avoid_family, other_family_only=True,
        )
        ordered = []
        if isinstance(filtered.get('selected'), dict):
            ordered.append(filtered['selected'])
        ordered.extend(filtered.get('candidates') or [])
        for cand in ordered:
            agent = cand.get('provider') or cand.get('agent')
            model = cand.get('model')
            if isinstance(agent, str) and agent and isinstance(model, str) and model:
                return 'ok', (agent, model)
        return 'unknown_builder', None
    if selected.get('eligible') is False or selected.get('verdict') == 'blocked':
        return 'blocked', None
    agent = selected.get('provider') or selected.get('agent')
    model = selected.get('model')
    if not isinstance(agent, str) or not agent or not isinstance(model, str) or not model:
        return 'blocked', None
    if agent.lower() == 'claude' and norm_paused and gate.claude_model(model) == norm_paused:
        return 'blocked', None
    return 'ok', (agent, model)


def _claude_limit_worker_host(w, config, env_names=None):
    """Resolved remote host name for --on / pick --host, or '' for a local worker."""
    if not isinstance(w, dict):
        return ''
    raw = (w.get('_host') or '').strip()
    if not raw and worker_is_remote(w, config):
        raw = (remote_environment(w) or '').strip()
    if not raw or raw == 'local':
        return ''
    local_host = (config or {}).get('local_host')
    if isinstance(local_host, str) and local_host.strip() and raw == local_host.strip():
        return ''
    mapped = host_cap_name(raw, config, env_names)
    if mapped == 'local' or (isinstance(local_host, str) and local_host.strip() and mapped == local_host.strip()):
        return ''
    return mapped


def _claude_limit_env_names(workers, config, rpc_call):
    """Map Orca environment ids to host names only when a remote row uses an unmapped id."""
    caps = (config or {}).get('host_caps') or {}
    local_host = (config or {}).get('local_host')
    for w in workers or []:
        if not isinstance(w, dict):
            continue
        raw = (w.get('_host') or '').strip()
        if not raw and worker_is_remote(w, config):
            raw = (remote_environment(w) or '').strip()
        if raw and raw != 'local' and raw != local_host and raw not in caps:
            return environment_name_by_id(rpc_call)
    return {}


def _claude_limit_worktree(w, old_dispatch_id=''):
    """Worktree selector for a Claude model failover restart, preferring _host_workspace on remote rows."""
    if isinstance(w, dict):
        host_ws = w.get('_host_workspace')
        if isinstance(host_ws, str) and host_ws.strip():
            ws = host_ws.strip()
            return ('path:' + ws) if ws.startswith('/') else ws
        wt = worker_worktree_selector(w)
        if wt:
            return ('path:' + wt) if wt.startswith('/') else wt
    if old_dispatch_id:
        rec_wt = _launch_record_worktree(old_dispatch_id)
        if rec_wt:
            return ('path:' + rec_wt) if rec_wt.startswith('/') else rec_wt
    return ''


def _claude_limit_is_verifier_or_secops(entry, own):
    kind = ((own or {}).get('kind') or (entry or {}).get('kind') or '').strip().lower()
    if kind in ('verifier', 'secops'):
        return True
    role = ((entry or {}).get('role') or '').strip().lower()
    return role in ('qa-sdet', 'secops-finops')


def _claude_limit_is_verifier(entry, own):
    kind = ((own or {}).get('kind') or (entry or {}).get('kind') or '').strip().lower()
    if kind:
        return kind == 'verifier'
    role = ((entry or {}).get('role') or '').strip().lower()
    return role == 'qa-sdet'


def _claude_limit_is_verifier_row(own):
    return isinstance(own, dict) and str(own.get('kind') or '').strip().lower() == 'verifier'


def _claude_limit_mark_give_up(entry, own):
    if own is None:
        return
    if _claude_limit_is_verifier(entry, own):
        own.pop('startup_handled', None)
    else:
        own['startup_handled'] = True


def _claude_limit_notice_context(entry, own):
    target_part = ''
    if _claude_limit_is_verifier_or_secops(entry, own):
        repo = str((own or {}).get('repo') or (entry or {}).get('repo') or '').strip()
        pr = (own or {}).get('pr') if (own or {}).get('pr') is not None else (entry or {}).get('pr')
        if repo and pr not in (None, ''):
            target_part = ' for %s#%s' % (repo, pr)
    verifier_suffix = '; normal verifier replacement takes over' if _claude_limit_is_verifier(entry, own) else ''
    return target_part, verifier_suffix


def _claude_limit_saved_builder(entry, own):
    agent = str((own or {}).get('builder_agent') or (entry or {}).get('builder_agent') or '').strip()
    model = str((own or {}).get('builder_model') or (entry or {}).get('builder_model') or '').strip()
    return (agent, model) if (agent and model) else None


def _claude_limit_restart_args(w, old_dispatch_id, run_id, config, agent, model, record=None, env_names=None):
    """Restart argv for a Claude model quota failover (start-remote-worker.sh --on <host> for remote,
    worker-startup.sh for local), or None when required fields are missing."""
    rec = record if isinstance(record, dict) else {}
    tid = (worker_task_id(w) if isinstance(w, dict) else '') or str(rec.get('task') or '').strip()
    if not tid:
        return None
    wt = _claude_limit_worktree(w, old_dispatch_id) or str(rec.get('worktree') or '').strip()
    if not wt:
        return None
    rid = (
        (run_id_for_stall_restart(w, run_id) if isinstance(w, dict) else (run_id or ''))
        or str(rec.get('run') or '').strip()
        or default_list_run_id(config or {})
    )
    if not rid:
        return None
    term_from = terminal_handle_for_configured_run(config or {}, rid)
    if term_from is None:
        raw_from = ((config or {}).get('issue_scan') or {}).get('from_terminal')
        term_from = raw_from.strip() if isinstance(raw_from, str) and raw_from.strip() else None
    if not term_from:
        return None
    host = (_claude_limit_worker_host(w, config, env_names) if isinstance(w, dict) else '') or str(rec.get('host') or '').strip()
    if host:
        args = [
            'bash', str(Path(__file__).with_name('start-remote-worker.sh')),
            '--on', host,
            '--run', rid, '--task', tid,
            '--retry-of', old_dispatch_id,
            '--worktree', wt,
            '--agent', agent,
            '--from', term_from,
        ]
    else:
        args = [
            'bash', _issue_scan_startup_script(config or {}),
            '--run', rid, '--task', tid,
            '--retry-of', old_dispatch_id,
            '--worktree', wt,
            '--agent', agent,
            '--from', term_from,
        ]
    if model:
        args.extend(['--model', model])
    return args


def _read_claude_worker_output(w, config, read, rpc_call):
    """Read terminal output (or remote transcript) for a failed/stopped worker; returns '' on read error."""
    terminal = w.get('_host_terminal') or worker_terminal_handle(w)
    remote = worker_is_remote(w, config) or bool(w.get('_host'))
    env = (w.get('_host') or (remote_environment(w) if remote else ''))
    if terminal:
        try:
            if read is not None:
                raw = read(terminal, env)
            else:
                raw = json.dumps(rpc_call(
                    'terminal', 'read', '--terminal', terminal, '--screen',
                    *(['--environment', env] if env else []),
                ))
            if isinstance(raw, str) and raw:
                return raw
        except SEND_ERRORS:
            pass
    if read is None and env and w.get('dispatchId'):
        try:
            return '\n'.join(remote_grok_lines(w.get('dispatchId'), env))
        except SEND_ERRORS:
            return ''
    return ''


def claude_model_limit_detect(
    config, workers, state=None, now=None,
    read=None, rpc_call=None, pauses_path=None,
):
    """Detect Claude per-model runtime quota limits on failed/stopped workers, write fleet-scoped
    `claude/<model>` runtime pauses, and save restart metadata in `state['claude_model_limit_deferred']` (#3219).

    Runs before remote terminals are closed so screens are always read first. Never re-reads or extends
    an already-deferred dispatch's pause.
    """
    now = time.time() if now is None else float(now)
    state = state if isinstance(state, dict) else {}
    rpc_call = rpc_call or rpc
    handled = state.setdefault('claude_model_limit_handled', {})
    if not isinstance(handled, dict):
        handled = {}
        state['claude_model_limit_handled'] = handled
    deferred = state.setdefault('claude_model_limit_deferred', {})
    if not isinstance(deferred, dict):
        deferred = {}
        state['claude_model_limit_deferred'] = deferred
    summary = {'paused': [], 'blocked': [], 'notices': []}
    env_names = None
    deferred_tasks = {
        str(rec.get('task') or '').strip()
        for rec in deferred.values()
        if isinstance(rec, dict) and str(rec.get('task') or '').strip()
    }
    for w in workers or []:
        if not _worker_failed_or_stopped(w):
            continue
        did = w.get('dispatchId')
        if not isinstance(did, str) or not did or did in handled or did in deferred:
            continue
        is_claude, worker_model = _worker_claude_identity(w, state=state)
        if not is_claude:
            continue
        raw_output = _read_claude_worker_output(w, config, read, rpc_call)
        if not raw_output:
            continue
        hit = detect_claude_model_quota_limit(raw_output, worker_model=worker_model, now=now)
        if hit is None:
            continue

        own = _own_row(state, did)
        model = hit['model']
        provider = hit['provider']
        until_iso = hit['until']
        pause_reason = 'runtime Claude %s quota limit (%s)' % (model, hit['marker'])
        pause_res = write_claude_model_runtime_pause(model, until_iso, pause_reason, now=now, path=pauses_path)
        if not pause_res['ok']:
            err = pause_res.get('error') or 'unknown'
            role_hint = {'role': _worker_pick_role(w, own)}
            _claude_limit_mark_give_up(role_hint, own)
            target_part, verifier_suffix = _claude_limit_notice_context(role_hint, own)
            handled[did] = {'model': model, 'until': until_iso, 'restarted': False, 'reason': err, 'at': now}
            log_fleet_watch('claude_model_limit_pause_failed dispatch=%s provider=%s err=%s' % (did, provider, err))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': err})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s): could not write runtime pause (%s); failover restart skipped%s'
                % (did, target_part, provider, err, verifier_suffix)
            ))
            continue

        effective_until = (pause_res.get('entry') or {}).get('until') or until_iso
        log_fleet_watch('claude_model_limit_pause=%s until=%s dispatch=%s written=%s' % (
            provider, effective_until, did, '1' if pause_res['written'] else '0'))
        summary['paused'].append({
            'dispatchId': did, 'provider': provider, 'model': model,
            'until': effective_until, 'written': pause_res['written'],
        })

        tid = worker_task_id(w)
        other_active = bool(tid) and any(
            isinstance(other, dict) and other.get('dispatchId') != did
            and worker_task_id(other) == tid and not _worker_failed_or_stopped(other)
            for other in (workers or [])
        )
        already_retried = (
            (bool(tid) and tid in deferred_tasks)
            or _retry_recorded(state, did)
            or (own is not None and (own.get('restarted') or own.get('retry_of') or own.get('quota_retry_of')))
            or other_active
        )
        if already_retried:
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'already_retried', 'at': now}
            continue

        if env_names is None:
            env_names = _claude_limit_env_names(workers, config, rpc_call)
        role = _worker_pick_role(w, own)
        host = _claude_limit_worker_host(w, config, env_names)
        raw_env = (w.get('_host') or (remote_environment(w) if worker_is_remote(w, config) else '')).strip()
        rid = run_id_for_stall_restart(w) or default_list_run_id(config or {})
        wt = _claude_limit_worktree(w, did)
        kind = (own or {}).get('kind') or ('verifier' if role == 'qa-sdet' else ('secops' if role == 'secops-finops' else 'restart'))
        deferred[did] = {
            'provider': provider,
            'model': model,
            'until': effective_until,
            'marker': hit['marker'],
            'at': now,
            'task': tid,
            'run': rid,
            'worktree': wt,
            'host': host,
            'env': raw_env,
            'role': role,
            'avoid_family': (own or {}).get('avoid_family') or '',
            'builder_agent': (own or {}).get('builder_agent') or '',
            'builder_model': (own or {}).get('builder_model') or '',
            'repo': (own or {}).get('repo') or '',
            'pr': (own or {}).get('pr'),
            'head': (own or {}).get('head') or '',
            'kind': kind,
            'passes': 0,
            'last_reason': '',
        }
        if tid:
            deferred_tasks.add(tid)
        if own is not None:
            own['startup_handled'] = True
    return summary


def claude_model_limit_restart(
    config, workers, state=None, now=None,
    rpc_call=None, pick=None, run_restart=None,
):
    """Run pending Claude model limit failover restarts from `state['claude_model_limit_deferred']` (#3219).

    Runs after agy_probe and claude_health_probe so signed-out hosts are marked before any start (#1968).
    Loops over saved records so a worker that leaves the worker list is still started or escalated.
    After ISSUE_DEFER_ESCALATE_PASSES (3) deferrals of any kind, drops the record, clears startup_handled
    for verifier/secops rows so normal replacement takes over, and sends one Urgent naming the real reason.
    """
    now = time.time() if now is None else float(now)
    state = state if isinstance(state, dict) else {}
    rpc_call = rpc_call or rpc
    pick_fn = pick or pick_role
    handled = state.setdefault('claude_model_limit_handled', {})
    if not isinstance(handled, dict):
        handled = {}
        state['claude_model_limit_handled'] = handled
    deferred = state.setdefault('claude_model_limit_deferred', {})
    if not isinstance(deferred, dict):
        deferred = {}
        state['claude_model_limit_deferred'] = deferred
    summary = {'restarted': [], 'blocked': [], 'deferred': [], 'notices': []}
    if not deferred:
        return summary

    by_id = {
        w.get('dispatchId'): w
        for w in (workers or [])
        if isinstance(w, dict) and isinstance(w.get('dispatchId'), str) and w.get('dispatchId')
    }
    env_names = _claude_limit_env_names(workers, config, rpc_call) if by_id else {}
    restarted_tasks = set()

    def _defer_or_escalate(did, entry, own, reason, tid):
        passes = int(entry.get('passes') or 0) + 1
        entry['passes'] = passes
        entry['last_reason'] = reason
        provider = entry['provider']
        model = entry['model']
        effective_until = entry.get('until') or ''
        role = entry.get('role') or 'fullstack-dev'
        if passes >= ISSUE_DEFER_ESCALATE_PASSES:
            deferred.pop(did, None)
            if own is not None and _claude_limit_is_verifier_or_secops(entry, own):
                own.pop('startup_handled', None)
            handled[did] = {
                'model': model, 'until': effective_until,
                'restarted': False, 'reason': reason, 'passes': passes, 'at': now,
            }
            target_part, verifier_suffix = _claude_limit_notice_context(entry, own)
            log_fleet_watch('claude_model_limit_defer_exhausted=%s provider=%s role=%s passes=%d reason=%s' % (
                did, provider, role, passes, reason))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': reason})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s paused until %s): backup restart for %s gave up after %d passes (%s)%s'
                % (did, target_part, provider, effective_until, role, passes, reason, verifier_suffix)
            ))
            return
        deferred[did] = entry
        if own is not None:
            own['startup_handled'] = True
        if tid:
            restarted_tasks.add(tid)
        summary['deferred'].append({
            'dispatchId': did, 'provider': provider, 'model': model, 'reason': reason, 'passes': passes,
        })

    for did, raw_entry in list(deferred.items()):
        if not isinstance(did, str) or not did or not isinstance(raw_entry, dict):
            deferred.pop(did, None)
            continue
        if did in handled:
            deferred.pop(did, None)
            continue
        entry = raw_entry
        model = entry.get('model')
        provider = entry.get('provider')
        if not model or not provider:
            deferred.pop(did, None)
            continue
        effective_until = entry.get('until') or ''
        w = by_id.get(did)
        own = _own_row(state, did)
        tid = (worker_task_id(w) if w is not None else '') or str(entry.get('task') or '').strip()
        if tid and not entry.get('task'):
            entry['task'] = tid
        other_active = bool(tid) and any(
            isinstance(other, dict) and other.get('dispatchId') != did
            and worker_task_id(other) == tid and not _worker_failed_or_stopped(other)
            for other in (workers or [])
        )
        already_retried = (
            (bool(tid) and tid in restarted_tasks)
            or _retry_recorded(state, did)
            or (own is not None and (own.get('restarted') or own.get('retry_of') or own.get('quota_retry_of')))
            or other_active
        )
        if already_retried:
            deferred.pop(did, None)
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'already_retried', 'at': now}
            continue

        role = (_worker_pick_role(w, own) if w is not None else '') or str(entry.get('role') or '').strip() or 'fullstack-dev'
        entry['role'] = role
        builder = _claude_limit_saved_builder(entry, own)
        avoid_family = (
            (own or {}).get('avoid_family')
            or entry.get('avoid_family')
            or (_avoid_family(builder) if builder else None)
            or None
        )
        is_verifier_row = _claude_limit_is_verifier_row(own)
        host = (_claude_limit_worker_host(w, config, env_names) if w is not None else '') or str(entry.get('host') or '').strip()
        if host and not entry.get('host'):
            entry['host'] = host
        pick_status, backup = _pick_backup_for_claude_limit(
            model, role, pick_fn, avoid_family=avoid_family, host=host or None,
            builder=builder, require_builder_check=is_verifier_row,
        )
        if pick_status == 'transient':
            reason = str(backup or 'pick_transient')
            log_fleet_watch('claude_model_limit_pick_deferred=%s provider=%s role=%s reason=%s' % (
                did, provider, role, reason))
            _defer_or_escalate(did, entry, own, reason, tid)
            continue
        if pick_status == 'unknown_builder':
            deferred.pop(did, None)
            _claude_limit_mark_give_up(entry, own)
            target_part, verifier_suffix = _claude_limit_notice_context(entry, own)
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'unknown_builder', 'at': now}
            log_fleet_watch('claude_model_limit_unknown_builder=%s provider=%s role=%s' % (did, provider, role))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': 'unknown_builder'})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s paused until %s): builder is unknown for %s; failover restart skipped%s'
                % (did, target_part, provider, effective_until, role, verifier_suffix)
            ))
            continue
        if pick_status != 'ok' or backup is None:
            deferred.pop(did, None)
            _claude_limit_mark_give_up(entry, own)
            target_part, verifier_suffix = _claude_limit_notice_context(entry, own)
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'no_backup', 'at': now}
            log_fleet_watch('claude_model_limit_no_backup=%s provider=%s role=%s' % (did, provider, role))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': 'no_backup'})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s paused until %s): no backup model available for %s; failover restart skipped%s'
                % (did, target_part, provider, effective_until, role, verifier_suffix)
            ))
            continue

        backup_agent, backup_model = backup
        start_args = _claude_limit_restart_args(w, did, '', config, backup_agent, backup_model, record=entry, env_names=env_names)
        if not start_args:
            if w is None:
                log_fleet_watch('claude_model_limit_worker_gone=%s provider=%s' % (did, provider))
                _defer_or_escalate(did, entry, own, 'worker_gone', tid)
                continue
            deferred.pop(did, None)
            _claude_limit_mark_give_up(entry, own)
            target_part, verifier_suffix = _claude_limit_notice_context(entry, own)
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'no_start_args', 'at': now}
            log_fleet_watch('claude_model_limit_no_start_args=%s provider=%s' % (did, provider))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': 'no_start_args'})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s paused until %s): missing restart metadata; failover restart skipped%s'
                % (did, target_part, provider, effective_until, verifier_suffix)
            ))
            continue

        if not start_fits_pass(agent_start_cost(backup_agent)):
            log_fleet_watch('claude_model_limit_deadline=%s backup=%s/%s' % (did, backup_agent, backup_model))
            _defer_or_escalate(did, entry, own, 'deadline', tid)
            continue

        try:
            result = run_restart(start_args) if run_restart is not None else rpc_call(*start_args)
        except SEND_ERRORS as exc:
            reason, exit_code = exception_start_failure(exc)
            if exit_code in BABYSIT_DEFERRED_EXITS:
                def_reason = reason or ('exit_%d' % exit_code)
                log_fleet_watch('claude_model_limit_restart_deferred=%s backup=%s/%s rc=%s' % (
                    did, backup_agent, backup_model, def_reason))
                _defer_or_escalate(did, entry, own, def_reason, tid)
                continue
            code = orchestration_failure_log_code(exc)
            deferred.pop(did, None)
            _claude_limit_mark_give_up(entry, own)
            target_part, verifier_suffix = _claude_limit_notice_context(entry, own)
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'start_failed', 'at': now}
            log_fleet_watch('claude_model_limit_restart_failed=%s backup=%s/%s err=%s' % (
                did, backup_agent, backup_model, code))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': 'start_failed'})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s paused until %s): backup restart on %s/%s failed (%s)%s'
                % (did, target_part, provider, effective_until, backup_agent, backup_model, reason or code, verifier_suffix)
            ))
            continue

        if isinstance(result, int) and result != 0:
            if result in BABYSIT_DEFERRED_EXITS:
                log_fleet_watch('claude_model_limit_restart_deferred=%s backup=%s/%s rc=%d' % (
                    did, backup_agent, backup_model, result))
                _defer_or_escalate(did, entry, own, 'start_rc_%d' % result, tid)
                continue
            deferred.pop(did, None)
            _claude_limit_mark_give_up(entry, own)
            target_part, verifier_suffix = _claude_limit_notice_context(entry, own)
            handled[did] = {'model': model, 'until': effective_until, 'restarted': False, 'reason': 'start_rc_%d' % result, 'at': now}
            log_fleet_watch('claude_model_limit_restart_failed=%s backup=%s/%s rc=%d' % (
                did, backup_agent, backup_model, result))
            summary['blocked'].append({'dispatchId': did, 'provider': provider, 'model': model, 'reason': 'start_rc_%d' % result})
            summary['notices'].append(Urgent(
                'claude model limit on %s%s (%s paused until %s): backup restart on %s/%s failed (exit %d)%s'
                % (did, target_part, provider, effective_until, backup_agent, backup_model, result, verifier_suffix)
            ))
            continue

        deferred.pop(did, None)
        if tid:
            restarted_tasks.add(tid)
        if w is None or not worker_terminal_released(w):
            try:
                rel_env = (
                    (w.get('_host') or (remote_environment(w) if worker_is_remote(w, config) else ''))
                    if w is not None else (entry.get('env') or entry.get('host') or '')
                )
                rpc_call('orchestration', 'worker-release', '--dispatch', did, *_env_args(rel_env))
            except SEND_ERRORS:
                pass

        kind = (own or {}).get('kind') or entry.get('kind') or ('verifier' if role == 'qa-sdet' else ('secops' if role == 'secops-finops' else 'restart'))
        record_own_dispatch(state, did, kind, restarted=True, restart_at=now)
        old_row = _own_row(state, did)
        if old_row is not None:
            old_row['restarted'] = True
            old_row['restart_at'] = now
            old_row['startup_handled'] = True
        new_id = dispatch_id_from_start(result)
        if new_id and new_id != did:
            record_own_dispatch(state, new_id, kind, retry_of=did, restart_at=now)
            new_row = _own_row(state, new_id)
            if new_row is not None:
                new_row['quota_retry_of'] = did
                new_row['agent'] = backup_agent
                new_row['model'] = backup_model
                if old_row:
                    new_row.update({
                        k: old_row[k]
                        for k in ('repo', 'pr', 'head', 'avoid_family', 'builder_agent', 'builder_model')
                        if k in old_row
                    })
            if _PASS is not None:
                _PASS.restarted_dispatches.add(new_id)
        count_worker_started()
        count_host_started(host, config)
        handled[did] = {
            'model': model, 'until': effective_until, 'restarted': True,
            'backup': '%s/%s' % (backup_agent, backup_model), 'new_dispatch': new_id, 'at': now,
        }
        log_fleet_watch('claude_model_limit_restart=%s new=%s backup=%s/%s role=%s' % (
            did, new_id or 'unknown', backup_agent, backup_model, role))
        summary['restarted'].append({
            'dispatchId': did, 'newDispatchId': new_id, 'agent': backup_agent,
            'model': backup_model, 'role': role, 'command': start_args,
        })
    return summary


def claude_model_limit_watch(
    config, workers, state=None, now=None,
    read=None, rpc_call=None, pick=None, run_restart=None, pauses_path=None,
):
    """Detect Claude per-model runtime quota limits and run pending backup restarts (#3219).

    Convenience wrapper running claude_model_limit_detect followed by claude_model_limit_restart.
    _main() calls the two steps separately so screen reads happen before remote release and
    backup restarts happen after agy_probe and claude_health_probe (#1968).
    """
    state = state if isinstance(state, dict) else {}
    det = claude_model_limit_detect(
        config, workers, state=state, now=now,
        read=read, rpc_call=rpc_call, pauses_path=pauses_path,
    )
    res = claude_model_limit_restart(
        config, workers, state=state, now=now,
        rpc_call=rpc_call, pick=pick, run_restart=run_restart,
    )
    return {
        'paused': det['paused'],
        'restarted': res['restarted'],
        'blocked': det['blocked'] + res['blocked'],
        'deferred': res['deferred'],
        'notices': det['notices'] + res['notices'],
    }


def persisted_released_ids(state_path):
    """Dispatch ids that earlier passes released (auto_released, remote_reconciled, followup_released) (#1273)."""
    state = _read_json_object(state_path) if state_path else None
    ids = set()
    for key in ('auto_released', 'remote_reconciled', 'followup_released'):
        rows = (state or {}).get(key)
        if isinstance(rows, list):
            ids.update(r for r in rows if isinstance(r, str))
    return ids


def _seat_worker(info, titles):
    evidence = info.get('evidence') if isinstance(info.get('evidence'), dict) else {}
    reason = 'release_unknown' if evidence.get('release_unknown') else str(evidence.get('status') or info.get('category') or '')
    return {'dispatchId': info.get('dispatchId'), 'title': titles.get(info.get('dispatchId'), ''),
            'role': info.get('role'), 'evidence': evidence, 'reason': reason}


def fleet_seat_report(config, config_path=None, state_path=None, workers=None):
    """Live and retained seats per host, with each retained worker named (#1273)."""
    config, _adopted = resolve_pass_config(config or {}, config_path or '')
    if workers is None:
        workers = fetch_workers(config)
    workers = deduplicate_workers(workers)
    titles = {w.get('dispatchId'): w.get('_task_title') or '' for w in workers if isinstance(w, dict)}
    released = persisted_released_ids(state_path)
    env_names = _resolve_env_names(workers, config, None)
    report = {}
    for host, cap in (config.get('host_caps') or {}).items():
        if cap <= 0:
            continue
        receipt = admit(host, config, workers=workers, env_names=env_names, released_ids=released)
        resources = receipt.get('resources') or []
        report[host] = {
            'cap': receipt.get('cap', cap),
            'occupied': receipt.get('occupied'),
            'live_count': receipt.get('live_count', 0),
            'retained_count': receipt.get('retained_count', 0),
            'live_workers': [_seat_worker(r, titles) for r in resources if r.get('category') == 'live'],
            'retained_workers': [_seat_worker(r, titles) for r in resources if r.get('category') != 'live'],
        }
    return report


def format_seat_report(report):
    lines = []
    for host, row in report.items():
        retained = ','.join('%s(%s,%s)' % (w['dispatchId'], w['title'] or w['role'], w['reason'])
                            for w in row['retained_workers']) or 'none'
        lines.append('%s: %s/%s live=%s retained=%s retained_workers=%s' % (
            host, row['occupied'], row['cap'], row['live_count'], row['retained_count'], retained))
    return '\n'.join(lines)


def main():
    # worker-startup.sh checks max_workers only on a hand start; this pass applies it itself (#1957).
    os.environ['FLEET_WATCH'] = '1'
    begin_pass_clock()
    try:
        return _main()
    finally:
        end_pass_clock()


def _main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=False, default=None)
    parser.add_argument('--state', type=Path, required=False)
    parser.add_argument('--admit', type=str, default=None, help='Check host admission under cap')
    parser.add_argument('--admit-local', action='store_true', help='Check coordinator load, memory, and cap admission')
    parser.add_argument('--seats', action='store_true', help='Print live and retained seats per host and exit')
    parser.add_argument('--metrics-digest', type=int, metavar='N', default=None,
                        help='Print the last N hourly metrics lines from the log and exit (#1957)')
    parser.add_argument('--json', action='store_true', help='Emit JSON output')
    parser.add_argument('--babysit-only', action='store_true', help='Run only the babysit dispatch pass')
    parser.add_argument('--babysit-dry-run', action='store_true', help='List babysit dispatches and start nothing')
    parser.add_argument('--sweep-dry-run', action='store_true',
                        help='List the idle orphan terminals the sweep would close and close nothing (#1963)')
    parser.add_argument('--workers-json', type=Path, default=None, help='Worker rows used to read a builder dispatch record')
    parser.add_argument('--next-issue', action='store_true', help='Print the ready issue to start next, in issue scan order, and exit')
    parser.add_argument('--release-worker', metavar='FRAGMENT', default=None,
                        help='Stop, release and close the terminal of the one worker whose id contains FRAGMENT')
    parser.add_argument('--live', action='store_true', help='With --release-worker, allow a live worker')
    parser.add_argument('--heavy-resources', choices=('list', 'teardown'), default=None,
                        help='On this host: list booted simulators, emulators, dev servers and heavy jobs, or with --worktree stop '
                             'the ones that belong to that worktree (#2068)')
    parser.add_argument('--worktree', default=None, help='With --heavy-resources teardown, the worktree path')
    parser.add_argument('--trial-summary', action='store_true', help='Print the standing vs fresh verifier trial report and exit')
    parser.add_argument('--list-worker-children', action='store_true',
                        help='Print the tool commands running under an agent CLI on this host and exit (read only)')
    args = parser.parse_args()

    if args.list_worker_children:
        # The records sim_stall_processes parses, so a coordinator reads them from this host's terminal.
        children = worker_child_processes()
        if children is None:
            # No SIM-END: the coordinator reads this host as not read, never as a host with nothing hung.
            print('SIM-UNREADABLE')
            return 1
        for proc in children:
            print('SIM|%d|%.1f|%d|%s|%s|EOR' % (proc['pid'], proc['cpu'], proc['age'], proc['cwd'], proc['command']))
        print('SIM-END')
        return 0

    if args.heavy_resources:
        if args.heavy_resources == 'list':
            print('\n'.join(format_heavy_resources(heavy_resources_local())))
        else:
            print('\n'.join(teardown_heavy_resources(args.worktree or '')))
        return 0

    if args.metrics_digest is not None:
        for line in metrics_digest(read_log_tail(), args.metrics_digest):
            print(line)
        return 0

    if args.trial_summary:
        print(trial_summary(read_trial_rows()))
        return 0

    if args.release_worker is not None:
        cfg_path = args.config or Path(os.environ.get('FLEET_WATCH_CONFIG') or os.path.expanduser('~/.config/fleet-watch/config.json'))
        config = json.loads(cfg_path.read_text()) if cfg_path.exists() else {}
        config, _adopted = resolve_pass_config(config, cfg_path)
        code, message = release_worker_by_fragment(args.release_worker, config, rpc, sweep_hosts(config), args.live)
        print('release-worker: ' + message, file=sys.stdout if code == 0 else sys.stderr)
        return code

    if args.next_issue:
        if args.config is not None:
            cfg_path = args.config
        else:
            cfg_path = Path(os.environ.get('FLEET_WATCH_CONFIG') or os.path.expanduser('~/.config/fleet-watch/config.json'))
        config = json.loads(cfg_path.read_text()) if cfg_path.exists() else {}
        config, _adopted = resolve_pass_config(config, cfg_path)
        scan = config.get('issue_scan') or {}
        repos = scan.get('repos') or repos_from_roots(scan.get('repo_roots') or config.get('repo_roots'))[0]
        found = next_ready_issue(repos, fetch_ready_issues, config)
        if found is None:
            print('none')
            return 1
        print('%s#%s %s' % (found[0], found[1].get('number'), found[1].get('title') or ''))
        return 0

    if args.admit or args.admit_local or args.seats:
        if args.config is not None:
            cfg_path = args.config
            config = json.loads(args.config.read_text()) if args.config.exists() else {}
        else:
            cfg_env = os.environ.get('FLEET_WATCH_CONFIG') or os.path.expanduser('~/.config/fleet-watch/config.json')
            cfg_path = Path(cfg_env)
            config = json.loads(cfg_path.read_text()) if cfg_path.exists() else {}
        if args.seats:
            report = fleet_seat_report(config, cfg_path, args.state)
            print(json.dumps(report, indent=2) if args.json else format_seat_report(report))
            return 0
        config, _adopted = resolve_pass_config(config, cfg_path)
        target = args.admit if args.admit else (config.get('local_host') or 'local')
        receipt = admit(target, config, released_ids=persisted_released_ids(args.state))
        print(json.dumps(receipt, indent=2))
        return 0 if receipt.get('admitted') else 1

    if not args.config:
        parser.error('--config is required')
    config = json.loads(args.config.read_text())
    config, adopted = resolve_pass_config(config, args.config)
    if adopted is not None:
        print('fleet-watch: using coordinator config %s' % adopted, file=sys.stderr)
    remember_config_mtime(config, adopted or args.config)
    config['_config_path'] = str(adopted or args.config)

    if args.sweep_dry_run:
        # Read only: no state file needed, and no pass lock, so it never blocks or skips a real pass.
        state = json.loads(args.state.read_text()) if args.state and args.state.exists() else {}
        apply_active_run(config)
        try:
            workers = fetch_workers(config)
        except Exception as error:
            print('fleet-watch: Orca workers unavailable: %s' % (repr(error),), file=sys.stderr)
            return 1
        hosts = sweep_hosts(config)
        workers = fleet_rows(config, workers, hosts, rpc, state)
        protect_pass_terminals(config, workers)
        now_dry = time.time()
        orphan_terminal_sweep(config, now_dry, rpc, hosts, workers, dry_run=print)
        finished_worktree_sweep(config, state, now_dry, rpc, hosts, workers, dry_run=print)
        return 0

    if not args.state:
        parser.error('--state is required when --admit is not specified')

    if not args.babysit_dry_run:
        pass_lock = acquire_pass_lock(args.state)
        if pass_lock is None:
            print('fleet-watch: another pass is running on %s; skipping this one' % args.state, file=sys.stderr)
            return 0

    state = json.loads(args.state.read_text()) if args.state.exists() else {}
    if args.babysit_only or args.babysit_dry_run:
        apply_active_run(config)
        workers = []
        if args.workers_json:
            loaded = json.loads(args.workers_json.read_text())
            workers = loaded if isinstance(loaded, list) else []
        else:
            try:
                workers = fetch_workers(config)
            except Exception as error:
                print('fleet-watch: Orca workers unavailable: %s' % (repr(error),), file=sys.stderr)
        dry = bool(args.babysit_dry_run)
        # The default release callback acts on these rows, so they carry their host like a full pass's (#1958).
        workers = fleet_rows(config, workers, [''] if args.workers_json else sweep_hosts(config), rpc, state)
        protect_pass_terminals(config, workers)

        def persist_babysit():
            save_state(args.state, state)

        _babysit_notices, babysit_lines, _babysit_log = babysit_pass(
            config, state, workers, dry_run=dry,
            persist_state=None if dry else persist_babysit,
            sibling_fetch=None if args.workers_json else sibling_run_workers,
        )
        for line in babysit_lines:
            print(line)
        if not dry:
            save_state(args.state, state)
        return 0
    begin_pass_counts()
    # A backup host has coordinator_watch and no runs. That path stays the one that
    # never calls Orca, including when this machine's Orca has other Runs.
    if config.get('coordinator_watch') and not config_runs(config):
        _coordinator, done = coordinator_stage(config, state, args.state)
        if done:
            finish_pass('coordinator watch')
            return 0
    stale_parts = []
    status = bind_pass_config(config)
    if status == 'run':
        state.pop('stale_run_alerted', None)
    if status == 'no-run':
        config['runs'] = []
        stale_parts = stale_coordinator_parts(config, state, config.pop('_stale_runs', []))
        message = '; '.join([NO_COORDINATOR_RUN] + stale_parts)
        print('fleet-watch: ' + message, file=sys.stderr)
        finish_pass(message)
        if stale_parts:
            save_state(args.state, state)
        if not config.get('coordinator_watch'):
            return 1 if stale_parts else 0
    apply_active_run(config)
    if not config_runs(config) and not config.get('coordinator_watch'):
        watched = adopted or args.config
        message = 'config %s has no runs; refusing this pass' % watched
        print('fleet-watch: ' + message, file=sys.stderr)
        finish_pass(message)
        return 1
    coordinator, done = coordinator_stage(config, state, args.state)
    if done:
        finish_pass('coordinator watch')
        return 1 if stale_parts else 0
    pass_start = time.time()
    now = pass_start

    def on_term(_signum, _frame):
        log_killed_pass(pass_start)
        os._exit(143)

    signal.signal(signal.SIGTERM, on_term)
    inv = {'messages': []}
    workers = []
    notices = []
    inventory_ok = True
    holds_ok = True
    pass_phase('inventory')
    try:
        inv = read_orca_inventory(config)
        # One row per dispatch, tagged with its host, read once; every later phase uses this list (#1958).
        workers = fleet_rows(config, inv['workers'], sweep_hosts(config), rpc, state)
        protect_pass_terminals(config, workers)
        notices = alerts(
            config, state, now,
            inv['messages'], workers, inv['alive'], inv['leads'],
        )
        state.pop('orca_inventory_skip_latched', None)
        try:
            notices += gone_remote_dispatch_notices(workers, state, rpc)
            notices += unanswered_ask_notices(state, now, inv['messages'], workers, answered=read_answered_asks(),
                                              read_threads=read_inbox_reply_threads)
            notices += take_ask_reply_lines(state)
            write_open_work(state, workers, config, now, open_work_path(args.state))
        except Exception as error:
            print('fleet-watch: live count check skipped: %s' % (repr(error),), file=sys.stderr)
        try:
            update_done_holds(state, inv['messages'], workers, now, read_full=read_full_inbox_bodies)
        except Exception as error:
            # Without fresh holds nothing may be released this pass.
            holds_ok = False
            print('fleet-watch: done hold check skipped: %s' % (repr(error),), file=sys.stderr)
        try:
            # Inspect failed/stopped Claude workers and write pauses before reconcile_remote_completions closes remote terminals (#3219).
            limit_res = claude_model_limit_detect(config, workers, state=state, now=now)
            if isinstance(limit_res, dict):
                notices += limit_res.get('notices') or []
        except Exception as error:
            print('fleet-watch: claude model limit detect skipped: %s' % (repr(error),), file=sys.stderr)
        try:
            if holds_ok:
                notices += reconcile_remote_completions(config, state, workers, inv['messages'], rpc)
                notices += send_done_hold_notices(state, workers, config, now, rpc)
            for failed in workers:
                enrich_failed_worker_show(failed, state, rpc)
        except Exception as error:
            print('fleet-watch: remote reconcile skipped: %s' % (repr(error),), file=sys.stderr)
    except Exception as error:
        inventory_ok = False
        workers = []
        print('fleet-watch: Orca inventory unavailable: %s' % (repr(error),), file=sys.stderr)
        if not state.get('orca_inventory_skip_latched'):
            notices.append(ORCA_SKIP_NOTICE)
            state['orca_inventory_skip_latched'] = True
    gh_remaining = github_rate_limit_remaining()
    record_github_rate_limit(state, now, gh_remaining)
    gh_read_only = github_budget_read_only(gh_remaining)
    if gh_read_only:
        print(GITHUB_BUDGET_LOG, file=sys.stderr)
        notices.append(GITHUB_BUDGET_LOG)
    if inventory_ok:
        def _notify_bounce(terminal, text):
            if not terminal:
                return
            try:
                rpc('terminal', 'send', '--terminal', terminal, '--text', text, '--enter')
            except SEND_ERRORS as error:
                log_send_failed(terminal, error)

        if not gh_read_only:
            try:
                for line in bounce_builder_dones(
                    inv['messages'], workers, fetch_pr_body, _notify_bounce, state, config, diff_of=fetch_pr_diff,
                ):
                    print('fleet-watch: ' + line)
            except Exception as error:
                print('fleet-watch: builder bounce skipped: %s' % (repr(error),), file=sys.stderr)
        try:
            notices += answered_owner_asks(inv['messages'], workers, state, config)
        except Exception as error:
            print('fleet-watch: owner answer check skipped: %s' % (repr(error),), file=sys.stderr)
    term_times = {}
    term_branches = {}
    term_out = None
    term_title_logs = []
    terminal_list_ok = True
    pass_phase('terminals')
    try:
        term_out = rpc('terminal', 'list', '--json')
        term_times = terminal_last_output_map(term_out)
        term_branches = terminal_branch_map(term_out)
    except SEND_ERRORS:
        terminal_list_ok = False
    term_titles = fleet_terminal_titles(
        config, rpc, local_term_out=term_out, local_read_ok=terminal_list_ok,
        state=state, now=now, log_bits=term_title_logs,
    )
    auto_target, auto_max = work_order_is_auto(config)
    pass_loads = read_fleet_host_loads(config, read_sensor=True) if (auto_target or auto_max) else None
    set_pass_host_loads(pass_loads)
    pass_prs = {}

    def fetch_once(repo):
        if gh_read_only:
            return None
        if repo not in pass_prs:
            pass_prs[repo] = fetch_prs(repo)
        return pass_prs[repo]

    def closed_from_pass(repo):
        rows = fetch_once(repo)
        if not isinstance(rows, list):
            return None
        return [row for row in rows if _babysit_closed(row)]

    pass_phase('release')
    if inventory_ok and holds_ok:
        try:
            def pr_of(repo, number):
                return next(
                    (row for row in (fetch_once(repo) or []) if isinstance(row, dict) and row.get('number') == number),
                    None,
                )

            def board_status(worker, status):
                return set_board_status(rpc, worker, status, worker.get('_host') or '')

            boards = {}

            def board_of(worker):
                env = worker.get('_host') or ''
                if env not in boards:
                    try:
                        listed = rpc('worktree', 'list', *(('--environment', env) if env else ()))
                        boards[env] = {
                            (row.get('path') or '').rstrip('/'): row.get('workspaceStatus') or ''
                            for row in (listed or {}).get('worktrees') or [] if isinstance(row, dict)
                        }
                    except SEND_ERRORS:
                        boards[env] = None
                if boards[env] is None:
                    return None
                return boards[env].get(worker_checkout_path(worker).rstrip('/'), 'absent')

            try:
                for line in relay_done_board(inv['messages'], workers, config, state, board_of, board_status, pr_of):
                    print('fleet-watch: board %s' % line)
            except Exception as error:
                print('fleet-watch: board relay skipped: %s' % (repr(error),), file=sys.stderr)
            freed = release_green_successes(
                inv['messages'], workers, config, state, _release_row, pr_of, set_status=board_status,
            )
            freed += release_dead_followups(workers, state, _release_row)
            for dispatch_id in freed:
                print('fleet-watch: released %s' % dispatch_id)
        except Exception as error:
            print('fleet-watch: auto-release skipped: %s' % (repr(error),), file=sys.stderr)

    pass_phase('pr_notices')
    if not gh_read_only:
        notices += pr_notices(config, state, now, fetch=fetch_once)
    pass_phase('notices')
    notices += usage_notices(config)
    workflow_watch_prior = copy.deepcopy(state.get('workflow_watch') or {})
    cancelled_log = []
    if not gh_read_only:
        cancelled_extra, cancelled_log = cancelled_checks_pass(config, state, now, fetch=fetch_once)
        notices += cancelled_extra
        notices += workflow_notices(config, state, now)
        notices += main_red_notices(config, state, now)
    backup_age = backup_age_seconds(config, now)
    notices += backup_notices(config, state, now)
    heavy_extra, heavy_log = heavy_gate_notices(config, state, now)
    wrap_extra, wrap_log = wrap_up_notices(config, state, now)
    notices += heavy_extra + wrap_extra
    notices += stale_board_notices(config, state, now)
    notices += fleet_pull_after_ship_notices(config, state, now)
    notices += template_pin_notices(config, state, now)
    notices += template_sync_reconcile(config, state, now)
    notices += changelog_fragment_notices(config, state)
    notices += stale_worktree_notices(config, state, now)
    notices += orphan_reaper_notices(config)
    mailbox_log = run_phase('mailbox_alert', lambda: mailbox_alert_pass(config), [])

    def persist_scan_state():
        save_state(args.state, state)

    def idle_seat():
        if not (inventory_ok and terminal_list_ok):
            return [], []
        try:
            return idle_seat_pass(config, state, now, workers, term_times, inv['messages'], rpc)
        except Exception as error:
            print('fleet-watch: idle seat skipped: %s' % (repr(error),), file=sys.stderr)
            return [], []

    def agy_probe_phase():
        try:
            return agy_probe_notices(config, state, now)
        except Exception as error:
            print('fleet-watch: agy probe skipped: %s' % (repr(error),), file=sys.stderr)
            return []

    def claude_health_probe_phase():
        try:
            return claude_health_probe_notices(config, state, now)
        except Exception as error:
            print('fleet-watch: claude health probe skipped: %s' % (repr(error),), file=sys.stderr)
            return []

    def local_network_phase():
        try:
            return local_network_notices(config, state, now)
        except Exception as error:
            print('fleet-watch: local network check skipped: %s' % (repr(error),), file=sys.stderr)
            return []

    def heavy_jobs_phase():
        try:
            heavy_jobs_pass(config, state, now, workers, rpc)
        except Exception as error:
            print('fleet-watch: heavy job report skipped: %s' % (repr(error),), file=sys.stderr)
        return []

    def sim_stall_phase():
        try:
            return sim_stall_pass(config, state, now, workers, rpc)
        except Exception as error:
            print('fleet-watch: simulator stall check skipped: %s' % (repr(error),), file=sys.stderr)
            return []

    # Before the first phase that can start a worker, so a signed out host is marked first (#1968).
    notices += run_phase('agy_probe', agy_probe_phase, [])
    notices += run_phase('claude_health_probe', claude_health_probe_phase, [])
    notices += run_phase('local_network', local_network_phase, [])

    def claude_limit_restart_phase():
        try:
            res = claude_model_limit_restart(config, workers, state=state, now=now)
            return (res.get('notices') or []) if isinstance(res, dict) else []
        except Exception as error:
            print('fleet-watch: claude model limit restart skipped: %s' % (repr(error),), file=sys.stderr)
            return []

    if inventory_ok:
        notices += run_phase('claude_limit_restart', claude_limit_restart_phase, [])
    idle_extra, idle_log = run_phase('idle_seat', idle_seat, ([], []))
    notices += idle_extra
    open_prs_cache = {}

    def fetch_open_once(repo):
        if gh_read_only:
            return None
        if repo not in open_prs_cache:
            open_prs_cache[repo] = fetch_open_prs(repo)
        return open_prs_cache[repo]

    if inventory_ok:
        # Without the pass rows every worker looks gone: no reap, no sweep, and the reaper book is kept.
        notices += run_phase('reap', lambda: start_unknown_reaper(config, state, now, workers, rpc, _release_row), [])
        notices += run_phase('quiet_ready', lambda: quiet_ready_reaper(config, state, now, workers, rpc, _release_row, messages=inv['messages'], holds_ok=holds_ok), [], catch=True)
        notices += run_phase('parked_unread', lambda: parked_unread_pass(config, state, now, workers, rpc), [], catch=True)
        swept = run_phase('sweep', lambda: orphan_terminal_sweep(config, now, rpc, sweep_hosts(config), workers), [])
        if swept:
            print('fleet-watch: closed %d orphan terminal(s): %s' % (len(swept), ' '.join(swept)))
        if not gh_read_only:
            removed_wts = run_phase(
                'worktree_sweep',
                lambda: finished_worktree_sweep(
                    config, state, now, rpc, sweep_hosts(config), workers,
                    pr_fetch=fetch_once, open_pr_fetch=fetch_open_once,
                ),
                [],
                catch=True,
            )
            if removed_wts:
                print('fleet-watch: removed %d finished worktree(s): %s' % (
                    len(removed_wts), ' '.join('%s:%s' % (e or 'local', p) for e, p in removed_wts)))

    pass_phase('babysit')
    if gh_read_only:
        babysit_notices, babysit_lines, babysit_log = [], [], ['github_budget_read_only=1']
        note_scan_stop(state, now, 'github_rate_limit')
        scan_extra, scan_log = [], ['github_budget_read_only=1']
    else:
        babysit_notices, babysit_lines, babysit_log = babysit_pass(
            config, state, workers, persist_state=persist_scan_state,
            now=now, term_times=term_times, pr_fetch=fetch_once, closed_fetch=closed_from_pass,
            pr_state_fetch=fetch_open_prs, sibling_fetch=sibling_run_workers,
            review_runs_fetch=fetch_review_runs, review_run_meta_fetch=fetch_review_run_meta,
            run_rerun=run_gh,
        )
        for line in babysit_lines:
            print(line)
        notices += babysit_notices

        def audit():
            try:
                audit_lines, audit_log = tier0_audit_pass(config, state, now, persist_state=persist_scan_state)
                for line in audit_lines:
                    print(line)
                return audit_log
            except Exception as error:
                print('fleet-watch: tier 0 audit skipped: %s' % (repr(error),), file=sys.stderr)
                return []

        # From here each phase is skipped once the pass is PASS_HARD_END old; deliver and save always run (#1838).
        babysit_log = list(babysit_log) + run_phase('audit', audit, [])
        scan_extra, scan_log = run_phase('issue_scan', lambda: issue_scan_pass(
            config, state, now, workers,
            pr_fetch=fetch_once,
            inventory_ok=inventory_ok,
            persist_state=persist_scan_state,
            workflow_watch_prior=workflow_watch_prior,
            babysit_repos=babysit_dispatch_repos(config),
            terminal_titles=term_titles,
            host_loads=pass_loads,
            messages=inv['messages'] if inventory_ok else None,
            read_full=read_full_inbox_bodies,
        ), ([], []))
        notices += scan_extra
    if inventory_ok and not gh_read_only:
        def tracking_epics():
            try:
                return tracking_epic_pass(config, state, now, workers)
            except Exception as error:
                print('fleet-watch: tracking epic check skipped: %s' % (repr(error),), file=sys.stderr)
                return []

        notices += run_phase('tracking_epics', tracking_epics, [])

        def handoff_pr(repo, number):
            row = next((r for r in (fetch_once(repo) or []) if isinstance(r, dict) and r.get('number') == number), None)
            if row is not None:
                return row
            listed_open = fetch_open_once(repo)
            if not isinstance(listed_open, list):
                return None
            return next((r for r in listed_open if isinstance(r, dict) and r.get('number') == number), False)

        def handoff_closed_issues(repo):
            return {r.get('number') for r in fetch_closed_issue_rows(repo) or [] if isinstance(r, dict)}

        def open_handoffs():
            try:
                return open_handoff_pass(state, now, workers, handoff_pr, handoff_closed_issues,
                                         handoff_escalation_sender(config))
            except Exception as error:
                print('fleet-watch: open handoff check skipped: %s' % (repr(error),), file=sys.stderr)
                return []

        notices += run_phase('open_handoffs', open_handoffs, [])

        def stage_budgets():
            out = []
            try:
                started_rows = worker_durations().read()
            except Exception as error:
                print('fleet-watch: stage budget start times skipped: %s' % (repr(error),), file=sys.stderr)
                started_rows = {}
            nudge = stage_budget_nudger()
            escalate = handoff_escalation_sender(config, subject='stage over budget')
            for repo in babysit_repos(config):
                try:
                    if repo not in open_prs_cache:
                        open_prs_cache[repo] = fetch_open_prs(repo)
                    out += stage_budget_pass(state, now, repo, open_prs_cache[repo], workers,
                                             lambda r, pr: pr_budget_size(r, pr), nudge, escalate, started_rows)
                except Exception as error:
                    print('fleet-watch: stage budget check skipped for %s: %s' % (repo, repr(error)), file=sys.stderr)
            return out

        notices += run_phase('stage_budget', stage_budgets, [])
    status = work_order_status_notice(config, state, now, workers, _PASS.started if _PASS is not None else 0, host_loads=pass_loads)
    if status:
        notices.append(status)
    notices += usage_gate_notices(state, now)
    if inventory_ok:
        try:
            notices += agy_signin_notices(config, workers, now=now)
        except Exception as error:
            print('fleet-watch: agy sign-in check skipped: %s' % (repr(error),), file=sys.stderr)
        try:
            grok_weekly_limit_watch(config, workers, now=now, state=state)
        except Exception as error:
            print('fleet-watch: grok weekly limit check skipped: %s' % (repr(error),), file=sys.stderr)
    stall_extra, stall_log = run_phase('stall', lambda: worker_stall_pass(
        config, state, now, workers, term_times, rpc,
        terminal_list_ok=terminal_list_ok, terminal_branches=term_branches,
        inventory_ok=inventory_ok, pr_list=fetch_once,
        waiting=waiting_on_coordinator(state, workers), reaper=reaper_owned(state)), ([], []))
    notices += stall_extra

    def budget_phase():
        if not (inventory_ok and terminal_list_ok):
            return [], []
        try:
            hung_notices, children = hung_child_pass(config, state, now, workers, rpc)
        except Exception as error:
            print('fleet-watch: hung command check skipped: %s' % (repr(error),), file=sys.stderr)
            hung_notices, children = [], None
        done = {_message_payload(m).get('dispatchId')
                for m in inv['messages'] if isinstance(m, dict) and m.get('type') == 'worker_done'}
        extra, bits = worker_budget_pass(
            config, state, now, workers, term_times, rpc, children=children,
            waiting=waiting_on_coordinator(state, workers), skip=set(reaper_owned(state)) | done)
        return hung_notices + extra, bits

    budget_extra, budget_log = run_phase('budget', budget_phase, ([], []))
    notices += budget_extra
    if inventory_ok:
        notices += run_phase('sim_stall', sim_stall_phase, [])
        notices += run_phase('heavy_jobs', heavy_jobs_phase, [])
    signal_extra, signal_log = run_phase('signal', lambda: worker_signal_pass(
        config, state, now, workers, term_times, terminal_branches=term_branches,
        inventory_ok=inventory_ok, terminal_list_ok=terminal_list_ok), ([], []))
    notices += signal_extra

    def durations():
        if not inventory_ok:
            return [], []
        try:
            return worker_duration_pass(config, state, now, workers, inv['messages'])
        except Exception as error:
            print('fleet-watch: worker limit check skipped: %s' % (repr(error),), file=sys.stderr)
            return [], []

    def ci_hang():
        if gh_read_only:
            return [], []
        try:
            return ci_hang_pass(config, state, now, fetch=fetch_once)
        except Exception as error:
            print('fleet-watch: hung check pass skipped: %s' % (repr(error),), file=sys.stderr)
            return [], []

    limit_extra, limit_log = run_phase('limits', durations, ([], []))
    hang_extra, hang_log = run_phase('ci_hang', ci_hang, ([], []))
    notices += limit_extra + hang_extra

    def nudge():
        if not (inventory_ok and terminal_list_ok):
            return []
        try:
            return unread_nudge_pass(state, now, workers, term_times, inv['messages'], rpc)
        except Exception as error:
            print('fleet-watch: unread nudge skipped: %s' % (repr(error),), file=sys.stderr)
            return []

    nudge_log = run_phase('nudge', nudge, [])
    notices += coordinator
    notices += drain_notices(config)
    pass_phase('deliver')

    duration = time.time() - pass_start
    parts = []
    if duration > PASS_FAIL_LIMIT:
        parts.append('pass failed: %.1fs' % duration)
    else:
        parts.append('pass ok %.1fs' % duration)
    if pass_deadline_line():
        parts.append(pass_deadline_line())
    if not terminal_list_ok:
        parts.append('terminal_list_failed')
    parts.extend(bit for bit in term_title_logs if bit != 'terminal_list_failed=local' or terminal_list_ok)
    if inventory_ok:
        parts.extend(pass_waste_parts(workers))  # read by the hourly metrics line (#1957)
    if backup_age is not None:
        parts.append('backup_age_s=%d' % int(backup_age))
        if backup_age > BACKUP_STALE_LOG:
            parts.append('backup_stale')
    if heavy_log:
        parts.extend(heavy_log)
    if wrap_log:
        parts.extend(wrap_log)
    parts.extend(mailbox_log)
    if stall_log:
        parts.append('stall ' + ','.join(stall_log))
    if budget_log:
        parts.append('budget ' + ','.join(budget_log))
    if signal_log:
        parts.append('signal ' + ','.join(signal_log))
    if limit_log:
        parts.append('limits ' + ','.join(limit_log))
    if hang_log:
        parts.append('ci ' + ','.join(hang_log))
    if cancelled_log:
        parts.append('cancelled ' + ','.join(cancelled_log))
    if nudge_log:
        parts.append('nudge ' + ','.join(nudge_log))
    if idle_log:
        parts.append('idle ' + ','.join(idle_log))
    if babysit_log:
        parts.append('babysit ' + ','.join(babysit_log))
    if scan_log:
        parts.append('scan ' + ','.join(scan_log))
    try:
        if not gh_read_only:
            for repo in babysit_repos(config):
                if pass_deadline_reached():  # the next pass prunes; a fetch here could run past the timeout
                    break
                if repo not in pass_prs and _state_tracks_repo(state, repo):
                    pass_prs[repo] = fetch_prs(repo)
            prune_closed_maps(state, pass_prs, {})
            prune_closed_issues(state, fetch_closed_issue_rows)
            if not pass_deadline_reached():
                try:
                    maybe_log_hourly_metrics(config, state, now)
                except Exception as error:
                    print('fleet-watch: hourly metrics skipped: %s' % (repr(error),), file=sys.stderr)
        enqueue_handoffs(state, handoff_queue_path(args.state), now)
        deliver_notices(config, state, notices, rpc, pass_start)
        if notices:
            print('fleet-watch: ' + '; '.join(str(notice) for notice in notices))
        save_state(args.state, state)
    finally:
        pass_phase(None)
        phases = pass_phases_line()
        # Counts go before the phases so the line ends with them (finish_pass appends counts that are missing).
        finish_pass('; '.join(parts + ([pass_counts_line(), phases] if phases else [])))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
