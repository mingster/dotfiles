"""#2104: a parent named on a ready issue's Refs line does not hold it; only its own number and its ## Issues list do."""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

_env_spec = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
fleet_watch_test_env = importlib.util.module_from_spec(_env_spec)
_env_spec.loader.exec_module(fleet_watch_test_env)

spec = importlib.util.spec_from_file_location('fleet_watch_2104', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

sys.path.insert(0, str(Path(__file__).parent))
from test_fleet_watch_1204 import fake_rpc, live_worker  # noqa: E402
from test_fleet_watch_1216 import row  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402


def with_body(number, extra):
    out = row(number)
    out['body'] = out['body'] + '\n\n' + extra + '\n'
    return out


def builder_on_parent():
    worker = live_worker('#90|fullstack-dev')
    worker['_task_spec'] = 'Refs #100\n\nbuild it\n'
    return worker


class ParentRefs(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def run_pass(self, rows, workers, target=None):
        starts = []
        config = scan_config('/work/app')
        if target:
            config['work_order'] = {'min_active': 1, 'target_workers': target}

        def start(command):
            starts.append(int(command[command.index('--title') + 1].split('|')[0].lstrip('#')))
            return 0

        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            notices, bits = fw.issue_scan_pass(
                config, {'issue_scan_backlog_sweep_at': 1}, 1, list(workers),
                pr_fetch=lambda _r: [], list_issues=lambda _r: list(rows),
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=start, act=lambda _c: 0,
            )
        return starts, bits, [str(n) for n in notices]

    def test_siblings_of_a_live_parent_ref_are_candidates(self):
        rows = [with_body(10, 'Refs #100'), with_body(11, 'Refs #100')]
        starts, bits, _n = self.run_pass(rows, [builder_on_parent()])
        self.assertEqual(starts, [10, 11], bits)

    def test_bundle_listing_a_live_issue_is_skipped(self):
        for number, listing in ((12, '## Issues\n\n- #12\n- #100'), (13, '## Issues: #13 #100'), (14, 'Issues: #14 #100')):
            starts, bits, _n = self.run_pass([with_body(number, listing)], [builder_on_parent()])
            self.assertEqual(starts, [], listing)
            self.assertIn('issue_live=%d:ref=100' % number, bits)

    def test_issues_section_ends_at_the_next_heading(self):
        body = '## Issues\n\n- #15\n\n## Notes\n\nsee #100'
        starts, bits, _n = self.run_pass([with_body(15, body)], [builder_on_parent()])
        self.assertEqual(starts, [15], bits)

    def test_skip_by_reference_with_free_seats_prints_a_fill_gap(self):
        rows = [with_body(12, '## Issues\n#12 #100')]
        _s, _b, notices = self.run_pass(rows, [builder_on_parent()], target=8)
        gap = [n for n in notices if n.startswith('fill gap:')]
        self.assertEqual(len(gap), 1, notices)
        self.assertIn('1 ready issue(s) not started (live_ref x1)', gap[0])

    def test_skip_for_its_own_live_worker_prints_no_fill_gap(self):
        _s, _b, notices = self.run_pass([row(90)], [builder_on_parent()], target=8)
        self.assertFalse([n for n in notices if n.startswith('fill gap:')], notices)


if __name__ == '__main__':
    unittest.main()
