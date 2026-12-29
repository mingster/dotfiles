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
        issues = {
            APP_A: [make_issue(11, files=('r1.ts',)), make_issue(12, files=('r2.ts',))],
            APP_B: [make_issue(21, files=('p1.ts',)), make_issue(22, files=('p2.ts',))],
        }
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
                # 140s elapsed == START_FINISH_BY; AGY cost=105 + tail=25 + 140 = 270 > PASS_HARD_END (250)
                with patch.object(fw.time, 'time', return_value=NOW + fw.START_FINISH_BY):
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_workers(2),
                        list_issues=lambda repo: issues.get(repo, []),
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 2, 'cap': 18},
                        start_worker=fake_start,
                    )
            finally:
                fw.end_pass_clock()
                fw._PASS = None
        started_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(len(started_nums), 4, bits)
        self.assertGreaterEqual(running['peak'], 2)

    def test_past_safe_hard_end_still_holds_for_budget(self):
        cfg = base_config(repos=[APP_A], work_order={'min_active': 12, 'target_workers': 18, 'max_workers': 18})
        issues = {APP_A: [make_issue(11, files=('r1.ts',))]}
        starts = []
        fleet_watch_test_env.guard_gh_writes(self)
        with patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', return_value='id:repo-1'):
            fw.begin_pass_counts()
            fw.begin_pass_clock(now=NOW)
            try:
                # 200s elapsed: 200 + START_COST_OTHER(45) + START_TAIL(25) = 270 > 250 -> must hold
                with patch.object(fw.time, 'time', return_value=NOW + 200.0):
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_workers(2),
                        list_issues=lambda repo: issues.get(repo, []),
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 2, 'cap': 18},
                        start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                    )
            finally:
                fw.end_pass_clock()
                fw._PASS = None
        self.assertEqual(starts, [])
        self.assertIn('issue_start_budget=11', bits)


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


class CrossPassOverlapAndTerminalTitle(unittest.TestCase):
    def test_cross_pass_overlap_against_claimed_issue_and_open_pr(self):
        cfg = base_config(repos=[APP_A], work_order={'min_active': 6, 'target_workers': 18, 'max_workers': 18})
        claimed = [make_issue(42, files=('src/core.ts',))]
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
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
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
        body = '## Allowed files\n- src/shared.ts\n'
        r = self._run_gate(
            {'body': body, 'labels': [{'name': 'P1'}]},
            [{'number': 55, 'body': body, 'labels': [{'name': 'status:進行中'}]}],
            [],
            [],
        )
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn('#55', r.stderr)
        self.assertIn('blocked', r.stderr)
        self.assertIn('Blocked by: #55', r.stderr)

    def test_refuses_overlap_with_ready_for_agent_issue_and_names_blocker(self):
        body = '## Allowed files\n- src/queue.ts\n'
        r = self._run_gate(
            {'body': body, 'labels': [{'name': 'P1'}]},
            [],
            [{'number': 66, 'body': body, 'labels': [{'name': 'ready-for-agent'}]}],
            [],
        )
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn('#66', r.stderr)
        self.assertIn('blocked', r.stderr)
        self.assertIn('Blocked by: #66', r.stderr)

    def test_fails_closed_when_ready_list_fails(self):
        body = '## Allowed files\n- src/unique.ts\n'
        r = self._run_gate(
            {'body': body, 'labels': [{'name': 'P1'}]},
            [],
            [],
            [],
            fail_ready_list=True,
        )
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn('could not list ready-for-agent issues', r.stderr)


if __name__ == '__main__':
    unittest.main()
