#!/usr/bin/env python3
"""Run a worker start command and record its begin and end state atomically by rename (#3341).

Each invocation writes one JSON file in the records folder (default
``~/.local/state/agent-team/start-records/``) when it begins and again when it ends,
using a temp file in the same directory followed by ``os.replace`` so readers never
observe a partial write.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

STALE_SECONDS = 600.0
LAUNCH_GRACE_SECONDS = 30.0
DEFAULT_TIMEOUT_SECONDS = 180.0
_SAFE_KEY_RE = re.compile(r'[^A-Za-z0-9._-]+')


def default_records_dir() -> Path:
    override = (os.environ.get('FLEET_WATCH_START_RECORDS_DIR') or '').strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / '.local' / 'state' / 'agent-team' / 'start-records'


def record_filename(key: str) -> str:
    slug = _SAFE_KEY_RE.sub('_', str(key or 'start')).strip('_')[:80] or 'start'
    digest = hashlib.sha256(str(key or '').encode('utf-8')).hexdigest()[:12]
    return f'{slug}_{digest}.json'


def record_path(records_dir: str | Path, key: str) -> Path:
    return Path(records_dir).expanduser() / record_filename(key)


def write_record_atomic(path: str | Path, record: dict) -> Path:
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(record, sort_keys=True) + '\n'
    fd, tmp_name = tempfile.mkstemp(prefix='.tmp-', suffix='.json', dir=str(target.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, str(target))
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return target


def read_record(path: str | Path) -> dict | None:
    try:
        raw = Path(path).read_text(encoding='utf-8')
        data = json.loads(raw)
    except (OSError, ValueError, TypeError):
        return None
    return data if isinstance(data, dict) else None


def list_records(records_dir: str | Path) -> list[tuple[Path, dict]]:
    folder = Path(records_dir).expanduser()
    if not folder.is_dir():
        return []
    out: list[tuple[Path, dict]] = []
    try:
        entries = sorted(folder.iterdir(), key=lambda p: p.name)
    except OSError:
        return []
    for entry in entries:
        if entry.name.startswith('.') or entry.suffix != '.json' or not entry.is_file():
            continue
        data = read_record(entry)
        if data is not None:
            out.append((entry, data))
    return out


def pid_is_alive(pid) -> bool:
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def record_is_finished(record: dict) -> bool:
    return record.get('end_time') is not None or record.get('exit_code') is not None


def record_is_stale_or_dead(
    record: dict,
    now: float | None = None,
    stale_seconds: float = STALE_SECONDS,
    pid_alive_fn=None,
) -> tuple[bool, str]:
    """Return ``(True, reason)`` when an unfinished record timed out or its pid exited."""
    if not isinstance(record, dict) or record_is_finished(record):
        return False, ''
    now_ts = time.time() if now is None else float(now)
    begin = record.get('begin_time')
    age = None
    if begin is not None:
        try:
            age = now_ts - float(begin)
        except (TypeError, ValueError):
            age = None
    if age is not None and age >= stale_seconds:
        return True, 'timeout'
    pid = record.get('pid')
    if pid is None:
        if age is not None and age >= min(LAUNCH_GRACE_SECONDS, stale_seconds):
            return True, 'dead_pid'
        return False, ''
    alive = pid_is_alive if pid_alive_fn is None else pid_alive_fn
    if not alive(pid):
        return True, 'dead_pid'
    return False, ''


def _json_error_message(text: str) -> str:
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
        if isinstance(data, dict):
            err = data.get('error')
            msg = err.get('message') if isinstance(err, dict) else (err if isinstance(err, str) else None)
            if isinstance(msg, str) and msg.strip():
                first = msg.strip().splitlines()[0].strip()
                return re.sub(r'[,;\s]+', ' ', first).strip()[:160]
        idx = max(end, start + 1)


def extract_reason(stderr: str, stdout: str = '') -> str:
    """First line of Orca's error.message, else the last non-empty stderr/stdout line."""
    for text in (stdout, stderr):
        message = _json_error_message(text)
        if message:
            return message
    for text in (stderr, stdout):
        lines = [line.strip() for line in (text or '').splitlines() if line.strip()]
        if lines:
            return re.sub(r'[,;\s]+', ' ', lines[-1]).strip()[:160]
    return ''


def _find_json_str(data, keys: tuple[str, ...]) -> str:
    if isinstance(data, dict):
        for key in keys:
            val = data.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
        for val in data.values():
            found = _find_json_str(val, keys)
            if found:
                return found
    elif isinstance(data, list):
        for item in data:
            found = _find_json_str(item, keys)
            if found:
                return found
    return ''


def extract_dispatch_id(stdout: str) -> str:
    raw = stdout if isinstance(stdout, str) else ''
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
        found = _find_json_str(data, ('dispatchId', 'dispatch_id'))
        if found:
            return found
        idx = max(end, start + 1)


def extract_terminal(stdout: str) -> str:
    raw = stdout if isinstance(stdout, str) else ''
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
        found = _find_json_str(data, ('terminalId', 'terminalHandle', 'terminal'))
        if found:
            return found
        idx = max(end, start + 1)


def parse_issue_value(raw):
    if raw is None:
        return None
    if isinstance(raw, int) and not isinstance(raw, bool):
        return raw
    text = str(raw).strip()
    if not text:
        return None
    if text.isdigit():
        return int(text)
    return text


def run_recorded(
    command: list[str],
    *,
    key: str,
    records_dir: str | Path | None = None,
    issue=None,
    host: str = 'local',
    kind: str = '',
    repo: str = '',
    timeout: float = DEFAULT_TIMEOUT_SECONDS,
    now_fn=time.time,
) -> tuple[int, dict]:
    folder = default_records_dir() if records_dir is None else Path(records_dir).expanduser()
    target = record_path(folder, key)
    begin_ts = float(now_fn())
    record = {
        'key': str(key),
        'issue': parse_issue_value(issue),
        'host': str(host or 'local'),
        'pid': os.getpid(),
        'begin_time': begin_ts,
        'end_time': None,
        'exit_code': None,
        'reason': '',
        'dispatch_id': '',
        'terminal': '',
        'kind': str(kind or ''),
        'repo': str(repo or ''),
    }
    write_record_atomic(target, record)

    proc = None
    terminated_by_signal = False

    def _on_term(_signum, _frame):
        nonlocal terminated_by_signal
        terminated_by_signal = True
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass

    prev_term = None
    if hasattr(signal, 'SIGTERM'):
        try:
            prev_term = signal.signal(signal.SIGTERM, _on_term)
        except ValueError:
            prev_term = None

    stdout = ''
    stderr = ''
    exit_code = 1
    reason = ''
    try:
        proc = subprocess.Popen(
            list(command),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            stdout, stderr = proc.communicate(timeout=timeout)
            exit_code = int(proc.returncode if proc.returncode is not None else 1)
            reason = extract_reason(stderr, stdout)
        except subprocess.TimeoutExpired:
            proc.kill()
            try:
                stdout, stderr = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                stdout, stderr = '', ''
            exit_code = 1
            reason = 'timed out after %ds' % int(timeout)
        if terminated_by_signal and exit_code == 0:
            exit_code = 143
            if not reason:
                reason = 'terminated by SIGTERM'
    except OSError as exc:
        exit_code = 127
        reason = extract_reason(str(exc))
    finally:
        if prev_term is not None:
            try:
                signal.signal(signal.SIGTERM, prev_term)
            except ValueError:
                pass

    end_record = dict(
        record,
        end_time=float(now_fn()),
        exit_code=exit_code,
        reason=reason,
        dispatch_id=extract_dispatch_id(stdout),
        terminal=extract_terminal(stdout),
    )
    write_record_atomic(target, end_record)
    return exit_code, end_record


def _parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description='Run a start command and write atomic begin/end JSON records.')
    parser.add_argument('--key', required=True, help='Unique start key for the record file.')
    parser.add_argument('--issue', default=None, help='Issue or PR number associated with this start.')
    parser.add_argument('--host', default='local', help='Host where the worker is being started.')
    parser.add_argument('--dir', dest='records_dir', default=None, help='Directory for start record JSON files.')
    parser.add_argument('--kind', default='', help='Start kind (issue, rework, refill).')
    parser.add_argument('--repo', default='', help='Repository owner/name.')
    parser.add_argument('--timeout', type=float, default=DEFAULT_TIMEOUT_SECONDS, help='Command timeout in seconds.')
    parser.add_argument('command', nargs=argparse.REMAINDER, help='Command to run (prefix with --).')
    args = parser.parse_args(argv)
    cmd = list(args.command or [])
    if cmd and cmd[0] == '--':
        cmd = cmd[1:]
    if not cmd:
        parser.error('command is required after --')
    args.command = cmd
    return args


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(argv)
    exit_code, _rec = run_recorded(
        args.command,
        key=args.key,
        records_dir=args.records_dir,
        issue=args.issue,
        host=args.host,
        kind=args.kind,
        repo=args.repo,
        timeout=args.timeout,
    )
    if exit_code < 0:
        return 128 + abs(exit_code)
    return exit_code & 0xFF


if __name__ == '__main__':
    raise SystemExit(main())
