"""#3341 (Slice A5): tests for script/record-start.py atomic begin/end JSON records and liveness checks."""
from __future__ import annotations

import importlib.util
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
RECORD_START_PATH = ROOT / 'script' / 'record-start.py'

_spec = importlib.util.spec_from_file_location('record_start_mod', RECORD_START_PATH)
rs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rs)


def _wait_for(predicate, timeout=5.0, interval=0.02):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        val = predicate()
        if val:
            return val
        time.sleep(interval)
    return predicate()


class RecordStartCliTests(unittest.TestCase):
    def test_writes_begin_and_end_record_atomically_by_rename(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            started_flag = Path(tmp) / 'started'
            go_flag = Path(tmp) / 'go'
            child_script = Path(tmp) / 'stub.py'
            child_script.write_text(
                'import json, pathlib, sys, time\n'
                'pathlib.Path(sys.argv[1]).write_text("up")\n'
                'deadline = time.monotonic() + 10\n'
                'while not pathlib.Path(sys.argv[2]).exists() and time.monotonic() < deadline:\n'
                '    time.sleep(0.02)\n'
                'print(json.dumps({"dispatchId": "ctx_det1", "terminalId": "term_det1"}))\n'
                'print("final notice line", file=sys.stderr)\n',
                encoding='utf-8',
            )
            key = 'issue:owner/app#42'
            proc = subprocess.Popen(
                [
                    sys.executable, str(RECORD_START_PATH),
                    '--dir', str(rec_dir),
                    '--key', key,
                    '--issue', '42',
                    '--host', 'host-a',
                    '--kind', 'issue',
                    '--repo', 'owner/app',
                    '--', sys.executable, str(child_script), str(started_flag), str(go_flag),
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                self.assertTrue(_wait_for(started_flag.exists), 'child did not start')
                rec_file = rs.record_path(rec_dir, key)
                begin_rec = _wait_for(lambda: rs.read_record(rec_file))
                self.assertIsNotNone(begin_rec)
                self.assertEqual(begin_rec['key'], key)
                self.assertEqual(begin_rec['issue'], 42)
                self.assertEqual(begin_rec['host'], 'host-a')
                self.assertEqual(begin_rec['pid'], proc.pid)
                self.assertTrue(rs.pid_is_alive(begin_rec['pid']))
                self.assertIsInstance(begin_rec['begin_time'], float)
                self.assertIsNone(begin_rec['end_time'])
                self.assertIsNone(begin_rec['exit_code'])
                self.assertEqual(begin_rec['reason'], '')
                self.assertFalse([p for p in rec_dir.iterdir() if p.name.startswith('.tmp-')])

                go_flag.write_text('go', encoding='utf-8')
                rc = proc.wait(timeout=10)
                self.assertEqual(rc, 0)

                end_rec = rs.read_record(rec_file)
                self.assertIsNotNone(end_rec)
                self.assertEqual(end_rec['exit_code'], 0)
                self.assertIsNotNone(end_rec['end_time'])
                self.assertGreaterEqual(end_rec['end_time'], end_rec['begin_time'])
                self.assertEqual(end_rec['reason'], 'final notice line')
                self.assertEqual(end_rec['dispatch_id'], 'ctx_det1')
                self.assertEqual(end_rec['terminal'], 'term_det1')
                self.assertFalse([p for p in rec_dir.iterdir() if p.name.startswith('.tmp-')])
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)

    def test_nonzero_exit_records_exit_code_and_last_reason_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = 'issue:owner/app#7'
            proc = subprocess.run(
                [
                    sys.executable, str(RECORD_START_PATH),
                    '--dir', str(rec_dir),
                    '--key', key,
                    '--issue', '7',
                    '--host', 'local',
                    '--', sys.executable, '-c',
                    'import sys; print("first err", file=sys.stderr); print("real failure reason", file=sys.stderr); sys.exit(7)',
                ],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(proc.returncode, 7)
            rec = rs.read_record(rs.record_path(rec_dir, key))
            self.assertIsNotNone(rec)
            self.assertEqual(rec['exit_code'], 7)
            self.assertIsNotNone(rec['end_time'])
            self.assertEqual(rec['reason'], 'real failure reason')

    def test_json_error_message_preferred_over_plain_stderr(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = 'rework:owner/app#9:aaaaaaaa'
            proc = subprocess.run(
                [
                    sys.executable, str(RECORD_START_PATH),
                    '--dir', str(rec_dir),
                    '--key', key,
                    '--issue', '9',
                    '--host', 'host-b',
                    '--', sys.executable, '-c',
                    'import json, sys; print(json.dumps({"error": {"message": "orca refused start\\nstack"}})); '
                    'print("trailing stderr", file=sys.stderr); sys.exit(2)',
                ],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(proc.returncode, 2)
            rec = rs.read_record(rs.record_path(rec_dir, key))
            self.assertEqual(rec['reason'], 'orca refused start')

    def test_timeout_kills_child_and_writes_end_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = 'issue:owner/app#99'
            t0 = time.monotonic()
            proc = subprocess.run(
                [
                    sys.executable, str(RECORD_START_PATH),
                    '--dir', str(rec_dir),
                    '--key', key,
                    '--issue', '99',
                    '--host', 'local',
                    '--timeout', '0.3',
                    '--', sys.executable, '-c', 'import time; time.sleep(30)',
                ],
                capture_output=True, text=True, timeout=10,
            )
            elapsed = time.monotonic() - t0
            self.assertLess(elapsed, 5.0)
            self.assertEqual(proc.returncode, 1)
            rec = rs.read_record(rs.record_path(rec_dir, key))
            self.assertEqual(rec['exit_code'], 1)
            self.assertIsNotNone(rec['end_time'])
            self.assertIn('timed out', rec['reason'])

    def test_missing_command_writes_failed_end_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = 'issue:owner/app#100'
            proc = subprocess.run(
                [
                    sys.executable, str(RECORD_START_PATH),
                    '--dir', str(rec_dir),
                    '--key', key,
                    '--issue', '100',
                    '--host', 'local',
                    '--', '/nonexistent-binary-for-3341-test',
                ],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(proc.returncode, 0)
            rec = rs.read_record(rs.record_path(rec_dir, key))
            self.assertIsNotNone(rec['end_time'])
            self.assertEqual(rec['exit_code'], 127)
            self.assertTrue(rec['reason'])

    def test_sigterm_terminates_child_and_writes_end_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = 'issue:owner/app#101'
            proc = subprocess.Popen(
                [
                    sys.executable, str(RECORD_START_PATH),
                    '--dir', str(rec_dir),
                    '--key', key,
                    '--issue', '101',
                    '--host', 'local',
                    '--', sys.executable, '-c', 'import time; time.sleep(30)',
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                rec_file = rs.record_path(rec_dir, key)
                self.assertTrue(_wait_for(lambda: rs.read_record(rec_file) is not None))
                proc.send_signal(signal.SIGTERM)
                proc.wait(timeout=10)
                end_rec = rs.read_record(rec_file)
                self.assertIsNotNone(end_rec['end_time'])
                self.assertNotEqual(end_rec['exit_code'], 0)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)


class RecordStartHelpersTests(unittest.TestCase):
    def test_default_records_dir_uses_home_or_env_override(self):
        with patch.dict(os.environ, {'FLEET_WATCH_START_RECORDS_DIR': ''}):
            self.assertEqual(
                rs.default_records_dir(),
                Path.home() / '.local' / 'state' / 'agent-team' / 'start-records',
            )
        with patch.dict(os.environ, {'FLEET_WATCH_START_RECORDS_DIR': '/tmp/custom-records'}):
            self.assertEqual(rs.default_records_dir(), Path('/tmp/custom-records'))

    def test_stale_and_dead_pid_detection(self):
        now = 1_700_000_000.0
        alive_rec = {'key': 'k1', 'pid': os.getpid(), 'begin_time': now - 30, 'end_time': None, 'exit_code': None}
        self.assertEqual(rs.record_is_stale_or_dead(alive_rec, now=now), (False, ''))

        dead_rec = {'key': 'k2', 'pid': 999999, 'begin_time': now - 30, 'end_time': None, 'exit_code': None}
        self.assertEqual(
            rs.record_is_stale_or_dead(dead_rec, now=now, pid_alive_fn=lambda _p: False),
            (True, 'dead_pid'),
        )

        timed_out_rec = {'key': 'k3', 'pid': os.getpid(), 'begin_time': now - 600, 'end_time': None, 'exit_code': None}
        self.assertEqual(rs.record_is_stale_or_dead(timed_out_rec, now=now), (True, 'timeout'))

        finished_rec = {'key': 'k4', 'pid': 999999, 'begin_time': now - 900, 'end_time': now - 850, 'exit_code': 1}
        self.assertEqual(
            rs.record_is_stale_or_dead(finished_rec, now=now, pid_alive_fn=lambda _p: False),
            (False, ''),
        )

    def test_list_records_ignores_tmp_and_corrupt_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp)
            rs.write_record_atomic(rs.record_path(rec_dir, 'k1'), {'key': 'k1', 'pid': 1})
            (rec_dir / '.tmp-partial.json').write_text('{bad', encoding='utf-8')
            (rec_dir / 'corrupt.json').write_text('{not json', encoding='utf-8')
            rows = rs.list_records(rec_dir)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0][1]['key'], 'k1')


if __name__ == '__main__':
    unittest.main()
