import importlib.util
import json
import os
from pathlib import Path
import subprocess
import threading
import time
import unittest
from unittest import mock
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc, live_worker  # noqa: E402
from test_fleet_watch_1216 import row as issue_row  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
from test_fleet_watch_triage import NOW as SCAN_NOW, pick as role_pick  # noqa: E402
from test_fleet_watch_stall import OLD_MS, T0, base_worker, stall_test_config  # noqa: E402

REPO = 'owner/app'
HEAD = 'ab' * 20
NOW = float(T0)


def recorded(name):
    """Load one #990-style reply. Tests do not build an Orca body inline."""
    root = Path(__file__).parent / 'fixtures' / 'fleet-watch'
    matches = sorted(root.glob('orca-*/%s.json' % name))
    if not matches:
        raise AssertionError('recorded reply %s is missing under %s' % (name, root))
    return json.loads(matches[-1].read_text(encoding='utf-8'))


def recorded_body(name):
    raw = recorded(name)
    text = (raw.get('stdout') or raw.get('stderr') or '').strip()
    return json.loads(text)


def recorded_result(name):
    body = recorded_body(name)
    if body.get('ok') is False:
        code = body['error']['code']
        err = fw.OrcaReadError(code)
        err.orca_error_code = code
        raise err
    result = body.get('result')
    return result if isinstance(result, dict) else {}


def recorded_dispatch_id(name='stall-worker-start-ok'):
    return recorded_result(name)['dispatchId']


def start_handle(name='stall-worker-start-ok'):
    return fw.BabysitStartResult(recorded(name)['exit'], '', recorded_dispatch_id(name))


def own_worker(**kw):
    w = base_worker(**kw)
    return w


def mark_own(state, *ids, kind='verifier'):
    bucket = state.setdefault('own_dispatches', {})
    for did in ids:
        bucket.setdefault(did, {'kind': kind})
    return state


class RecordedStartReplies(unittest.TestCase):
    def test_start_parsers_read_the_recorded_dispatch_id(self):
        raw = recorded('stall-worker-start-ok')

        def run(command, **_kwargs):
            return subprocess.CompletedProcess(
                command, raw['exit'], stdout=raw['stdout'], stderr=raw['stderr'])

        babysit = fw.default_babysit_start(['bash', 'worker-startup.sh'], run=run)
        scan = fw.default_issue_scan_start(['bash', 'worker-startup.sh'], run=run)
        self.assertEqual(babysit, 0)
        self.assertEqual(scan, 0)
        self.assertEqual(babysit.dispatch_id, recorded_dispatch_id())
        self.assertEqual(scan.dispatch_id, recorded_dispatch_id())

    def test_failed_reply_names_the_recorded_error_code(self):
        body = recorded_body('stall-worker-start-fail')
        self.assertFalse(body['ok'])
        self.assertEqual(body['error']['code'], 'no_active_sender_terminal')


class OwnDispatchRecord(unittest.TestCase):
    def test_verifier_rework_and_issue_are_recorded_ship_and_sweep_are_not(self):
        did = recorded_dispatch_id()
        state = {}
        root = '/tmp/app-does-not-exist'
        config = {
            'issue_scan': {
                'enabled': True,
                'repos': [REPO],
                'pr_repos': [REPO],
                'run': 'run_x',
                'from_terminal': 'term_coord',
                'host': 'local',
                'agent': 'cursor',
                'model': 'm1',
                'rework_agent': 'cursor',
                'rework_model': 'm1',
                'repo_roots': {REPO: root},
            },
            'host_caps': {'local': 4},
            'runs': [{'id': 'run_x', 'terminal': 'term_coord', 'waiter_pattern': 'w'}],
            'babysit': {'repos': [REPO], 'startup': '/bin/true'},
        }
        head = HEAD
        ready = {
            'number': 3, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head,
            'headRefName': 'ready-branch', 'mergeable': 'MERGEABLE',
            'statusCheckRollup': [{
                'name': 'checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True,
            }],
            'comments': [{'body': 'Verdict: PASS head=%s verifier=ctx_v author=ctx_a' % head}],
            'labels': [], 'body': '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet',
        }
        fix = {
            'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': '1' * 40,
            'headRefName': 'fix-branch', 'mergeable': 'MERGEABLE',
            'comments': [{'body': 'Checks: FAIL head=%s' % ('1' * 40)}],
            'labels': [], 'statusCheckRollup': [],
        }
        brief = (
            '## Acceptance criteria\n- [ ] prove it\n\n'
            '## Out of scope\nother files\n\n## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n'
            '## Verify\nbash script/checks-local.sh\n\n'
            '## Finish\nworker_done.\n'
        )

        def admit(_h, _c, _w):
            return {'admitted': True, 'occupied': 0}

        ship_state = {'issue_scan_backlog_sweep_at': NOW}
        _ship_notices, ship_log = fw.issue_scan_pass(
            config, ship_state, NOW, [],
            list_issues=lambda _repo: [],
            pr_fetch=lambda _repo: [ready],
            gate_check=lambda _c: True,
            admit_fn=admit,
            start_worker=lambda _cmd: start_handle(),
            act=lambda _cmd: 0,
        )
        self.assertTrue(any(bit.startswith('ship_start=') for bit in ship_log), ship_log)
        self.assertNotIn('own_dispatches', ship_state)

        sweep_state = {}
        _sweep_notices, sweep_log = fw.issue_scan_pass(
            config, sweep_state, NOW, [],
            list_issues=lambda _repo: [],
            pr_fetch=lambda _repo: [],
            gate_check=lambda _c: True,
            admit_fn=admit,
            start_worker=lambda _cmd: start_handle(),
            pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
            act=lambda _cmd: 0,
        )
        self.assertTrue(any(bit.startswith('backlog_sweep_start=') for bit in sweep_log), sweep_log)
        self.assertNotIn('own_dispatches', sweep_state)

        rework_state = {'issue_scan_backlog_sweep_at': NOW}
        fw.issue_scan_pass(
            config, rework_state, NOW, [],
            list_issues=lambda _repo: [],
            pr_fetch=lambda _repo: [fix],
            gate_check=lambda _c: True,
            admit_fn=admit,
            start_worker=lambda _cmd: start_handle(),
            act=lambda _cmd: 0,
        )
        self.assertEqual(rework_state['own_dispatches'][did]['kind'], 'rework')

        issue_state = {'issue_scan_backlog_sweep_at': NOW}
        fw.issue_scan_pass(
            config, issue_state, NOW, [],
            list_issues=lambda _repo: [{
                'number': 4,
                'title': 'ticket',
                'body': brief,
                'labels': [{'name': 'ready-for-agent'}],
                'comments': [],
                'createdAt': '2026-01-01T00:00:00Z',
            }],
            pr_fetch=lambda _repo: [],
            gate_check=lambda _c: True,
            admit_fn=admit,
            start_worker=lambda _cmd: start_handle(),
            act=lambda _cmd: 0,
        )
        self.assertEqual(issue_state['own_dispatches'][did]['kind'], 'issue')

        green = {
            'number': 11, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head,
            'headRefName': 'verify-branch', 'mergeable': 'MERGEABLE',
            'statusCheckRollup': [{
                'name': 'checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True,
            }],
            'comments': [{'body': 'Review: PASS head=%s' % head}], 'labels': [], 'body': '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet',
        }
        babysit_state = {}
        _b_notices, b_lines, _b_log = fw.babysit_pass(
            config, babysit_state, [],
            pr_fetch=lambda _repo: [green],
            start_worker=lambda _cmd: start_handle(),
            pick=lambda _role: {'selected': {'provider': 'cursor', 'model': 'grok', 'eligible': True}},
            owner_check=lambda _pr: None,
        )
        self.assertTrue(any('verifier' in line for line in b_lines), b_lines)
        self.assertEqual(babysit_state['own_dispatches'][did]['kind'], 'verifier')


class StallOwnWorkers(unittest.TestCase):
    def test_foreign_stall_is_one_notice_and_never_stops(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if '--retry-of' in args:
                return recorded_result('stall-worker-start-ok')
            return {}

        w = own_worker(dispatchId='disp_foreign')
        state = {}
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], {'term_fix': OLD_MS}, rpc)
        self.assertEqual(calls, [])
        self.assertIn('stall_report=disp_foreign', bits)
        self.assertEqual(len(notices), 1)
        self.assertIn('worker-watch.sh', notices[0])
        self.assertIsInstance(notices[0], fw.Urgent)
        again, bits2 = fw.worker_stall_pass(
            stall_test_config(), state, T0 + 60, [w], {'term_fix': OLD_MS}, rpc)
        self.assertEqual(again, [])
        self.assertNotIn('stall_report=disp_foreign', bits2)

    def test_own_stall_restarts_once_and_records_the_retry(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if '--retry-of' in args:
                return recorded_result('stall-worker-start-ok')
            return {}

        w = own_worker(dispatchId='disp_own')
        state = mark_own({}, 'disp_own')
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], {'term_fix': OLD_MS}, rpc)
        self.assertEqual(notices, [])
        self.assertIn('stall_restart=disp_own', bits)
        stops = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(len(stops), 1)
        self.assertEqual(stops[0][3], 'disp_own')
        starts = [c for c in calls if '--retry-of' in c]
        self.assertEqual(len(starts), 1)
        retry = recorded_dispatch_id()
        self.assertEqual(state['own_dispatches'][retry]['retry_of'], 'disp_own')
        calls.clear()
        fw.worker_stall_pass(
            stall_test_config(), state, T0 + 60, [w], {'term_fix': OLD_MS}, rpc)
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))

    def test_failed_restart_parks_and_reports_once(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if '--retry-of' in args:
                recorded_result('stall-worker-start-fail')
            return {}

        w = own_worker(dispatchId='disp_fail')
        state = mark_own({}, 'disp_fail')
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], {'term_fix': OLD_MS}, rpc)
        self.assertIn('stall_parked=disp_fail', bits)
        self.assertTrue(state['own_dispatches']['disp_fail']['parked'])
        self.assertEqual(len(notices), 1)
        self.assertIn('no_active_sender_terminal', notices[0])
        self.assertIn('disp_fail', notices[0])
        calls.clear()
        again, _bits = fw.worker_stall_pass(
            stall_test_config(), state, T0 + 4000, [w], {'term_fix': OLD_MS}, rpc)
        self.assertEqual(again, [])
        self.assertFalse(any('--retry-of' in c for c in calls))
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))

    def test_silent_retry_parks_once_without_a_second_stop(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if '--retry-of' in args:
                return recorded_result('stall-worker-start-ok')
            return {}

        original = own_worker(dispatchId='disp_own')
        state = mark_own({}, 'disp_own')
        fw.worker_stall_pass(
            stall_test_config(), state, T0, [original], {'term_fix': OLD_MS}, rpc)
        retry_id = recorded_dispatch_id()
        retry = own_worker(
            dispatchId=retry_id, taskId='task_recorded', agentTerminalHandle='term_retry')
        calls.clear()
        later = T0 + 30 * 60
        quiet = int((later - 4000) * 1000)
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, later, [retry],
            {'term_retry': quiet, 'term_fix': quiet}, rpc)
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertIn('stall_parked=%s' % retry_id, bits)
        self.assertEqual(len(notices), 1)
        self.assertIn('still silent after restart', notices[0])
        again, _bits = fw.worker_stall_pass(
            stall_test_config(), state, later + 60, [retry],
            {'term_retry': quiet, 'term_fix': quiet}, rpc)
        self.assertEqual(again, [])


def ready_issue(number, path=None, labels=('ready-for-agent',)):
    out = issue_row(number, labels)
    out['body'] = out['body'].replace('src/foo.sh', path or 'src/%d.sh' % number)
    return out


class StartPass:
    """One issue scan on a fake clock. Starts that overlap share their start time, so a wave costs its slowest start."""

    def __init__(self, issues, elapsed=50.0, seconds=45.0, live=0, host_cap=20, hosts=None, reply=None, **order):
        self.clock = 1_800_000_000.0
        self.began, self.seconds, self.reply = self.clock, seconds, reply
        self.lock, self.running, self.peak = threading.Lock(), 0, 0
        self.commands, self.handles, self.spans = [], [], {}
        self.state = {'issue_scan_backlog_sweep_at': SCAN_NOW}
        config = scan_config('/work/app')
        config['host_caps'] = {'local': host_cap}
        config['work_order'] = order or None
        if hosts:
            config['host_caps'].update(hosts)  # the local host then refuses, so every start goes to one of these
        workers = [live_worker('#%d|fullstack-dev' % n) for n in range(live)]
        with mock.patch.object(fw.time, 'time', lambda: self.clock), mock.patch.object(fw, 'rpc', side_effect=fake_rpc), \
                mock.patch.dict(os.environ):
            os.environ.pop('ORCA_TERMINAL_HANDLE', None)
            fw.begin_pass_counts()  # as main() does: the fleet ceiling counts this pass's starts through it
            fw.begin_pass_clock(now=self.clock)
            self.clock += elapsed
            try:
                _notices, self.bits = fw.issue_scan_pass(
                    config, self.state, SCAN_NOW, workers, pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues),
                    gate_check=lambda _c: True,
                    admit_fn=lambda host, *_a: {'admitted': not hosts or host in hosts, 'occupied': 0, 'reason': 'load'},
                    start_worker=self.start, act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'repo-id',
                    pick_fn=role_pick, list_backlog=lambda _r: 0)
                self.handle_after = os.environ.get('ORCA_TERMINAL_HANDLE')
            finally:
                fw.end_pass_clock()
                fw._PASS = None
        self.elapsed = self.clock - self.began

    def start(self, command):
        with self.lock:
            begin = self.clock
            self.commands.append(command)
            self.handles.append(os.environ.get('ORCA_TERMINAL_HANDLE'))
            self.running += 1
            self.peak = max(self.peak, self.running)
        threading.Event().wait(0.15)  # real time, so every start of the wave has begun before the clock moves
        title = command[command.index('--title') + 1] if '--title' in command else ''
        with self.lock:
            self.running -= 1
            self.clock = max(self.clock, begin + self.seconds)
            self.spans[title] = begin
        return self.reply(command) if self.reply else 0

    def numbers(self, name):
        return [int(bit.split('=')[1].split(':')[0]) for bit in self.bits if bit.startswith(name + '=')]


class IssueStartBudget(unittest.TestCase):
    """#2702/#3184: one pass starts up to 10 ready issues, in overlapping waves of 6."""

    def test_an_idle_fleet_starts_six_in_one_pass_and_holds_the_rest(self):
        run = StartPass([ready_issue(n) for n in range(101, 113)])
        self.assertEqual(run.numbers('issue_start'), list(range(101, 111)), run.bits)
        self.assertEqual(run.numbers('issue_start_budget'), [111, 112], run.bits)
        self.assertEqual(run.peak, fw.ISSUE_START_WAVE)
        self.assertLessEqual(run.elapsed, fw.PASS_HARD_END)

    def test_six_start_across_several_hosts_and_no_host_passes_its_cap(self):
        run = StartPass([ready_issue(n) for n in range(101, 109)], hosts={'host-a': 2, 'host-b': 4})
        hosts = [c[c.index('--on') + 1] for c in run.commands]
        self.assertEqual((hosts.count('host-a'), hosts.count('host-b')), (2, 4), run.bits)

    def test_the_budget_is_read_from_the_config(self):
        run = StartPass([ready_issue(n) for n in range(101, 109)], max_starts_per_pass=2)
        self.assertEqual(run.numbers('issue_start'), [101, 102], run.bits)
        self.assertEqual(run.numbers('issue_start_budget'), list(range(103, 109)), run.bits)
        for bad in (0, -1, True, '6', None):
            with self.subTest(bad=bad), mock.patch.object(fw, '_work_order_warn') as warn:
                self.assertEqual(fw.issue_starts_per_pass({'work_order': {'max_starts_per_pass': bad}}), 10)
                warn.assert_called_once()
        self.assertEqual(fw.issue_starts_per_pass({'work_order': None}), 10)
        example = json.loads((Path(__file__).parent.parent / 'fleet-watch.config.example.json').read_text())
        self.assertEqual(fw.issue_starts_per_pass(example), 10)

    def test_max_workers_stops_the_pass_inside_a_wave(self):
        run = StartPass([ready_issue(n) for n in range(101, 107)], live=16, max_workers=18, target_workers=18, min_active=12, open_pr_ceiling=0)
        self.assertEqual(len(run.commands), 2, run.bits)
        skips = run.state['issue_scan_deferred']['o/r']
        self.assertEqual({n: skips[str(n)]['reason'] for n in range(103, 107)},
                         dict.fromkeys(range(103, 107), fw.MAX_WORKERS_REASON), run.bits)

    def test_a_full_host_never_gets_more_than_its_cap(self):
        run = StartPass([ready_issue(n) for n in range(101, 107)], host_cap=2)
        self.assertEqual(run.numbers('issue_start'), [101, 102], run.bits)

    def test_a_late_pass_stops_before_the_hard_end(self):
        run = StartPass([ready_issue(n) for n in range(101, 109)], elapsed=125.0)
        started, held = run.numbers('issue_start'), run.numbers('issue_start_budget')
        self.assertEqual(started, [101, 102, 103, 104, 105, 106, 107], run.bits)  # wave of 6, then one single start fits
        self.assertEqual(held, [108], run.bits)
        self.assertLessEqual(run.elapsed + fw.START_TAIL, fw.PASS_HARD_END)
        spent = StartPass([ready_issue(n) for n in range(101, 104)], elapsed=200.0)
        self.assertEqual(spent.commands, [])
        self.assertEqual(spent.numbers('issue_start_budget'), [101, 102, 103], spent.bits)

    def test_issues_that_share_files_never_overlap(self):
        run = StartPass([ready_issue(101, 'src/'), ready_issue(102, 'src/a.sh')])
        self.assertEqual(run.numbers('issue_start'), [101, 102], run.bits)
        self.assertEqual(run.peak, 1)

    def test_conflict_rules(self):
        def clash(one, other, repo='o/r', other_repo='o/r'):
            return fw.issue_starts_conflict(repo, ready_issue(1, one), other_repo, ready_issue(2, other))
        self.assertFalse(clash('src/a.sh', 'src/b.sh'))
        self.assertFalse(clash('src/a.sh', 'src/a.sh.bak'))
        self.assertTrue(clash('./src/a.sh', 'src/a.sh'))
        self.assertTrue(clash('src/*.sh', 'src/a.sh'))
        self.assertFalse(clash('src/a.sh', 'src/a.sh', other_repo='o/other'))
        self.assertFalse(clash('src/a.sh', 'src/b.sh', other_repo='o/dotfiles'))
        nothing = dict(ready_issue(2), body='no file list')
        self.assertTrue(fw.issue_starts_conflict('o/r', ready_issue(1), 'o/r', nothing))

    def test_only_one_start_of_a_wave_may_take_grok(self):
        run = StartPass([ready_issue(n) for n in range(101, 104)])
        self.assertEqual(sorted(fw.start_may_take_grok(c) for c in run.commands), [False, False, True])

    def test_the_coordinator_handle_is_set_for_the_whole_wave_and_removed_after(self):
        run = StartPass([ready_issue(n) for n in range(101, 104)])
        self.assertEqual(run.handles, ['term_coord'] * 3)
        self.assertIsNone(run.handle_after)

    def test_each_start_of_a_wave_keeps_its_own_result(self):
        def reply(command):
            text = ' '.join(command)
            if '#102' in text:
                return fw.BabysitStartResult(4, 'worker-startup: refused: pull lock busy, another start is refreshing /work/app')
            return fw.BabysitStartResult(1, 'boom') if '#103' in text else 0
        run = StartPass([ready_issue(n) for n in range(101, 105)], reply=reply)
        self.assertEqual(run.numbers('issue_start'), [101, 104], run.bits)
        self.assertEqual(run.numbers('issue_start_deferred'), [102], run.bits)
        self.assertEqual(run.numbers('issue_start_fail'), [103], run.bits)

    def test_a_crash_in_one_start_still_records_the_others(self):
        def reply(command):
            if '#101' in ' '.join(command):
                raise RuntimeError('start crashed')
            return 0
        seen = []
        real = fw.remember_started_dispatch
        with mock.patch.object(fw, 'remember_started_dispatch', side_effect=lambda *a: seen.append(a) or real(*a)), \
                self.assertRaises(RuntimeError):
            StartPass([ready_issue(n) for n in range(101, 104)], reply=reply)
        self.assertEqual(len(seen), 2)

    def test_the_timeout_signal_ends_a_pass_while_a_wave_waits(self):
        code = (
            'import importlib.util, os, signal, sys, time\n'
            'spec = importlib.util.spec_from_file_location("fw", sys.argv[1])\n'
            'fw = importlib.util.module_from_spec(spec)\n'
            'spec.loader.exec_module(fw)\n'
            'signal.signal(signal.SIGTERM, lambda *_a: os._exit(143))\n'
            'def start(_command):\n'
            '    print("up", flush=True)\n'
            '    time.sleep(30)\n'
            'fw.run_start_wave(start, [[], [], []])\n')
        child = subprocess.Popen([sys.executable, '-c', code, str(Path(fw.__file__))], stdout=subprocess.PIPE, text=True)
        self.addCleanup(child.stdout.close)
        self.addCleanup(child.kill)
        for _ in range(3):
            self.assertEqual(child.stdout.readline().strip(), 'up')
        began = time.monotonic()
        child.terminate()
        self.assertEqual(child.wait(timeout=10), 143)
        self.assertLess(time.monotonic() - began, 5)


if __name__ == '__main__':
    unittest.main()
