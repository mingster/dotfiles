"""#2456: carve out target_workers from deferred-escalation; count _PASS.worker_starts in ceiling and under-floor."""
import importlib.util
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


def begin_pass(case):
    fw.begin_pass_counts()
    case.addCleanup(setattr, fw, '_PASS', None)


class TargetWorkersNoEscalation(unittest.TestCase):
    """Deferring on target_workers for 3+ passes must NOT send an Urgent escalation (#2456)."""

    def test_target_workers_defer_does_not_escalate_after_3_passes(self):
        state = {}
        notices = []
        bits = []
        for i in range(fw.ISSUE_DEFER_ESCALATE_PASSES):
            fw.defer_issue(state, NOW + 300 * i, APP, 1, 'target_workers', [], notices, bits)
        urgent = [n for n in notices if isinstance(n, fw.Urgent)]
        self.assertEqual(urgent, [], 'target_workers defer must not escalate: %s' % notices)

    def test_max_workers_defer_does_not_escalate_after_3_passes(self):
        state = {}
        notices = []
        bits = []
        for i in range(fw.ISSUE_DEFER_ESCALATE_PASSES):
            fw.defer_issue(state, NOW + 300 * i, APP, 2, fw.MAX_WORKERS_REASON, [], notices, bits)
        urgent = [n for n in notices if isinstance(n, fw.Urgent)]
        self.assertEqual(urgent, [], 'max_workers defer must not escalate: %s' % notices)

    def test_other_reason_still_escalates_after_3_passes(self):
        state = {}
        notices = []
        bits = []
        for i in range(fw.ISSUE_DEFER_ESCALATE_PASSES):
            fw.defer_issue(state, NOW + 300 * i, APP, 3, 'overlap', [], notices, bits)
        urgent = [n for n in notices if isinstance(n, fw.Urgent)]
        self.assertEqual(len(urgent), 1, 'other reasons should escalate; got %s' % notices)


class BabysitStartsCountTowardTargetCeiling(unittest.TestCase):
    """Babysit starts in _PASS.worker_starts count toward the target_workers fill ceiling (#2456)."""

    def setUp(self):
        fleet_env.guard_gh_writes(self)
        begin_pass(self)
        for name, value in (('run_gh', 0), ('brief_lint_missing', [])):
            p = patch.object(fw, name, return_value=value)
            p.start()
            self.addCleanup(p.stop)

    def scan(self, cfg, issues, workers, state=None):
        starts = []
        notices, log = fw.issue_scan_pass(
            cfg, state if state is not None else {}, NOW, workers,
            list_issues=lambda repo: issues.get(repo, []),
            pr_fetch=lambda _repo: [],
            gate_check=lambda _cfg: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': len(workers)},
            start_worker=lambda command: (starts.append(command), 0)[1],
            inventory_ok=True,
            start_detached=lambda _command, extra_env=None: 0,
        )
        return notices, log, starts

    def test_babysit_starts_prevent_exceeding_target_workers(self):
        # target=6, 3 live workers, 3 babysit starts already this pass => should start 0 more
        cfg = config(work_order={'min_active': 4, 'target_workers': 6, 'max_workers': 12})
        fw._PASS.worker_starts = 3  # simulate 3 babysit starts earlier this pass
        issues = {APP: [ready(n) for n in range(1, 10)]}
        _notices, _log, starts = self.scan(cfg, issues, live(3))
        self.assertEqual(len(starts), 0, 'babysit starts should count toward target ceiling; got %d starts' % len(starts))

    def test_babysit_starts_partial_fill_respects_ceiling(self):
        # target=8, 2 live, 3 babysit starts => only 3 more (8 - 2 - 3) can start
        cfg = config(work_order={'min_active': 4, 'target_workers': 8, 'max_workers': 12})
        fw._PASS.worker_starts = 3
        issues = {APP: [ready(n) for n in range(1, 20)]}
        _notices, _log, starts = self.scan(cfg, issues, live(2))
        self.assertEqual(len(starts), 3, 'expected 3 starts (8-2-3); got %d' % len(starts))

    def test_no_babysit_starts_behavior_unchanged(self):
        # With _PASS.worker_starts=0, behavior matches existing ceiling logic
        cfg = config(work_order={'min_active': 4, 'target_workers': 6, 'max_workers': 12})
        # _PASS.worker_starts is 0 (default after begin_pass)
        issues = {APP: [ready(n) for n in range(1, 10)]}
        _notices, _log, starts = self.scan(cfg, issues, live(3))
        self.assertEqual(len(starts), 3, 'without babysit starts, should fill to target (6-3=3); got %d' % len(starts))


class BabysitStartsCountInUnderFloorNotice(unittest.TestCase):
    """Babysit starts in _PASS.worker_starts are reflected in under_floor_notice (#2456)."""

    CFG = {'work_order': {'min_active': 6, 'target_workers': 10}}

    def setUp(self):
        fw.begin_pass_counts()
        self.addCleanup(setattr, fw, '_PASS', None)

    def test_babysit_starts_suppress_under_floor_notice(self):
        # 3 live + 3 babysit starts = 6 >= min_active 6 => no under-floor
        fw._PASS.worker_starts = 3
        workers = live(3)
        notice = fw.under_floor_notice(self.CFG, workers, ['issue_start_fail=1'], ['host_cap'])
        self.assertIsNone(notice, 'babysit starts should bring live count to floor; got: %s' % notice)

    def test_babysit_starts_reduce_deficit_in_under_floor_notice(self):
        # 1 live + 2 babysit starts = 3 < min_active 6 => still fires, but reports 3 of 6
        fw._PASS.worker_starts = 2
        workers = live(1)
        notice = fw.under_floor_notice(self.CFG, workers, ['issue_start_fail=1'], ['host_cap'])
        self.assertIsNotNone(notice, 'should fire when below floor even with babysit starts')
        self.assertIn('3 of 6', notice, 'notice should reflect babysit starts in live count: %s' % notice)

    def test_no_pass_counts_falls_back_to_log_bits(self):
        # When _PASS is None, under_floor_notice falls back to log_bits started count
        fw._PASS = None
        workers = live(0)
        # 2 issue_start= in log_bits, min_active=6 => fires, 2 of 6
        log_bits = ['issue_start=1', 'issue_start=2', 'issue_start_fail=3']
        notice = fw.under_floor_notice(self.CFG, workers, log_bits, [])
        self.assertIsNotNone(notice)
        self.assertIn('2 of 6', notice)


class FillGapCountsSamePassStarts(unittest.TestCase):
    """fill_gap_notice counts _PASS.worker_starts like under_floor_notice (#2454 review)."""

    CFG = {'work_order': {'min_active': 6, 'target_workers': 8}}

    def setUp(self):
        fw.begin_pass_counts()
        self.addCleanup(setattr, fw, '_PASS', None)

    def test_same_pass_verifier_starts_reach_target_no_false_notice(self):
        fw._PASS.worker_starts = 4
        self.assertIsNone(fw.fill_gap_notice(self.CFG, NOW, live(5), [], ['host_cap']))

    def test_same_pass_starts_below_target_still_notices(self):
        fw._PASS.worker_starts = 1
        notice = fw.fill_gap_notice(self.CFG, NOW, live(5), [], ['host_cap'])
        self.assertIn('6 of 8 live', notice)


class UnderFloorWorkExistedBits(unittest.TestCase):
    """Deadline, start budget and agy sign-in undo count as ready work that existed (#2454 review)."""

    CFG = {'work_order': {'min_active': 6, 'target_workers': 8}}

    def setUp(self):
        fw.begin_pass_counts()
        self.addCleanup(setattr, fw, '_PASS', None)

    def test_each_blocked_bit_fires_notice(self):
        for bit in ('issue_scan_deadline_ready', 'issue_start_budget=7', 'issue_start_agy_signin=7',
                    'issue_route_blocked=7:no_route', 'issue_start_deferred=7'):
            with self.subTest(bit=bit):
                notice = fw.under_floor_notice(self.CFG, live(2), [bit], [])
                self.assertEqual(notice, 'under floor: 2 of 6 active (min_active)')

    def test_pre_fetch_bits_do_not_fire_notice(self):
        # Logged before any ready issue is fetched, so they prove no ready work existed.
        for bit in ('issue_scan_deadline', 'issue_scan_gate=usage'):
            with self.subTest(bit=bit):
                self.assertIsNone(fw.under_floor_notice(self.CFG, live(2), [bit], []))

    def test_no_work_bit_no_notice(self):
        self.assertIsNone(fw.under_floor_notice(self.CFG, live(2), [], []))

    def test_keep_target_until_go_live_uses_now(self):
        cfg = {'work_order': {'min_active': 6, 'target_workers': 8, 'keep_target_until_go_live': True},
               'go_live_date': '2099-01-01'}
        before = fw.under_floor_notice(cfg, live(7), ['issue_scan_deadline_ready'], [], now=NOW)
        self.assertEqual(before, 'under floor: 7 of 8 active (min_active)')
        after = dict(cfg, go_live_date='2000-01-01')
        self.assertIsNone(fw.under_floor_notice(after, live(7), ['issue_scan_deadline_ready'], [], now=NOW))


class WorkOrderLimitsValidation(unittest.TestCase):
    """Invalid or out of order work_order values never crash and never raise an explicit ceiling (#2695)."""

    def setUp(self):
        warned = patch.object(fw, '_WORK_ORDER_WARNED', set())
        warned.start()
        self.addCleanup(warned.stop)

    def limits(self, block):
        with patch('sys.stderr') as err:
            result = fw.work_order_limits({'work_order': block})
        return result, ''.join(str(c.args[0]) for c in err.write.call_args_list)

    def test_non_positive_or_non_integer_values_are_ignored_with_a_warning(self):
        for bad in (0, -3, 7.5, '9', True, [], None):
            for key in ('min_active', 'target_workers', 'max_workers'):
                with self.subTest(key=key, bad=bad):
                    fw._WORK_ORDER_WARNED.clear()
                    result, err = self.limits({key: bad})
                    self.assertEqual(result, (12, 18, 18))
                    self.assertIn('%s=%r is not a positive integer' % (key, bad), err)

    def test_min_active_over_target_workers_clamps_down(self):
        result, err = self.limits({'min_active': 20, 'target_workers': 10, 'max_workers': 30})
        self.assertEqual(result, (10, 10, 30))
        self.assertIn('min_active 20 is over target_workers 10', err)

    def test_target_workers_over_max_workers_clamps_down(self):
        result, err = self.limits({'min_active': 4, 'target_workers': 20, 'max_workers': 10})
        self.assertEqual(result, (4, 10, 10))
        self.assertIn('target_workers 20 is over max_workers 10', err)

    def test_a_default_never_raises_an_explicit_ceiling(self):
        self.assertEqual(self.limits({'max_workers': 3})[0], (3, 3, 3))
        self.assertEqual(self.limits({'target_workers': 8})[0], (8, 8, 18))
        self.assertEqual(self.limits({'min_active': 2, 'max_workers': 5})[0], (2, 5, 5))

    def test_explicit_values_above_the_defaults_lift_the_missing_ones(self):
        self.assertEqual(self.limits({'target_workers': 24})[0], (12, 24, 24))
        self.assertEqual(self.limits({'min_active': 20})[0], (20, 20, 20))

    def test_a_block_that_is_not_an_object_takes_the_defaults(self):
        result, err = self.limits('many')
        self.assertEqual(result, (12, 18, 18))
        self.assertIn('block is not an object', err)

    def test_a_fault_warns_once_per_process(self):
        with patch('sys.stderr') as err:
            for _ in range(3):
                fw.work_order_limits({'work_order': {'max_workers': 0}})
        self.assertEqual(sum('max_workers=0' in str(c.args[0]) for c in err.write.call_args_list), 1)


class DefaultsWithoutWorkOrderBlock(unittest.TestCase):
    """A private config with no work_order block fills to 18 and stops at the 18 ceiling (#2695)."""

    setUp = BabysitStartsCountTowardTargetCeiling.setUp
    scan = BabysitStartsCountTowardTargetCeiling.scan

    def test_no_block_fills_to_target_18(self):
        cfg = config(host_caps={'local': 40})
        _notices, log, starts = self.scan(cfg, {APP: [ready(n) for n in range(1, 10)]}, live(15))
        self.assertEqual(len(starts), 3, log)

    def test_no_block_starts_nothing_at_max_18(self):
        cfg = config(host_caps={'local': 40})
        _notices, log, starts = self.scan(cfg, {APP: [ready(n) for n in range(1, 5)]}, live(18))
        self.assertEqual(starts, [])
        self.assertTrue([b for b in log if b.endswith(':max_workers')], log)
