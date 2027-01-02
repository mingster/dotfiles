"""Tests for #3184: multi-lane round-robin fill, wave budget floor guarantee, hardware-driven concurrency,
cross-pass live overlap & terminal-title exclusion, issue-label-gate.sh overlap refusal, and MissingKickoffFileError."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT_DIR = Path(__file__).resolve().parent.parent
FW_PATH = SCRIPT_DIR / 'fleet-watch.py'
GATE_PATH = SCRIPT_DIR / 'issue-label-gate.sh'
PREAMBLE_PATH = SCRIPT_DIR / 'worker-preamble.py'

spec = importlib.util.spec_from_file_location('fleet_watch_multilane', FW_PATH)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

preamble_spec = importlib.util.spec_from_file_location('worker_preamble_test', PREAMBLE_PATH)
wp = importlib.util.module_from_spec(preamble_spec)
preamble_spec.loader.exec_module(wp)

DOT = 'owner/dotfiles'
APP_A = 'owner/project-a'
APP_B = 'owner/project-b'
NOW = 1_700_000_000.0


def make_issue(number, title=None, labels=('P1',), files=('src/a.py',), created='2026-01-01T00:00:00Z'):
    allowed = '\n'.join('- %s' % f for f in files)
    body = '## Acceptance\n- [ ] done\n\n## Allowed files\n%s\n' % allowed
    all_labels = ['ready-for-agent', 'size:M'] + list(labels)
    return {
        'number': number,
        'title': title or 'feat(core): issue %d' % number,
        'body': body,
        'comments': [],
        'labels': [{'name': n} for n in all_labels],
        'createdAt': created,
        'updatedAt': created,
    }


def base_config(repos=None, work_order=None, host_caps=None, host_load_ceilings=None):
    repos = repos or [DOT, APP_A, APP_B]
    roots = {r: '/work/%s' % r.rsplit('/', 1)[-1] for r in repos}
    cfg = {
        'issue_scan': {
            'enabled': True,
            'repos': repos,
            'repo_roots': roots,
            'run': 'run_ml',
            'from_terminal': 'term_coord',
            'host': 'local',
            'agent': 'antigravity',
            'model': 'gemini-helium-high',
            'rework_agent': 'antigravity',
            'rework_model': 'gemini-helium-high',
            'backlog_sweep_interval_seconds': 10 ** 9,
        },
        'local_host': 'local',
        'host_caps': host_caps if host_caps is not None else {'local': 18},
    }
    if work_order is not None:
        cfg['work_order'] = work_order
    if host_load_ceilings is not None:
        cfg['host_load_ceilings'] = host_load_ceilings
    return cfg


def live_workers(n, host='local'):
    return [
        {
            'dispatchId': 'd%d' % i,
            'dispatchStatus': 'ready',
            'terminalState': 'active',
            '_task_title': '#%d|fullstack-dev' % (900 + i),
            'projection': {'liveness': {'verdict': 'unverifiable'}, 'host': {'id': host}},
        }
        for i in range(n)
    ]


class MultiLaneOrdering(unittest.TestCase):
    def test_round_robin_interleaves_repos_with_dotfiles_first(self):
        cfg = base_config(
            work_order={
                'queue_groups': [
                    {'name': 'dotfiles', 'repo': DOT},
                    {'name': 'project-a', 'repo': APP_A},
                    {'name': 'project-b', 'repo': APP_B},
                ]
            }
        )
        candidates = [
            (DOT, make_issue(1, files=('script/d1.py',))),
            (DOT, make_issue(2, files=('script/d2.py',))),
            (APP_A, make_issue(11, files=('web/r1.ts',))),
            (APP_A, make_issue(12, files=('web/r2.ts',))),
            (APP_B, make_issue(21, files=('app/p1.ts',))),
            (APP_B, make_issue(22, files=('app/p2.ts',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A, APP_B])
        self.assertEqual([r['number'] for _repo, r in ordered], [1, 11, 21, 2, 12, 22])

    def test_main_red_and_p0_stay_above_round_robin(self):
        cfg = base_config(
            work_order={
                'queue_groups': [
                    {'name': 'dotfiles', 'repo': DOT},
                    {'name': 'project-a', 'repo': APP_A},
                ]
            }
        )
        red = make_issue(99, title=fw.MAIN_RED_TITLE_PREFIX + ' ci', labels=('P2',), files=('x.py',))
        p0 = make_issue(88, title='fix(pay): crash', labels=('P0',), files=('y.py',))
        candidates = [
            (DOT, make_issue(1, files=('d1.py',))),
            (DOT, make_issue(2, files=('d2.py',))),
            (APP_A, make_issue(11, files=('r1.ts',))),
            (APP_A, red),
            (APP_A, p0),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A])
        self.assertEqual([r['number'] for _repo, r in ordered], [99, 88, 1, 11, 2])

    def test_priority_tiers_stay_ordered_across_repos_in_multilane(self):
        cfg = base_config(
            work_order={
                'queue_groups': [
                    {'name': 'dotfiles', 'repo': DOT},
                    {'name': 'project-a', 'repo': APP_A},
                    {'name': 'project-b', 'repo': APP_B},
                ]
            }
        )
        candidates = [
            (DOT, make_issue(1, labels=('P3',), files=('d3.py',))),
            (DOT, make_issue(2, labels=('P2',), files=('d2.py',))),
            (APP_A, make_issue(11, labels=('P1',), files=('a1.ts',))),
            (APP_A, make_issue(12, labels=('P1',), files=('a2.ts',))),
            (APP_B, make_issue(21, labels=('P1',), files=('b1.ts',))),
            (APP_A, make_issue(13, labels=('P2',), files=('a3.ts',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A, APP_B])
        self.assertEqual([r['number'] for _repo, r in ordered], [11, 21, 12, 2, 13, 1])

    def test_without_queue_groups_interleaves_distinct_repos(self):
        cfg = base_config(work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        candidates = [
            (DOT, make_issue(1, files=('d1.py',))),
            (DOT, make_issue(2, files=('d2.py',))),
            (APP_A, make_issue(11, files=('r1.ts',))),
            (APP_A, make_issue(12, files=('r2.ts',))),
            (APP_B, make_issue(21, files=('p1.ts',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [DOT, APP_A, APP_B])
        self.assertEqual([r['number'] for _repo, r in ordered], [1, 11, 21, 2, 12])

    def test_without_queue_groups_single_repo_interleaves_platforms(self):
        cfg = base_config(repos=[APP_A], work_order={})
        candidates = [
            (APP_A, make_issue(1, title='feat(web): a', files=('web/a.ts',))),
            (APP_A, make_issue(2, title='feat(web): b', files=('web/b.ts',))),
            (APP_A, make_issue(3, title='feat(ios): c', files=('ios/c.swift',))),
            (APP_A, make_issue(4, title='feat(android): d', files=('android/d.kt',))),
        ]
        ordered = fw.order_candidates_multilane(candidates, cfg, [APP_A])
        self.assertEqual([r['number'] for _repo, r in ordered], [1, 3, 4, 2])

    def test_single_pass_schedules_interleaved_multilane_order(self):
        cfg = base_config(
            work_order={
                'min_active': 6,
                'target_workers': 18,
                'max_workers': 18,
                'max_starts_per_pass': 10,
                'queue_groups': [
                    {'name': 'dotfiles', 'repo': DOT},
                    {'name': 'project-a', 'repo': APP_A},
                    {'name': 'project-b', 'repo': APP_B},
                ],
            },
            host_caps={'local': 18},
        )
        issues = {
            DOT: [make_issue(1, files=('d1.py',)), make_issue(2, files=('d2.py',))],
            APP_A: [make_issue(11, files=('r1.ts',)), make_issue(12, files=('r2.ts',))],
            APP_B: [make_issue(21, files=('p1.ts',)), make_issue(22, files=('p2.ts',))],
        }
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            fw.begin_pass_clock(now=NOW)
            try:
                with patch.object(fw.time, 'time', return_value=NOW):
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                        list_issues=lambda repo: issues.get(repo, []),
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                        start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                    )
            finally:
                fw.end_pass_clock()
                fw._PASS = None
        started_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started_nums, [1, 11, 21, 2, 12, 22], bits)
        self.assertEqual(len(starts), 6)


class WaveConstantsAndFloorGuarantee(unittest.TestCase):
    def test_default_constants_raised(self):
        self.assertEqual(fw.ISSUE_START_WAVE, 6)
        self.assertEqual(fw.ISSUE_STARTS_PER_PASS, 10)
        self.assertEqual(fw.issue_starts_per_pass({}), 10)
        self.assertEqual(fw.issue_starts_per_pass({'work_order': {'max_starts_per_pass': 4}}), 4)

    def test_under_floor_starts_one_parallel_wave_near_start_finish_by(self):
        cfg = base_config(repos=[APP_A, APP_B], work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18})
        # Use role:qa routed to antigravity so start_cost == START_COST_AGY (105s):
        # At 130s elapsed: 130 + 105 + 25(tail) = 260 > PASS_HARD_END (250) -> fails without floor branch;
        # with floor branch: 260 <= PASS_KILL_LIMIT (280) -> starts one parallel wave.
        issues = {
            APP_A: [make_issue(11, labels=('P1', 'role:qa'), files=('r1.ts',)),
                    make_issue(12, labels=('P1', 'role:qa'), files=('r2.ts',))],
            APP_B: [make_issue(21, labels=('P1', 'role:qa'), files=('p1.ts',)),
                    make_issue(22, labels=('P1', 'role:qa'), files=('p2.ts',))],
        }
        agy_pick = lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high'}}
        lock = threading.Lock()
        running = {'cur': 0, 'peak': 0}
        starts = []

        def fake_start(cmd):
            with lock:
                starts.append(cmd)
                running['cur'] += 1
                running['peak'] = max(running['peak'], running['cur'])
            threading.Event().wait(0.05)
            with lock:
                running['cur'] -= 1
            return 0

        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            fw.begin_pass_clock(now=NOW)
            try:
                with patch.object(fw.time, 'time', return_value=NOW + 130.0):
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_workers(2),
                        list_issues=lambda repo: issues.get(repo, []),
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 2, 'cap': 18},
                        start_worker=fake_start,
                        pick_fn=agy_pick,
                    )
            finally:
                fw.end_pass_clock()
                fw._PASS = None
        started_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(len(started_nums), 4, bits)
        self.assertGreaterEqual(running['peak'], 2)

    def test_floor_wave_uses_real_start_cost(self):
        # Blocker 6: floor wave allows elapsed + cost + START_TAIL <= PASS_KILL_LIMIT (280s) using real cost;
        # a command with no --agent counts as START_COST_AGY (105s) because worker-startup.sh may still pick Antigravity.
        self.assertEqual(fw.PASS_KILL_LIMIT, 280.0)
        self.assertEqual(fw.floor_wave_start_cost(['bash', 'worker-startup.sh']), fw.START_COST_AGY)
        self.assertEqual(fw.floor_wave_start_cost(['bash', 'worker-startup.sh', '--agent', 'claude']), fw.START_COST_OTHER)
        self.assertEqual(fw.floor_wave_start_cost(['bash', 'worker-startup.sh', '--agent', 'antigravity']), fw.START_COST_AGY)

        cfg = base_config(repos=[APP_A], work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18})
        agy_pick = lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high'}}
        claude_pick = lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'sonnet'}}
        qa_issue = {APP_A: [make_issue(11, labels=('P1', 'role:qa'), files=('r1.ts',))]}

        def run_case(elapsed, issue_map, pick):
            starts = []
            with patch.object(fw, 'run_gh', return_value=0), \
                    patch.object(fw, 'brief_lint_missing', return_value=[]), \
                    patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
                fw.begin_pass_counts()
                fw.begin_pass_clock(now=NOW)
                try:
                    with patch.object(fw.time, 'time', return_value=NOW + elapsed):
                        _n, bits = fw.issue_scan_pass(
                            cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_workers(2),
                            list_issues=lambda repo: issue_map.get(repo, []),
                            pr_fetch=lambda _r: [],
                            list_claimed=lambda _r: [],
                            gate_check=lambda _c: True,
                            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 2, 'cap': 18},
                            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                            pick_fn=pick,
                        )
                finally:
                    fw.end_pass_clock()
                    fw._PASS = None
            return starts, bits

        fleet_watch_test_env.guard_gh_writes(self)
        # --agent antigravity (105s): 178 + 105 + 25 = 308 > 280 -> held; 140 + 105 + 25 = 270 <= 280 -> starts.
        s178, b178 = run_case(178.0, qa_issue, agy_pick)
        self.assertEqual(s178, [])
        self.assertIn('issue_start_budget=11', b178)
        s140, b140 = run_case(140.0, qa_issue, agy_pick)
        self.assertEqual(len(s140), 1, b140)
        self.assertIn('issue_start=11', b140)
        # --agent claude (45s): 200 + 45 + 25 = 270 > 250 (normal holds) and <= 280 (floor wave starts).
        s200, b200 = run_case(200.0, qa_issue, claude_pick)
        self.assertEqual(len(s200), 1, b200)
        self.assertIn('issue_start=11', b200)
        # No --agent (defaults to 105s in floor branch): 178s is held.
        no_agent_issue = {APP_A: [make_issue(12, files=('r2.ts',))]}
        sno, bno = run_case(178.0, no_agent_issue, None)
        self.assertEqual(sno, [])
        self.assertIn('issue_start_budget=12', bno)


class OverlapAndCapEnforcement(unittest.TestCase):
    def test_same_repo_overlapping_issues_do_not_share_wave(self):
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        issues = {
            APP_A: [
                make_issue(1, files=('src/shared.ts',)),
                make_issue(2, files=('src/shared.ts',)),
            ]
        }
        lock = threading.Lock()
        running = {'cur': 0, 'peak': 0}

        def fake_start(_cmd):
            with lock:
                running['cur'] += 1
                running['peak'] = max(running['peak'], running['cur'])
            threading.Event().wait(0.05)
            with lock:
                running['cur'] -= 1
            return 0

        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                start_worker=fake_start,
            )
            fw._PASS = None
        self.assertEqual(running['peak'], 1, bits)

    def test_max_workers_and_host_cap_strictly_enforced(self):
        cfg = base_config(
            repos=[APP_A, APP_B],
            work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 5},
            host_caps={'local': 10},
        )
        issues = {
            APP_A: [make_issue(1, files=('a.ts',)), make_issue(2, files=('b.ts',))],
            APP_B: [make_issue(3, files=('c.ts',)), make_issue(4, files=('d.ts',))],
        }
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_workers(3),
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 3, 'cap': 10},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
            )
            fw._PASS = None
        self.assertEqual(len(starts), 2, bits)  # 5 max_workers - 3 live = 2


class HardwareDrivenConcurrency(unittest.TestCase):
    def test_auto_scales_above_fixed_default_under_low_load(self):
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 6, 'target_workers': 'auto', 'max_workers': 'auto'},
            host_caps={},
            host_load_ceilings={'host-a': 14, 'host-b': 16},
        )
        loads = {
            'host-a': (1.0, 14, 1.0, 32.0),  # cpu headroom=13, mem headroom=14 -> 13
            'host-b': (2.0, 16, 2.0, 36.0),  # cpu headroom=14, mem headroom=16 -> 14
        }
        floor, target, high = fw.work_order_limits(cfg, host_loads=loads, workers=[])
        self.assertEqual(floor, 6)
        self.assertEqual(target, 27)
        self.assertEqual(high, 27)
        self.assertGreater(high, fw.WORK_ORDER_DEFAULTS['max_workers'])

    def test_load_ceiling_and_memory_pressure_stop_scaling_below_min_active(self):
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 12, 'target_workers': 'auto', 'max_workers': 'auto'},
            host_caps={'local': 18},
            host_load_ceilings={'local': 8},
        )
        # Host load at ceiling (8.0 >= 8.0) with only 2 active workers (< min_active 12)
        high_load = {'local': (8.0, 8, 7.5, 24.0)}
        hw = fw.hardware_host_headroom('local', cfg, high_load, occupied=2)
        self.assertTrue(hw['breached'])
        self.assertEqual(hw['reason'], 'load_ceiling')
        self.assertEqual(hw['addable'], 0)

        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_workers(2),
                list_issues=lambda repo: [make_issue(1, files=('a.ts',))] if repo == APP_A else [],
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 2, 'cap': 18},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                host_loads=high_load,
            )
            fw._PASS = None
        self.assertEqual(starts, [], bits)
        self.assertTrue(any('max_workers' in b or 'load_ceiling' in b for b in bits), bits)

        # High memory pressure (< min_free_gb 4.0)
        low_mem = {'local': (1.0, 8, 1.0, 2.5)}
        hw_mem = fw.hardware_host_headroom('local', cfg, low_mem, occupied=2)
        self.assertTrue(hw_mem['breached'])
        self.assertEqual(hw_mem['reason'], 'memory_pressure')
        self.assertEqual(hw_mem['addable'], 0)

        # Dict sample with mem_pressure='high'
        pressure = {'local': {'load_1m': 1.0, 'cores': 8, 'free_gb': 16.0, 'mem_pressure': 'high'}}
        hw_press = fw.hardware_host_headroom('local', cfg, pressure, occupied=2)
        self.assertTrue(hw_press['breached'])
        self.assertEqual(hw_press['reason'], 'memory_pressure')
        self.assertEqual(hw_press['addable'], 0)

    def test_missing_keys_default_to_hardware_capacity(self):
        # Blocker 2: omitted target_workers/max_workers default to hardware-derived capacity when a snapshot exists;
        # no load data falls back to 18; explicit 18 stays 18; no snapshot never runs the real sensor.
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 6},
            host_caps={},
            host_load_ceilings={'host-a': 14, 'host-b': 16},
        )
        loads = {
            'host-a': (1.0, 14, 1.0, 32.0),  # 13
            'host-b': (2.0, 16, 2.0, 36.0),  # 14
        }
        self.assertGreater(fw.work_order_limits(cfg, host_loads=loads, workers=[])[1], 18)
        self.assertEqual(fw.work_order_limits(cfg, host_loads=loads, workers=[]), (6, 27, 27))
        bare_cfg = {'host_load_ceilings': {'host-a': 14, 'host-b': 16}}
        self.assertEqual(fw.work_order_limits(bare_cfg, host_loads=loads, workers=[]), (12, 27, 27))
        self.assertEqual(fw.work_order_limits(bare_cfg, host_loads={}, workers=[]), (12, 18, 18))
        # Direct call with no snapshot uses fixed defaults and never invokes the real sensor.
        sensor_calls = []
        fake_placement = type('P', (), {
            'load_sensor_path': staticmethod(lambda _c: Path('/nonexistent/fleet-load.sh')),
            'read_loads': staticmethod(lambda _p, timeout=15.0: (sensor_calls.append(1), loads)[1]),
        })()
        with patch.dict(fw._SIBLINGS, {'worker_placement': fake_placement}):
            fw._PASS = None
            self.assertEqual(fw.work_order_limits(bare_cfg, workers=[]), (12, 18, 18))
        self.assertEqual(sensor_calls, [])
        # Explicit 18 stays 18 even under idle load.
        pinned = base_config(repos=[APP_A], work_order={'min_active': 6, 'max_workers': 18},
                             host_caps={}, host_load_ceilings={'host-a': 14, 'host-b': 16})
        self.assertEqual(fw.work_order_limits(pinned, host_loads=loads, workers=[]), (6, 18, 18))

    def test_load_sensor_read_once_per_pass(self):
        # Blocker 2: a full auto pass through _main() reads the load sensor exactly once and shares the snapshot.
        loads = {'host-a': (1.0, 14, 1.0, 32.0)}
        sensor_calls = []
        seen_snapshots = []
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sensor = root / 'fleet-load.sh'
            sensor.write_text('#!/bin/sh\n', encoding='utf-8')
            config = root / 'config.json'
            config.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'local_host': 'local',
                'host_caps': {'local': 4, 'host-a': 14},
                'host_load_ceilings': {'host-a': 14},
                'worker_placement': {'load_sensor': str(sensor)},
            }))
            fake_placement = type('P', (), {
                'load_sensor_path': staticmethod(lambda _c: sensor),
                'read_loads': staticmethod(lambda _p, timeout=15.0: (sensor_calls.append(1), loads)[1]),
            })()

            def rpc(*args):
                return {'messages': []} if len(args) > 1 and args[1] == 'inbox' else {'workers': [], 'terminals': [], 'tasks': []}

            def fake_scan(*_a, **kw):
                seen_snapshots.append(kw.get('host_loads'))
                seen_snapshots.append(fw.pass_host_loads())
                return [], []

            with patch.dict(fw._SIBLINGS, {'worker_placement': fake_placement}), \
                    patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(root / 's.json')]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'environment_name_by_id', return_value={}), \
                    patch.object(fw, 'fetch_prs', return_value=[]), \
                    patch.object(fw, 'babysit_pass', return_value=([], [], [])), \
                    patch.object(fw, 'issue_scan_pass', side_effect=fake_scan), \
                    patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None):
                self.assertEqual(fw.main(), 0)
        self.assertEqual(len(sensor_calls), 1)
        self.assertEqual(seen_snapshots, [loads, loads])

    def test_host_headroom_shrinks_with_each_start(self):
        # Blocker 3: host-a has load 13 vs ceiling 14 (room for 1 more), 5 workers, cap 10; host-b is idle.
        # With 5 ready issues, host-a gets exactly 1 and host-b gets the remaining 4.
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 6, 'target_workers': 'auto', 'max_workers': 'auto', 'open_pr_ceiling': 0},
            host_caps={'local': 1, 'host-a': 10, 'host-b': 10},
            host_load_ceilings={'local': 4, 'host-a': 14, 'host-b': 14},
        )
        cfg['worker_placement'] = {'order': ['host-a', 'host-b']}
        loads = {
            'local': (4.0, 4, 4.0, 16.0),
            'host-a': (13.0, 14, 12.0, 32.0),
            'host-b': (1.0, 14, 1.0, 32.0),
        }
        workers = live_workers(5, host='host-a')
        issues = {APP_A: [make_issue(i, files=('src/f%d.ts' % i,)) for i in range(1, 6)]}
        starts = []

        def fake_admit(host, _cfg, _w):
            if host == 'local':
                return {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'load_ceiling'}
            if host == 'host-a':
                return {'admitted': True, 'occupied': 5, 'cap': 10}
            return {'admitted': True, 'occupied': 0, 'cap': 10}

        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, '_host_maps_repo', return_value=True):
            fw.begin_pass_counts()
            fw.set_pass_host_loads(loads)
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, workers,
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=fake_admit,
                repo_id_lookup=lambda _h, _r: 'repo-1',
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                host_loads=loads,
            )
            fw._PASS = None
        placed_hosts = [cmd[cmd.index('--on') + 1] for cmd in starts]
        self.assertEqual(len(placed_hosts), 5, bits)
        # Freest-host placement keeps all 5 starts on host-b (10 free) instead of pushing near-ceiling host-a (1 free) (#3341).
        self.assertEqual(placed_hosts.count('host-a'), 0, bits)
        self.assertEqual(placed_hosts.count('host-b'), 5, bits)

        # When host-b is also near ceiling (1 free slot each), host-a takes 1 (tie -> config order) then shrinks to 0.
        tight_loads = {
            'local': (4.0, 4, 4.0, 16.0),
            'host-a': (13.0, 14, 12.0, 32.0),
            'host-b': (13.0, 14, 12.0, 32.0),
        }
        starts_tight = []
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, '_host_maps_repo', return_value=True):
            fw.begin_pass_counts()
            fw.set_pass_host_loads(tight_loads)
            _n, bits_tight = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, workers,
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=fake_admit,
                repo_id_lookup=lambda _h, _r: 'repo-1',
                start_worker=lambda cmd: (starts_tight.append(cmd), 0)[1],
                host_loads=tight_loads,
            )
            fw._PASS = None
        placed_tight = [cmd[cmd.index('--on') + 1] for cmd in starts_tight]
        self.assertEqual(placed_tight, ['host-a', 'host-b'], bits_tight)

        # A verifier/earlier pass start recorded via count_host_started consumes host-a's 1 spare slot too.
        starts_after_verifier = []
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, '_host_maps_repo', return_value=True):
            fw.begin_pass_counts()
            fw.set_pass_host_loads(tight_loads)
            fw.count_host_started('host-a', cfg)
            _n, bits2 = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, workers,
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=fake_admit,
                repo_id_lookup=lambda _h, _r: 'repo-1',
                start_worker=lambda cmd: (starts_after_verifier.append(cmd), 0)[1],
                host_loads=tight_loads,
            )
            fw._PASS = None
        placed_after = [cmd[cmd.index('--on') + 1] for cmd in starts_after_verifier]
        self.assertEqual(placed_after, ['host-b'], bits2)

    def test_local_headroom_shrinks_with_each_start(self):
        # Blocker 3: same numbers on the local host only -> starts exactly 1 issue and holds the rest.
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 6, 'target_workers': 'auto', 'max_workers': 'auto'},
            host_caps={'local': 10},
            host_load_ceilings={'local': 14},
        )
        loads = {'local': (13.0, 14, 12.0, 32.0)}  # room for 1 more on top of 5 live
        workers = live_workers(5, host='local')
        issues = {APP_A: [make_issue(i, files=('src/f%d.ts' % i,)) for i in range(1, 6)]}
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            fw.set_pass_host_loads(loads)
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, workers,
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 5, 'cap': 10},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                host_loads=loads,
            )
            fw._PASS = None
        self.assertEqual(len(starts), 1, bits)

    def test_auto_target_counts_live_workers_everywhere(self):
        # Blocker 4: 20 live workers + room for 8 more => target is 28 everywhere using the pass snapshot.
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 12, 'target_workers': 'auto', 'max_workers': 'auto'},
            host_caps={'host-a': 30},
            host_load_ceilings={'host-a': 18},
        )
        loads = {'host-a': (10.0, 18, 9.0, 32.0)}  # room for 8 more on top of 20 live => total_cap = 28
        workers = live_workers(20, host='host-a')

        # 1. Backlog sweep uses pass snapshot and does NOT return backlog_sweep_target_workers.
        sweep_starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            fw.set_pass_host_loads(loads)
            sweep_bits = fw.issue_scan_try_backlog_sweep(
                cfg, {}, NOW, [APP_A], 0, 'host-a', {'admitted': True, 'occupied': 20, 'cap': 30}, 0, workers,
                lambda cmd: (sweep_starts.append(cmd), 0)[1], None,
                pick_fn=lambda _r, **_k: {'selected': {'provider': 'claude', 'model': 'sonnet'}},
            )
            fw._PASS = None
        self.assertNotIn('backlog_sweep_target_workers', sweep_bits)
        self.assertEqual(len(sweep_starts), 1, sweep_bits)

        # 2. fill_gap_notice, free_slots_line, and work_order_settings all see target 28 via pass snapshot.
        fw.begin_pass_counts()
        fw.set_pass_host_loads(loads)
        try:
            self.assertEqual(fw.work_order_settings(cfg, workers=workers), (12, 28))
            self.assertEqual(fw.work_order_limits(cfg, workers=workers), (12, 28, 28))
            gap = fw.fill_gap_notice(cfg, NOW, workers, [], ['host_cap'])
            with patch.object(fw, 'admit', return_value={'admitted': True, 'occupied': 20, 'cap': 30}):
                slots = fw.free_slots_line(cfg, workers, [])
        finally:
            fw._PASS = None
        self.assertIsNotNone(gap)
        self.assertIn('20 of 28 live', gap)
        self.assertIsNotNone(slots)
        self.assertIn('8 under target 28', slots)

    def test_auto_capacity_counts_remote_environment_ids(self):
        # Redesign #3184: remote rows carry an environment id, not a host name.
        loads = {
            'host-a': (10.0, 18, 9.0, 32.0),  # room for 8 more on top of 20 live => 28
            'host-b': (18.0, 18, 18.0, 32.0),  # at ceiling => 0
        }
        workers = [
            {
                'dispatchId': 'dr%d' % i,
                'dispatchStatus': 'ready',
                'terminalState': 'active',
                '_task_title': '#%d|fullstack-dev' % (900 + i),
                'projection': {
                    'liveness': {'verdict': 'unverifiable'},
                    'host': {'kind': 'remote', 'id': 'env-host-a'},
                },
            }
            for i in range(20)
        ]
        for label, work_order in (
            ('omitted', {'min_active': 12}),
            ('auto', {'min_active': 12, 'target_workers': 'auto', 'max_workers': 'auto'}),
        ):
            with self.subTest(work_order=label):
                cfg = base_config(
                    repos=[APP_A],
                    work_order=work_order,
                    host_caps={'host-a': 30, 'host-b': 30},
                    host_load_ceilings={'host-a': 18, 'host-b': 18},
                )
                with patch.object(fw, '_environment_names', return_value={'env-host-a': 'host-a'}) as env_mock:
                    fw.begin_pass_counts()
                    fw.set_pass_host_loads(loads)
                    try:
                        limits = fw.work_order_limits(cfg, workers=workers)
                        at_max = fw.at_max_workers(cfg, workers)
                    finally:
                        fw._PASS = None
                self.assertEqual(limits, (12, 28, 28))
                self.assertFalse(at_max)
                self.assertEqual(env_mock.call_count, 1)

    def test_unreadable_environment_list_holds_starts(self):
        # Redesign #3184 failure path: unreadable env list leaves ids unmatched so capacity reads 8 and holds starts.
        cfg = base_config(
            repos=[APP_A],
            work_order={'min_active': 12, 'target_workers': 'auto', 'max_workers': 'auto'},
            host_caps={'host-a': 30, 'host-b': 30},
            host_load_ceilings={'host-a': 18, 'host-b': 18},
        )
        loads = {
            'host-a': (10.0, 18, 9.0, 32.0),
            'host-b': (18.0, 18, 18.0, 32.0),
        }
        workers = [
            {
                'dispatchId': 'dr%d' % i,
                'dispatchStatus': 'ready',
                'terminalState': 'active',
                '_task_title': '#%d|fullstack-dev' % (900 + i),
                'projection': {
                    'liveness': {'verdict': 'unverifiable'},
                    'host': {'kind': 'remote', 'id': 'env-host-a'},
                },
            }
            for i in range(20)
        ]
        # Pass 1: environment list returns nothing -> fails closed (cap=8, at_max_workers=True).
        with patch.object(fw, '_environment_names', return_value={}) as env_mock:
            fw.begin_pass_counts()
            fw.set_pass_host_loads(loads)
            try:
                limits_fail = fw.work_order_limits(cfg, workers=workers)
                at_max_fail = fw.at_max_workers(cfg, workers)
            finally:
                fw._PASS = None
        self.assertEqual(limits_fail, (12, 8, 8))
        self.assertTrue(at_max_fail)
        self.assertEqual(env_mock.call_count, 1)

        # Pass 2: readable list -> reads full capacity 28 and allows starts again.
        with patch.object(fw, '_environment_names', return_value={'env-host-a': 'host-a'}) as env_mock:
            fw.begin_pass_counts()
            fw.set_pass_host_loads(loads)
            try:
                limits_ok = fw.work_order_limits(cfg, workers=workers)
                at_max_ok = fw.at_max_workers(cfg, workers)
            finally:
                fw._PASS = None
        self.assertEqual(limits_ok, (12, 28, 28))
        self.assertFalse(at_max_ok)
        self.assertEqual(env_mock.call_count, 1)

    def test_local_headroom_resolves_local_host_name(self):
        # Review blocker: with local_host='primary-code-host' and issue_scan.host='local',
        # local headroom checks must resolve 'local' via _host_start_key before indexing loads/ceilings/caps.
        issues = {APP_A: [make_issue(i, files=('src/f%d.ts' % i,)) for i in range(1, 5)]}
        for label, load_1m, expected_starts in (
            ('at_ceiling', 12.0, 0),
            ('room_for_one', 11.0, 1),
        ):
            with self.subTest(case=label):
                cfg = base_config(
                    repos=[APP_A],
                    # Explicit max_workers=8 ensures at_max_workers does not mask the local headroom guards.
                    work_order={'min_active': 4, 'target_workers': 8, 'max_workers': 8},
                    host_caps={'primary-code-host': 8},
                    host_load_ceilings={'primary-code-host': 12},
                )
                cfg['local_host'] = 'primary-code-host'
                cfg['issue_scan']['host'] = 'local'
                loads = {'primary-code-host': (load_1m, 24, load_1m, 32.0)}
                starts = []
                fleet_watch_test_env.guard_gh_writes(self)
                with patch.object(fw, 'run_gh', return_value=0), \
                        patch.object(fw, 'brief_lint_missing', return_value=[]), \
                        patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
                    fw.begin_pass_counts()
                    fw.set_pass_host_loads(loads)
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                        list_issues=lambda repo: issues.get(repo, []),
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 8},
                        start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                        host_loads=loads,
                    )
                    fw._PASS = None
                self.assertEqual(len(starts), expected_starts, bits)
                if expected_starts == 0:
                    self.assertIn('issue_scan_refused_local=load_ceiling', bits)
                self.assertEqual(fw.hardware_host_headroom('local', cfg, loads, occupied=0)['load_1m'], load_1m)


class CrossPassOverlapAndTerminalTitle(unittest.TestCase):
    def test_cross_pass_overlap_against_claimed_issue_and_open_pr(self):
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        claimed = [make_issue(42, files=('src/core.ts',))]
        workers = [{
            'dispatchId': 'd_42',
            'dispatchStatus': 'ready',
            'terminalState': 'active',
            '_task_title': '#42|fullstack-dev',
            '_repo': APP_A,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }]
        open_prs = [{'number': 77, 'state': 'OPEN', 'body': 'Closes #55', 'files': [{'path': 'src/api.ts'}]}]
        issues = {
            APP_A: [
                make_issue(10, files=('src/core.ts',)),  # overlaps active #42
                make_issue(11, files=('src/api.ts',)),   # overlaps open PR #77
                make_issue(12, files=('src/clean.ts', 'changelog.d/12.md')),  # independent
            ]
        }
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, workers,
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: open_prs,
                list_claimed=lambda _r: claimed,
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
            )
            fw._PASS = None
        self.assertIn('issue_start_overlap=42', bits)
        self.assertIn('issue_start_overlap=77', bits)
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=12'], bits)

    def test_live_terminal_title_and_cross_role_prevent_duplicate(self):
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        # Issue 10 has a live release-manager worker; issue 11 only shows up in terminal_titles
        workers = [{
            'dispatchId': 'd_ops',
            'dispatchStatus': 'ready',
            'terminalState': 'active',
            '_task_title': '#10|release-manager',
            'projection': {'liveness': {'verdict': 'unverifiable'}, 'host': {'id': 'local'}},
        }]
        issues = {
            APP_A: [
                make_issue(10, labels=('P1',), files=('a.ts',)),  # builder vs live ops worker
                make_issue(11, labels=('P1',), files=('b.ts',)),  # active terminal title only
                make_issue(12, labels=('P1',), files=('c.ts',)),  # free
            ]
        }
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, workers,
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 1, 'cap': 18},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                terminal_titles={'#11|fullstack-dev'},
            )
            fw._PASS = None
        self.assertIn('issue_live=10', bits)
        self.assertIn('issue_live=11', bits)
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=12'], bits)

    def test_main_blocks_duplicate_for_remote_terminal_title(self):
        # Blocker 1: drive _main() with fake rpc where only remote host lists #11|fullstack-dev and no worker row exists.
        captured_titles = []
        rpc_calls = []
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / 'config.json'
            config.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'local_host': 'local',
                'host_caps': {'local': 18},
            }))

            def rpc(*args):
                rpc_calls.append(args)
                if args[:2] == ('terminal', 'list'):
                    if '--environment' in args and args[args.index('--environment') + 1] == 'host-b':
                        return {'terminals': [{'title': '#11|fullstack-dev'}]}
                    return {'terminals': []}
                if len(args) > 1 and args[1] == 'inbox':
                    return {'messages': []}
                return {'workers': [], 'terminals': [], 'tasks': []}

            cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
            issues = {
                APP_A: [
                    make_issue(11, labels=('P1',), files=('b.ts',)),
                    make_issue(12, labels=('P1',), files=('c.ts',)),
                ]
            }
            starts = []
            real_scan = fw.issue_scan_pass

            def fake_scan(*_a, **kw):
                captured_titles.append(set(kw.get('terminal_titles') or ()))
                with patch.object(fw, 'run_gh', return_value=0), \
                        patch.object(fw, 'brief_lint_missing', return_value=[]), \
                        patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
                    return real_scan(
                        cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                        list_issues=lambda repo: issues.get(repo, []),
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                        start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                        terminal_titles=kw.get('terminal_titles'),
                    )

            fleet_watch_test_env.guard_gh_writes(self)
            with patch('sys.argv', ['fleet-watch', '--config', str(config), '--state', str(root / 's.json')]), \
                    patch.object(fw, 'rpc', side_effect=rpc), \
                    patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(fw, 'environment_name_by_id', return_value={'env-b': 'host-b'}), \
                    patch.object(fw, 'fetch_prs', return_value=[]), \
                    patch.object(fw, 'babysit_pass', return_value=([], [], [])), \
                    patch.object(fw, 'issue_scan_pass', side_effect=fake_scan), \
                    patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]), \
                    patch.object(fw, 'deliver_notices', return_value=None):
                self.assertEqual(fw.main(), 0)
        self.assertIn(('terminal', 'list', '--environment', 'host-b', '--json'), rpc_calls)
        self.assertEqual(captured_titles, [{'#11|fullstack-dev'}])
        self.assertEqual(len(starts), 1)
        self.assertIn('#12|builder', starts[0])

    def test_unreadable_host_uses_last_read_titles(self):
        # Blocker 1: when remote host read fails after a good pass (within 60 min), keep #11 held, start #12, and log host.
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        state = {}
        logs_good, logs_fail, logs_expired = [], [], []

        def rpc_good(*args):
            if args == ('terminal', 'list', '--environment', 'host-b', '--json'):
                return {'terminals': [{'title': '#11|fullstack-dev'}]}
            return {'terminals': []}

        def rpc_fail(*args):
            if args == ('terminal', 'list', '--environment', 'host-b', '--json'):
                raise OSError('host unreachable')
            return {'terminals': []}

        with patch.object(fw, 'log_fleet_watch') as log_mock:
            good_titles = fw.fleet_terminal_titles(
                cfg, rpc_good, local_term_out={'terminals': []}, hosts=['', 'host-b'],
                state=state, now=NOW, log_bits=logs_good,
            )
            self.assertIn('#11|fullstack-dev', good_titles)
            self.assertEqual(logs_good, [])
            cached_titles = fw.fleet_terminal_titles(
                cfg, rpc_fail, local_term_out={'terminals': []}, hosts=['', 'host-b'],
                state=state, now=NOW + 1800.0, log_bits=logs_fail,
            )
            expired_titles = fw.fleet_terminal_titles(
                cfg, rpc_fail, local_term_out={'terminals': []}, hosts=['', 'host-b'],
                state=state, now=NOW + fw.TERMINAL_TITLES_CACHE_SECONDS + 1.0, log_bits=logs_expired,
            )
        self.assertIn('#11|fullstack-dev', cached_titles)
        self.assertIn('terminal_list_failed=host-b', logs_fail)
        self.assertTrue(any('terminal_list_failed=host-b' in c.args[0] for c in log_mock.call_args_list))
        self.assertNotIn('#11|fullstack-dev', expired_titles)

        issues = {
            APP_A: [
                make_issue(11, labels=('P1',), files=('b.ts',)),
                make_issue(12, labels=('P1',), files=('c.ts',)),
            ]
        }
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                terminal_titles=cached_titles,
            )
            fw._PASS = None
        self.assertIn('issue_live=11', bits)
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=12'], bits)


class PreambleAndMissingKickoff(unittest.TestCase):
    def test_with_preamble_passes_repo_argument(self):
        captured = {}

        def fake_prepend(text, role, repo=None):
            captured['role'] = role
            captured['repo'] = repo
            return text

        fake_mod = type('M', (), {'prepend': staticmethod(fake_prepend)})()
        with patch.dict(fw._SIBLINGS, {'worker_preamble': fake_mod}):
            fw._with_preamble('hello', 'builder', repo='/work/my-repo')
        self.assertEqual(captured, {'role': 'fullstack-dev', 'repo': '/work/my-repo'})

    def test_missing_kickoff_defers_only_that_candidate(self):
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        issues = {
            APP_A: [
                make_issue(1, files=('a.ts',)),
                make_issue(2, files=('b.ts',)),
            ]
        }
        orig_build = fw.build_issue_start_command
        missing_err = fw._sibling('worker_preamble', 'worker-preamble.py').MissingKickoffFileError

        def flaky_build(c, repo, row, placement=None, route=None, avoid_provider=None):
            if row['number'] == 1:
                raise missing_err('worker-preamble: missing poteto-mode/worker.md')
            return orig_build(c, repo, row, placement, route, avoid_provider=avoid_provider)

        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'), \
                patch.object(fw, 'build_issue_start_command', side_effect=flaky_build):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
            )
            fw._PASS = None
        self.assertIn('issue_start_kickoff_missing=1', bits)
        self.assertEqual([b for b in bits if b.startswith('issue_start=')], ['issue_start=2'], bits)

    def test_missing_kickoff_never_escapes_a_start_builder(self):
        # Blocker 5: one shared guard on every start builder catches MissingKickoffFileError, logs kickoff_missing=<title>, returns None.
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        missing_err = fw._sibling('worker_preamble', 'worker-preamble.py').MissingKickoffFileError
        head = 'a' * 40
        pr_row = {
            'number': 50, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'b',
            'body': 'Closes #50', 'statusCheckRollup': [], 'labels': [],
            'comments': [], 'files': [{'path': 'src/rework.ts'}],
        }
        babysit_settings = ('/bin/worker-startup.sh', 'run_ml', 'term_coord', {APP_A: '/work/project-a'})
        builders = [
            ('rework', '#50|fullstack-dev', lambda: fw.build_rework_start_command(cfg, APP_A, pr_row)),
            ('backlog_sweep', '#0|architect-pm', lambda: fw.build_backlog_sweep_command(cfg, APP_A, 'claude', 'sonnet')),
            ('triage', '#0|architect-pm', lambda: fw.build_triage_command(cfg, APP_A, 'claude', 'sonnet')),
            ('fail_pm', '#50|architect-pm', lambda: fw.build_fail_pm_command(cfg, APP_A, pr_row, 50, 'claude', 'sonnet')),
            ('babysit_verifier', '#50|qa-sdet', lambda: fw.build_babysit_command(cfg, APP_A, pr_row, 'verifier', 'claude', 'sonnet', ('grok', 'grok-4.7-high'))),
            ('babysit_fixer', '#50|fullstack-dev', lambda: fw.build_babysit_command(cfg, APP_A, pr_row, 'fixer', 'claude', 'sonnet', ('grok', 'grok-4.7-high'))),
            ('babysit_secops', '#50|%s' % fw.SECOPS_ROLE, lambda: fw.build_babysit_command(cfg, APP_A, pr_row, 'secops', 'claude', 'sonnet', ('grok', 'grok-4.7-high'))),
        ]
        with patch.object(fw, '_with_preamble', side_effect=missing_err('missing worker.md')), \
                patch.object(fw, 'babysit_settings', return_value=babysit_settings), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'), \
                patch.object(fw, 'pr_base_ref', return_value='main'), \
                patch.object(fw, 'log_fleet_watch') as log_mock:
            for name, expected_title, call in builders:
                with self.subTest(builder=name):
                    log_mock.reset_mock()
                    self.assertIsNone(call())
                    logged = [c.args[0] for c in log_mock.call_args_list]
                    self.assertTrue(
                        any(line.startswith('kickoff_missing=%s' % expected_title) for line in logged),
                        '%s logged %r' % (name, logged),
                    )

    def test_missing_kickoff_on_rework_and_refill_keeps_the_pass(self):
        # Blocker 5: a PR needs rework and a refill is due while worker.md is missing ->
        # issue_scan_pass returns, logs both kickoff_missing entries, starts neither, leaves no pending entry.
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        cfg['issue_scan']['backlog_sweep_interval_seconds'] = 0
        missing_err = fw._sibling('worker_preamble', 'worker-preamble.py').MissingKickoffFileError
        head = 'a' * 40
        rework_pr = {
            'number': 50, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'b',
            'body': 'Closes #50', 'statusCheckRollup': [], 'labels': [],
            'comments': [{'body': 'Checks: FAIL head=%s' % head}],
            'files': [{'path': 'src/rework.ts'}],
        }
        state = {}
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'), \
                patch.object(fw, 'pr_base_ref', return_value='main'), \
                patch.object(fw, '_with_preamble', side_effect=missing_err('missing worker.md')), \
                patch.object(fw, 'log_fleet_watch') as log_mock:
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: [rework_pr],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0, 'cap': 18},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                pick_fn=lambda _r, **_k: {'selected': {'provider': 'claude', 'model': 'sonnet'}},
            )
            fw._PASS = None
        logged = [c.args[0] for c in log_mock.call_args_list]
        self.assertEqual(starts, [])
        self.assertIn('rework_skip=50', bits)
        self.assertIn('backlog_sweep_kickoff_missing=%s' % APP_A, bits)
        self.assertTrue(any('kickoff_missing=#50|fullstack-dev' in line for line in logged), logged)
        self.assertTrue(any('kickoff_missing=#0|architect-pm' in line for line in logged), logged)
        self.assertFalse(state.get('issue_scan_backlog_sweep_pending'))
        self.assertFalse(any(state.get('issue_scan_rework_pending', {}).values()))


class IssueLabelGateOverlap(unittest.TestCase):
    def _run_gate(self, issue_json, inflight_json, ready_json, prs_json, fail_ready_list=False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            (root / 'issue.json').write_text(json.dumps(issue_json), encoding='utf-8')
            (root / 'inflight.json').write_text(json.dumps(inflight_json), encoding='utf-8')
            (root / 'ready.json').write_text(json.dumps(ready_json), encoding='utf-8')
            (root / 'prs.json').write_text(json.dumps(prs_json), encoding='utf-8')
            gh = bin_dir / 'gh'
            gh.write_text(
                '#!/usr/bin/env bash\n'
                'case "$1 $2" in\n'
                '  "issue view")\n'
                '    if printf "%s" "$*" | grep -q "\\-q \\.body"; then\n'
                '      jq -r .body "$FAKE/issue.json"\n'
                '    else\n'
                '      cat "$FAKE/issue.json"\n'
                '    fi ;;\n'
                '  "issue list")\n'
                '    if printf "%s" "$*" | grep -q "ready-for-agent"; then\n'
                '      [ "${FAIL_READY_LIST:-0}" = 1 ] && exit 1\n'
                '      cat "$FAKE/ready.json"\n'
                '    else\n'
                '      cat "$FAKE/inflight.json"\n'
                '    fi ;;\n'
                '  "pr list") cat "$FAKE/prs.json" ;;\n'
                '  *) exit 0 ;;\n'
                'esac\n',
                encoding='utf-8',
            )
            gh.chmod(0o755)
            env = dict(
                os.environ,
                FAKE=str(root),
                FAIL_READY_LIST='1' if fail_ready_list else '0',
                FLEET_WATCH_CONFIG=str(root / 'missing.json'),
                PATH='%s%s%s' % (bin_dir, os.pathsep, os.environ['PATH']),
            )
            return subprocess.run(
                ['bash', str(GATE_PATH), '--repo', 'acme/app', '--issue', '100', '--add-label', 'ready-for-agent'],
                capture_output=True, text=True, env=env, check=False,
            )

    def test_refuses_overlap_with_inflight_issue_and_names_blocker(self):
        body = 'Cause: user-bug\nEvidence: overlap fixture repro\n\n## Allowed files\n- src/shared.ts\n'
        r = self._run_gate(
            {'body': body, 'labels': [{'name': 'P1'}]},
            [{'number': 55, 'body': body, 'labels': [{'name': 'status:進行中'}]}],
            [],
            [],
        )
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn('#55', r.stderr)
        self.assertNotIn('Blocked by:', r.stderr)
        self.assertIn("do not use 'blocked' for file overlap alone", r.stderr)

    def test_refuses_overlap_with_ready_for_agent_issue_and_names_blocker(self):
        body = 'Cause: user-bug\nEvidence: overlap fixture repro\n\n## Allowed files\n- src/queue.ts\n'
        r = self._run_gate(
            {'body': body, 'labels': [{'name': 'P1'}]},
            [],
            [{'number': 66, 'body': body, 'labels': [{'name': 'ready-for-agent'}]}],
            [],
        )
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn('#66', r.stderr)
        self.assertNotIn('Blocked by:', r.stderr)
        self.assertIn("do not use 'blocked' for file overlap alone", r.stderr)

    def test_fails_closed_when_ready_list_fails(self):
        body = 'Cause: user-bug\nEvidence: overlap fixture repro\n\n## Allowed files\n- src/unique.ts\n'
        r = self._run_gate(
            {'body': body, 'labels': [{'name': 'P1'}]},
            [],
            [],
            [],
            fail_ready_list=True,
        )
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn('could not list ready-for-agent issues', r.stderr)

    def test_elon_dispatch_forbids_file_overlap_blocked_chains(self):
        doc = (SCRIPT_DIR.parent / 'templates/agent-team/docs/agents/elon-dispatch.md').read_text(encoding='utf-8')
        self.assertIn('Never add `blocked` or `Blocked by` for file overlap alone', doc)
        self.assertIn('overlap_held', doc)
        self.assertNotIn('(blocked-by on overlap)', doc)


if __name__ == '__main__':
    unittest.main()
