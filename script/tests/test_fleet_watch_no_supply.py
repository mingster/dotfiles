"""Only approved work fills a seat: fleet-watch never starts or asks for an architect-pm supply planner (#2212)."""
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules load from any cwd
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SOURCE = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_no_supply', SOURCE)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
from test_fleet_watch_1216 import row  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402  (a module import keeps its TestCases out of this file)

NOW = triage.NOW


def scan(issues=(), workers=(), state=None, open_count=5):
    """One issue scan pass with free seats under the work order and the old forced supply state already due."""
    config = scan_config('/work/app')
    config['work_order'] = {'min_active': 3, 'target_workers': 10}
    state = {'issue_scan_backlog_sweep_at': NOW, 'work_order_short_passes': 5} if state is None else state
    starts, notices = [], []

    def start(command):
        starts.append(command)
        return 0

    with patch.object(fw, 'rpc', side_effect=fake_rpc):
        notices, bits = fw.issue_scan_pass(
            config, state, NOW, list(workers), pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues),
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=start, act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'repo-id',
            pick_fn=triage.pick, list_backlog=lambda _r: 0,
        )
    return starts, bits, notices


def supply_starts(starts):
    return [c for c in starts if any('supply' in str(part) for part in c)]


class NoSupplyPlanner(unittest.TestCase):
    def test_free_seats_and_no_ready_issue_start_no_planner(self):
        starts, bits, _n = scan()
        self.assertEqual(supply_starts(starts), [], bits)
        self.assertFalse([b for b in bits if b.startswith('supply_')], bits)

    def test_free_seats_above_the_ready_issues_start_only_those_issues(self):
        starts, bits, _n = scan(issues=[row(1), row(2)], workers=triage.TriageWorker.live(None, 2, title='#99|fullstack-dev'))
        self.assertEqual(supply_starts(starts), [], bits)
        self.assertIn('issue_start=1', bits)
        self.assertIn('issue_start=2', bits)
        self.assertEqual(len(starts), 2, starts)

    def test_no_notice_asks_for_a_planner(self):
        _s, _b, notices = scan()
        self.assertFalse([n for n in notices if 'architect-pm' in n or 'supply run' in n], notices)

    def test_the_pass_has_no_supply_step(self):
        text = SOURCE.read_text(encoding='utf-8')
        for gone in ("run_phase('supply_first'", 'supply-worker-brief.md', '#0|architect-pm|supply', 'supply_done_notices'):
            self.assertNotIn(gone, text)


if __name__ == '__main__':
    unittest.main()
