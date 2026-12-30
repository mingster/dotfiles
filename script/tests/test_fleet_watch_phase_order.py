"""#3332: early recovery phase order (open_handoffs + stall before babysit) and shared 30 s budget."""
import contextlib
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_phase_order', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

isolated_main_env = fleet_watch_test_env.isolated_main_env

T0 = 1_700_000_000.0
OLD_MS = int((T0 - 4000) * 1000)
REPO = 'o/r'
STALL_RUNS = [{'id': 'run_fixture', 'terminal': 'term_stall_sender', 'waiter_pattern': 'fw-stall-wait'}]


class Clock:
    def __init__(self, start=T0):
        self.now = float(start)

    def __call__(self):
        return self.now


def stall_config():
    return {'runs': list(STALL_RUNS), 'worker_stall': {'label_repo': REPO}}


def stalled_worker(did, term, task_id=None, worktree='/p', pr=99, title=None):
    row = {
        'dispatchId': did,
        'taskId': task_id or ('task_' + did),
        'runId': 'run_fixture',
        'terminalState': 'retained',
        'dispatchStatus': 'dispatched',
        'agentTerminalHandle': term,
        'githubPullRequestNumber': pr,
        'agent': 'claude',
        'resource': {'worktreeId': 'repo-x::' + worktree},
        'projection': {
            'host': {'id': 'local'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        },
    }
    if title:
        row['_task_title'] = title
    return row


def phase_order_from_line(log_line):
    match = re.search(r'phases ([^;\n]+)', log_line)
    assert match, f'missing phases in log line: {log_line!r}'
    entries = match.group(1).split(' starts=')[0].split(',')
    return [entry.split('=')[0] for entry in entries if '=' in entry]


class EarlyRecoveryPhaseOrder(unittest.TestCase):
    def test_slow_issue_scan_still_runs_open_handoffs_and_stall_before_babysit(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
                'worker_stall': {'label_repo': REPO},
            }))
            clock = Clock(T0)
            ran = []
            logged_lines = []

            def tick(name, seconds, ret):
                def _fn(*_a, **_k):
                    ran.append(name)
                    clock.now += seconds
                    return ret
                return _fn

            def rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {'workers': [], 'terminals': [], 'tasks': [], 'worktrees': []}

            with isolated_main_env(directory), contextlib.ExitStack() as stack:
                stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                stack.enter_context(patch.object(fw.time, 'time', clock))
                stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                stack.enter_context(patch.object(fw, 'alerts', return_value=[]))
                stack.enter_context(patch.object(fw, 'fetch_prs', return_value=[]))
                stack.enter_context(patch.object(fw, 'open_handoff_pass', side_effect=tick('open_handoffs', 1.0, [])))
                stack.enter_context(patch.object(fw, 'worker_stall_pass', side_effect=tick('stall', 1.0, ([], []))))
                stack.enter_context(patch.object(fw, 'babysit_pass', side_effect=tick('babysit', 1.0, ([], [], []))))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', side_effect=tick('issue_scan', 260.0, ([], []))))
                stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'deliver_notices', return_value=None))
                stack.enter_context(patch.object(fw, 'finish_pass', side_effect=logged_lines.append))
                stack.enter_context(patch.object(fw, 'github_rate_limit_remaining', return_value=5000))
                stack.enter_context(patch.object(fw, 'agy_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_health_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'local_network_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_model_limit_detect', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'claude_model_limit_restart', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'start_unknown_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'quiet_ready_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_terminal_sweep', side_effect=tick('sweep', 0.5, [])))
                stack.enter_context(patch.object(fw, 'idle_seat_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'stage_budget_pass', side_effect=tick('stage_budget', 1.0, [])))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)

            self.assertIn('open_handoffs', ran)
            self.assertIn('stall', ran)
            self.assertNotIn('stage_budget', ran)
            self.assertEqual(len(logged_lines), 1)
            phases = phase_order_from_line(logged_lines[0])
            self.assertIn('sweep', phases)
            self.assertIn('open_handoffs', phases)
            self.assertIn('stall', phases)
            self.assertIn('babysit', phases)
            self.assertLess(phases.index('sweep'), phases.index('open_handoffs'))
            self.assertLess(phases.index('open_handoffs'), phases.index('stall'))
            self.assertLess(phases.index('stall'), phases.index('babysit'))
            self.assertIn('pass deadline 250s: skipped', logged_lines[0])
            skipped_phases = logged_lines[0].split('pass deadline 250s: skipped ', 1)[1].split(';', 1)[0].split(',')
            self.assertNotIn('open_handoffs', skipped_phases)
            self.assertNotIn('stall', skipped_phases)
            self.assertIn('stage_budget', skipped_phases)

    def test_unreadable_inventory_skips_stall_stops_nothing_and_logs_reason(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if args[:2] == ('orchestration', 'inbox'):
                raise RuntimeError('inventory unreadable')
            return {}

        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'w'}],
                'worker_stall': {'label_repo': REPO},
            }))
            state_path.write_text(json.dumps({'worker_stall': {'task_x': {'restarted': True}}}))
            log_path = Path(directory) / 'fleet-watch-test.log'
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw.time, 'time', return_value=T0):
                self.assertEqual(fw.main(), 0)
            self.assertFalse(any(c[:2] in (('orchestration', 'worker-stop'), ('orchestration', 'worker-release')) for c in calls))
            text = log_path.read_text()
            self.assertIn('orca_inventory_failed_stall_skipped', text)
            saved = json.loads(state_path.read_text())
            self.assertIn('task_x', saved.get('worker_stall', {}))


class EarlyRecoveryBudget(unittest.TestCase):
    def test_constant_is_30_seconds(self):
        self.assertEqual(fw.EARLY_RECOVERY_SECONDS, 30.0)

    def test_three_stalled_workers_budget_handles_one_finishes_in_flight_and_rotates_next_pass(self):
        clock = Clock(T0)
        workers = [
            stalled_worker('d1', 't1'),
            stalled_worker('d2', 't2'),
            stalled_worker('d3', 't3'),
        ]
        term_times = {'t1': OLD_MS, 't2': OLD_MS, 't3': OLD_MS}
        state = {'own_dispatches': {'d1': {'kind': 'verifier'}, 'd2': {'kind': 'verifier'}, 'd3': {'kind': 'verifier'}}}
        cfg = stall_config()

        def make_rpc(events):
            def rpc(*args):
                if args[:2] == ('orchestration', 'worker-stop'):
                    did = args[3]
                    events.append(('stop', did))
                    clock.now += 20.0  # still inside 30 s budget
                    return {}
                if '--retry-of' in args:
                    did = args[args.index('--retry-of') + 1]
                    events.append(('start', did))
                    clock.now += 15.0  # crosses 30 s during the restart; must finish completely
                    return {'dispatchId': 'new_' + did}
                return {}
            return rpc

        with patch.object(fw.time, 'time', clock):
            # Pass 1: handles d1 completely (both stop and start), stops before d2, logs deadline.
            pass1_events = []
            _n1, bits1 = fw.worker_stall_pass(
                cfg, state, T0, workers, term_times, make_rpc(pass1_events),
                deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(pass1_events, [('stop', 'd1'), ('start', 'd1')])
            self.assertIn('early_recovery_deadline=stall', bits1)

            # Pass 2: rotates to d2 (not d1), handles d2 completely, stops before d3.
            pass2_events = []
            _n2, bits2 = fw.worker_stall_pass(
                cfg, state, T0 + 300, workers, term_times, make_rpc(pass2_events),
                deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(pass2_events, [('stop', 'd2'), ('start', 'd2')])
            self.assertIn('early_recovery_deadline=stall', bits2)

            # Pass 3: rotates to d3, handles d3 completely.
            pass3_events = []
            _n3, bits3 = fw.worker_stall_pass(
                cfg, state, T0 + 600, workers, term_times, make_rpc(pass3_events),
                deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(pass3_events, [('stop', 'd3'), ('start', 'd3')])
            self.assertIn('early_recovery_deadline=stall', bits3)

    def test_ladder_workers_rotate_without_pruning_unvisited_ladder_entries(self):
        clock = Clock(T0)
        window = fw.stall_idle_limit_seconds(stall_config())
        since = T0 - 4 * window
        nudged_at = T0 - 2 * window
        workers = [
            stalled_worker('b1', 't1', pr=None, title='#101|fullstack-dev'),
            stalled_worker('b2', 't2', pr=None, title='#102|fullstack-dev'),
            stalled_worker('b3', 't3', pr=None, title='#103|fullstack-dev'),
        ]
        term_times = {'t1': int(since * 1000), 't2': int(since * 1000), 't3': int(since * 1000)}
        state = {
            'own_dispatches': {'b1': {'kind': 'issue'}, 'b2': {'kind': 'issue'}, 'b3': {'kind': 'issue'}},
            'stall_ladder': {
                'b1': {'since': since, 'head': 'abc', 'nudged_at': nudged_at},
                'b2': {'since': since, 'head': 'abc', 'nudged_at': nudged_at},
                'b3': {'since': since, 'head': 'abc', 'nudged_at': nudged_at},
            },
        }
        released = []

        def fake_stop_release(_rpc, _w, did, _env):
            released.append(did)
            clock.now += 35.0
            return ''

        with patch.object(fw.time, 'time', clock), \
                patch.object(fw, 'stop_and_release_stalled', side_effect=fake_stop_release):
            _n1, bits1 = fw.worker_stall_pass(
                stall_config(), state, T0, workers, term_times, lambda *_a: {},
                act=lambda _c: 0, head_of=lambda _w: 'abc', holds_work=lambda _w: False,
                pr_list=lambda _r: [], deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(released, ['b1'])
            self.assertIn('early_recovery_deadline=stall', bits1)
            self.assertIn('b2', state['stall_ladder'])
            self.assertIn('b3', state['stall_ladder'])

            # Pass 2 with b1 already gone still handles b2 next and preserves b3.
            _n2, bits2 = fw.worker_stall_pass(
                stall_config(), state, T0 + 300, workers[1:], term_times, lambda *_a: {},
                act=lambda _c: 0, head_of=lambda _w: 'abc', holds_work=lambda _w: False,
                pr_list=lambda _r: [], deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(released, ['b1', 'b2'])
            self.assertIn('early_recovery_deadline=stall', bits2)
            self.assertIn('b3', state['stall_ladder'])

            # Pass 3 with only b3 finishes cleanly and clears cursor.
            _n3, bits3 = fw.worker_stall_pass(
                stall_config(), state, T0 + 600, workers[2:], term_times, lambda *_a: {},
                act=lambda _c: 0, head_of=lambda _w: 'abc', holds_work=lambda _w: False,
                pr_list=lambda _r: [], deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(released, ['b1', 'b2', 'b3'])
            self.assertNotIn('early_recovery_deadline=stall', bits3)
            self.assertNotIn('early_recovery_cursor', state)

    def test_cursor_does_not_starve_remaining_worker_when_next_key_disappears(self):
        clock = Clock(T0)
        workers = [
            stalled_worker('d1', 't1'),
            stalled_worker('d2', 't2'),
            stalled_worker('d3', 't3'),
        ]
        term_times = {'t1': OLD_MS, 't2': OLD_MS, 't3': OLD_MS}
        state = {'own_dispatches': {'d1': {'kind': 'verifier'}, 'd2': {'kind': 'verifier'}, 'd3': {'kind': 'verifier'}}}
        cfg = stall_config()

        def make_rpc(handled):
            def rpc(*args):
                if args[:2] == ('orchestration', 'worker-stop'):
                    handled.append(args[3])
                    clock.now += 35.0
                return {}
            return rpc

        with patch.object(fw.time, 'time', clock):
            p1 = []
            fw.worker_stall_pass(
                cfg, state, T0, workers, term_times, make_rpc(p1),
                deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(p1, ['d1'])

            # d2 vanished before Pass 2, leaving [d1, d3]; Pass 2 must handle d3 rather than restarting at d1.
            p2 = []
            fw.worker_stall_pass(
                cfg, state, T0 + 300, [workers[0], workers[2]], term_times, make_rpc(p2),
                deadline=clock() + fw.EARLY_RECOVERY_SECONDS,
            )
            self.assertEqual(p2, ['d3'])

    def test_shared_budget_between_open_handoffs_and_stall_and_handoff_rotation(self):
        clock = Clock(T0)
        state = {
            'open_handoffs': {
                'verifier|o/r#1': {'kind': 'verifier', 'repo': REPO, 'number': 1, 'since': T0 - 1000, 'line': 'handoff 1'},
                'verifier|o/r#2': {'kind': 'verifier', 'repo': REPO, 'number': 2, 'since': T0 - 1000, 'line': 'handoff 2'},
                'verifier|o/r#3': {'kind': 'verifier', 'repo': REPO, 'number': 3, 'since': T0 - 1000, 'line': 'handoff 3'},
            },
            'own_dispatches': {'d1': {'kind': 'verifier'}},
        }
        seen_prs = []

        def slow_pr_of(_repo, number):
            seen_prs.append(number)
            clock.now += 35.0
            return {'number': number, 'state': 'OPEN', 'headRefOid': 'a' * 40}

        stall_calls = []
        w = stalled_worker('d1', 't1')

        with patch.object(fw.time, 'time', clock):
            deadline = clock() + fw.EARLY_RECOVERY_SECONDS
            handoff_log = []
            fw.open_handoff_pass(
                state, T0, [], slow_pr_of, lambda _r: set(), lambda _t: True,
                deadline=deadline, log_bits=handoff_log,
            )
            self.assertEqual(seen_prs, [1])
            self.assertEqual(handoff_log, ['early_recovery_deadline=open_handoffs'])

            # Stall shares the same deadline, so it starts no worker and logs early_recovery_deadline=stall.
            _sn, stall_bits = fw.worker_stall_pass(
                stall_config(), state, T0, [w], {'t1': OLD_MS},
                lambda *a: stall_calls.append(a) or {}, deadline=deadline,
            )
            self.assertEqual(stall_calls, [])
            self.assertIn('early_recovery_deadline=stall', stall_bits)

            # Next pass continues open_handoffs with #2, not #1.
            handoff_log2 = []
            fw.open_handoff_pass(
                state, T0 + 300, [], slow_pr_of, lambda _r: set(), lambda _t: True,
                deadline=clock() + fw.EARLY_RECOVERY_SECONDS, log_bits=handoff_log2,
            )
            self.assertEqual(seen_prs, [1, 2])
            self.assertEqual(handoff_log2, ['early_recovery_deadline=open_handoffs'])

    def test_worker_holding_unpushed_work_is_never_stopped(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'wt'
            repo.mkdir()
            subprocess.run(['git', 'init', '-q'], cwd=repo, check=True)
            subprocess.run(['git', 'config', 'user.email', 'test@example.com'], cwd=repo, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=repo, check=True)
            (repo / 'work.txt').write_text('uncommitted change\n')
            subprocess.run(['git', 'add', 'work.txt'], cwd=repo, check=True)
            subprocess.run(['git', 'commit', '-q', '-m', 'unpushed commit'], cwd=repo, check=True)
            head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, text=True).strip()

            window = fw.stall_idle_limit_seconds(stall_config())
            since = T0 - 4 * window
            nudged_at = T0 - 2 * window
            w = stalled_worker('b_dirty', 't_dirty', worktree=str(repo), pr=None, title='#201|fullstack-dev')
            state = {
                'own_dispatches': {'b_dirty': {'kind': 'issue'}},
                'stall_ladder': {'b_dirty': {'since': since, 'head': head, 'nudged_at': nudged_at}},
            }
            rpc_calls = []
            with patch.object(fw.time, 'time', Clock(T0)):
                notices, bits = fw.worker_stall_pass(
                    stall_config(), state, T0, [w], {'t_dirty': int(since * 1000)},
                    lambda *a: rpc_calls.append(a) or {},
                    pr_list=lambda _r: [], deadline=T0 + fw.EARLY_RECOVERY_SECONDS,
                )
            self.assertIn('stall_hold=b_dirty', bits)
            self.assertNotIn('stall_release=b_dirty', bits)
            self.assertEqual(len(notices), 1)
            self.assertFalse(any(c[:2] in (('orchestration', 'worker-stop'), ('orchestration', 'worker-release')) for c in rpc_calls))

    def test_main_shares_30s_budget_between_open_handoffs_and_stall_and_logs_both(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'run_fixture', 'terminal': 'term_stall_sender', 'waiter_pattern': 'w'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': False, 'repos': [REPO]},
                'worker_stall': {'label_repo': REPO},
            }))
            state_path.write_text(json.dumps({
                'open_handoffs': {
                    'verifier|o/r#1': {'kind': 'verifier', 'repo': REPO, 'number': 1, 'since': T0 - 1000, 'line': 'handoff 1'},
                    'verifier|o/r#2': {'kind': 'verifier', 'repo': REPO, 'number': 2, 'since': T0 - 1000, 'line': 'handoff 2'},
                },
                'own_dispatches': {'d1': {'kind': 'verifier'}},
            }))
            clock = Clock(T0)
            logged_lines = []
            w = stalled_worker('d1', 't1')

            def slow_fetch_prs(_repo):
                clock.now += 35.0
                return [{'number': 1, 'state': 'OPEN', 'headRefOid': 'a' * 40}]

            def rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('orchestration', 'worker-list'):
                    return {'workers': [w], 'page': {'hasMore': False}}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': [{'handle': 't1', 'lastOutputAt': OLD_MS}]}
                return {'workers': [], 'terminals': [], 'tasks': [], 'worktrees': []}

            with isolated_main_env(directory), contextlib.ExitStack() as stack:
                stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                stack.enter_context(patch.object(fw.time, 'time', clock))
                stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                stack.enter_context(patch.object(fw, 'alerts', return_value=[]))
                stack.enter_context(patch.object(fw, 'fetch_prs', side_effect=slow_fetch_prs))
                stack.enter_context(patch.object(fw, 'babysit_pass', return_value=([], [], [])))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'deliver_notices', return_value=None))
                stack.enter_context(patch.object(fw, 'finish_pass', side_effect=logged_lines.append))
                stack.enter_context(patch.object(fw, 'github_rate_limit_remaining', return_value=5000))
                stack.enter_context(patch.object(fw, 'agy_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_health_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'local_network_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_model_limit_detect', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'claude_model_limit_restart', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'start_unknown_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'quiet_ready_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_terminal_sweep', return_value=[]))
                stack.enter_context(patch.object(fw, 'idle_seat_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'pr_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'main_red_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'backup_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'usage_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'cancelled_checks_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'workflow_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'heavy_gate_notices', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'wrap_up_notices', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'stale_board_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'template_pin_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'template_sync_reconcile', return_value=[]))
                stack.enter_context(patch.object(fw, 'changelog_fragment_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'stale_worktree_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_reaper_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'mailbox_alert_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'parked_unread_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'finished_worktree_sweep', return_value=[]))
                stack.enter_context(patch.object(fw, 'tracking_epic_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'stage_budget_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'hung_child_pass', return_value=([], None)))
                stack.enter_context(patch.object(fw, 'worker_budget_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'sim_stall_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'heavy_jobs_pass', return_value=None))
                stack.enter_context(patch.object(fw, 'worker_signal_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'worker_duration_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'ci_hang_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'unread_nudge_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)

            self.assertEqual(len(logged_lines), 1)
            self.assertIn('early_recovery_deadline=open_handoffs', logged_lines[0])
            self.assertIn('early_recovery_deadline=stall', logged_lines[0])
            saved = json.loads(state_path.read_text())
            self.assertEqual(saved['early_recovery_cursor']['open_handoffs']['next'], 'verifier|o/r#2')
            self.assertEqual(saved['early_recovery_cursor']['stall']['next'], 'd1')

    def test_stall_restart_before_babysit_is_not_treated_as_dead_verifier_in_same_pass(self):
        """A verifier restarted in early stall recovery is missing from the pass's cached worker list;
        babysit in the same pass must see it as active and never park the PR (#3332)."""
        head = 'a' * 40
        pr_row = {
            'number': 99,
            'state': 'OPEN',
            'isDraft': False,
            'headRefName': 'feat/x',
            'headRefOid': head,
            'body': 'Closes #10\nBuilder: agent=claude model=opus\n',
            'labels': [],
            'files': [{'path': 'script/app.py', 'additions': 100, 'deletions': 0}],
            'statusCheckRollup': [{'name': 'Checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
            'comments': [{'body': f'Review: PASS head={head} agent=antigravity model=gemini-4-neon-high',
                          'createdAt': '2026-12-30T00:00:00Z'}],
        }

        for case, setup in (
            ('startup_failed', lambda: (
                [stalled_worker('d1', 't1', pr=99) | {
                    'dispatchStatus': 'failed',
                    'terminalState': 'exited',
                    'stage': 'agent_readiness',
                    'lastError': 'agent_not_in_foreground',
                    'projection': {'host': {'id': 'local'}, 'provider': {'id': 'claude', 'model': None},
                                   'outcome': 'failed', 'liveness': {'verdict': 'exited'}},
                }],
                {'own_dispatches': {'d1': {'kind': 'verifier', 'repo': REPO, 'pr': 99, 'head': head}},
                 'babysit': {REPO: {'99': {'head': head, 'action': 'verifier'}}}},
            )),
            ('delayed_pending_restart', lambda: (
                [stalled_worker('d_other', 't_other', pr=50)],
                {'own_dispatches': {'d1': {'kind': 'verifier', 'repo': REPO, 'pr': 99, 'head': head}},
                 'stall_pending_start': {'task_d1': {
                     'old_dispatch': 'd1', 'stall_restart_run_id': 'run_fixture',
                     'repo': REPO, 'pr': 99, 'started': False, 'failures': 0,
                     'row_snapshot': stalled_worker('d1', 't1', pr=99),
                 }},
                 'babysit': {REPO: {'99': {'head': head, 'action': 'verifier'}}}},
            )),
            ('silent_stalled_own', lambda: (
                [stalled_worker('d1', 't1', pr=99)],
                {'own_dispatches': {'d1': {'kind': 'verifier', 'repo': REPO, 'pr': 99, 'head': head}},
                 'babysit': {REPO: {'99': {'head': head, 'action': 'verifier'}}}},
            )),
        ):
            with self.subTest(case=case), patch.object(fw.time, 'time', Clock(T0)):
                fw.begin_pass_counts()
                workers, state = setup()
                cfg = {
                    'runs': list(STALL_RUNS),
                    'worker_stall': {'label_repo': REPO},
                    'babysit': {'repos': [REPO], 'from_terminal': 'term_stall_sender'},
                }

                def rpc(*args):
                    if '--retry-of' in args:
                        return {'dispatchId': 'd2'}
                    return {}

                _sn, stall_bits = fw.worker_stall_pass(
                    cfg, state, T0, workers, {'t1': OLD_MS, 't_other': int(T0 * 1000)}, rpc,
                    deadline=T0 + fw.EARLY_RECOVERY_SECONDS,
                )
                self.assertIn('stall_restart=d1', stall_bits)
                self.assertIn('d2', fw._PASS.restarted_dispatches)
                self.assertEqual(fw.dead_verifier(state, workers, REPO, 99, head), ('', None))

                with tempfile.TemporaryDirectory() as tmp:
                    cfg['repo_roots'] = {REPO: tmp}
                    babysit_notices, babysit_lines, _babysit_bits = fw.babysit_pass(
                        cfg, state, workers,
                        pr_fetch=lambda _r: [pr_row],
                        closed_fetch=lambda _r: [],
                        pr_state_fetch=lambda _r: [pr_row],
                        start_worker=lambda _c: (_ for _ in ()).throw(AssertionError('must not start duplicate verifier')),
                        pick=lambda *_a, **_k: {'selected': {'provider': 'antigravity', 'model': 'm'}},
                        owner_check=lambda _pr, **_kw: None,
                        release_worker=lambda *_a, **_k: None,
                        notify_worker=lambda *_a: None,
                        now=T0, term_times={},
                    )
                self.assertFalse(any('verifier ended twice' in str(n) for n in babysit_notices), babysit_notices)
                self.assertFalse(state['own_dispatches']['d2'].get('startup_handled'))
                self.assertFalse(fw.park_is_active(state, fw.park_id('verifier', REPO, 99, head), cfg))
                self.assertFalse(any('start-failed' in line for line in babysit_lines), babysit_lines)


if __name__ == '__main__':
    unittest.main()
