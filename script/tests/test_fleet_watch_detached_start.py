"""#3341 (Slice A5): detached starts via record-start.py, failure settlement one pass later,
dead-pid seat release + reconcile requeue, host cap enforcement, and freest-host placement."""
from __future__ import annotations

import contextlib
import importlib.util
import json
import os
import signal
import stat
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parents[2]
FW_PATH = ROOT / 'script' / 'fleet-watch.py'
RS_PATH = ROOT / 'script' / 'record-start.py'

_fw_spec = importlib.util.spec_from_file_location('fleet_watch_detached_3341', FW_PATH)
fw = importlib.util.module_from_spec(_fw_spec)
_fw_spec.loader.exec_module(fw)

_rs_spec = importlib.util.spec_from_file_location('record_start_3341', RS_PATH)
rs = importlib.util.module_from_spec(_rs_spec)
_rs_spec.loader.exec_module(rs)

REPO = 'owner/app'
NOW = 1_700_000_000.0


def valid_brief(path='src/a.py'):
    return (
        'Refs #1\n'
        'Grill approved: owner 2026-12-30\n'
        '## Allowed files\n'
        '- %s\n\n'
        '## Acceptance\n'
        '- [ ] works\n\n'
        '## Out of scope\n'
        '- none\n\n'
        '## Verify\n'
        '- `python3 -m unittest`\n'
    ) % path


def make_issue(number, path=None, labels=('ready-for-agent', 'P2')):
    return {
        'number': number,
        'title': 'feat: item %d' % number,
        'body': valid_brief(path or ('src/f%d.py' % number)),
        'comments': [],
        'labels': [{'name': n} for n in labels],
        'createdAt': '2026-01-01T00:00:0%dZ' % (number % 10),
        'updatedAt': '2026-01-01T00:00:00Z',
    }


def make_pr(number, head='a' * 40, branch='dev/pr-9'):
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'headRefName': branch,
        'statusCheckRollup': [],
        'comments': [{'body': 'Checks: FAIL head=%s\nunit test broke' % head}],
        'labels': [],
    }


def write_stub_script(directory, name, body):
    path = Path(directory) / name
    path.write_text('#!/usr/bin/env bash\n' + body, encoding='utf-8')
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return str(path)


def wait_for(predicate, timeout=8.0, interval=0.03):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        val = predicate()
        if val:
            return val
        time.sleep(interval)
    return predicate()


def _pid_and_pgid_gone(pid):
    if rs.pid_is_alive(pid):
        return False
    try:
        os.killpg(pid, 0)
        return False
    except OSError:
        return True


def kill_recorded_pids(records_dir):
    wait_for(
        lambda: all(r.get('pid') or rs.record_is_finished(r) for _p, r in rs.list_records(records_dir)),
        timeout=5.0,
    )
    me = os.getpid()
    killed = []
    for _p, rec in rs.list_records(records_dir):
        pid = rec.get('pid')
        if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0 or pid == me:
            continue
        killed.append(pid)
        if not rs.record_is_finished(rec):
            try:
                os.killpg(pid, signal.SIGKILL)
            except OSError:
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
    for pid in killed:
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
    if killed:
        def _kill_and_check():
            all_gone = True
            for pid in killed:
                if _pid_and_pgid_gone(pid):
                    continue
                all_gone = False
                try:
                    os.killpg(pid, signal.SIGKILL)
                except OSError:
                    pass
            return all_gone

        wait_for(_kill_and_check, timeout=5.0)


@contextlib.contextmanager
def temp_records_workspace():
    with tempfile.TemporaryDirectory() as tmp:
        rec_dir = Path(tmp) / 'records'
        try:
            yield tmp, rec_dir
        finally:
            kill_recorded_pids(rec_dir)


def scan_config(root, startup, host_caps=None, local_host=None, work_order=None):
    cfg = {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_x',
            'from_terminal': 'term_coord',
            'host': 'local',
            'agent': 'claude',
            'model': 'sonnet',
            'startup': startup,
            'repo_roots': {REPO: str(root)},
            'backlog_sweep_interval_seconds': 10 ** 9,
        },
        'host_caps': dict(host_caps or {'local': 8}),
    }
    if local_host:
        cfg['local_host'] = local_host
    if work_order is not None:
        cfg['work_order'] = work_order
    return cfg


class DetachedStartsTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()
        fw.begin_pass_counts()
        self.addCleanup(setattr, fw, '_PASS', None)
        self._patches = [
            patch.object(fw, 'run_gh', return_value=0),
            patch.object(fw, 'lint_issue_body', return_value=('clean', [])),
            patch.object(fw, 'brief_lint_missing', return_value=[]),
            patch.object(fw, '_host_maps_repo', return_value=True),
        ]
        for p in self._patches:
            p.start()
            self.addCleanup(p.stop)

    def test_six_60s_stubbed_starts_launch_all_six_under_120s(self):
        with temp_records_workspace() as (tmp, rec_dir):
            tmp_path = Path(tmp)
            stub = write_stub_script(tmp, 'slow-startup.sh', 'sleep 60\n')

            cfg = scan_config(tmp, stub, host_caps={'local': 6})
            issues = [make_issue(n) for n in range(1, 7)]
            state = {'issue_scan_backlog_sweep_at': NOW}

            fw.begin_pass_counts()
            t0 = time.monotonic()
            _notices, bits = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 6},
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            elapsed = time.monotonic() - t0
            self.assertLess(elapsed, 120.0, 'detached pass should not wait for 60s starts')
            self.assertLess(elapsed, 15.0, '6 detached launches should finish in seconds')
            launched = [b for b in bits if b.startswith('issue_launch=')]
            self.assertEqual(launched, ['issue_launch=%d' % n for n in range(1, 7)], bits)
            records = rs.list_records(rec_dir)
            self.assertEqual(len(records), 6)
            self.assertTrue(
                wait_for(lambda: all(r.get('pid') for _p, r in rs.list_records(rec_dir))),
                'all 6 record-start processes should write live pids',
            )
            pids = []
            for _p, rec in rs.list_records(rec_dir):
                self.assertIsNone(rec['end_time'])
                self.assertTrue(rs.pid_is_alive(rec['pid']))
                pids.append(rec['pid'])
        self.assertFalse(tmp_path.exists(), 'temp workspace should stay removed after teardown')
        for pid in pids:
            self.assertFalse(rs.pid_is_alive(pid), 'detached start pid %d should be killed before tempdir cleanup' % pid)

    def test_killed_pass_after_launch_does_not_double_start_on_next_pass(self):
        with temp_records_workspace() as (tmp, rec_dir):
            tmp_path = Path(tmp)
            count_file = tmp_path / 'launches.log'
            stub = write_stub_script(
                tmp, 'slow-count.sh',
                'echo 1 >> %s\nsleep 60\n' % json.dumps(str(count_file)),
            )

            cfg = scan_config(tmp, stub, host_caps={'local': 4})
            issues = [make_issue(42)]

            # Pass 1 launches detached; simulate SIGKILL right after launch by discarding state completely.
            _n1, bits1 = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 4},
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertIn('issue_launch=42', bits1)
            self.assertTrue(wait_for(lambda: count_file.exists() and len(count_file.read_text().splitlines()) == 1))

            # Pass 2 starts with a fresh state (as if Pass 1 died before save_state).
            fw.begin_pass_counts()
            state2 = {'issue_scan_backlog_sweep_at': NOW + 30}
            _n2, bits2 = fw.issue_scan_pass(
                cfg, state2, NOW + 30, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 4},
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertFalse([b for b in bits2 if b.startswith('issue_launch=')], bits2)
            self.assertEqual(len(count_file.read_text().splitlines()), 1)
            pids = [rec['pid'] for _p, rec in rs.list_records(rec_dir) if rec.get('pid')]
            self.assertEqual(len(pids), 1)
        self.assertFalse(tmp_path.exists(), 'temp workspace should stay removed after teardown')
        for pid in pids:
            self.assertFalse(rs.pid_is_alive(pid), 'detached start pid %d should be killed before tempdir cleanup' % pid)

    def test_nonzero_exit_gives_same_labels_and_notice_one_pass_later(self):
        with temp_records_workspace() as (tmp, rec_dir):
            stub = write_stub_script(
                tmp, 'fail-startup.sh',
                'echo "worker-startup: exploded badly" >&2\nexit 1\n',
            )
            cfg = scan_config(tmp, stub, host_caps={'local': 4})
            issues = [make_issue(17)]
            state = {'issue_scan_backlog_sweep_at': NOW}
            acts1 = []

            notices1, bits1 = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 4},
                act=lambda cmd: acts1.append(cmd) or 0,
                records_dir=rec_dir,
            )
            self.assertIn('issue_launch=17', bits1)
            self.assertEqual(acts1, [], 'no failure relabel during Pass 1 launch')

            key = fw.start_record_key('issue', REPO, 17)
            rec_file = rs.record_path(rec_dir, key)
            self.assertTrue(
                wait_for(lambda: (rs.read_record(rec_file) or {}).get('end_time') is not None),
                'record-start.py did not finish',
            )

            # Pass 2 settles the finished failure record with the same labels, park, and notice as today.
            fw.begin_pass_counts()
            acts2 = []
            fw.begin_pass_counts()
            notices2, bits2 = fw.issue_scan_pass(
                cfg, state, NOW + 60, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 4},
                act=lambda cmd: acts2.append(cmd) or 0,
                records_dir=rec_dir,
            )
            self.assertTrue(any(b.startswith('issue_start_fail=17:') for b in bits2), bits2)
            self.assertIn('worker-startup: exploded badly', ' '.join(bits2))
            self.assertTrue(
                any('issue' in c and 'edit' in c and '17' in c and 'needs-triage' in ' '.join(c) for c in acts2),
                acts2,
            )
            self.assertTrue(
                any('17' in str(n) and 'exploded badly' in str(n) for n in notices2),
                notices2,
            )
            self.assertFalse(rec_file.exists(), 'settled record should be cleaned up')
            self.assertTrue(any(k.startswith('issue|%s|17|' % REPO) for k in state.get('parked') or {}))

    def test_successful_issue_rework_and_refill_settle_on_next_pass(self):
        with temp_records_workspace() as (tmp, rec_dir):
            stub = write_stub_script(
                tmp, 'ok-startup.sh',
                'echo \'{"dispatchId": "ctx_ok99", "terminalId": "term_ok99"}\'\n',
            )
            cfg = scan_config(
                tmp, stub, host_caps={'local': 6},
                work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'backlog_floor': 12},
            )
            cfg['issue_scan']['backlog_sweep_interval_seconds'] = 60
            head = 'b' * 40
            prs = [make_pr(9, head=head)]
            issues = [make_issue(5)]
            state = {}
            acts = []

            _n1, bits1 = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: prs,
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 6},
                act=lambda cmd: acts.append(cmd) or 0,
                pick_fn=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                records_dir=rec_dir,
            )
            self.assertIn('rework_launch=9', bits1)
            self.assertIn('issue_launch=5', bits1)
            self.assertIn('backlog_sweep_launch=architect-pm', bits1)

            self.assertTrue(
                wait_for(lambda: len(rs.list_records(rec_dir)) == 3 and all(
                    rs.record_is_finished(r) for _p, r in rs.list_records(rec_dir)
                )),
                'all three detached starts should finish',
            )

            fw.begin_pass_counts()
            notices2, bits2 = fw.issue_scan_pass(
                cfg, state, NOW + 30, [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: prs,
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 6},
                act=lambda cmd: acts.append(cmd) or 0,
                records_dir=rec_dir,
            )
            self.assertIn('issue_start=5', bits2)
            self.assertIn('rework_start=%s' % head[:8], bits2)
            self.assertIn('backlog_sweep_start=architect-pm', bits2)
            self.assertEqual(rs.list_records(rec_dir), [])
            self.assertTrue(state.get('issue_scan_rework', {}).get(REPO, {}).get(head))
            self.assertIn(5, state.get('issue_scan_started', {}).get(REPO, []))
            self.assertEqual(state.get('issue_scan_backlog_sweep_at'), NOW + 30)
            self.assertTrue(any('issue %s #5' % REPO in str(n) for n in notices2), notices2)

    def test_dead_pid_record_frees_seat_and_reconcile_requeues_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = fw.start_record_key('issue', REPO, 42)
            rec_file = rs.record_path(rec_dir, key)
            rs.write_record_atomic(rec_file, {
                'key': key,
                'issue': 42,
                'host': 'local',
                'pid': 999999,
                'begin_time': NOW - 60,
                'end_time': None,
                'exit_code': None,
                'reason': '',
                'kind': 'issue',
                'repo': REPO,
            })

            cfg = scan_config(tmp, '/bin/true', host_caps={'local': 1})
            in_prog_row = make_issue(42, labels=(fw.ISSUE_CLAIM_LABEL, 'P1'))
            state = {'issue_scan_pending': {REPO: [42]}, 'issue_scan_backlog_sweep_at': NOW}
            acts = []

            # First dead start -> frees seat and requeues status:進行中 -> ready-for-agent immediately.
            bits, changed = fw.reconcile_pass(
                cfg, state, NOW, [],
                list_open=lambda _r: [in_prog_row],
                list_prs=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0,
                has_unpushed_work=lambda *_a: False,
                records_dir=rec_dir,
                pid_alive_fn=lambda _pid: False,
            )
            self.assertIn('reconcile=42:%s:ready-for-agent' % fw.ISSUE_CLAIM_LABEL, bits)
            self.assertTrue(any(b.startswith('start_record_dead=%s:dead_pid' % key) for b in bits), bits)
            self.assertFalse(rec_file.exists(), 'dead start record must be removed to free seat')
            self.assertIn(REPO, changed)

            # Seat on local (cap 1) is now free, so a ready issue can launch on it.
            starts = []
            _n, scan_bits = fw.issue_scan_pass(
                cfg, state, NOW + 5, [],
                list_issues=lambda _r: [make_issue(42, labels=('ready-for-agent', 'P1'))],
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 1},
                start_worker=lambda cmd: starts.append(cmd) or 0,
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertEqual(len(starts), 1, scan_bits)

            # Second dead start on the same body -> moves to needs-triage (requeued only once).
            rs.write_record_atomic(rec_file, {
                'key': key,
                'issue': 42,
                'host': 'local',
                'pid': 999998,
                'begin_time': NOW - 60,
                'end_time': None,
                'exit_code': None,
                'reason': '',
                'kind': 'issue',
                'repo': REPO,
            })
            bits2, _ = fw.reconcile_pass(
                cfg, state, NOW + 120, [],
                list_open=lambda _r: [in_prog_row],
                list_prs=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0,
                has_unpushed_work=lambda *_a: False,
                records_dir=rec_dir,
                pid_alive_fn=lambda _pid: False,
            )
            self.assertIn('reconcile=42:%s:needs-triage' % fw.ISSUE_CLAIM_LABEL, bits2)
            self.assertFalse(rec_file.exists())

    def test_ten_minute_timeout_without_end_also_frees_seat_and_requeues(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            key = fw.start_record_key('issue', REPO, 55)
            rec_file = rs.record_path(rec_dir, key)
            rs.write_record_atomic(rec_file, {
                'key': key,
                'issue': 55,
                'host': 'local',
                'pid': os.getpid(),  # alive pid, but 10+ minutes old
                'begin_time': NOW - 601,
                'end_time': None,
                'exit_code': None,
                'reason': '',
                'kind': 'issue',
                'repo': REPO,
            })
            cfg = scan_config(tmp, '/bin/true', host_caps={'local': 1})
            row = make_issue(55, labels=(fw.ISSUE_CLAIM_LABEL, 'P2'))
            bits, _ = fw.reconcile_pass(
                cfg, {}, NOW, [],
                list_open=lambda _r: [row],
                list_prs=lambda _r: [],
                act=lambda _c: 0,
                has_unpushed_work=lambda *_a: False,
                records_dir=rec_dir,
            )
            self.assertIn('reconcile=55:%s:ready-for-agent' % fw.ISSUE_CLAIM_LABEL, bits)
            self.assertTrue(any(b.startswith('start_record_dead=%s:timeout' % key) for b in bits), bits)
            self.assertFalse(rec_file.exists())

    def test_in_flight_detached_start_counts_against_host_cap(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_dir = Path(tmp) / 'records'
            # Local cap is 2: 1 live occupied + 1 in-flight detached start -> 0 free seats on local!
            rs.write_record_atomic(rs.record_path(rec_dir, 'issue:%s#10' % REPO), {
                'key': 'issue:%s#10' % REPO,
                'issue': 10,
                'host': 'local',
                'pid': os.getpid(),
                'begin_time': NOW - 20,
                'end_time': None,
                'exit_code': None,
                'reason': '',
                'kind': 'issue',
                'repo': REPO,
            })
            cfg = scan_config(tmp, '/bin/true', host_caps={'local': 2})
            starts = []
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [make_issue(11)],
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 1, 'cap': 2},
                start_worker=lambda cmd: starts.append(cmd) or 0,
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertEqual(starts, [], bits)
            self.assertIn('issue_deferred=11:host_cap', bits)

            # Remote host-a cap 2 with 1 occupied + 1 in-flight -> spills to host-b instead of exceeding host-a's cap.
            rs.write_record_atomic(rs.record_path(rec_dir, 'issue:%s#12' % REPO), {
                'key': 'issue:%s#12' % REPO,
                'issue': 12,
                'host': 'host-a',
                'pid': os.getpid(),
                'begin_time': NOW - 15,
                'end_time': None,
                'exit_code': None,
                'reason': '',
                'kind': 'issue',
                'repo': REPO,
            })
            cfg2 = scan_config(tmp, '/bin/true', host_caps={'local': 1, 'host-a': 2, 'host-b': 2})
            starts2 = []
            _n2, bits2 = fw.issue_scan_pass(
                cfg2, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [make_issue(13)],
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda h, _c, _w: (
                    {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'}
                    if h == 'local' else {'admitted': True, 'occupied': 1 if h == 'host-a' else 0, 'cap': 2}
                ),
                repo_id_lookup=lambda h, _r: 'id-' + h,
                start_worker=lambda cmd: starts2.append(cmd) or 0,
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertEqual(len(starts2), 1, bits2)
            self.assertEqual(starts2[0][starts2[0].index('--on') + 1], 'host-b', bits2)

    def test_unhandled_review_fail_pr_does_not_block_ready_issues_or_p0(self):
        """Blocker 1: start_fail_pm must not shadow the issue_scan_started dict."""
        with temp_records_workspace() as (tmp, rec_dir):
            stub = write_stub_script(
                tmp, 'ok-startup.sh',
                'echo \'{"dispatchId": "ctx_ok", "terminalId": "term_ok"}\'\n',
            )
            cfg = scan_config(tmp, stub, host_caps={'local': 6})
            head = 'c' * 40
            failed_pr = {
                'number': 90,
                'state': 'OPEN',
                'isDraft': False,
                'headRefOid': head,
                'headRefName': 'dev/pr-90',
                'body': 'Closes #900',
                'statusCheckRollup': [],
                'comments': [{
                    'body': 'Review: FAIL head=%s\nmissing check' % head,
                    'createdAt': '2026-12-30T01:00:00Z',
                    'url': 'https://github.com/%s/pull/90#issuecomment-1' % REPO,
                }],
                'labels': [],
            }
            p0_issue = make_issue(21, path='src/p0.py', labels=('ready-for-agent', 'P0'))
            p2_issue = make_issue(22, path='src/p2.py', labels=('ready-for-agent', 'P2'))
            state = {'issue_scan_backlog_sweep_at': NOW}

            fw.begin_pass_counts()
            _notices, bits = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: [p0_issue, p2_issue],
                pr_fetch=lambda _r: [failed_pr],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 6},
                act=lambda _c: 0,
                pick_fn=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                records_dir=rec_dir,
            )
            self.assertIn('issue_launch=21', bits, bits)
            self.assertIn('issue_launch=22', bits, bits)
            self.assertIsInstance(state.get('issue_scan_started'), dict)
            self.assertTrue(
                wait_for(lambda: len(rs.list_records(rec_dir)) == 2 and all(
                    rs.record_is_finished(r) for _p, r in rs.list_records(rec_dir)
                )),
                'both detached starts should finish',
            )

    def test_detached_rework_branch_checked_out_on_host_a_retries_on_host_b(self):
        """Blocker 2 (rework): checked-out refusal on host-a excludes host-a and retries on host-b."""
        with temp_records_workspace() as (tmp, rec_dir):
            log_file = Path(tmp) / 'calls.log'
            stub = write_stub_script(
                tmp, 'rework-startup.sh',
                'echo "$*" >> %s\n'
                'case " $* " in\n'
                '  *" --on host-a "*) echo "worker-startup: refused: PR #9 branch dev/pr-9 is already checked out at /work/wt" >&2; exit 2 ;;\n'
                '  *) echo \'{"dispatchId": "ctx_rw_b", "terminalId": "term_rw_b"}\'; exit 0 ;;\n'
                'esac\n' % json.dumps(str(log_file)),
            )
            cfg = scan_config(tmp, stub, host_caps={'local': 2, 'host-a': 4, 'host-b': 4})
            head = 'd' * 40
            prs = [make_pr(9, head=head, branch='dev/pr-9')]
            state = {'issue_scan_backlog_sweep_at': NOW}

            def admit(h, _c, _w):
                if h == 'local':
                    return {'admitted': False, 'occupied': 2, 'cap': 2, 'reason': 'load 12.0 >= 8.0'}
                return {'admitted': True, 'occupied': 0, 'cap': 4}

            # Pass 1: tie between host-a and host-b picks host-a first (config order), fails with checked-out.
            fw.begin_pass_counts()
            _n1, bits1 = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: prs,
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, _r: 'id-' + h,
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertIn('rework_launch=9', bits1, bits1)
            self.assertIn('issue_scan_placed=host-a', bits1, bits1)
            rec_file = rs.record_path(rec_dir, fw.start_record_key('rework', REPO, 9, head))
            self.assertTrue(
                wait_for(lambda: rs.record_is_finished(rs.read_record(rec_file) or {})),
                'host-a rework record did not finish',
            )

            # Pass 2: settles host-a refusal, remembers host-a excluded, and places retry on host-b.
            fw.begin_pass_counts()
            _n2, bits2 = fw.issue_scan_pass(
                cfg, state, NOW + 60, [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: prs,
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, _r: 'id-' + h,
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertTrue(any(b.startswith('rework_deferred=9:') and 'already checked out' in b for b in bits2), bits2)
            self.assertIn('issue_scan_placed=host-b', bits2, bits2)
            self.assertIn('rework_launch=9', bits2, bits2)
            self.assertFalse(state.get('parked'))
            self.assertEqual(state.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('9', 0), 0)
            self.assertTrue(
                wait_for(lambda: (rs.read_record(rec_file) or {}).get('exit_code') == 0),
                'host-b rework record did not finish with exit 0',
            )

            # Pass 3: settles host-b success and prunes the exclusion entry.
            fw.begin_pass_counts()
            _n3, bits3 = fw.issue_scan_pass(
                cfg, state, NOW + 120, [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: prs,
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, _r: 'id-' + h,
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertIn('rework_start=%s' % head[:8], bits3, bits3)
            self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
            self.assertFalse(state.get('issue_scan_pr_branch_excluded'))
            calls = log_file.read_text(encoding='utf-8').splitlines()
            self.assertEqual(len(calls), 2, calls)
            self.assertIn('--on host-a', calls[0])
            self.assertIn('--on host-b', calls[1])

    def test_detached_fix_round_branch_checked_out_on_local_retries_on_host_b(self):
        """Blocker 2 (fix-round): checked-out refusal on local excludes local and retries on host-b."""
        with temp_records_workspace() as (tmp, rec_dir):
            log_file = Path(tmp) / 'calls.log'
            stub = write_stub_script(
                tmp, 'fix-startup.sh',
                'echo "$*" >> %s\n'
                'case " $* " in\n'
                '  *" --on host-b "*) echo \'{"dispatchId": "ctx_fix_b", "terminalId": "term_fix_b"}\'; exit 0 ;;\n'
                '  *) echo "worker-startup: refused: PR #9 branch dev/pr-9 is already checked out at /work/wt" >&2; exit 2 ;;\n'
                'esac\n' % json.dumps(str(log_file)),
            )
            cfg = scan_config(tmp, stub, host_caps={'local': 4, 'host-b': 4})
            head = 'e' * 40
            fix_pr = {
                'number': 9,
                'state': 'OPEN',
                'isDraft': False,
                'headRefOid': head,
                'headRefName': 'dev/pr-9',
                'body': 'Closes #5\nBuilder: agent=claude model=opus',
                'statusCheckRollup': [],
                'comments': [{
                    'body': 'Review: FAIL head=%s\nmissing check' % head,
                    'createdAt': '2026-12-30T01:00:00Z',
                    'url': 'https://github.com/%s/pull/9#issuecomment-1' % REPO,
                }],
                'labels': [],
            }
            fix_issue = make_issue(5, path='src/fix.py', labels=('ready-for-agent', 'P1'))
            fix_issue['body'] = fix_issue['body'] + '\n## Fix round\n- [ ] fix review blocker\n'
            state = {'issue_scan_backlog_sweep_at': NOW}
            acts = []

            def admit(_h, _c, _w):
                return {'admitted': True, 'occupied': 0, 'cap': 4}

            # Pass 1: local is free, launches fix-round locally, fails with already checked out.
            fw.begin_pass_counts()
            _n1, bits1 = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: [fix_issue],
                pr_fetch=lambda _r: [fix_pr],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, _r: 'id-' + h,
                act=lambda cmd: acts.append(list(cmd)) or 0,
                records_dir=rec_dir,
            )
            self.assertIn('issue_launch=5', bits1, bits1)
            rec_file = rs.record_path(rec_dir, fw.start_record_key('issue', REPO, 5))
            self.assertTrue(
                wait_for(lambda: rs.record_is_finished(rs.read_record(rec_file) or {})),
                'local fix-round record did not finish',
            )

            # Pass 2: settles local refusal without parking or needs-triage, excludes local, launches on host-b.
            fw.begin_pass_counts()
            _n2, bits2 = fw.issue_scan_pass(
                cfg, state, NOW + 60, [],
                list_issues=lambda _r: [fix_issue],
                pr_fetch=lambda _r: [fix_pr],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, _r: 'id-' + h,
                act=lambda cmd: acts.append(list(cmd)) or 0,
                records_dir=rec_dir,
            )
            self.assertTrue(any(b.startswith('issue_start_deferred=5:') and 'already checked out' in b for b in bits2), bits2)
            self.assertIn('issue_scan_placed=host-b', bits2, bits2)
            self.assertIn('issue_launch=5', bits2, bits2)
            self.assertFalse(any('needs-triage' in cmd for cmd in acts), acts)
            self.assertFalse(state.get('parked'))
            self.assertEqual(state.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('9', 0), 0)
            self.assertTrue(
                wait_for(lambda: (rs.read_record(rec_file) or {}).get('exit_code') == 0),
                'host-b fix-round record did not finish with exit 0',
            )

            # Pass 3: settles host-b success, counts round, and clears exclusion.
            fw.begin_pass_counts()
            _n3, bits3 = fw.issue_scan_pass(
                cfg, state, NOW + 120, [],
                list_issues=lambda _r: [fix_issue],
                pr_fetch=lambda _r: [fix_pr],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, _r: 'id-' + h,
                act=lambda cmd: acts.append(list(cmd)) or 0,
                records_dir=rec_dir,
            )
            self.assertIn('issue_start=5', bits3, bits3)
            self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
            self.assertTrue(state['issue_scan_rework'][REPO][head])
            self.assertFalse(state.get('issue_scan_pr_branch_excluded'))
            calls = log_file.read_text(encoding='utf-8').splitlines()
            self.assertEqual(len(calls), 2, calls)
            self.assertNotIn('--on', calls[0])
            self.assertIn('--on host-b', calls[1])
            self.assertIn('--pr 9', calls[1])
            self.assertIn('--repo %s' % REPO, calls[1])

    def test_pr_branch_exclusion_expires_prunes_on_head_or_close_and_does_not_block_other_issues(self):
        """Exclusion prunes on expiry/head change/PR close, and an unplaceable fix-round never blocks other issues."""
        with temp_records_workspace() as (tmp, rec_dir):
            stub = write_stub_script(
                tmp, 'ok-startup.sh',
                'echo \'{"dispatchId": "ctx_ok", "terminalId": "term_ok"}\'\n',
            )
            head = 'f' * 40
            state = {'issue_scan_backlog_sweep_at': NOW}
            fw.pr_branch_excluded_mark(state, REPO, 9, 'local', head=head, branch='dev/pr-9', now=NOW)
            self.assertEqual(
                fw.pr_branch_excluded_hosts(state, REPO, 9, head=head, branch='dev/pr-9', now=NOW + 10),
                {'local'},
            )
            # Only local exists and it is excluded for PR #9: fix-round #5 defers, but unrelated issue #6 still launches!
            cfg = scan_config(tmp, stub, host_caps={'local': 4})
            fix_pr = {
                'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'dev/pr-9',
                'body': 'Closes #5', 'statusCheckRollup': [], 'labels': [],
                'comments': [{'body': 'Review: FAIL head=%s\nfix' % head, 'createdAt': '2026-12-30T01:00:00Z',
                              'url': 'https://github.com/%s/pull/9#issuecomment-1' % REPO}],
            }
            fix_issue = make_issue(5, path='src/fix.py', labels=('ready-for-agent', 'P0'))
            fix_issue['body'] = fix_issue['body'] + '\n## Fix round\n- [ ] fix\n'
            other_issue = make_issue(6, path='src/other.py', labels=('ready-for-agent', 'P2'))
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, state, NOW + 10, [],
                list_issues=lambda _r: [fix_issue, other_issue],
                pr_fetch=lambda _r: [fix_pr],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 4},
                act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertIn('issue_deferred=5:branch_checked_out', bits, bits)
            self.assertIn('issue_launch=6', bits, bits)
            self.assertTrue(
                wait_for(lambda: len(rs.list_records(rec_dir)) == 1 and all(
                    rs.record_is_finished(r) for _p, r in rs.list_records(rec_dir)
                )),
            )

            # Expiry prunes the exclusion.
            self.assertEqual(
                fw.pr_branch_excluded_hosts(
                    state, REPO, 9, head=head, branch='dev/pr-9',
                    now=NOW + fw.PR_BRANCH_EXCLUDED_TTL_SECONDS + 1,
                ),
                set(),
            )
            self.assertFalse(state.get('issue_scan_pr_branch_excluded'))

            # Head change prunes the exclusion.
            fw.pr_branch_excluded_mark(state, REPO, 9, 'host-a', head=head, branch='dev/pr-9', now=NOW)
            self.assertEqual(
                fw.pr_branch_excluded_hosts(state, REPO, 9, head='1' * 40, branch='dev/pr-9', now=NOW + 5),
                set(),
            )
            self.assertFalse(state.get('issue_scan_pr_branch_excluded'))

            # PR close prunes the exclusion via prune_closed_maps.
            fw.pr_branch_excluded_mark(state, REPO, 9, 'host-a', head=head, branch='dev/pr-9', now=NOW)
            fw.prune_closed_maps(state, {REPO: [{'number': 9, 'state': 'MERGED'}]}, {})
            self.assertFalse(state.get('issue_scan_pr_branch_excluded'))


class FreestHostPlacementTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()
        fw.begin_pass_counts()
        self.addCleanup(setattr, fw, '_PASS', None)
        self._patches = [
            patch.object(fw, 'run_gh', return_value=0),
            patch.object(fw, 'lint_issue_body', return_value=('clean', [])),
            patch.object(fw, 'brief_lint_missing', return_value=[]),
            patch.object(fw, '_host_maps_repo', return_value=True),
        ]
        for p in self._patches:
            p.start()
            self.addCleanup(p.stop)

    def _run_remote(self, host_caps, occupied, issues):
        fw.begin_pass_counts()
        cfg = scan_config('/tmp/app', '/bin/true', host_caps=host_caps)
        starts = []

        def admit(h, _c, _w):
            if h == 'local':
                return {'admitted': False, 'occupied': host_caps['local'], 'cap': host_caps['local'], 'reason': 'host_cap'}
            return {'admitted': True, 'occupied': occupied.get(h, 0), 'cap': host_caps[h]}

        _n, bits = fw.issue_scan_pass(
            cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda _r: issues,
            pr_fetch=lambda _r: [],
            list_claimed=lambda _r: [],
            gate_check=lambda _c: True,
            admit_fn=admit,
            repo_id_lookup=lambda h, _r: 'id-' + h,
            start_worker=lambda cmd: starts.append(cmd) or 0,
            act=lambda _c: 0,
        )
        return [cmd[cmd.index('--on') + 1] for cmd in starts], bits

    def test_chooses_host_with_more_free_seats_and_tie_keeps_config_order(self):
        # host-b has 3 free seats vs host-a's 1 free seat -> host-b chosen first.
        hosts, bits = self._run_remote(
            {'local': 1, 'host-a': 4, 'host-b': 4},
            {'host-a': 3, 'host-b': 1},
            [make_issue(1)],
        )
        self.assertEqual(hosts, ['host-b'], bits)

        # Tie (both have 2 free seats) -> config order picks host-a first, then host-b for the 2nd start.
        hosts_tie, bits_tie = self._run_remote(
            {'local': 1, 'host-a': 4, 'host-b': 4},
            {'host-a': 2, 'host-b': 2},
            [make_issue(1), make_issue(2), make_issue(3)],
        )
        self.assertEqual(hosts_tie, ['host-a', 'host-b', 'host-a'], bits_tie)

    def test_overflow_host_selection_picks_freest_with_config_order_tiebreak(self):
        cfg = {'local_host': 'coord', 'host_caps': {'coord': 2, 'host-a': 4, 'host-b': 6}}
        workers = [
            {'dispatchId': 'd1', 'dispatchStatus': 'running', 'projection': {'host': {'id': 'host-a'}}},
            {'dispatchId': 'd2', 'dispatchStatus': 'running', 'projection': {'host': {'id': 'host-a'}}},
            {'dispatchId': 'd3', 'dispatchStatus': 'running', 'projection': {'host': {'id': 'host-b'}}},
        ]
        # host-a has 2 free (4-2), host-b has 5 free (6-1) -> host-b wins.
        self.assertEqual(fw._first_admitted_overflow_host('local', cfg, workers), 'host-b')

        # Tie: host-a cap 4 occ 0 (4 free), host-b cap 4 occ 0 (4 free) -> host-a wins (config order).
        cfg_tie = {'local_host': 'coord', 'host_caps': {'coord': 2, 'host-a': 4, 'host-b': 4}}
        self.assertEqual(fw._first_admitted_overflow_host('local', cfg_tie, []), 'host-a')


if __name__ == '__main__':
    unittest.main()
