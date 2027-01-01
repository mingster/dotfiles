import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

_spec_env = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
_fwe = importlib.util.module_from_spec(_spec_env)
_spec_env.loader.exec_module(_fwe)
isolated_main_env = _fwe.isolated_main_env

T0 = 1_700_000_000
OLD_MS = int((T0 - 4000) * 1000)

STALL_RUNS = [{'id': 'run_fixture', 'terminal': 'term_stall_sender', 'waiter_pattern': 'fw-stall-wait'}]


def stall_test_config(worker_stall_extra=None):
    """Minimal config: stall restarts need a matching runs[].terminal for --from."""
    cfg = {'runs': list(STALL_RUNS), 'worker_stall': {'label_repo': 'o/r'}}
    if worker_stall_extra:
        cfg['worker_stall'] = {**cfg['worker_stall'], **worker_stall_extra}
    return cfg


def mark_own(state, *ids, kind='verifier'):
    bucket = state.setdefault('own_dispatches', {})
    for did in ids:
        bucket.setdefault(did, {'kind': kind})
    return state


def base_worker(**kw):
    w = {
        'dispatchId': 'disp_fixture',
        'taskId': 'task_fix',
        'runId': 'run_fixture',
        'terminalState': 'retained',
        'dispatchStatus': 'dispatched',
        'agentTerminalHandle': 'term_fix',
        'githubPullRequestNumber': 99,
        'agent': 'claude',
        'resource': {'worktreeId': 'repo-x::/p'},
        'projection': {
            'host': {'id': 'local'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        },
    }
    w.update(kw)
    return w


class WorkerStallHelpers(unittest.TestCase):
    def test_fleet_watch_log_path_env_override(self):
        with tempfile.TemporaryDirectory() as directory:
            p = Path(directory) / 'fw.log'
            with patch.dict(os.environ, {'FLEET_WATCH_LOG_PATH': str(p), 'HOME': directory}):
                self.assertEqual(fw.fleet_watch_log_path(), p)

    def test_fleet_watch_log_path_default_ignores_empty_override(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory) / 'h'
            home.mkdir()
            with patch.dict(os.environ, {'HOME': str(home), 'FLEET_WATCH_LOG_PATH': '   '}):
                self.assertEqual(
                    fw.fleet_watch_log_path(),
                    home / '.orca' / 'logs' / 'fleet-watch.log',
                )

    def test_normalize_zero_is_unknown(self):
        self.assertIsNone(fw._normalize_terminal_time_ms(0))

    def test_projection_host_id_accepts_string_or_object(self):
        self.assertEqual(fw.projection_host_id({'host': 'remote-1'}), 'remote-1')
        self.assertEqual(fw.projection_host_id({'projection': {'host': {'id': 'x'}}}), 'x')
        remote_row = {
            'dispatchId': 'ctx_remote_1',
            'workerState': 'ready',
            'dispatchStatus': 'dispatched',
            'agentTerminalHandle': None,
            'terminalState': None,
            'resource': None,
            'server': {'environmentId': 'env-1', 'name': 'remote-host', 'asOf': '2023-11-14T21:00:00Z'},
        }
        self.assertEqual(fw.projection_host_id(remote_row), 'remote-host')
        self.assertTrue(fw.worker_row_is_live(remote_row))
        state = {}
        notices, log_bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [remote_row], {}, lambda *_a: {},
        )
        # A reply with no transcript says nothing about activity: unknown, never silent (#2996).
        self.assertIn('remote_stall_check=ctx_remote_1:unknown', log_bits)
        self.assertEqual(notices, [])

    def test_terminal_branch_map_from_refs_heads(self):
        result = {
            'terminals': [
                {'handle': 't1', 'branch': 'refs/heads/mingster/fsd-watchdog-fold'},
                {'handle': 't2'},
            ],
        }
        self.assertEqual(fw.terminal_branch_map(result), {'t1': 'mingster/fsd-watchdog-fold'})

    def test_retry_start_args_uses_agent_not_terminal_after_stop(self):
        cfg = {'runs': STALL_RUNS}
        w = base_worker(taskId='t1', resource={'worktreeId': 'id::path'})
        args = fw.worker_stall_restart_start_args(w, 'd1', 'run_ignored', cfg)
        self.assertIsNotNone(args)
        self.assertEqual(args[0], 'bash')
        self.assertTrue(str(args[1]).endswith('worker-startup.sh'))
        self.assertNotIn('worker-start', args)
        self.assertIn('--task', args)
        self.assertIn('--run', args)
        self.assertEqual(args[args.index('--run') + 1], 'run_fixture')
        self.assertIn('--agent', args)
        self.assertNotIn('--terminal', args)
        self.assertIn('--from', args)
        self.assertEqual(args[args.index('--from') + 1], 'term_stall_sender')
        self.assertIn('claude', args)
        w_no_run = base_worker(taskId='t1', resource={'worktreeId': 'id::path'})
        del w_no_run['runId']
        w_no_run['_fleet_watch_list_run'] = 'run_from_list'
        cfg_list = {'runs': [{'id': 'run_from_list', 'terminal': 't_other', 'waiter_pattern': 'w'}]}
        args2 = fw.worker_stall_restart_start_args(w_no_run, 'd1', 'run_persisted', cfg_list)
        self.assertIsNotNone(args2)
        self.assertEqual(args2[args2.index('--run') + 1], 'run_from_list')
        self.assertEqual(args2[args2.index('--from') + 1], 't_other')
        w3 = base_worker(taskId='t1', resource={'worktreeId': 'id::path'})
        del w3['runId']
        cfg_persist = {'runs': [{'id': 'run_persisted', 'terminal': 't_persist', 'waiter_pattern': 'w'}]}
        args3 = fw.worker_stall_restart_start_args(w3, 'd1', 'run_persisted', cfg_persist)
        self.assertIsNotNone(args3)
        self.assertEqual(args3[args3.index('--run') + 1], 'run_persisted')
        self.assertEqual(args3[args3.index('--from') + 1], 't_persist')
        w2 = base_worker(taskId='t1', resource={'worktreeId': 'id::path'},
                         agentTerminalHandle='', agent='', projection={
                             'host': {'id': 'local'},
                             'outcome': 'in_progress',
                             'liveness': {'verdict': 'idle'},
                         })
        self.assertIsNone(fw.worker_stall_restart_start_args(w2, 'd1', 'run_z', cfg))

    def test_retry_start_args_none_for_antigravity_on_a_host_signed_out_of_agy(self):
        # 1966: a stall restart never starts antigravity on a marked host; claude there still restarts.
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / 'agy-unavailable.json'
            with patch.dict(os.environ, {'AGY_UNAVAILABLE_STATE': str(state_file),
                                         'FLEET_WATCH_CONFIG': str(Path(tmp) / 'none.json')}):
                fw._agy_signin().mark('hostb', path=state_file, config={})
                cfg = {'runs': STALL_RUNS}
                w = base_worker(taskId='t1', resource={'worktreeId': 'id::path'}, agent='antigravity', _host='hostb')
                self.assertIsNone(fw.worker_stall_restart_start_args(w, 'd1', 'run_ignored', cfg))
                self.assertEqual(fw.stall_restart_start_blocked_log('d1', cfg, w, 'run_ignored'),
                                 'stall_restart_agy_unusable=d1')
                w['agent'] = 'claude'
                self.assertIsNotNone(fw.worker_stall_restart_start_args(w, 'd1', 'run_ignored', cfg))
                w.update(agent='antigravity', _host='hostc')
                self.assertIsNotNone(fw.worker_stall_restart_start_args(w, 'd1', 'run_ignored', cfg))

    def test_retry_start_args_none_without_configured_sender_terminal(self):
        w = base_worker(taskId='t1', resource={'worktreeId': 'id::path'})
        cfg_no_row = {'runs': [{'id': 'other', 'terminal': 't1', 'waiter_pattern': 'w'}]}
        self.assertIsNone(fw.worker_stall_restart_start_args(w, 'd1', 'run_ignored', cfg_no_row))
        cfg_blank = {'runs': [{'id': 'run_fixture', 'terminal': '', 'waiter_pattern': 'w'}]}
        self.assertIsNone(fw.worker_stall_restart_start_args(w, 'd1', 'run_ignored', cfg_blank))

    def test_worker_pr_number_accepts_string_digits(self):
        w = base_worker(githubPullRequestNumber='42')
        self.assertEqual(fw.worker_pr_number(w), 42)

    def test_resolve_pr_uses_terminal_branch_hint(self):
        w = base_worker(headRefName='', resource={'worktreeId': 'wt::/p'}, githubPullRequestNumber=None)
        gh_cmd = []

        def fake_run(cmd, **kwargs):
            gh_cmd.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout='[{"number": 7}]')

        def act(cmd):
            return 0

        with patch.object(fw.subprocess, 'run', side_effect=fake_run):
            n, status = fw.resolve_pr_number_for_worker(w, 'o/r', act, branch_hint='feature-x')
        self.assertEqual(n, 7)
        self.assertEqual(status, 'ok')
        self.assertTrue(any('feature-x' in c for c in gh_cmd))


class WorkerStallPass(unittest.TestCase):
    def test_live_verdict_skips_restart_despite_quiet_terminal(self):
        """liveness.verdict live means the agent is active; do not stop/restart for stale lastOutputAt."""
        calls = []
        w = base_worker(projection={
            'host': {'id': 'local'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'live'},
        })
        term_times = {'term_fix': OLD_MS}

        def rpc(*a):
            calls.append(a)
            return {}

        state = {}
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], term_times, rpc)
        self.assertEqual(notices, [])
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertNotIn('stall_restart=', ' '.join(bits))

    def test_idle_verdict_restarts_on_terminal_stall(self):
        """Non-live liveness and old lastOutputAt still trigger one stop/restart."""
        calls = []
        w = base_worker(projection={
            'host': {'id': 'local'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        })
        term_times = {'term_fix': OLD_MS}

        def rpc(*a):
            calls.append(a)
            return {}

        state = mark_own({}, 'disp_fixture')
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], term_times, rpc)
        self.assertEqual(notices, [])
        self.assertTrue(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertIn('stall_restart=', ' '.join(bits))

    def test_terminal_list_failure_skips_stall_detection(self):
        calls = []
        w = base_worker()

        def rpc(*a):
            calls.append(a)
            return {}

        notices, bits = fw.worker_stall_pass(
            stall_test_config(), {}, T0, [w], {}, rpc, terminal_list_ok=False)
        self.assertEqual(notices, [])
        self.assertIn('terminal_list_failed', bits)
        self.assertEqual(calls, [])

    def test_one_restart_per_task_survives_dispatch_change(self):
        """One restart of the recorded dispatch. A later dispatch id is reported, not stopped or labeled."""
        calls = []
        w1 = base_worker(dispatchId='disp_old')
        w2 = base_worker(dispatchId='disp_new')
        term_times = {'term_fix': OLD_MS}

        def rpc(*a):
            calls.append(a)
            return {}

        state = mark_own({}, 'disp_old')
        cfg = stall_test_config({'label_cooldown_seconds': 0})
        gh_calls = []

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        fw.worker_stall_pass(cfg, state, T0, [w1], term_times, rpc, act=fake_act)
        stops_after_first = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(len(stops_after_first), 1)
        calls.clear()
        gh_calls.clear()
        notices, _bits = fw.worker_stall_pass(cfg, state, T0 + 1, [w2], term_times, rpc, act=fake_act)
        stops_after_second = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(len(stops_after_second), 0)
        edits = [c for c in gh_calls if len(c) >= 4 and c[0] == 'gh' and c[1] == 'pr' and c[2] == 'edit']
        self.assertEqual(edits, [])
        self.assertTrue(any('disp_new' in n for n in notices))

    def test_failed_start_after_stop_is_parked(self):
        """A failed restart of our own worker is parked once and is not tried again."""
        starts = []

        def rpc(*a):
            if '--retry-of' in a:
                starts.append(a)
                body = json.dumps({'ok': False, 'error': {'code': 'no_active_sender_terminal',
                                                         'message': 'no active sender terminal'}})
                proc_err = subprocess.CalledProcessError(1, ['orca'], body, '}\n')
                err = fw.OrcaReadError('no_active_sender_terminal')
                err.orca_error_code = 'no_active_sender_terminal'
                raise err from proc_err
            return {}

        w = base_worker(dispatchId='d1', taskId='t_retry', resource={'worktreeId': 'wt::/p'})
        term_times = {'term_fix': OLD_MS}
        state = mark_own({}, 'd1')
        cfg = stall_test_config()
        notices, bits1 = fw.worker_stall_pass(cfg, state, T0, [w], term_times, rpc)
        self.assertEqual(len(notices), 1)
        self.assertIn('no active sender terminal', notices[0])
        self.assertIn('no_active_sender_terminal', notices[0])
        self.assertIn('stall_parked=d1', bits1)
        self.assertTrue(any(bit.startswith('stall_restart_fail=d1:') for bit in bits1), bits1)
        self.assertTrue(state['own_dispatches']['d1']['parked'])
        self.assertNotIn('t_retry', state.get('stall_pending_start', {}))
        self.assertEqual(len(starts), 1)
        self.assertEqual(starts[0][0], 'bash')
        self.assertTrue(str(starts[0][1]).endswith('worker-startup.sh'))
        self.assertIn('--agent', starts[0])
        self.assertIn('--run', starts[0])
        self.assertEqual(starts[0][starts[0].index('--run') + 1], 'run_fixture')
        self.assertNotIn('--terminal', starts[0])
        self.assertIn('--from', starts[0])
        self.assertEqual(starts[0][starts[0].index('--from') + 1], 'term_stall_sender')

        notices2, bits2 = fw.worker_stall_pass(cfg, state, T0 + 2, [w], term_times, rpc)
        self.assertEqual(notices2, [])
        self.assertEqual(len(starts), 1)
        self.assertFalse(any(bit.startswith('stall_restart_retry=') for bit in bits2), bits2)

    def test_pending_start_retries_old_record_without_stored_run_uses_single_config_run(self):
        """Legacy pending (no stall_restart_run_id): retry uses the sole configured run id."""
        seq = []

        def rpc(*a):
            seq.append(a)
            return {}

        wt_sel = 'wt::/p'
        state = {
            'stall_pending_start': {
                't_legacy': {
                    'old_dispatch': 'd_old',
                    'row_snapshot': {
                        'taskId': 't_legacy',
                        'resource': {'worktreeId': wt_sel},
                        'projection': {
                            'provider': {'id': 'claude', 'model': None},
                        },
                    },
                    'started': False,
                },
            },
        }
        cfg = {
            'runs': [{'id': 'solo_run', 'terminal': 't', 'waiter_pattern': 'w'}],
            'worker_stall': {'label_repo': 'o/r'},
        }
        _, bits = fw.worker_stall_pass(cfg, state, T0, [], {'term_fix': OLD_MS}, rpc)
        self.assertIn('stall_restart=d_old', bits)
        starts = [a for a in seq if len(a) >= 4 and '--retry-of' in a]
        self.assertEqual(len(starts), 1)
        self.assertEqual(starts[0][0], 'bash')
        self.assertTrue(str(starts[0][1]).endswith('worker-startup.sh'))
        self.assertIn('--run', starts[0])
        self.assertEqual(starts[0][starts[0].index('--run') + 1], 'solo_run')

    def test_remote_row_logs_remote_only(self):
        calls = []
        w = base_worker(projection={
            'host': {'id': 'remote-host'},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        })
        term_times = {'term_fix': OLD_MS}

        def rpc(*a):
            calls.append(a)
            return {}

        notices, bits = fw.worker_stall_pass(
            stall_test_config(), {}, T0, [w], term_times, rpc)
        self.assertEqual(calls[0][:2], ('orchestration', 'worker-read'))
        self.assertIn('--environment', calls[0])
        self.assertEqual(bits, ['remote_stall_check=disp_fixture:unknown'])
        self.assertEqual(notices, [])

    def test_stall_no_sender_terminal_skips_restart_and_logs(self):
        """Without runs[].terminal for the resolved run, do not stop; log and keep trying next pass."""
        calls = []

        def rpc(*a):
            calls.append(a)
            return {}

        w = base_worker(dispatchId='d_ns', projection={
            'host': {'id': 'local'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        })
        term_times = {'term_fix': OLD_MS}
        cfg = {'runs': [{'id': 'run_fixture', 'waiter_pattern': 'w'}], 'worker_stall': {'label_repo': 'o/r'}}
        notices, bits = fw.worker_stall_pass(cfg, mark_own({}, 'd_ns'), T0, [w], term_times, rpc)
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertTrue(any(b == 'stall_no_sender_terminal=d_ns' for b in bits))

    def test_orchestration_failure_log_code_prefers_json_code(self):
        body = json.dumps({'ok': False, 'error': {'code': 'task_gone'}})
        proc = subprocess.CalledProcessError(1, ['orca'], '', body)
        err = fw.OrcaReadError('task_gone')
        err.orca_error_code = 'task_gone'
        self.assertEqual(fw.orchestration_failure_log_code(err), 'task_gone')
        wrapped = RuntimeError('wrapper')
        wrapped.__cause__ = proc
        self.assertEqual(fw.orchestration_failure_log_code(wrapped), 'task_gone')

    def test_non_live_sibling_same_task_one_restart_then_label(self):
        """Two rows same task: only the live own row restarts, and a later pass does not label it."""
        calls = []
        w_old = base_worker(
            dispatchId='disp_completed',
            taskId='task_shared',
            agentTerminalHandle='term_other',
            dispatchStatus='completed',
        )
        w_live = base_worker(dispatchId='disp_live', taskId='task_shared')
        term_times = {'term_fix': OLD_MS}

        def rpc(*a):
            calls.append(a)
            return {}

        gh_calls = []

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        state = mark_own({}, 'disp_live')
        cfg = stall_test_config({'label_cooldown_seconds': 0})
        fw.worker_stall_pass(cfg, state, T0, [w_old, w_live], term_times, rpc, act=fake_act)
        stops = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(len(stops), 1)
        self.assertEqual(stops[0][3], 'disp_live')
        calls.clear()
        gh_calls.clear()
        fw.worker_stall_pass(cfg, state, T0 + 1, [w_old, w_live], term_times, rpc, act=fake_act)
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        edits = [c for c in gh_calls if len(c) >= 4 and c[0] == 'gh' and c[1] == 'pr' and c[2] == 'edit']
        self.assertEqual(edits, [])

    def test_inventory_failure_skipped_pass_preserves_restart_state(self):
        """Orca inventory failure skips stall logic without clearing one-restart state."""
        state = {'worker_stall': {'task_fix': {'restarted': True, 'labeled': False, 'restart_at': T0}}}
        w = base_worker()
        notices, bits = fw.worker_stall_pass(
            stall_test_config({'label_cooldown_seconds': 0}),
            state, T0 + 10, [w], {'term_fix': OLD_MS}, lambda *a: None,
            inventory_ok=False)
        self.assertIn('orca_inventory_failed_stall_skipped', bits)
        self.assertIn('task_fix', state['worker_stall'])
        self.assertTrue(state['worker_stall']['task_fix']['restarted'])

    def test_failed_inventory_between_passes_then_label_no_second_restart(self):
        """After restart, a failed inventory pass preserves state; the next ok pass does not stop again."""
        calls = []

        def rpc(*a):
            calls.append(a)
            return {}

        gh_calls = []

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        w = base_worker(dispatchId='d1')
        term_times = {'term_fix': OLD_MS}
        state = mark_own({}, 'd1')
        cfg = stall_test_config({'label_cooldown_seconds': 0})
        fw.worker_stall_pass(cfg, state, T0, [w], term_times, rpc, act=fake_act)
        self.assertTrue(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        calls.clear()
        gh_calls.clear()
        fw.worker_stall_pass(cfg, state, T0 + 1, [w], term_times, rpc, act=fake_act,
                             inventory_ok=False)
        self.assertEqual(calls, [])
        self.assertTrue(state['own_dispatches']['d1'].get('restarted'))
        fw.worker_stall_pass(cfg, state, T0 + 2, [w], term_times, rpc, act=fake_act,
                             inventory_ok=True)
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertFalse(any(c for c in gh_calls if 'pr' in c and 'edit' in c))

    def test_fresh_terminal_after_restart_clears_stall_no_label(self):
        """Fresh output after a restart does not park the dispatch or stop it again."""
        calls = []

        def rpc(*a):
            calls.append(a)
            return {}

        gh_calls = []

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        w = base_worker(dispatchId='d1')
        fresh_ms = int(T0 * 1000)
        state = mark_own({}, 'd1')
        cfg = stall_test_config({'label_cooldown_seconds': 0})
        fw.worker_stall_pass(cfg, state, T0, [w], {'term_fix': OLD_MS}, rpc, act=fake_act)
        calls.clear()
        gh_calls.clear()
        _, bits2 = fw.worker_stall_pass(cfg, state, T0 + 60, [w], {'term_fix': fresh_ms}, rpc, act=fake_act)
        self.assertEqual(gh_calls, [])
        self.assertFalse(any('stall_parked' in b for b in bits2))
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        st = state['own_dispatches'].get('d1')
        self.assertIsInstance(st, dict)
        self.assertTrue(st.get('restarted'))
        self.assertFalse(st.get('parked'))

    def test_recovery_then_stall_again_labels_once_no_second_restart(self):
        """After fresh output, silence for another 30 minutes parks once and does not restart again."""
        calls = []

        def rpc(*a):
            calls.append(a)
            return {}

        gh_calls = []

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        w = base_worker(dispatchId='d1')
        state = mark_own({}, 'd1')
        cfg = stall_test_config({
            'label_cooldown_seconds': 0,
            'stall_restart_record_ttl_seconds': 24 * 3600,
        })
        # Pass 1: stalled -> one restart
        fw.worker_stall_pass(cfg, state, T0, [w], {'term_fix': OLD_MS}, rpc, act=fake_act)
        stops_pass1 = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(len(stops_pass1), 1)
        calls.clear()
        gh_calls.clear()
        # Pass 2: replacement prints (fresh output) -> no label, no restart; record retained
        fresh_ms = int((T0 + 120) * 1000)
        _, bits2 = fw.worker_stall_pass(cfg, state, T0 + 120, [w], {'term_fix': fresh_ms}, rpc, act=fake_act)
        self.assertEqual(gh_calls, [])
        self.assertFalse(any('stall_label_pr' in b for b in bits2))
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        calls.clear()
        gh_calls.clear()
        # Pass 3: stuck again for 30+ minutes, still inside 24h TTL -> label, no second restart
        t3 = T0 + 3 * 3600
        stuck_ms = int((t3 - 2000) * 1000)
        _, bits3 = fw.worker_stall_pass(cfg, state, t3, [w], {'term_fix': stuck_ms}, rpc, act=fake_act)
        stops_pass3 = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(len(stops_pass3), 0)
        edits = [c for c in gh_calls if len(c) >= 4 and c[0] == 'gh' and c[1] == 'pr' and c[2] == 'edit']
        self.assertEqual(edits, [])
        self.assertEqual(len([b for b in bits3 if b == 'stall_parked=d1']), 1)

    def test_labeled_worker_next_pass_does_not_label_again(self):
        gh_calls = []

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        state = {'worker_stall': {'task_fix': {'restarted': True, 'labeled': True, 'restart_at': T0}}}
        w = base_worker()
        fw.worker_stall_pass(
            stall_test_config({'label_cooldown_seconds': 0}),
            state, T0 + 4000, [w], {'term_fix': OLD_MS}, lambda *a: None, act=fake_act)
        edits = [c for c in gh_calls if len(c) >= 3 and c[:3] == ['gh', 'pr', 'edit']]
        self.assertEqual(len(edits), 0)

    def test_record_ttl_expiry_does_not_restart_a_foreign_dispatch(self):
        calls = []

        def rpc(*a):
            calls.append(a)
            return {}

        state = {
            'worker_stall': {
                'task_fix': {'restarted': True, 'labeled': True, 'restart_at': T0 - 4000},
            }
        }
        w = base_worker(dispatchId='d_after_ttl')
        cfg = stall_test_config({
            'label_cooldown_seconds': 0,
            'stall_restart_record_ttl_seconds': 3600,
        })
        notices, _bits = fw.worker_stall_pass(cfg, state, T0, [w], {'term_fix': OLD_MS}, rpc)
        stops = [c for c in calls if c[:2] == ('orchestration', 'worker-stop')]
        self.assertEqual(stops, [])
        self.assertTrue(any('d_after_ttl' in n for n in notices))

    def test_silent_own_worker_parks_without_github_calls(self):
        """A silent restart is a notice. Fleet watch does not label the PR or open an issue."""
        calls = []

        def rpc(*a):
            calls.append(a)
            return {}

        gh_calls = []

        def fake_run(cmd, **kwargs):
            raise subprocess.CalledProcessError(1, cmd)

        def fake_act(cmd):
            gh_calls.append(cmd)
            return 0

        w = base_worker(dispatchId='d_gh', githubPullRequestNumber=None, headRefName='feature-retry')
        state = {'own_dispatches': {
            'd_gh': {'kind': 'verifier', 'restarted': True, 'restart_at': T0 - 4000},
        }}
        with patch.object(fw.subprocess, 'run', side_effect=fake_run):
            notices, bits = fw.worker_stall_pass(
                stall_test_config(), state, T0, [w], {'term_fix': OLD_MS}, rpc, act=fake_act)
            again, bits2 = fw.worker_stall_pass(
                stall_test_config(), state, T0 + 100, [w], {'term_fix': OLD_MS}, rpc, act=fake_act)
        self.assertIn('stall_parked=d_gh', bits)
        self.assertNotIn('stall_parked=d_gh', bits2)
        self.assertEqual(len(notices), 1)
        self.assertEqual(again, [])
        self.assertEqual(gh_calls, [])
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))


class MainStallInventory(unittest.TestCase):
    def test_main_skips_stall_when_inventory_fails(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if args[1] == 'inbox':
                raise RuntimeError('inventory failed')
            return {}

        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'config.json'
            state = Path(directory) / 'state.json'
            config.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'w'}],
                'worker_stall': {'label_repo': 'o/r'},
            }))
            state.write_text(json.dumps({'worker_stall': {'task_x': {'restarted': True}}}))
            log_path = Path(directory) / 'fleet-watch-test.log'
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw.time, 'time', return_value=T0):
                code = fw.main()
                self.assertEqual(code, 0)
                text = log_path.read_text()
                self.assertIn('orca_inventory_failed_stall_skipped', text)
                saved = json.loads(state.read_text())
                self.assertIn('task_x', saved.get('worker_stall', {}))

    def test_main_skips_stall_when_worker_list_empty(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [], 'page': {'hasMore': False}}
            if args[:2] == ('terminal', 'list'):
                return {'terminals': []}
            return {}

        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'config.json'
            state = Path(directory) / 'state.json'
            config.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'w'}],
                'worker_stall': {'label_repo': 'o/r'},
            }))
            state.write_text('{}')
            log_path = Path(directory) / 'fleet-watch-test.log'
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw.time, 'time', return_value=T0):
                code = fw.main()
                self.assertEqual(code, 0)
                text = log_path.read_text()
                self.assertIn('stall_skipped_empty_workers', text)


class MainTerminalListFailure(unittest.TestCase):
    def test_main_logs_terminal_list_failure_and_exits_ok(self):
        calls = []

        def rpc(*args):
            calls.append(args)
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [], 'page': {'hasMore': False}}
            if args[:2] == ('terminal', 'list'):
                raise RuntimeError('list failed')
            return {}

        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'config.json'
            state = Path(directory) / 'state.json'
            config.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'w'}],
                'worker_stall': {'label_repo': 'o/r'},
            }))
            state.write_text('{}')
            log_path = Path(directory) / 'fleet-watch-test.log'
            home_root = Path(directory) / 'home'
            home_root.mkdir()
            default_log = home_root / '.orca' / 'logs' / 'fleet-watch.log'
            default_log.parent.mkdir(parents=True)
            default_log.write_text('untouched\n')
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw, 'fetch_workers', return_value=[]), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw.time, 'time', return_value=T0):
                code = fw.main()
                self.assertEqual(code, 0)
                text = log_path.read_text()
                self.assertIn('terminal_list_failed', text)
                self.assertIn('pass ok', text)
                self.assertEqual(default_log.read_text(), 'untouched\n')

    def test_main_pass_writes_to_log_env_and_leaves_default_path_untouched(self):
        """A full pass appends only to FLEET_WATCH_LOG_PATH, not the default under HOME."""

        def rpc(*args):
            if args[1] == 'inbox':
                return {'messages': []}
            if args[1] == 'worker-list':
                return {'workers': [], 'page': {'hasMore': False}}
            if args[:2] == ('terminal', 'list'):
                raise RuntimeError('list failed')
            return {}

        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'config.json'
            state = Path(directory) / 'state.json'
            config.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'w'}],
                'worker_stall': {'label_repo': 'o/r'},
            }))
            state.write_text('{}')
            log_path = Path(directory) / 'fleet-watch-test.log'
            home_root = Path(directory) / 'home'
            home_root.mkdir()
            default_log = home_root / '.orca' / 'logs' / 'fleet-watch.log'
            default_log.parent.mkdir(parents=True)
            default_log.write_text('seed\n')
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw, 'fetch_workers', return_value=[]), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw.time, 'time', return_value=T0):
                code = fw.main()
                self.assertEqual(code, 0)
            self.assertTrue(log_path.is_file())
            self.assertIn('pass ok', log_path.read_text())
            self.assertEqual(default_log.read_text(), 'seed\n')


class GrokVerifierStall(unittest.TestCase):
    """ADR 0003: a silent or startup dead Grok verifier is not restarted on Grok."""

    def test_a_stalled_grok_verifier_is_released_and_not_restarted(self):
        released, calls = [], []
        row = {'dispatchId': 'ctx_g', 'taskId': 'task_g', 'terminal': 'term_g', 'agent': 'grok',
               'workspace': 'ws::/work/g', 'workerState': 'ready', 'dispatchStatus': 'dispatched',
               'terminalState': 'active', 'projection': {'liveness': {'verdict': 'idle'}}}
        state = {'own_dispatches': {'ctx_g': {'kind': 'verifier', 'agent': 'grok', 'repo': 'o/r', 'pr': 7}}}
        config = {'worker_stall': {'label_repo': 'o/r', 'stall_idle_seconds': 600}}
        with patch.object(fw, 'release_worker', lambda _rpc, w: released.append(w['dispatchId']) or 'closed'):
            _notices, log = fw.worker_stall_pass(
                config, state, 100_000, [row], {'term_g': 1000}, lambda *a: calls.append(a) or {},
                act=lambda _command: 0, head_of=lambda _w: '', holds_work=lambda _w: False)
        self.assertEqual(released, ['ctx_g'], log)
        self.assertEqual([c for c in calls if c[0] == 'bash' or 'worker-start' in c], [])


class SimStall(unittest.TestCase):
    """#1970: a 0% CPU xcodebuild of a live worker is reported, and nothing is killed. Fake rows and processes."""

    ROW = {'dispatchId': 'ctx_ios', 'terminal': 'term_ios', 'workerState': 'ready', 'dispatchStatus': 'dispatched',
           'terminalState': 'active', 'projection': {'liveness': {'verdict': 'live'}},
           'workspace': 'ws::/work/ios'}

    def proc(self, **changes):
        return dict({'pid': 4242, 'cpu': 0.0, 'age': 1000, 'cwd': '/work/ios/app',
                     'command': '/usr/bin/xcodebuild -scheme App test'}, **changes)

    def run_pass(self, state, now, procs, row=None, config=None):
        calls = []
        notices = fw.sim_stall_pass(config or {}, state, now, [row or self.ROW], lambda *a: calls.append(a),
                                    processes=lambda _rpc, _host: procs, env_names={'env-b': 'host-b'})
        return notices, calls

    def test_reported_once_per_pass_with_nothing_killed(self):
        state = {}
        self.assertEqual(self.run_pass(state, 1000, [self.proc()]), ([], []))
        notices, calls = self.run_pass(state, 1900, [self.proc(age=1900)])
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('PID 4242', notices[0])
        self.assertIn('shared booted simulator', notices[0])
        self.assertEqual([c[:4] for c in calls], [('terminal', 'send', '--terminal', 'term_ios')])
        self.assertIn('PID 4242', calls[0][5])
        notices, calls = self.run_pass(state, 2200, [self.proc(age=2200)])
        self.assertEqual((len(notices), calls), (1, []))

    def test_cpu_use_a_young_process_or_no_owner_is_no_stall(self):
        for change in ({'cpu': 3.0}, {'age': 100}, {'cwd': '/elsewhere'}):
            state = {}
            self.run_pass(state, 1000, [self.proc(**change)])
            self.assertEqual(self.run_pass(state, 1900, [self.proc(**change)]), ([], []), change)

    def test_cpu_in_between_and_a_reused_pid_restart_the_clock(self):
        for middle in (self.proc(cpu=50.0), self.proc(age=30)):
            state = {}
            self.run_pass(state, 1000, [self.proc()])
            self.run_pass(state, 1600, [middle])
            self.assertEqual(self.run_pass(state, 1900, [self.proc(age=1900)])[0], [])

    def test_an_unread_host_keeps_the_clock(self):
        state = {}
        self.run_pass(state, 1000, [self.proc()])
        self.run_pass(state, 1500, None)
        self.assertEqual(len(self.run_pass(state, 1900, [self.proc(age=1900)])[0]), 1)

    def test_a_remote_host_is_read_only_when_listed_and_told_on_that_host(self):
        row = dict(self.ROW, _host='env-b', _host_terminal='term_b', _host_workspace='ws::/work/ios', resource=None, workspace=None)
        state = {}
        self.assertEqual(self.run_pass(state, 1000, [self.proc()], row=row), ([], []))
        self.assertEqual(state['sim_stall'], {})
        config = {'sim_stall': {'hosts': ['host-b']}}
        self.run_pass(state, 1000, [self.proc()], row=row, config=config)
        notices, calls = self.run_pass(state, 1900, [self.proc(age=1900)], row=row, config=config)
        self.assertIn('on host-b', notices[0])
        self.assertEqual(calls[0][3], 'term_b')
        self.assertEqual(calls[0][-2:], ('--environment', 'env-b'))

    def test_the_lister_prints_tree_cpu_and_cwd(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp)
            (fake / 'ps').write_text(
                '#!/bin/sh\ncat <<EOF\n'
                ' 10 1 0.0 20:00 bash /work/ios/build-and-test.sh\n'
                ' 11 10 0.0 19:00 /usr/bin/xcodebuild -scheme App test\n'
                ' 20 1 0.0 01-00:00:05 /usr/bin/xcodebuild test\n'
                ' 21 20 7.5 00:10 swift-frontend\n'
                ' 30 1 0.0 20:00 vim build-and-test.sh\n'
                'EOF\n')
            (fake / 'lsof').write_text('#!/bin/sh\necho p1\necho n/work/ios\n')
            for name in ('ps', 'lsof'):
                (fake / name).chmod(0o755)
            out = subprocess.run(['bash', str(fw.SIM_STALL_SCRIPT)], capture_output=True, text=True, check=True,
                                 env=dict(os.environ, PATH='%s:%s' % (tmp, os.environ['PATH']))).stdout
        self.assertEqual([line.split('|')[:5] for line in out.splitlines()], [
            ['SIM', '11', '0.0', '1140', '/work/ios'], ['SIM', '20', '7.5', '86405', '/work/ios'], ['SIM-END']])
        rows = fw.sim_stall_processes(None, '', run=lambda *a, **k: subprocess.CompletedProcess(a, 0, out, ''))
        self.assertEqual([r['pid'] for r in rows], [11, 20])

    def test_a_remote_read_joins_wrapped_rows_and_closes_its_terminal(self):
        record = 'SIM|4242|0.0|1000|/work/ios|/usr/bin/xcodebuild -scheme App test|EOR'
        calls = []

        def rpc(tail):
            def call(*args):
                calls.append(args[:2])
                if args[:2] == ('worktree', 'list'):
                    return {'worktrees': [{'path': '/srv/x'}]}
                if args[:2] == ('terminal', 'create'):
                    return {'terminal': {'handle': 'term_p'}}
                return {'terminal': {'tail': tail}} if args[:2] == ('terminal', 'read') else {}
            return call

        rows = fw.sim_stall_processes(rpc([record[:30], record[30:], 'SIM-END', fw.PROBE_END_LINE]), 'env-b')
        self.assertEqual([(r['pid'], r['cwd']) for r in rows], [(4242, '/work/ios')])
        self.assertIn(('terminal', 'close'), calls)
        # No end marker (an old checkout, a cut screen) is unread, not "no processes".
        self.assertIsNone(fw.sim_stall_processes(rpc(['bash: no such file', fw.PROBE_END_LINE]), 'env-b'))

        def broken(*_args):
            raise RuntimeError('host gone')

        self.assertIsNone(fw.sim_stall_processes(broken, 'env-b'))


if __name__ == '__main__':
    unittest.main()


def remote_worker(**kw):
    """A supervised worker on a paired server; its clock reads stale until its transcript proves activity."""
    w = base_worker(
        server='niteking',
        projection={
            'host': {'id': 'niteking'},
            'provider': {'id': 'claude', 'model': None},
            'outcome': 'in_progress',
            'liveness': {'verdict': 'idle'},
        },
    )
    w.update(kw)
    return w


def transcript_rpc(calls, messages):
    """Fake rpc: worker-read returns one transcript page; every other call returns an empty result."""
    def rpc(*a):
        calls.append(a)
        if a[:2] == ('orchestration', 'worker-read'):
            return {'dispatchId': 'disp_fixture', 'transcript': {'messages': messages, 'nextCursor': None}}
        return {}
    return rpc


def tool_message(timestamp_ms):
    return {'id': 'm%d' % timestamp_ms, 'role': 'tool', 'timestamp': timestamp_ms,
            'blocks': [{'type': 'tool-result', 'output': 'ok'}]}


class RemoteWorkerStall(unittest.TestCase):
    def test_active_remote_worker_is_not_flagged_or_stopped(self):
        calls = []
        w = remote_worker()
        recent = [tool_message(int((T0 - 60) * 1000))]
        state = mark_own({}, 'disp_fixture')
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], {'term_fix': OLD_MS}, transcript_rpc(calls, recent))
        self.assertEqual(notices, [])
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertIn('remote_stall_check=disp_fixture:active', bits)

    def test_silent_remote_worker_is_flagged_once(self):
        calls = []
        w = remote_worker(dispatchId='disp_silent')
        old = [tool_message(OLD_MS)]
        state = {}
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [w], {'term_fix': OLD_MS}, transcript_rpc(calls, old))
        self.assertEqual(len(notices), 1)
        self.assertIn('stall_report=disp_silent', bits)
        self.assertIn('~/dotfiles/.agents/skills/orca-team/worker-watch.sh', notices[0])
        again, _ = fw.worker_stall_pass(
            stall_test_config(), state, T0 + 60, [w], {'term_fix': OLD_MS}, transcript_rpc(calls, old))
        self.assertEqual(again, [])

    def test_unreadable_remote_transcript_is_not_flagged(self):
        calls = []

        def rpc(*a):
            calls.append(a)
            if a[:2] == ('orchestration', 'worker-read'):
                raise fw.OrcaReadError('orca CLI failed')
            return {}

        notices, bits = fw.worker_stall_pass(
            stall_test_config(), {}, T0, [remote_worker()], {'term_fix': OLD_MS}, rpc)
        self.assertEqual(notices, [])
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-stop') for c in calls))
        self.assertIn('remote_stall_check=disp_fixture:unknown', bits)


WINDOW = fw.STALL_IDLE_LIMIT_DEFAULT


class StallLadder(unittest.TestCase):
    """Owner Q6 (#1842): nudge after 2 stall windows, stop and release after 3, never with unpushed work."""

    def setUp(self):
        self.calls = []
        self.edits = []

    def rpc(self, *a):
        self.calls.append(a)
        return {}

    def act(self, argv):
        self.edits.append(argv)
        return 0

    def run_pass(self, state, now, last_s, w, head='sha1', holds=False, pr_rows=()):
        term = {'term_fix': int(last_s * 1000)}
        return fw.worker_stall_pass(
            stall_test_config(), state, now, [w], term, self.rpc, act=self.act,
            head_of=lambda _w: head, holds_work=lambda _w: holds, pr_list=lambda _repo: list(pr_rows))

    def stops(self):
        return [c for c in self.calls if c[:2] == ('orchestration', 'worker-stop')]

    def sends(self):
        return [c for c in self.calls if c[:2] == ('terminal', 'send')]

    def issue_worker(self):
        return base_worker(dispatchId='disp_ladder', githubPullRequestNumber=None, title='#77|fullstack-dev')

    def climb_to_nudge(self, state, w, **kw):
        start = T0 - WINDOW - 60
        self.run_pass(state, T0, start, w, **kw)
        self.assertEqual(self.sends(), [])
        _, bits = self.run_pass(state, start + 2 * WINDOW, start, w, **kw)
        self.assertIn('stall_nudge=disp_ladder', bits)
        return start

    def test_nudges_once_after_two_windows(self):
        state, w = {}, self.issue_worker()
        start = self.climb_to_nudge(state, w)
        self.assertEqual(len(self.sends()), 1)
        self.assertIn('no new commit', self.sends()[0][5])
        self.run_pass(state, start + 2 * WINDOW + 60, start, w)
        self.assertEqual(len(self.sends()), 1)
        self.assertEqual(self.stops(), [])

    def test_stops_and_releases_after_third_window(self):
        state, w = {}, self.issue_worker()
        start = self.climb_to_nudge(state, w)
        # The nudge made fresh output; that must not reset the ladder.
        fresh = start + 3 * WINDOW
        notices, bits = self.run_pass(state, start + 3 * WINDOW + 1, fresh, w)
        self.assertIn('stall_release=disp_ladder', bits)
        self.assertEqual(len(self.stops()), 1)
        self.assertTrue(any(c[:2] == ('orchestration', 'worker-release') for c in self.calls))
        board = [c for c in self.calls if c[:2] == ('worktree', 'set')]
        self.assertEqual(board, [('worktree', 'set', '--worktree', 'path:/p', '--workspace-status', 'archived')])
        self.assertEqual(self.edits, [['gh', 'issue', 'edit', '77', '--repo', 'o/r', '--add-label', 'ready-for-agent',
                                       '--remove-label', fw.ISSUE_CLAIM_LABEL]])
        released = [n for n in notices if 'stopped and released' in n]
        self.assertEqual(len(released), 1)
        self.assertIn('#77', released[0])
        again, _ = self.run_pass(state, start + 5 * WINDOW, start, w)
        self.assertEqual(len(self.stops()), 1)
        self.assertFalse(any('stopped and released' in n for n in again))

    def test_unpushed_work_is_never_stopped(self):
        state, w = {}, self.issue_worker()
        start = self.climb_to_nudge(state, w, holds=True)
        notices, bits = self.run_pass(state, start + 3 * WINDOW + 1, start, w, holds=True)
        self.assertIn('stall_hold=disp_ladder', bits)
        self.assertEqual(self.stops(), [])
        self.assertEqual(self.edits, [])
        self.assertEqual(len([n for n in notices if 'did not stop' in n]), 1)
        again, _ = self.run_pass(state, start + 4 * WINDOW, start, w, holds=True)
        self.assertFalse(any('did not stop' in n for n in again))

    def test_unpushed_resource_holds_with_real_checker(self):
        self.assertTrue(fw.stall_holds_work(base_worker(resource={'worktreeId': 'r::/p', 'retainedReason': 'unpushed'})))
        self.assertTrue(fw.stall_holds_work(base_worker(resource={'worktreeId': 'r::/no/such/checkout'})))

    def test_new_commit_resets_the_ladder(self):
        state, w = {}, self.issue_worker()
        start = self.climb_to_nudge(state, w)
        _, bits = self.run_pass(state, start + 3 * WINDOW + 1, start, w, head='sha2')
        self.assertNotIn('stall_release=disp_ladder', bits)
        self.assertEqual(self.stops(), [])

    def test_open_pr_keeps_the_issue_claimed(self):
        state, w = {}, self.issue_worker()
        rows = [{'number': 5, 'state': 'OPEN', 'body': 'Closes #77', 'headRefName': 'b',
                 'closingIssuesReferences': [{'number': 77}]}]
        start = self.climb_to_nudge(state, w, pr_rows=rows)
        _, bits = self.run_pass(state, start + 3 * WINDOW + 1, start, w, pr_rows=rows)
        self.assertIn('stall_release=disp_ladder', bits)
        self.assertEqual(self.edits, [])

    def test_waiting_on_coordinator_is_not_nudged(self):
        state, w = {}, self.issue_worker()
        start = T0 - 2 * WINDOW - 60
        fw.worker_stall_pass(stall_test_config(), state, T0, [w], {'term_fix': int(start * 1000)}, self.rpc,
                             act=self.act, head_of=lambda _w: 'sha1', holds_work=lambda _w: False,
                             waiting={'disp_ladder'})
        self.assertEqual(self.sends(), [])

    def test_failed_nudge_never_leads_to_a_stop(self):
        state, w = {}, self.issue_worker()
        start = T0 - WINDOW - 60
        self.run_pass(state, T0, start, w)

        def no_send(*a):
            self.calls.append(a)
            if a[:2] == ('terminal', 'send'):
                raise fw.OrcaReadError('send failed')
            return {}

        for now in (start + 2 * WINDOW, start + 3 * WINDOW + 1, start + 4 * WINDOW):
            _, bits = fw.worker_stall_pass(
                stall_test_config(), state, now, [w], {'term_fix': int(start * 1000)}, no_send, act=self.act,
                head_of=lambda _w: 'sha1', holds_work=lambda _w: False)
            self.assertNotIn('stall_nudge=disp_ladder', bits)
        self.assertEqual(self.stops(), [])

    def test_remote_worker_with_clean_local_path_is_not_stopped(self):
        state = {}
        w = self.issue_worker()
        w['projection'] = dict(w['projection'], host={'id': 'otherHost'})
        silent = [tool_message(int((T0 - 10 * WINDOW) * 1000))]

        def rpc(*a):
            self.calls.append(a)
            if a[:2] == ('orchestration', 'worker-read'):
                return {'transcript': {'messages': silent, 'nextCursor': None}}
            return {}

        start = T0 - WINDOW - 60
        notices = []
        for now in (T0, start + 2 * WINDOW, start + 3 * WINDOW + 1):
            n, _bits = fw.worker_stall_pass(
                stall_test_config(), state, now, [w], {'term_fix': int(start * 1000)}, rpc, act=self.act,
                head_of=lambda _w: 'sha1', holds_work=lambda _w: False)
            notices += n
        self.assertEqual(self.stops(), [])
        self.assertTrue(any('did not stop' in str(n) for n in notices), notices)

    def test_remote_worker_that_resumes_leaves_the_ladder(self):
        state = {}
        w = self.issue_worker()
        w['projection'] = dict(w['projection'], host={'id': 'otherHost'})
        start = T0 - WINDOW - 60
        reads = {'stamp': int((T0 - 2 * WINDOW) * 1000)}

        def rpc(*a):
            self.calls.append(a)
            if a[:2] == ('orchestration', 'worker-read'):
                return {'transcript': {'messages': [tool_message(reads['stamp'])], 'nextCursor': None}}
            return {}

        def run(now):
            return fw.worker_stall_pass(
                stall_test_config(), state, now, [w], {'term_fix': int(start * 1000)}, rpc, act=self.act,
                head_of=lambda _w: 'sha1', holds_work=lambda _w: False)[1]

        run(T0)
        self.assertEqual(state['stall_ladder']['disp_ladder']['since'], T0 - 2 * WINDOW)
        reads['stamp'] = int((T0 + WINDOW) * 1000)
        bits = run(T0 + WINDOW + 60)
        self.assertIn('remote_stall_check=disp_ladder:active', bits)
        self.assertNotIn('disp_ladder', state['stall_ladder'])
        self.assertEqual(self.stops(), [])
        self.assertEqual(self.sends(), [])

    def test_remote_worker_quiet_one_window_after_an_hour_is_not_nudged(self):
        state = {}
        w = self.issue_worker()
        w['projection'] = dict(w['projection'], host={'id': 'otherHost'})
        # server.asOf is an hour old, but the transcript shows tool activity until one window ago.
        start = T0 - 3 * WINDOW
        quiet = T0 - WINDOW - 60

        def rpc(*a):
            self.calls.append(a)
            if a[:2] == ('orchestration', 'worker-read'):
                return {'transcript': {'messages': [tool_message(int(quiet * 1000))], 'nextCursor': None}}
            return {}

        for now in (T0, T0 + 120):
            fw.worker_stall_pass(
                stall_test_config(), state, now, [w], {'term_fix': int(start * 1000)}, rpc, act=self.act,
                head_of=lambda _w: 'sha1', holds_work=lambda _w: False)
        self.assertEqual(state['stall_ladder']['disp_ladder']['since'], quiet)
        self.assertEqual(self.sends(), [])

    def test_settled_worker_leaves_the_ladder(self):
        state, w = {}, self.issue_worker()
        self.climb_to_nudge(state, w)
        settled = dict(w, workerState='succeeded')
        self.run_pass(state, T0 + 10 * WINDOW, T0 - 2 * WINDOW, settled)
        self.assertEqual(self.stops(), [])
        self.assertNotIn('disp_ladder', state['stall_ladder'])

    def test_own_verifier_still_restarts_instead(self):
        state = mark_own({}, 'disp_ladder')
        w = self.issue_worker()
        _, bits = self.run_pass(state, T0, T0 - 4 * WINDOW, w)
        self.assertNotIn('stall_nudge=disp_ladder', bits)
        self.assertEqual(len(self.stops()), 1)


class RemoteReadRetry(unittest.TestCase):
    def test_failed_read_is_retried_once(self):
        calls = []

        def rpc(*a):
            calls.append(a)
            if len(calls) == 1:
                raise fw.OrcaReadError('blip')
            return {'transcript': {'messages': [tool_message(int((T0 - 60) * 1000))], 'nextCursor': None}}

        self.assertEqual(fw.remote_worker_activity(rpc, 'd', 'env', T0, WINDOW), 'active')
        self.assertEqual(len(calls), 2)

    def test_two_failed_reads_are_unknown(self):
        calls = []

        def rpc(*a):
            calls.append(a)
            raise fw.OrcaReadError('down')

        self.assertEqual(fw.remote_worker_activity(rpc, 'd', 'env', T0, WINDOW), 'unknown')
        self.assertEqual(len(calls), 2)


def done_message(mid='m1', dispatch='disp_done', body='', outcome='succeeded'):
    return {'id': mid, 'type': 'worker_done', 'body': body, 'payload': {'dispatchId': dispatch, 'outcome': outcome}}


class DoneRelayBoard(unittest.TestCase):
    def setUp(self):
        self.set_calls = []

    def set_status(self, worker, status):
        self.set_calls.append((worker['dispatchId'], status))
        return True

    def relay(self, worker, board='in-progress', pr_row=None, state=None, messages=None):
        state = {} if state is None else state
        with patch.object(fw, 'repo_for_worker', return_value='o/r'):
            return fw.relay_done_board(
                messages or [done_message()], [worker], stall_test_config(), state,
                lambda _w: board, self.set_status, lambda _repo, _n: pr_row), state

    def test_open_pr_moves_to_in_review(self):
        moved, state = self.relay(base_worker(dispatchId='disp_done'), pr_row={'number': 99, 'state': 'OPEN'})
        self.assertEqual(self.set_calls, [('disp_done', 'in-review')])
        self.assertEqual(moved, ['disp_done:in-review'])
        self.relay(base_worker(dispatchId='disp_done'), pr_row={'number': 99, 'state': 'OPEN'}, state=state)
        self.assertEqual(len(self.set_calls), 1)

    def test_no_pr_moves_to_completed(self):
        self.relay(base_worker(dispatchId='disp_done', githubPullRequestNumber=None))
        self.assertEqual(self.set_calls, [('disp_done', 'completed')])

    def test_board_the_worker_set_is_left_alone(self):
        self.relay(base_worker(dispatchId='disp_done'), board='in-review', pr_row={'number': 99, 'state': 'OPEN'})
        self.assertEqual(self.set_calls, [])

    def test_unknown_board_or_pr_waits_for_next_pass(self):
        moved, state = self.relay(base_worker(dispatchId='disp_done'), board=None)
        self.assertEqual((moved, self.set_calls, state['board_done']), ([], [], []))
        moved, state = self.relay(base_worker(dispatchId='disp_done'), pr_row=None)
        self.assertEqual((moved, self.set_calls, state['board_done']), ([], [], []))

    def test_checkout_missing_from_board_is_marked_handled(self):
        moved, state = self.relay(base_worker(dispatchId='disp_done'), board='absent',
                                  pr_row={'number': 99, 'state': 'OPEN'})
        self.assertEqual((moved, self.set_calls, state['board_done']), ([], [], ['m1']))

    def test_main_pass_lists_the_board_and_sets_the_card(self):
        calls = []
        worker = base_worker(dispatchId='disp_done', githubPullRequestNumber=None,
                             resource={'worktreeId': 'repo-x::/w/fixture/done'})
        inventory = {'messages': [done_message()], 'workers': [worker], 'alive': {'run_fixture': True}, 'leads': {}}

        def rpc(*args):
            calls.append(args)
            if args[:2] == ('worktree', 'list'):
                return {'worktrees': [{'path': '/w/fixture/done', 'workspaceStatus': 'in-progress'}]}
            return {}

        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'config.json'
            state = Path(directory) / 'state.json'
            config.write_text(json.dumps({'runs': list(STALL_RUNS), 'worker_stall': {'label_repo': 'o/r'}}))
            state.write_text('{}')
            with isolated_main_env(directory), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(state)]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw, 'read_orca_inventory', return_value=inventory), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'pr_notices', return_value=[]), \
                    patch.object(fw, 'usage_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None), \
                    patch.object(fw.time, 'time', return_value=T0):
                fw.main()
                saved = json.loads(state.read_text())
        sets = [c for c in calls if c[:2] == ('worktree', 'set')]
        self.assertIn(('worktree', 'set', '--worktree', 'path:/w/fixture/done', '--workspace-status', 'completed'), sets)
        self.assertEqual(saved.get('board_done'), ['m1'])

    def test_bounced_or_failed_done_is_skipped(self):
        self.relay(base_worker(dispatchId='disp_done'), state={'bounced_done': ['m1']},
                   pr_row={'number': 99, 'state': 'OPEN'})
        self.relay(base_worker(dispatchId='disp_done'), messages=[done_message(outcome='failed')],
                   pr_row={'number': 99, 'state': 'OPEN'})
        self.assertEqual(self.set_calls, [])


class ReleaseBoardStatus(unittest.TestCase):
    def run_release(self, pr_state):
        calls = []
        pr_row = {'number': 99, 'state': pr_state, 'statusCheckRollup': [
            {'name': 'checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}]}
        with patch.object(fw, 'repo_for_worker', return_value='o/r'):
            freed = fw.release_green_successes(
                [done_message()], [base_worker(dispatchId='disp_done')], stall_test_config(), {},
                lambda _row: 'closed', lambda _r, _n: pr_row, set_status=lambda w, s: calls.append(s) or True)
        return freed, calls

    def test_merged_pr_release_sets_completed(self):
        freed, calls = self.run_release('MERGED')
        self.assertEqual(freed, ['disp_done'])
        self.assertEqual(calls, ['completed'])

    def test_open_pr_release_keeps_the_card(self):
        freed, calls = self.run_release('OPEN')
        self.assertEqual(freed, ['disp_done'])
        self.assertEqual(calls, [])


# A test loads fleet-watch.py when it execs the module or runs it with python. A mere mention does not count.
LOADS_FLEET_WATCH = re.compile(
    r"spec_from_file_location\([^)]*fleet-watch\.py|load\('fleet_watch', 'fleet-watch\.py'\)"
    r"|\$\{?PYTHON\b[^\n]*fleet-watch\.py|\bpython3?\b[^\n]*(?<![\w-])fleet-watch\.py")
ISOLATION_CHILD = 'FLEET_WATCH_LOG_ISOLATION_CHILD'


class TestLogIsolation(unittest.TestCase):
    """#1864: no fleet-watch test writes its fixture lines to ~/.orca/logs/fleet-watch.log."""
    TESTS = Path(__file__).resolve().parent
    RUNS = ('fleet-watch-babysit.test.sh', 'fleet-watch-wake.test.sh', 'test_fleet_watch_1016.py',
            'test_fleet_watch_1199.py', 'test_fleet_watch_1706.py', 'test_fleet_watch_986.py',
            'test_fleet_watch_stall.py')

    def test_every_file_that_loads_fleet_watch_isolates_the_log(self):
        missing = []
        for path in sorted(self.TESTS.iterdir()):
            if path.suffix not in ('.py', '.sh') or path == Path(__file__).resolve():
                continue
            text = path.read_text()
            if not LOADS_FLEET_WATCH.search(text):
                continue
            if 'FLEET_WATCH_LOG_PATH' not in text and 'fleet_watch_test_env' not in text:
                missing.append(path.name)
        self.assertEqual(missing, [])

    def test_blank_log_path_gets_a_temp_file(self):
        code = ('import os, fleet_watch_test_env; p = os.environ["FLEET_WATCH_LOG_PATH"]; '
                'print(p); print(os.path.isdir(os.path.dirname(p)))')
        for blank in (None, '', '  '):
            env = {k: v for k, v in os.environ.items() if k != 'FLEET_WATCH_LOG_PATH'}
            if blank is not None:
                env['FLEET_WATCH_LOG_PATH'] = blank
            out = subprocess.run(['python3', '-c', code], cwd=self.TESTS, env=env,
                                 capture_output=True, text=True, check=True).stdout.split()
            self.assertEqual(out[1], 'True')
            self.assertNotIn('.orca', out[0])
            self.assertFalse(os.path.exists(os.path.dirname(out[0])), 'temp dir not removed at exit')

    @unittest.skipIf(os.environ.get(ISOLATION_CHILD), 'child run of the isolation check')
    def test_runs_with_log_path_unset_write_no_default_log_line(self):
        with tempfile.TemporaryDirectory() as home:
            env = {k: v for k, v in os.environ.items() if k != 'FLEET_WATCH_LOG_PATH'}
            env.update({'HOME': home, ISOLATION_CHILD: '1',
                        'ASDF_DATA_DIR': os.environ.get('ASDF_DATA_DIR') or str(Path.home() / '.asdf')})
            for name in self.RUNS:
                cmd = ['bash', str(self.TESTS / name)] if name.endswith('.sh') else ['python3', str(self.TESTS / name)]
                result = subprocess.run(cmd, cwd=self.TESTS, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, '%s failed:\n%s' % (name, result.stderr[-2000:]))
            self.assertFalse((Path(home) / '.orca' / 'logs' / 'fleet-watch.log').exists())


# Recorded from Orca on 2026-12-26 (#2996), with ids, paths and host names replaced.
# `worker-read --limit 100` on a live Claude worker: the first page ends with a cursor, and the page that cursor
# returns is empty and carries the same cursor again. That empty page is the end of the transcript.
RECORDED_CURSOR = 'owr1_eyJ2IjoxLCJkIjoiY3R4X2ZpeHR1cmUiLCJzIjoidHJhbnNjcmlwdCJ9'


def recorded_transcript_pages(newest_ms):
    status = {'worker': 'ready', 'terminal': 'running', 'liveness': 'live'}
    first = {
        'dispatchId': 'ctx_fixture', 'source': 'transcript', 'sourceIdentity': 'nk5bViyn', 'provider': 'claude',
        'transcript': {
            'messages': [
                {'id': 'ebfcde8f', 'role': 'tool', 'blocks': [{'type': 'tool-result'}],
                 'timestamp': newest_ms - 7006, 'source': 'transcript', 'parentId': 'a3ace127'},
                {'id': '9d9b92e0', 'role': 'assistant', 'blocks': [{'type': 'tool-call'}],
                 'timestamp': newest_ms, 'source': 'transcript', 'parentId': 'cc596158'},
            ],
            'nextCursor': RECORDED_CURSOR, 'limited': True, 'returnedMessageCount': 2},
        'cursor': RECORDED_CURSOR, 'status': status, 'fallbackReason': None,
        'warnings': ['Oversized tool input was clipped.'], 'sourceExact': True, 'contentComplete': False,
        'clipping': ['transcript_payload'],
    }
    last = {
        'dispatchId': 'ctx_fixture', 'source': 'transcript', 'sourceIdentity': 'nk5bViyn', 'provider': 'claude',
        'transcript': {'messages': [], 'nextCursor': RECORDED_CURSOR, 'limited': False, 'returnedMessageCount': 0},
        'cursor': RECORDED_CURSOR, 'status': status, 'fallbackReason': None, 'warnings': [], 'sourceExact': True,
        'contentComplete': True,
    }
    return first, last


# `worker-read --source terminal`: what an agent with no transcript file answers. There is no transcript key.
RECORDED_TERMINAL_ONLY = {
    'dispatchId': 'ctx_fixture', 'source': 'terminal', 'sourceIdentity': '6k7_oVTP', 'fallbackReason': None,
    'status': {'worker': 'ready', 'terminal': 'running', 'liveness': 'live'},
    'contentComplete': True, 'sourceExact': True, 'warnings': [], 'cursor': '3',
    'terminal': {'handle': 'term_host_b', 'status': 'running', 'tail': ['', '  Working (4m 12s)', ''],
                 'truncated': False, 'limited': True, 'oldestCursor': '0', 'nextCursor': '3', 'latestCursor': '3',
                 'returnedLineCount': 3, 'tailRows': 3, 'source': 'screen'},
}


def recorded_coordinator_row(**kw):
    """The coordinator's worker-list row for a worker on another host: no terminal, no projection."""
    row = {'dispatchId': 'ctx_remote', 'taskId': 'task_remote', 'state': 'ready', 'host': 'host-b',
           'asOf': '2026-12-25T17:49:45Z'}
    row.update(kw)
    return row


# The same worker on its own host: worker-show and one terminal list row.
RECORDED_HOST_SHOW = {
    'dispatchId': 'ctx_remote', 'taskId': 'task_remote', 'runId': 'run_host_b', 'state': 'ready',
    'stage': 'input_accepted', 'liveness': 'live', 'activity': 'working', 'lastActivity': 'just now',
    'terminal': 'term_host_b', 'terminalState': 'active', 'workspace': 'repo-b::/w/dev-77', 'coordinatedFrom': 'host-a',
}


def recorded_host_terminal(last_output_ms):
    return {'handle': 'term_host_b', 'title': '#77|fullstack-dev', 'lastOutputAt': last_output_ms, 'connected': True,
            'verdict': 'live', 'orphaned': False, 'executionHostId': 'local', 'writable': True,
            'branch': 'refs/heads/dev-77', 'worktreeId': 'repo-b::/w/dev-77', 'worktreePath': '/w/dev-77',
            'tabId': 'tab_1', 'leafId': 'leaf_1', 'ptyId': 'pty_1'}


def remote_row(last_output_ms, **kw):
    """recorded_coordinator_row as the pass holds it once its host's terminal list was read."""
    row = recorded_coordinator_row(_host='host-b', _host_terminal='term_host_b', _host_last_output=last_output_ms,
                                   title='#77|fullstack-dev')
    row.update(kw)
    return row


STOP_CALLS = ('worker-stop', 'worker-release', 'close', 'interrupt', 'kill')


def stops_in(calls):
    return [c for c in calls if any(word in c for word in STOP_CALLS) or (c and c[0] == 'bash')]


class RemoteTranscriptRecorded(unittest.TestCase):
    """remote_last_activity on the replies Orca really gives (#2996)."""

    def paged(self, pages, calls):
        def rpc(*a):
            calls.append(a)
            return pages[min(len(calls), len(pages)) - 1]
        return rpc

    def test_empty_last_page_with_a_cursor_ends_the_transcript(self):
        calls = []
        pages = recorded_transcript_pages(int((T0 - 60) * 1000))
        self.assertEqual(fw.remote_last_activity(self.paged(pages, calls), 'ctx_fixture', 'host-b', T0, WINDOW),
                         ('active', T0 - 60))
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[1][-2:], ('--cursor', RECORDED_CURSOR))

    def test_old_activity_before_that_empty_page_is_silent(self):
        pages = recorded_transcript_pages(int((T0 - 2 * WINDOW) * 1000))
        self.assertEqual(fw.remote_last_activity(self.paged(pages, []), 'ctx_fixture', 'host-b', T0, WINDOW),
                         ('silent', T0 - 2 * WINDOW))

    def test_a_cursor_that_does_not_move_ends_the_transcript(self):
        calls = []
        first, _last = recorded_transcript_pages(int((T0 - 60) * 1000))
        self.assertEqual(fw.remote_last_activity(self.paged([first, first], calls), 'd', 'host-b', T0, WINDOW)[0],
                         'active')
        self.assertEqual(len(calls), 2)

    def test_terminal_only_agent_is_unknown_never_silent(self):
        self.assertEqual(fw.remote_last_activity(lambda *a: RECORDED_TERMINAL_ONLY, 'ctx_fixture', 'host-b', T0, WINDOW),
                         ('unknown', None))

    def test_no_dated_tool_activity_is_unknown(self):
        text_only = {'transcript': {'messages': [{'role': 'assistant', 'blocks': [{'type': 'text'}],
                                                  'timestamp': OLD_MS}], 'nextCursor': None}}
        self.assertEqual(fw.remote_last_activity(lambda *a: text_only, 'd', 'host-b', T0, WINDOW), ('unknown', None))
        empty = {'transcript': {'messages': [], 'nextCursor': None}}
        self.assertEqual(fw.remote_last_activity(lambda *a: empty, 'd', 'host-b', T0, WINDOW), ('unknown', None))

    def test_a_transcript_past_the_page_cap_is_still_unknown(self):
        calls = []

        def rpc(*a):
            calls.append(a)
            return {'transcript': {'messages': [tool_message(OLD_MS)], 'nextCursor': 'c%d' % len(calls)}}

        self.assertEqual(fw.remote_last_activity(rpc, 'd', 'host-b', T0, WINDOW), ('unknown', None))
        self.assertEqual(len(calls), fw.REMOTE_READ_MAX_PAGES)

    def test_a_terminal_only_worker_is_not_flagged_by_the_stall_pass(self):
        calls = []

        def rpc(*a):
            calls.append(a)
            return RECORDED_TERMINAL_ONLY if a[:2] == ('orchestration', 'worker-read') else {}

        notices, bits = fw.worker_stall_pass(
            stall_test_config(), {}, T0, [remote_worker()], {'term_fix': OLD_MS}, rpc)
        self.assertEqual(notices, [])
        self.assertIn('remote_stall_check=disp_fixture:unknown', bits)
        self.assertEqual(stops_in(calls), [])


class RemoteHostClock(unittest.TestCase):
    """A worker on another host is judged by its own host's lastOutputAt and reached on its own terminal (#2996)."""

    def host_rpc(self, calls, last_output_ms, show=RECORDED_HOST_SHOW):
        def rpc(*a):
            calls.append(a)
            if a[:2] == ('terminal', 'list'):
                return {'terminals': [recorded_host_terminal(last_output_ms)], 'truncated': False,
                        'hostScope': {'hostIds': ['local'], 'omittedHostIds': []}}
            if a[:2] == ('orchestration', 'worker-show'):
                return show
            return {}
        return rpc

    def test_the_host_terminal_list_gives_the_row_its_handle_and_clock(self):
        calls, row = [], recorded_coordinator_row()
        stamp = int((T0 - 60) * 1000)
        self.assertEqual(fw.gone_remote_dispatch_notices([row], {}, self.host_rpc(calls, stamp)), [])
        self.assertEqual((row['_host_terminal'], row['_host_last_output']), ('term_host_b', stamp))
        self.assertEqual(fw.worker_output_clock(row, {}, {}), ('term_host_b', T0 - 60))
        self.assertIn(('terminal', 'list', '--environment', 'host-b'), calls)

    def test_a_row_whose_terminal_is_gone_keeps_no_clock(self):
        row = recorded_coordinator_row()
        gone = dict(RECORDED_HOST_SHOW, terminal='term_other')
        notices = fw.gone_remote_dispatch_notices([row], {}, self.host_rpc([], OLD_MS, show=gone))
        self.assertEqual(len(notices), 1)
        self.assertNotIn('_host_last_output', row)

    def test_local_rows_read_the_local_terminal_list(self):
        self.assertEqual(fw.worker_output_clock(base_worker(), {'term_fix': OLD_MS}, {}), ('term_fix', OLD_MS / 1000))
        self.assertEqual(fw.worker_output_clock(base_worker(), {}, {}), ('term_fix', None))
        self.assertEqual(fw.worker_output_clock(recorded_coordinator_row(), {}, {}), ('', None))

    def test_a_busy_remote_worker_is_never_flagged_and_its_transcript_is_not_read(self):
        calls = []
        row = remote_row(int((T0 - 30) * 1000))
        for now in (T0, T0 + 300, T0 + 600):
            row['_host_last_output'] = int((now - 30) * 1000)
            notices, bits = fw.worker_stall_pass(
                stall_test_config(), {}, now, [row], {}, lambda *a: calls.append(a) or {})
            self.assertEqual((notices, bits), ([], []))
        self.assertEqual(calls, [])

    def test_a_silent_remote_worker_is_flagged_from_its_host_clock(self):
        calls = []
        row = remote_row(int((T0 - 2 * WINDOW) * 1000))
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), {}, T0, [row], {}, lambda *a: calls.append(a) or {})
        self.assertIn('remote_stall_check=ctx_remote:silent', bits)
        self.assertIn('stall_report=ctx_remote', bits)
        self.assertEqual(len(notices), 1)
        self.assertFalse(any(c[:2] == ('orchestration', 'worker-read') for c in calls))

    def test_no_output_time_from_the_host_is_unknown_never_silent(self):
        for value in (None, 0):
            notices, bits = fw.worker_stall_pass(
                stall_test_config(), {}, T0, [remote_row(value)], {}, lambda *a: {})
            self.assertEqual(notices, [])
            self.assertEqual(bits, ['remote_stall_check=ctx_remote:unknown'])

    def nudged_remote_worker(self):
        """A remote worker silent for two windows, right after its ladder nudge: its host now reports the typed
        nudge as the terminal's newest output. Returns (calls, state, row, run, start, nudged)."""
        calls, state = [], {}
        start = T0 - WINDOW - 60
        row = remote_row(int(start * 1000))

        def run(now):
            return fw.worker_stall_pass(stall_test_config(), state, now, [row], {}, lambda *a: calls.append(a) or {},
                                        head_of=lambda _w: 'sha1', holds_work=lambda _w: False)

        run(T0)
        nudged = start + 2 * WINDOW
        _, bits = run(nudged)
        self.assertIn('stall_nudge=ctx_remote', bits)
        row['_host_last_output'] = int((nudged + 2) * 1000)
        return calls, state, row, run, start, nudged

    def nudges_in(self, calls):
        return [c for c in calls if c[:2] == ('terminal', 'send')]

    def test_the_ladder_nudge_reaches_the_remote_terminal(self):
        calls, state, _row, run, start, nudged = self.nudged_remote_worker()
        sends = self.nudges_in(calls)
        self.assertEqual(len(sends), 1)
        self.assertEqual(sends[0][2:4], ('--terminal', 'term_host_b'))
        self.assertEqual(sends[0][-2:], ('--environment', 'host-b'))
        # The pass after the nudge reads the nudge's own echo. The worker is still silent and still on the ladder.
        notices, bits = run(nudged + 300)
        self.assertEqual((notices, bits), ([], ['remote_stall_check=ctx_remote:silent']))
        self.assertEqual(state['stall_ladder']['ctx_remote']['nudged_at'], nudged)
        notices, bits = run(start + 3 * WINDOW + 1)
        self.assertIn('stall_hold=ctx_remote', bits)
        self.assertEqual(len(notices), 1)
        self.assertEqual(len(self.nudges_in(calls)), 1)
        self.assertEqual(stops_in(calls), [])

    def test_the_nudge_echo_keeps_a_silent_remote_worker_on_the_ladder_until_it_is_escalated(self):
        calls, state, _row, run, start, nudged = self.nudged_remote_worker()
        notices, bits = [], []
        for now in range(nudged + 300, start + 4 * WINDOW, 300):
            more, log = run(now)
            self.assertIn('ctx_remote', state['stall_ladder'], now - nudged)
            if 'stall_hold=ctx_remote' in log:
                self.assertGreaterEqual(now, start + 3 * WINDOW)
            notices += more
            bits += log
        self.assertEqual(bits.count('stall_hold=ctx_remote'), 1)
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('fleet-watch did not stop it', notices[0])
        self.assertEqual(len(self.nudges_in(calls)), 1)
        self.assertEqual(stops_in(calls), [])

    def test_output_of_its_own_after_the_nudge_takes_a_remote_worker_off_the_ladder(self):
        calls, state, row, run, start, nudged = self.nudged_remote_worker()
        printed = nudged + 240  # later than the echo of the nudge: the worker itself printed
        row['_host_last_output'] = int(printed * 1000)
        self.assertEqual(run(nudged + 300), ([], []))
        self.assertNotIn('ctx_remote', state['stall_ladder'])
        for now in range(nudged + 600, start + 4 * WINDOW, 300):
            row['_host_last_output'] = int((now - 20) * 1000)
            self.assertEqual(run(now), ([], []))
        self.assertEqual(len(self.nudges_in(calls)), 1)
        # Silent again: a new stall, counted from its last output, with its own nudge two windows in.
        last = row['_host_last_output'] / 1000
        _, bits = run(last + WINDOW)
        self.assertNotIn('stall_nudge=ctx_remote', bits)
        self.assertEqual(state['stall_ladder']['ctx_remote'], {'since': last, 'head': ''})
        _, bits = run(last + 2 * WINDOW)
        self.assertIn('stall_nudge=ctx_remote', bits)
        self.assertEqual(len(self.nudges_in(calls)), 2)
        self.assertEqual(stops_in(calls), [])

    def test_output_after_the_nudge_that_is_first_seen_late_starts_the_count_again(self):
        calls, state, row, run, start, nudged = self.nudged_remote_worker()
        printed = nudged + 240
        row['_host_last_output'] = int(printed * 1000)
        # No pass ran while it printed. By now it is silent again, past the old third window and the nudge window.
        notices, bits = run(printed + WINDOW + 60)
        self.assertGreater(printed + WINDOW + 60, start + 3 * WINDOW)
        self.assertNotIn('stall_hold=ctx_remote', bits)
        self.assertEqual(notices, [])
        self.assertEqual(state['stall_ladder']['ctx_remote'], {'since': printed, 'head': ''})
        self.assertEqual(len(self.nudges_in(calls)), 1)

    def test_a_budget_nudge_echo_does_not_restart_the_remote_ladder(self):
        calls, state = [], {}
        start = T0 - WINDOW - 60
        row = remote_row(int(start * 1000))
        rpc = lambda *a: calls.append(a) or {}  # noqa: E731

        def run(now):
            _, stall_bits = fw.worker_stall_pass(stall_test_config(), state, now, [row], {}, rpc,
                                                 head_of=lambda _w: 'sha1', holds_work=lambda _w: False)
            _, budget_bits = fw.worker_budget_pass(stall_test_config(), state, now, [row], {}, rpc,
                                                   labels_of=labels_for('L'), holds_work=lambda _w: False)
            return stall_bits + budget_bits

        self.assertIn('budget_nudge=ctx_remote', run(T0))
        row['_host_last_output'] = int((T0 + 2) * 1000)  # the budget nudge, as its host reports it
        self.assertIn('remote_stall_check=ctx_remote:silent', run(T0 + 300))
        self.assertEqual(state['stall_ladder']['ctx_remote']['since'], start)
        self.assertIn('stall_nudge=ctx_remote', run(start + 2 * WINDOW))
        row['_host_last_output'] = int((start + 2 * WINDOW + 2) * 1000)
        self.assertIn('stall_hold=ctx_remote', run(start + 3 * WINDOW + 1))
        self.assertEqual(stops_in(calls), [])

    def test_the_runtime_line_printing_on_a_remote_screen_does_not_start_a_new_silence(self):
        calls, state = [], {}
        row = remote_row(int(T0 * 1000))

        def run(minutes):
            typed = len(calls)
            bits = fw.worker_budget_pass(stall_test_config(), state, T0 + minutes * 60, [row], {},
                                         lambda *a: calls.append(a) or {}, labels_of=labels_for('L'))[1]
            if len(calls) > typed:
                row['_host_last_output'] = int((T0 + minutes * 60 + 2) * 1000)  # the line, as its host reports it
            return bits

        self.assertEqual(run(0), [])
        self.assertEqual(run(15), ['budget_nudge=ctx_remote'])
        self.assertEqual(run(25), ['budget_urgent=ctx_remote:silence'])
        self.assertEqual(run(45), ['budget_urgent=ctx_remote:runtime'])
        self.assertEqual(run(60), [])
        self.assertEqual(len([c for c in calls if c[:2] == ('terminal', 'send')]), 2)
        row['_host_last_output'] = int((T0 + 65 * 60) * 1000)  # the worker itself
        self.assertEqual(run(66), [])
        self.assertEqual(run(81), ['budget_nudge=ctx_remote'])
        self.assertEqual(stops_in(calls), [])

    def test_a_line_typed_over_an_unknown_output_time_is_never_an_earlier_silence(self):
        state = {}
        row = remote_row(None)
        fw.note_remote_typing(state, row, T0)
        self.assertNotIn('remote_typed', state)
        self.assertIsNone(fw.remote_own_output(state, row))
        notices, bits = fw.worker_stall_pass(stall_test_config(), state, T0 + 300, [row], {}, lambda *a: {})
        self.assertEqual((notices, bits), ([], ['remote_stall_check=ctx_remote:unknown']))
        # With no earlier time to fall back on, the typed line is the clock: silence counts from it, not before.
        row['_host_last_output'] = int((T0 + 2) * 1000)
        self.assertEqual(fw.worker_stall_pass(stall_test_config(), state, T0 + WINDOW, [row], {}, lambda *a: {}),
                         ([], []))
        fw.worker_stall_pass(stall_test_config(), state, T0 + 2 + WINDOW, [row], {}, lambda *a: {})
        self.assertEqual(state['stall_ladder']['ctx_remote']['since'], T0 + 2)

    def test_a_line_typed_into_a_local_terminal_leaves_no_record(self):
        state = {}
        fw.note_remote_typing(state, base_worker(), T0)
        self.assertEqual(state, {})

    def test_the_typing_record_leaves_with_the_worker(self):
        state = {}
        row = remote_row(int((T0 - 60) * 1000))
        fw.note_remote_typing(state, row, T0)
        self.assertEqual(state['remote_typed'], {'ctx_remote': {'at': T0, 'before': T0 - 60}})
        other = remote_row(int((T0 + 290) * 1000), dispatchId='ctx_other')
        fw.worker_stall_pass(stall_test_config(), state, T0 + 300, [other], {}, lambda *a: {})
        self.assertEqual(state['remote_typed'], {})

    def test_a_silent_remote_verifier_fleet_watch_started_is_never_stopped(self):
        calls = []
        state = mark_own({}, 'ctx_remote')
        row = remote_row(int((T0 - 4 * WINDOW) * 1000), title='#99|qa-sdet')
        notices, bits = fw.worker_stall_pass(
            stall_test_config(), state, T0, [row], {}, lambda *a: calls.append(a) or {})
        self.assertEqual(stops_in(calls), [])
        self.assertIn('stall_hold=ctx_remote', bits)
        self.assertEqual(len(notices), 1)
        self.assertIn('did not stop or restart', notices[0])
        again, _ = fw.worker_stall_pass(
            stall_test_config(), state, T0 + 300, [row], {}, lambda *a: calls.append(a) or {})
        self.assertEqual(again, [])
        self.assertEqual(stops_in(calls), [])

    def test_the_signal_pass_reads_the_remote_clock(self):
        row = remote_row(int((T0 - 3600) * 1000))
        state = {}
        notices, bits = fw.worker_signal_pass({}, state, T0, [row], {}, runs_fn=lambda *_a: None)
        self.assertEqual(notices, [])
        notices, bits = fw.worker_signal_pass({}, state, T0 + 3600, [row], {}, runs_fn=lambda *_a: None)
        self.assertEqual(bits, ['signal_idle=ctx_remote'])
        unknown = remote_row(None, dispatchId='ctx_unknown')
        for now in (T0, T0 + 7200):
            self.assertEqual(fw.worker_signal_pass({}, {}, now, [unknown], {}, runs_fn=lambda *_a: None), ([], []))

    def test_a_remote_worker_its_own_host_says_finished_is_left_alone(self):
        # The coordinator's row still says ready; the terminal it left behind has been quiet for hours.
        calls = []
        row = remote_row(int((T0 - 6 * WINDOW) * 1000), _state='succeeded')
        rpc = lambda *a: calls.append(a) or {}  # noqa: E731
        self.assertEqual(fw.worker_stall_pass(stall_test_config(), {}, T0, [row], {}, rpc), ([], []))
        state = {}
        for now in (T0, T0 + 7200):
            self.assertEqual(fw.worker_signal_pass({}, state, now, [row], {}, runs_fn=lambda *_a: None), ([], []))
        self.assertEqual(fw.worker_budget_pass(stall_test_config(), {}, T0, [row], {}, rpc), ([], []))
        self.assertEqual(fw.unread_nudge_pass({}, T0, [row], {}, [{'id': 'm1', 'to': 'term_host_b'}], rpc), [])
        self.assertEqual(calls, [])

    def test_the_unread_nudge_is_sent_on_the_workers_host(self):
        calls = []
        row = remote_row(int((T0 - 3600) * 1000))
        bits = fw.unread_nudge_pass({}, T0, [row], {}, [{'id': 'm1', 'to': 'term_host_b'}],
                                    lambda *a: calls.append(a) or {})
        self.assertEqual(bits, ['nudged=term_host_b'])
        self.assertEqual(calls[0][2:4], ('--terminal', 'term_host_b'))
        self.assertEqual(calls[0][-2:], ('--environment', 'host-b'))


def sized_worker(size_class, **kw):
    title = '#99|qa-sdet' if size_class == 'verifier' else '#77|fullstack-dev'
    return base_worker(dispatchId='disp_' + size_class, githubPullRequestNumber=None, title=title, **kw)


def labels_for(size_class):
    return lambda _repo, _number: [] if size_class in ('L', 'verifier') else ['P1', 'size:' + size_class]


class SizeBudgets(unittest.TestCase):
    """Silence and runtime budgets by task size (#2996, tightened #3491). Messages only, never a stop."""

    TABLE = {'S': (6, 10, 18), 'M': (10, 15, 28), 'L': (15, 25, 45), 'verifier': (8, 12, 20)}

    def setUp(self):
        self.calls = []

    def rpc(self, *a):
        self.calls.append(a)
        return {}

    def sends(self):
        return [c for c in self.calls if c[:2] == ('terminal', 'send')]

    def run_pass(self, state, now, w, last_s, size_class='L', config=None, **kw):
        kw.setdefault('holds_work', lambda _w: False)
        kw.setdefault('labels_of', labels_for(size_class))
        term = {} if last_s is None else {'term_fix': int(last_s * 1000)}
        return fw.worker_budget_pass(config or stall_test_config(), state, now, [w], term, self.rpc, **kw)

    def test_default_budgets_and_overrides(self):
        for size_class, minutes in self.TABLE.items():
            self.assertEqual(fw.stall_budget_seconds({}, size_class), tuple(m * 60 for m in minutes))
        config = stall_test_config({'budgets': {'S': {'nudge_minutes': 5, 'urgent_minutes': 20, 'runtime_minutes': 'soon'},
                                                'verifier': {'urgent_minutes': 0}}})
        self.assertEqual(fw.stall_budget_seconds(config, 'S'), (300, 600, 1080))
        self.assertEqual(fw.stall_budget_seconds(config, 'verifier'), (480, 720, 1200))
        self.assertEqual(fw.stall_budget_seconds(config, 'M'), (600, 900, 1680))
        # stall_idle_limit_seconds clamps looser overrides to the tightened 15 min default.
        self.assertEqual(fw.stall_idle_limit_seconds({'worker_stall': {'stall_idle_seconds': 1800}}), 900)
        self.assertEqual(fw.stall_idle_limit_seconds({'worker_stall': {'stall_idle_seconds': 600}}), 600)

    def test_class_comes_from_the_size_label_or_the_verifier_role(self):
        cfg = stall_test_config()
        for labels, want in ((['size:S'], 'S'), (['P1', 'size:M'], 'M'), (['size:L'], 'L'), (['P1'], 'L'),
                             (['size:S', 'size:L'], 'L')):
            self.assertEqual(fw.stall_budget_class(sized_worker('x'), {}, cfg, lambda _r, _n, got=labels: got), want)
        never = lambda _r, _n: self.fail('a verifier needs no label read')  # noqa: E731
        self.assertEqual(fw.stall_budget_class(sized_worker('verifier'), {}, cfg, never), 'verifier')
        secops = base_worker(dispatchId='d2', title='#12|secops-finops')
        self.assertEqual(fw.stall_budget_class(secops, {}, cfg, never), 'verifier')
        own = base_worker(dispatchId='d3', title='')
        self.assertEqual(fw.stall_budget_class(own, mark_own({}, 'd3'), cfg, never), 'verifier')
        no_issue = base_worker(dispatchId='d4', title='', githubPullRequestNumber=None)
        self.assertEqual(fw.stall_budget_class(no_issue, {}, cfg, never), 'L')

    def test_unread_labels_get_the_lenient_budget_and_are_asked_again(self):
        asked, state, cfg = [], {}, stall_test_config()

        def labels_of(repo, number):
            asked.append((repo, number))
            return None if len(asked) == 1 else ['size:S']

        w = sized_worker('S')
        self.assertEqual(fw.stall_budget_class(w, state, cfg, labels_of), 'L')
        self.assertEqual(fw.stall_budget_class(w, state, cfg, labels_of), 'S')
        self.assertEqual(fw.stall_budget_class(w, state, cfg, labels_of), 'S')
        self.assertEqual(asked, [('o/r', 77), ('o/r', 77)])

    def test_each_size_nudges_then_escalates_at_its_own_thresholds(self):
        for size_class, (nudge, urgent, _runtime) in self.TABLE.items():
            with self.subTest(size=size_class):
                self.calls = []
                state, w = {}, sized_worker(size_class)
                quiet_from = T0
                notices, bits = self.run_pass(state, quiet_from + nudge * 60 - 30, w, quiet_from, size_class)
                self.assertEqual((notices, bits, self.sends()), ([], [], []))
                at_nudge = quiet_from + nudge * 60
                notices, bits = self.run_pass(state, at_nudge, w, quiet_from, size_class)
                self.assertEqual(bits, ['budget_nudge=disp_' + size_class])
                self.assertEqual(len(notices), 1)
                self.assertNotIsInstance(notices[0], fw.Urgent)
                self.assertIn('size %s nudge budget of %d min' % (size_class, nudge), notices[0])
                self.assertIn('nudged in its terminal', notices[0])
                self.assertEqual(len(self.sends()), 1)
                self.assertIn('--enter', self.sends()[0])
                # The nudge itself prints in the terminal: that output must not restart the silence.
                echo = at_nudge + 5
                notices, bits = self.run_pass(state, quiet_from + urgent * 60 - 30, w, echo, size_class)
                self.assertEqual((notices, bits), ([], []))
                notices, bits = self.run_pass(state, quiet_from + urgent * 60, w, echo, size_class)
                self.assertEqual(bits, ['budget_urgent=disp_%s:silence' % size_class])
                self.assertEqual(len(notices), 1)
                self.assertIsInstance(notices[0], fw.Urgent)
                self.assertIn('size %s urgent budget of %d min' % (size_class, urgent), notices[0])
                notices, bits = self.run_pass(state, quiet_from + urgent * 60 + 600, w, echo, size_class)
                self.assertEqual((notices, bits), ([], []))
                self.assertEqual(len(self.sends()), 1)
                self.assertEqual(stops_in(self.calls), [])

    def test_runtime_budget_validates_a_worker_that_is_still_printing(self):
        for size_class, (_nudge, _urgent, runtime) in self.TABLE.items():
            with self.subTest(size=size_class):
                self.calls = []
                state, w = {}, sized_worker(size_class)
                self.run_pass(state, T0, w, T0 - 5, size_class)
                before = T0 + runtime * 60 - 30
                self.assertEqual(self.run_pass(state, before, w, before - 5, size_class), ([], []))
                over = T0 + runtime * 60
                notices, bits = self.run_pass(state, over, w, over - 5, size_class)
                self.assertEqual(bits, ['budget_urgent=disp_%s:runtime' % size_class])
                self.assertEqual(len(notices), 1)
                self.assertIsInstance(notices[0], fw.Urgent)
                self.assertIn('running %d min, past its size %s runtime budget of %d min' % (
                    runtime, size_class, runtime), notices[0])
                self.assertIn('terminal silent 0 min', notices[0])
                self.assertEqual(len(self.sends()), 1)
                self.assertEqual(self.run_pass(state, over + 600, w, over + 595, size_class), ([], []))
                self.assertEqual(len(self.sends()), 1)
                self.assertEqual(stops_in(self.calls), [])

    def test_a_busy_worker_inside_its_budgets_gets_nothing(self):
        state, w = {}, sized_worker('S')
        asked = []
        for minute in range(0, 17, 4):
            now = T0 + minute * 60
            self.assertEqual(self.run_pass(state, now, w, now - 20, labels_of=lambda r, n: asked.append(n)), ([], []))
        self.assertEqual((self.calls, asked), ([], []))

    def test_output_after_the_nudge_ends_the_silence_and_a_new_one_nudges_again(self):
        state, w = {}, sized_worker('S')
        self.run_pass(state, T0 + 360, w, T0, 'S')
        self.assertEqual(len(self.sends()), 1)
        working = T0 + 360 + 240
        self.assertEqual(self.run_pass(state, working + 60, w, working, 'S'), ([], []))
        self.assertNotIn('nudged_at', state['stall_budget']['disp_S'])
        notices, bits = self.run_pass(state, working + 360, w, working, 'S')
        self.assertEqual(bits, ['budget_nudge=disp_S'])
        self.assertEqual(len(self.sends()), 2)

    def test_unknown_output_time_is_never_silence(self):
        state, w = {}, sized_worker('S')
        for now in (T0, T0 + 600, T0 + 900):
            self.assertEqual(self.run_pass(state, now, w, None, 'S'), ([], []))
        notices, bits = self.run_pass(state, T0 + 1080, w, None, 'S')
        self.assertEqual(bits, ['budget_urgent=disp_S:runtime'])
        self.assertIn('terminal output time unknown', notices[0])
        self.assertFalse(any('silent' in bit for bit in bits))

    def test_an_undelivered_nudge_is_said_and_tried_again(self):
        state, w = {}, sized_worker('S')
        fail = {'on': True}

        def rpc(*a):
            self.calls.append(a)
            if fail['on'] and a[:2] == ('terminal', 'send'):
                raise fw.OrcaReadError('terminal_not_writable')
            return {}

        kw = dict(labels_of=labels_for('S'), holds_work=lambda _w: True)
        notices, bits = fw.worker_budget_pass(stall_test_config(), state, T0 + 360, [w],
                                              {'term_fix': T0 * 1000}, rpc, **kw)
        self.assertEqual(bits, ['budget_nudge_undelivered=disp_S'])
        self.assertIn('the nudge could not be delivered', notices[0])
        self.assertIn('checkout holds unpushed commits or changed files', notices[0])
        fail['on'] = False
        notices, bits = fw.worker_budget_pass(stall_test_config(), state, T0 + 600, [w],
                                              {'term_fix': T0 * 1000}, rpc, **kw)
        self.assertEqual(bits, ['budget_urgent=disp_S:silence', 'budget_nudge=disp_S'])
        self.assertEqual(stops_in(self.calls), [])

    def test_the_nudge_reaches_a_worker_on_another_host(self):
        state = {}
        row = remote_row(int(T0 * 1000))
        notices, bits = fw.worker_budget_pass(
            stall_test_config(), state, T0 + 900, [row], {}, self.rpc, labels_of=labels_for('L'),
            children={'ctx_remote': 'not read'})
        self.assertEqual(bits, ['budget_nudge=ctx_remote'])
        self.assertEqual(self.sends()[0][2:4], ('--terminal', 'term_host_b'))
        self.assertEqual(self.sends()[0][-2:], ('--environment', 'host-b'))
        self.assertIn('checkout on another host, not read', notices[0])
        self.assertIn('child processes not read', notices[0])
        row['_host_last_output'] = int((T0 + 905) * 1000)
        notices, bits = fw.worker_budget_pass(
            stall_test_config(), state, T0 + 1500, [row], {}, self.rpc, labels_of=labels_for('L'))
        self.assertEqual(bits, ['budget_urgent=ctx_remote:silence'])
        self.assertEqual(stops_in(self.calls), [])

    def test_a_child_check_that_did_not_run_is_not_read_never_no_hung_command(self):
        w = sized_worker('S')
        notices, _bits = self.run_pass({}, T0 + 360, w, T0, size_class='S')
        self.assertIn('child processes not read', notices[0])
        notices, _bits = self.run_pass({}, T0 + 360, w, T0, size_class='S', children={})
        self.assertIn('child processes show no hung command', notices[0])

    def test_a_worker_waiting_on_its_coordinator_is_not_silent(self):
        state, w = {}, sized_worker('S')
        self.assertEqual(self.run_pass(state, T0 + 1200, w, T0, 'S', waiting={'disp_S'}), ([], []))
        self.assertEqual(self.calls, [])

    def test_held_reaper_and_exempt_workers_are_left_alone(self):
        w = sized_worker('S')
        self.assertEqual(self.run_pass({}, T0 + 1200, w, T0, 'S', skip={'disp_S'}), ([], []))
        manager = base_worker(dispatchId='disp_rm', title='#5|release-manager')
        state = {'stall_budget': {'disp_rm': {'first_seen': T0 - 9000}}}
        self.assertEqual(self.run_pass(state, T0, manager, T0 - 9000), ([], []))
        self.assertEqual(self.calls, [])

    def test_a_standing_verifier_waiting_at_its_prompt_is_left_alone(self):
        w = sized_worker('verifier')
        state = {'standing_verifiers': {'host-b': {'dispatch_id': 'disp_verifier'}},
                 'stall_budget': {'disp_verifier': {'first_seen': T0 - 9000}}}
        self.assertEqual(self.run_pass(state, T0, w, T0 - 9000, 'verifier'), ([], []))
        self.assertEqual(self.calls, [])
        # The same row with no standing record is past every verifier budget.
        del state['standing_verifiers']
        _notices, bits = self.run_pass(state, T0, w, T0 - 9000, 'verifier')
        self.assertEqual(bits, ['budget_nudge=disp_verifier', 'budget_urgent=disp_verifier:runtime'])

    def test_no_stall_config_means_no_validation(self):
        w = sized_worker('S')
        self.assertEqual(fw.worker_budget_pass({}, {}, T0 + 9000, [w], {'term_fix': T0 * 1000}, self.rpc), ([], []))
        self.assertEqual(self.calls, [])

    def test_a_gone_worker_leaves_the_book(self):
        state, w = {}, sized_worker('S')
        self.run_pass(state, T0 + 600, w, T0, 'S')
        self.assertIn('disp_S', state['stall_budget'])
        fw.worker_budget_pass(stall_test_config(), state, T0 + 900, [], {}, self.rpc)
        self.assertEqual(state['stall_budget'], {})


# `ps -axww -o pid=,ppid=,pcpu=,etime=,command=` under one Claude worker, recorded 2026-12-26 (#2996) and cut to the
# rows that matter; paths and names replaced. 900 is the agent. 910 is a tool command stuck at a prompt under the
# agent's moving spinner. The rest are what an agent keeps open or a worker starts on purpose.
RECORDED_PS = '''\
  900   800   3.1    41:10 claude --dangerously-skip-permissions
  910   900   0.0    21:40 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'npx create-thing demo'
  911   910   0.0    21:40 npm exec create-thing demo
  912   911   0.0    21:39 node /home/dev/.npm/_npx/6583/node_modules/.bin/create-thing demo
  920   900   0.0    41:05 npm exec @modelcontextprotocol/server-pdf --stdio
  921   920   0.0    41:04 node /home/dev/.npm/_npx/6583/node_modules/.bin/mcp-pdf-server --stdio
  930   900   0.0    00:38 caffeinate -i -t 300
  940   900   0.0    51:49 /bin/sh -c exec 3<&0; "$@" & watcher=$!; (read -r _ <&3; kill 0) & stopper=$!; wait $watcher; kill $stopper sh /opt/homebrew/bin/git -c protocol.ext.allow=never cat-file --batch
  950   900   0.0    08:48 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'bash both.sh'
  951   950   0.0    08:48 /home/dev/.asdf/installs/python/3.15.2/bin/python3 /home/dev/dotfiles/script/heavy-gate.py gate --weight 2 -- both.sh
  960   900   0.0    30:02 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'bun run dev'
  961   960   0.0    30:02 bun run dev
  970   900   0.0    30:02 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'npx tsc --noEmit --watch'
  971   970   0.0    30:02 node /w/dev-77/node_modules/.bin/tsc --noEmit --watch
  980   900   0.0    12:00 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'sleep 900; gh pr checks 12'
  981   980   0.0    12:00 sleep 900
  990   900   0.0    15:00 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'grok -p review'
  991   990   0.0    15:00 grok -p review
  995   900  12.5    02:00 /bin/zsh -c source /home/dev/.claude/shell-snapshots/snapshot-zsh-akiw.sh 2>/dev/null || true && eval 'bun test'
  996   995  88.0    02:00 bun test
  300     1   0.0 1-02:27:30 /usr/libexec/somed
'''


RECORDED_LSOF = 'p900\nfcwd\nn/w/dev-77\n'


def recorded_ps_run(calls=None, ps=RECORDED_PS, ps_code=0, lsof=RECORDED_LSOF, lsof_code=0):
    def run(argv, **_kw):
        if calls is not None:
            calls.append(argv)
        if argv[0] == 'ps':
            return subprocess.CompletedProcess(argv, ps_code, stdout=ps, stderr='')
        return subprocess.CompletedProcess(argv, lsof_code, stdout=lsof, stderr='')
    return run


class HungChild(unittest.TestCase):
    """A tool command at 0% CPU under a moving spinner is reported, and nothing is killed (#2996)."""

    ROW = {'dispatchId': 'ctx_kid', 'terminal': 'term_kid', 'state': 'ready', 'liveness': 'live',
           'terminalState': 'active', 'workspace': 'repo-b::/w/dev-77', 'host': 'local', 'title': '#77|fullstack-dev',
           '_repo': 'o/r'}

    def proc(self, **changes):
        return dict({'pid': 912, 'cpu': 0.0, 'age': 5000, 'cwd': '/w/dev-77',
                     'command': 'node /home/dev/.npm/_npx/6583/node_modules/.bin/create-thing demo'}, **changes)

    def run_pass(self, state, now, procs, row=None, config=None, size_class='S'):
        calls = []
        notices, findings = fw.hung_child_pass(
            config or {}, state, now, [row or self.ROW], lambda *a: calls.append(a),
            processes=lambda _rpc, _host: procs, labels_of=labels_for(size_class), env_names={'env-b': 'host-b'})
        return notices, findings, calls

    def test_the_lister_keeps_only_the_stuck_command_and_the_busy_one(self):
        calls = []
        records = fw.worker_child_processes(run=recorded_ps_run(calls))
        self.assertEqual(records, [
            {'pid': 912, 'cpu': 0.0, 'age': 21 * 60 + 39, 'cwd': '/w/dev-77',
             'command': 'node /home/dev/.npm/_npx/6583/node_modules/.bin/create-thing demo'},
            {'pid': 996, 'cpu': 100.5, 'age': 120, 'cwd': '/w/dev-77', 'command': 'bun test'},
        ])
        self.assertEqual([c[0] for c in calls], ['ps', 'lsof'])
        self.assertEqual(calls[1][:4], ['lsof', '-a', '-p', '900'])

    def test_dev_servers_watchers_and_waits_are_skipped(self):
        for command in ('bun run dev', 'npm run dev', 'next dev --turbo', 'vite preview', 'php artisan serve',
                        'node node_modules/.bin/tsc --noEmit --watch', 'fswatch -o src', 'tail -f log.txt',
                        'sleep 900', 'gh pr checks 12 --watch', 'gh run watch 77', 'python3 heavy-gate.py gate -- t.sh',
                        'xcodebuild test -scheme App', 'npm exec prisma mcp', 'caffeinate -i -t 300',
                        'docker compose up', 'python3 -m http.server 8000', 'orca orchestration check --wait',
                        'bash /home/dev/dotfiles/script/pr-review.sh 12 abc123'):
            self.assertTrue(fw.HUNG_CHILD_SKIP_RE.search(command), command)
        for command in ('npx create-thing demo', 'gh auth login', 'git commit', 'bun test', 'npm install',
                        'python3 manage.py migrate', 'ssh host-b uptime'):
            self.assertFalse(fw.HUNG_CHILD_SKIP_RE.search(command), command)

    def test_unreadable_ps_is_none(self):
        self.assertIsNone(fw.worker_child_processes(run=recorded_ps_run(ps_code=1)))

        def boom(*_a, **_kw):
            raise OSError('no ps')

        self.assertIsNone(fw.worker_child_processes(run=boom))

    def test_unreadable_lsof_is_none_never_a_command_that_belongs_to_nobody(self):
        # Without the agent's directory a command matches no worker, which reads as "no hung command".
        self.assertIsNone(fw.worker_child_processes(run=recorded_ps_run(lsof='', lsof_code=1)))
        self.assertIsNone(fw.worker_child_processes(run=recorded_ps_run(lsof='p900\nfcwd\n')))

        def run(argv, **kw):
            if argv[0] == 'lsof':
                raise subprocess.TimeoutExpired(argv, 10)
            return recorded_ps_run()(argv, **kw)

        self.assertIsNone(fw.worker_child_processes(run=run))

    def list_worker_children(self, children):
        """What `fleet-watch.py --list-worker-children` prints and returns on a host whose read gave `children`."""
        out = io.StringIO()
        with patch.object(fw, 'worker_child_processes', return_value=children), \
                patch('sys.argv', ['fleet-watch', '--list-worker-children']), contextlib.redirect_stdout(out):
            code = fw.main()
        return code, out.getvalue()

    def test_a_host_that_cannot_read_its_processes_says_so_and_is_not_read(self):
        code, printed = self.list_worker_children(None)
        self.assertEqual(code, 1)
        self.assertEqual(printed, 'SIM-UNREADABLE\n')
        row = dict(self.ROW, host='remote', _host='host-b', _host_terminal='term_host_b')
        state = {'hung_child': {'host-b:912': {'since': T0 - 5000, 'age': 5000}}}
        calls = []
        with patch.object(fw, 'reap_orphan_remote_lines', return_value=printed.splitlines()):
            self.assertIsNone(fw.hung_child_processes('rpc', 'host-b'))
            notices, findings = fw.hung_child_pass(
                {'hung_child': {'hosts': ['host-b']}}, state, T0, [row], lambda *a: calls.append(a) or {},
                labels_of=labels_for('S'), env_names={})
        self.assertEqual((notices, findings, calls), ([], {'ctx_kid': 'not read'}, []))
        self.assertEqual(state['hung_child'], {'host-b:912': {'since': T0 - 5000, 'age': 5000}})

    def test_a_host_with_no_tool_command_running_lists_none(self):
        code, printed = self.list_worker_children([])
        self.assertEqual((code, printed), (0, 'SIM-END\n'))
        with patch.object(fw, 'reap_orphan_remote_lines', return_value=printed.splitlines()):
            self.assertEqual(fw.hung_child_processes('rpc', 'host-b'), [])

    def test_reported_once_after_the_silence_window_with_nothing_killed(self):
        state = {}
        self.assertEqual(self.run_pass(state, T0, [self.proc()])[0], [])
        self.assertEqual(self.run_pass(state, T0 + 300, [self.proc()])[:2], ([], {}))
        notices, findings, calls = self.run_pass(state, T0 + 360, [self.proc()])
        self.assertEqual(len(notices), 1)
        self.assertIsInstance(notices[0], fw.Urgent)
        self.assertIn('hung command, worker ctx_kid: PID 912', notices[0])
        self.assertIn('at 0% CPU for 6 minutes', notices[0])
        self.assertIn('Nothing was killed', notices[0])
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][:4], ('terminal', 'send', '--terminal', 'term_kid'))
        self.assertIn('PID 912', findings['ctx_kid'])
        notices, findings, calls = self.run_pass(state, T0 + 600, [self.proc()])
        self.assertEqual((notices, calls), ([], []))
        self.assertIn('at 0% CPU for 10 minutes', findings['ctx_kid'])

    def test_any_cpu_use_starts_the_count_again(self):
        state = {}
        self.run_pass(state, T0, [self.proc()])
        self.run_pass(state, T0 + 300, [self.proc(cpu=0.4)])
        self.assertEqual(self.run_pass(state, T0 + 600, [self.proc()])[0], [])
        self.assertEqual(self.run_pass(state, T0 + 900, [self.proc()])[0], [])
        self.assertEqual(len(self.run_pass(state, T0 + 960, [self.proc()])[0]), 1)

    def test_a_young_process_a_reused_pid_or_no_owner_is_not_hung(self):
        state = {}
        self.run_pass(state, T0, [self.proc()])
        self.assertEqual(self.run_pass(state, T0 + 600, [self.proc(age=30)])[0], [])
        self.assertEqual(self.run_pass({}, T0 + 600, [self.proc(cwd='/w/other')])[0], [])
        state = {'hung_child': {':912': {'since': T0 - 9000, 'age': 9000}}}
        self.assertEqual(len(self.run_pass(state, T0, [self.proc(age=9300)])[0]), 1)

    def test_the_window_is_the_workers_own_nudge_budget(self):
        state = {}
        for minute in (0, 5, 10, 14):
            self.assertEqual(self.run_pass(state, T0 + minute * 60, [self.proc()], size_class='L')[0], [])
        self.assertEqual(len(self.run_pass(state, T0 + 15 * 60, [self.proc()], size_class='L')[0]), 1)

    def test_a_remote_host_is_read_only_when_listed_and_told_on_that_host(self):
        row = dict(self.ROW, _host='env-b', _host_terminal='term_remote_kid')
        state = {}
        notices, findings, _calls = self.run_pass(state, T0 + 360, [self.proc()], row=row)
        self.assertEqual((notices, findings), ([], {'ctx_kid': 'not read'}))
        config = {'hung_child': {'hosts': ['host-b']}}
        self.run_pass(state, T0, [self.proc()], row=row, config=config)
        notices, _findings, calls = self.run_pass(state, T0 + 360, [self.proc()], row=row, config=config)
        self.assertIn('worker ctx_kid on host-b', notices[0])
        self.assertEqual(calls[0][2:4], ('--terminal', 'term_remote_kid'))
        self.assertEqual(calls[0][-2:], ('--environment', 'env-b'))

    def test_an_unread_host_keeps_the_clock_and_says_not_read(self):
        state = {}
        self.run_pass(state, T0, [self.proc()])
        notices, findings, _calls = self.run_pass(state, T0 + 300, None)
        self.assertEqual((notices, findings), ([], {'ctx_kid': 'not read'}))
        self.assertEqual(len(self.run_pass(state, T0 + 360, [self.proc()])[0]), 1)

    def test_disabled_by_config(self):
        self.assertEqual(self.run_pass({}, T0, [self.proc()], config={'hung_child': {'enabled': False}})[:2], ([], None))

    def test_a_hung_command_under_a_moving_spinner_reaches_the_validation(self):
        # The spinner keeps lastOutputAt fresh, so only the runtime budget and the child check can see this worker.
        state, calls = {}, []
        rpc = lambda *a: calls.append(a) or {}  # noqa: E731
        procs = lambda _rpc, _host: [self.proc()]  # noqa: E731
        config = stall_test_config()
        row = dict(self.ROW)
        for minute in (0, 3, 6, 12, 15, 18):
            now = T0 + minute * 60
            hung, findings = fw.hung_child_pass(config, state, now, [row], rpc, processes=procs,
                                                labels_of=labels_for('S'))
            notices, bits = fw.worker_budget_pass(
                config, state, now, [row], {'term_kid': int((now - 2) * 1000)}, rpc, children=findings,
                labels_of=labels_for('S'), holds_work=lambda _w: False)
            if minute == 6:
                self.assertEqual(len(hung), 1)
            if minute < 18:
                self.assertEqual(notices, [])
        self.assertEqual(bits, ['budget_urgent=ctx_kid:runtime'])
        self.assertIn('terminal silent 0 min', notices[0])
        self.assertIn('child processes PID 912', notices[0])
        self.assertIn('at 0% CPU for 18 minutes', notices[0])
        self.assertEqual(stops_in(calls), [])

    def test_the_remote_listing_is_the_format_the_host_read_parses(self):
        out = io.StringIO()
        with patch.object(fw, 'worker_child_processes', return_value=[self.proc(cpu=0.0, age=1299)]), \
                patch('sys.argv', ['fleet-watch', '--list-worker-children']), contextlib.redirect_stdout(out):
            self.assertEqual(fw.main(), 0)
        self.assertTrue(out.getvalue().endswith('SIM-END\n'))
        with patch.object(fw, 'reap_orphan_remote_lines', return_value=out.getvalue().splitlines()) as read:
            self.assertEqual(fw.hung_child_processes('rpc', 'host-b'), [self.proc(age=1299)])
        self.assertEqual(read.call_args.args, ('rpc', 'host-b', fw.CHILD_LIST_REMOTE))
