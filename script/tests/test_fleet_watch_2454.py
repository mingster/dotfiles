"""#2454: stop issue_scan at target_workers, emit under-floor notice. #2695: fleet defaults 12 / 18 / 18."""
import importlib.util
import json
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
_env_spec = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
fleet_env = importlib.util.module_from_spec(_env_spec)
_env_spec.loader.exec_module(fleet_env)

APP = 'owner/app'
NOW = 1_700_000_000.0
BODY = '## Acceptance criteria\n- x'


def ready(number, priority='P2'):
    return {
        'number': number, 'title': 'ticket %d' % number, 'body': BODY, 'comments': [],
        'labels': [{'name': 'ready-for-agent'}, {'name': priority}], 'createdAt': '2026-01-01T00:00:00Z',
    }


def live(n):
    return [{'dispatchId': 'ctx_%d' % i, 'state': 'running', 'name': 'w%d' % i} for i in range(n)]


def config(**extra):
    cfg = {
        'issue_scan': {
            'enabled': True, 'repos': [APP], 'run': 'run_x', 'from_terminal': 'term_coord', 'host': 'local',
            'agent': 'cursor', 'model': 'm1', 'rework_agent': 'cursor', 'rework_model': 'm1',
            'repo_roots': {APP: '/tmp/app'}, 'backlog_sweep_interval_seconds': 10 ** 9,
        },
        'host_caps': {'local': 12},
    }
    cfg.update(extra)
    return cfg


class WorkOrderSettingsDefault(unittest.TestCase):
    """Fleet defaults live in fleet-watch.py, not the private config (#2695, owner 2026-12-19)."""

    def test_min_active_default_is_12(self):
        self.assertEqual(fw.work_order_settings({'work_order': {}})[0], 12)

    def test_target_workers_default_is_18(self):
        self.assertEqual(fw.work_order_settings({'work_order': {}})[1], 18)

    def test_explicit_min_active_overrides_default(self):
        self.assertEqual(fw.work_order_settings({'work_order': {'min_active': 3}}), (3, 18))

    def test_no_work_order_block_takes_the_fleet_defaults(self):
        self.assertEqual(fw.work_order_settings({}), (12, 18))
        self.assertEqual(fw.work_order_max_workers({}), 18)

    def test_example_config_records_the_same_defaults(self):
        example = json.loads((Path(__file__).parent.parent / 'fleet-watch.config.example.json').read_text())
        self.assertEqual(
            {k: example['work_order'][k] for k in fw.WORK_ORDER_DEFAULTS},
            {'min_active': 12, 'target_workers': 'auto', 'max_workers': 'auto'},
        )
        self.assertEqual(fw.WORK_ORDER_DEFAULTS, {'min_active': 12, 'target_workers': 18, 'max_workers': 18})

    def test_null_or_false_block_turns_the_work_order_off(self):
        for off in (None, False):
            cfg = {'work_order': off}
            self.assertIsNone(fw.work_order_settings(cfg), off)
            self.assertIsNone(fw.work_order_max_workers(cfg), off)
            self.assertFalse(fw.at_max_workers(cfg, live(50)), off)


class UnderFloorNoticeDirect(unittest.TestCase):
    """Unit tests for under_floor_notice directly, covering all work-bit paths."""

    CFG = {'work_order': {'min_active': 6, 'target_workers': 10}}

    def test_fires_on_deferred(self):
        notice = fw.under_floor_notice(self.CFG, [], ['issue_start_fail=1'], ['host_cap'])
        self.assertIsNotNone(notice)
        self.assertIn('under floor', notice)

    def test_fires_on_issue_start_fail(self):
        notice = fw.under_floor_notice(self.CFG, [], ['issue_start_fail=5'], [])
        self.assertIsNotNone(notice)
        self.assertIn('0 of 6', notice)

    def test_fires_on_rework_fail_builder(self):
        notice = fw.under_floor_notice(self.CFG, [], ['rework_fail_builder=101'], [])
        self.assertIsNotNone(notice)

    def test_fires_on_rework_fail_digest(self):
        notice = fw.under_floor_notice(self.CFG, [], ['rework_fail_digest=102'], [])
        self.assertIsNotNone(notice)

    def test_fires_on_rework_fail(self):
        notice = fw.under_floor_notice(self.CFG, [], ['rework_fail=103'], [])
        self.assertIsNotNone(notice)
        self.assertIn('under floor', notice)

    def test_fires_on_rework_deferred(self):
        notice = fw.under_floor_notice(self.CFG, [], ['rework_deferred=104'], [])
        self.assertIsNotNone(notice)
        self.assertIn('under floor', notice)

    def test_silent_when_no_work(self):
        notice = fw.under_floor_notice(self.CFG, [], [], [])
        self.assertIsNone(notice)

    def test_silent_when_at_floor(self):
        workers = [{'dispatchId': 'ctx_%d' % i, 'state': 'running', 'name': 'w%d' % i} for i in range(6)]
        notice = fw.under_floor_notice(self.CFG, workers, ['issue_start_fail=1'], [])
        self.assertIsNone(notice)


class Base(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)
        lint = patch.object(fw, 'brief_lint_missing', return_value=[])
        lint.start()
        self.addCleanup(lint.stop)

    def scan(self, cfg, state, issues, workers=None, now=NOW, prs=None):
        starts = []
        state = dict(state)
        state.setdefault('issue_scan_backlog_sweep_at', now)

        def start_worker(command):
            starts.append(command)
            return 0

        notices, log = fw.issue_scan_pass(
            cfg, state, now, workers or [],
            list_issues=lambda repo: issues.get(repo, []),
            pr_fetch=lambda repo: (prs or {}).get(repo, []),
            gate_check=lambda _cfg: True,
            admit_fn=lambda _host, _cfg, _workers: {'admitted': True, 'occupied': len(workers or [])},
            start_worker=start_worker,
            inventory_ok=True,
            start_detached=lambda _command, extra_env=None: 0,
        )
        return notices, log, starts


class IssueScanTargetWorkersCeiling(Base):
    """issue_scan stops filling at target_workers even when max_workers is higher."""

    def test_stops_at_target_workers_not_max_workers(self):
        # 5 live, target_workers=9, max_workers=12, host_cap=12 (plenty of room)
        # issue_scan should start exactly 4 (to reach target=9), not more
        cfg = config(work_order={'min_active': 6, 'target_workers': 9, 'max_workers': 12})
        issues = {APP: [ready(n) for n in range(1, 13)]}  # 12 is the backlog floor, so no refill starts
        notices, log, starts = self.scan(cfg, {}, issues, workers=live(5))
        self.assertEqual(len(starts), 4)  # 9 - 5 = 4
        deferred_target = [b for b in log if 'target_workers' in b]
        self.assertTrue(deferred_target)

    def test_at_target_workers_no_new_starts(self):
        # Already at target_workers: no issue starts even with available host cap
        cfg = config(work_order={'min_active': 6, 'target_workers': 9, 'max_workers': 12})
        issues = {APP: [ready(n) for n in range(1, 5)]}
        notices, log, starts = self.scan(cfg, {}, issues, workers=live(9))
        self.assertEqual(len(starts), 0)

    def test_no_target_workers_uses_host_cap(self):
        # No work_order block: the default target 18 is above the host cap, so the host cap stops the fill
        cfg = config(host_caps={'local': 5})
        issues = {APP: [ready(n) for n in range(1, 10)]}
        notices, log, starts = self.scan(cfg, {}, issues, workers=live(0))
        self.assertEqual(len(starts), 5)  # fills to host cap


class UnderFloorNotice(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)
        lint = patch.object(fw, 'brief_lint_missing', return_value=[])
        lint.start()
        self.addCleanup(lint.stop)

    def scan(self, cfg, state, issues, workers=None, now=NOW, prs=None):
        starts = []
        state = dict(state)
        state.setdefault('issue_scan_backlog_sweep_at', now)

        def start_worker(command):
            starts.append(command)
            return 0

        notices, log = fw.issue_scan_pass(
            cfg, state, now, workers or [],
            list_issues=lambda repo: issues.get(repo, []),
            pr_fetch=lambda repo: (prs or {}).get(repo, []),
            gate_check=lambda _cfg: True,
            admit_fn=lambda _host, _cfg, _workers: {'admitted': True, 'occupied': len(workers or [])},
            start_worker=start_worker,
            inventory_ok=True,
            start_detached=lambda _command, extra_env=None: 0,
        )
        return notices, log, starts

    def test_under_floor_emitted_when_live_below_min_active_and_work_deferred(self):
        # 2 live workers, min_active=6, host_cap=4 so only 2 more can start, floor not met
        cfg = config(work_order={'min_active': 6, 'target_workers': 10}, host_caps={'local': 4})
        issues = {APP: [ready(n) for n in range(1, 8)]}
        notices, _log, starts = self.scan(cfg, {}, issues, workers=live(2))
        self.assertEqual(len(starts), 2)  # 4 cap - 2 live = 2 more
        floor = [n for n in notices if str(n).startswith('under floor:')]
        self.assertEqual(len(floor), 1)
        self.assertIn('4 of 6', floor[0])

    def test_under_floor_not_emitted_when_live_meets_min_active(self):
        cfg = config(work_order={'min_active': 3, 'target_workers': 10})
        issues = {APP: [ready(n) for n in range(1, 5)]}
        notices, _log, starts = self.scan(cfg, {}, issues, workers=live(2))
        # 2 live + 2 starts = 4 >= min_active 3, no under-floor
        floor = [n for n in notices if str(n).startswith('under floor:')]
        self.assertEqual(floor, [])

    def test_under_floor_uses_default_12_without_work_order(self):
        cfg = config()  # no work_order block: the fleet defaults apply (#2695)
        issues = {APP: [ready(1)]}
        notices, _log, _starts = self.scan(cfg, {}, issues, workers=live(0))
        floor = [n for n in notices if str(n).startswith('under floor:')]
        self.assertEqual(floor, ['under floor: 1 of 12 active (min_active)'])

    def test_under_floor_not_emitted_with_work_order_off(self):
        cfg = config(work_order=None)
        issues = {APP: [ready(1)]}
        notices, _log, _starts = self.scan(cfg, {}, issues, workers=live(0))
        floor = [n for n in notices if str(n).startswith('under floor:')]
        self.assertEqual(floor, [])

    def test_under_floor_not_emitted_when_no_ready_issues(self):
        cfg = config(work_order={'min_active': 6, 'target_workers': 10})
        notices, _log, _starts = self.scan(cfg, {}, {}, workers=live(1))
        floor = [n for n in notices if str(n).startswith('under floor:')]
        self.assertEqual(floor, [])

    def test_under_floor_emitted_when_some_started_but_still_below_floor(self):
        # 1 live, min_active=6, cap=3 so 2 more start, total 3 still < 6
        cfg = config(work_order={'min_active': 6, 'target_workers': 10}, host_caps={'local': 3})
        issues = {APP: [ready(n) for n in range(1, 10)]}
        notices, _log, starts = self.scan(cfg, {}, issues, workers=live(1))
        self.assertEqual(len(starts), 2)  # cap 3 - 1 live = 2
        floor = [n for n in notices if str(n).startswith('under floor:')]
        self.assertEqual(len(floor), 1)
        self.assertIn('3 of 6', floor[0])


if __name__ == '__main__':
    unittest.main()
