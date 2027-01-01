"""#2108: a ship or verifier start held for budget goes first on the next pass, and a third hold in a row prints `fill gap:`."""
import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_budget_carry', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import BIG_CODE, PICK, TEST_FILES, pr as tier_pr, scan_config as tier_config  # noqa: E402
from test_fleet_watch_standing import FakeIO  # noqa: E402
from test_fleet_watch_pass_deadline import Clock, T0  # noqa: E402

# 150 s in: a 45 s ship misses START_FINISH_BY (140 s) but fits PASS_HARD_END with its tail (150 + 45 + 25 = 220 <= 250).
LATE = 150.0
TOO_LATE = fw.PASS_HARD_END - 5
NOW = 1_700_000_000.0


def ship_pass(state, elapsed, prs=None):
    starts = []
    rows = [tier_pr(1, TEST_FILES)] if prs is None else prs
    with patch.object(fw.time, 'time', Clock(elapsed)):
        fw.begin_pass_clock(now=T0)
        notices, bits = fw.issue_scan_pass(
            tier_config('/tmp/app'), state, NOW, [], list_issues=lambda _r: [],
            pr_fetch=lambda _r: list(rows),
            gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
        )
    return starts, notices, bits


def babysit_pass(state, elapsed, prs, cap=1):
    starts = []
    with tempfile.TemporaryDirectory() as root, \
            patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}), \
            patch.object(fw.time, 'time', Clock(elapsed)):
        fw.begin_pass_clock(now=T0)
        config = tier_config(root)
        config['babysit']['per_pass_cap'] = cap
        notices, _lines, bits = fw.babysit_pass(
            config, state, [], pr_fetch=lambda _r: prs,
            start_worker=lambda c: starts.append(c) or fw.BabysitStartResult(0, '', 'ctx_1', 'term_x'),
            pick=PICK, owner_check=lambda _pr, **_kw: None,
            release_worker=lambda *_a, **_k: None, notify_worker=lambda *_a: None,
            now=10_000.0, term_times={}, standing_io=FakeIO(),
        )
    return starts, notices, bits


class BudgetCarry(unittest.TestCase):
    def setUp(self):
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_a_ship_past_140s_is_not_starved_and_a_hard_end_hold_carries_first_next_pass(self):
        # #3458: ready ships use start_fits_pass so 150s is not starved by START_FINISH_BY (140s).
        starts, _n, bits = ship_pass({'issue_scan_backlog_sweep_at': NOW}, LATE)
        self.assertEqual(len(starts), 1, bits)
        self.assertTrue(any(b.startswith('ship_start=') for b in bits), bits)

        # A ship held at PASS_HARD_END carries over and goes ahead of lower-numbered PRs on the next pass.
        state = {'issue_scan_backlog_sweep_at': NOW}
        starts, _n, bits = ship_pass(state, TOO_LATE, prs=[tier_pr(3, TEST_FILES)])
        self.assertEqual(starts, [], bits)
        self.assertIn('ship_budget=3', bits)
        starts, _n, bits = ship_pass(state, 10.0, prs=[tier_pr(2, TEST_FILES), tier_pr(3, TEST_FILES)])
        self.assertEqual(len(starts), 2, bits)
        self.assertEqual(int(starts[0][starts[0].index('--pr') + 1]), 3, starts)

    def test_a_ship_past_the_hard_end_stays_held_and_the_third_hold_prints_a_fill_gap(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        for held in (1, 2, 3):
            starts, notices, bits = ship_pass(state, TOO_LATE)
            self.assertEqual(starts, [])
            gaps = [n for n in notices if str(n).startswith('fill gap:')]
            self.assertEqual(len(gaps), 1 if held == 3 else 0, (held, notices))
        self.assertIn('ship_budget', gaps[0])
        self.assertIn('#1', gaps[0])

    def test_a_ship_that_goes_ahead_clears_its_count(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ship_pass(state, TOO_LATE)
        ship_pass(state, LATE)
        self.assertEqual(state['budget_skips']['ship'], {})

    def test_a_verifier_held_at_the_pass_end_starts_first_next_pass(self):
        state = {}
        late = fw.PASS_HARD_END - 5
        starts, _n, bits = babysit_pass(state, late, [tier_pr(3, BIG_CODE)])
        self.assertEqual(starts, [], bits)
        self.assertIn('start_deadline=3', bits)
        # Next pass the cap is one start. PR 2 sorts first by number, but PR 3 was held, so it goes first.
        starts, _n, bits = babysit_pass(state, 0.0, [tier_pr(2, BIG_CODE), tier_pr(3, BIG_CODE)])
        self.assertEqual(len(starts), 1, bits)
        self.assertIn('verify-3', starts[0])
        self.assertNotIn('start_deadline=3', bits)

    def test_a_third_verifier_hold_prints_a_fill_gap(self):
        state = {}
        for held in (1, 2, 3):
            _s, notices, _b = babysit_pass(state, fw.PASS_HARD_END - 5, [tier_pr(3, BIG_CODE)])
            gaps = [n for n in notices if str(n).startswith('fill gap:')]
            self.assertEqual(len(gaps), 1 if held == 3 else 0, (held, notices))
        self.assertIn('start_deadline', gaps[0])


if __name__ == '__main__':
    unittest.main()
