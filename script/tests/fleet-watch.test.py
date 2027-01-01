"""#2524, #3279: one fleet-watch pass ships up to SHIP_PER_PASS (8) ready PRs. The first ship keeps the start line
(START_FINISH_BY); the next ships in the same pass need only fit the hard end (start_fits_pass). A ready PR past
the cap, or one that does not fit, stays held (ship_budget) and is not marked shipped, so a later pass ships it.

Run: python3 script/tests/fleet-watch.test.py"""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_ship_cap', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import TEST_FILES, pr as tier_pr, scan_config as tier_config  # noqa: E402
from test_fleet_watch_pass_deadline import Clock, T0  # noqa: E402

NOW = 1_700_000_000.0
SHIP_SECONDS = 60.0  # a real ship.sh run: two of them push the pass past the 140 s start line for a third


def ship_pass(state, prs, start_at=0.0, ship_seconds=SHIP_SECONDS):
    """One pass whose clock moves ship_seconds per ship start. Returns (shipped PR numbers, notices, bits)."""
    clock = Clock(start_at)
    shipped = []

    def start(cmd):
        shipped.append(int(cmd[cmd.index('--pr') + 1]) if '--pr' in cmd else cmd)
        clock.now += ship_seconds
        return 0

    with patch.object(fw.time, 'time', clock):
        fw.begin_pass_clock(now=T0)
        notices, bits = fw.issue_scan_pass(
            tier_config('/tmp/app'), state, NOW, [], list_issues=lambda _r: [],
            pr_fetch=lambda _r: list(prs),
            gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=start,
        )
    return shipped, notices, bits


def shipped_heads(state):
    return {head for heads in (state.get('issue_scan_ship') or {}).values() for head in heads}


class ShipCap(unittest.TestCase):
    def setUp(self):
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_the_cap_is_eight(self):
        self.assertEqual(fw.SHIP_PER_PASS, 8)

    def test_eight_ready_prs_ship_in_one_pass(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        shipped, _n, bits = ship_pass(state, [tier_pr(n, TEST_FILES) for n in range(1, 9)], ship_seconds=10.0)
        self.assertEqual(len(shipped), 8, bits)
        self.assertEqual(len([b for b in bits if b.startswith('ship_start=')]), 8, bits)
        self.assertFalse([b for b in bits if b.startswith('ship_budget=')], bits)

    def test_a_ninth_ready_pr_is_held_and_not_marked_shipped(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        prs = [tier_pr(n, TEST_FILES) for n in range(1, 10)]
        shipped, _n, bits = ship_pass(state, prs, ship_seconds=1.0)
        self.assertEqual(len(shipped), 8, bits)
        held = [b for b in bits if b.startswith('ship_budget=')]
        self.assertEqual(len(held), 1, bits)
        ninth = [p for p in prs if 'ship_budget=%d' % p['number'] in bits][0]
        self.assertNotIn(ninth['headRefOid'], shipped_heads(state))
        # Next pass the held PR ships.
        shipped, _n, bits = ship_pass(state, prs, ship_seconds=1.0)
        self.assertEqual(len(shipped), 1, bits)
        self.assertIn('ship_start=%s' % ninth['headRefOid'][:8], bits)

    def test_a_second_ship_past_the_hard_end_stays_held(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        # Ship 1 starts at 0 s and ends at 200 s: 200 + 45 + 25 > 250, so ship 2 does not fit the pass.
        shipped, _n, bits = ship_pass(state, [tier_pr(n, TEST_FILES) for n in (1, 2)], ship_seconds=200.0)
        self.assertEqual(len(shipped), 1, bits)
        self.assertEqual(len([b for b in bits if b.startswith('ship_budget=')]), 1, bits)

    def test_the_first_ship_uses_pass_hard_end_not_the_140s_start_line(self):
        # #3458: ready ships use start_fits_pass so 150s is not starved by START_FINISH_BY (140s),
        # while a ship past PASS_HARD_END stays held with ship_budget=1.
        state = {'issue_scan_backlog_sweep_at': NOW}
        shipped, _n, bits = ship_pass(state, [tier_pr(1, TEST_FILES)], start_at=150.0)
        self.assertEqual(shipped, [1], bits)
        self.assertFalse([b for b in bits if b.startswith('ship_budget=')], bits)

        state2 = {'issue_scan_backlog_sweep_at': NOW}
        shipped2, _n2, bits2 = ship_pass(state2, [tier_pr(1, TEST_FILES)], start_at=fw.PASS_HARD_END - 5)
        self.assertEqual(shipped2, [], bits2)
        self.assertIn('ship_budget=1', bits2)

    def test_a_held_ship_never_skips_its_gates(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        not_ready = tier_pr(9, TEST_FILES, review=False)
        prs = [tier_pr(n, TEST_FILES) for n in (1, 2, 3)] + [not_ready]
        shipped, _n, bits = ship_pass(state, prs, ship_seconds=1.0)
        self.assertEqual(sorted(shipped), [1, 2, 3], bits)
        self.assertNotIn(not_ready['headRefOid'], shipped_heads(state))
        shipped, _n, bits = ship_pass(state, prs, ship_seconds=1.0)
        self.assertEqual(shipped, [], bits)


if __name__ == '__main__':
    unittest.main()
