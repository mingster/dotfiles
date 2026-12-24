"""#2920: the issue scan tells the coordinator when ready supply is under the floor and when host slots are free."""
import contextlib
import importlib.util
import io
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules load from any cwd
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_backlog_floor', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_1216 import row  # noqa: E402
from test_fleet_watch_park import REPO, scan_config  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402  (a module import keeps its TestCases out of this file)

NOW = triage.NOW
OTHER = 'acme/other'


def issue(number, *labels, **extra):
    """A ready-for-agent issue, plus any extra labels and fields."""
    out = row(number)
    out['labels'] = [{'name': name} for name in ('ready-for-agent',) + labels]
    out.update(extra)
    return out


def ready(count, first=1):
    return [issue(n) for n in range(first, first + count)]


def scan(issues, order=None, workers=(), occupied=None, issue_state=None, gate=True, caps=None, admitted=True, **scan_keys):
    """One issue scan pass. `issues` is the ready list of REPO, or {repo: list or None (unreadable)}."""
    lists = issues if isinstance(issues, dict) else {REPO: issues}
    config = scan_config('/work/app')
    config['work_order'] = {} if order is None else order
    config['host_caps'] = caps or {'local': 4}
    config['issue_scan'].update({'repos': list(lists), 'pr_repos': list(lists),
                                 'repo_roots': {repo: '/work/app' for repo in lists}}, **scan_keys)
    def admit(host, *_a):
        return {'admitted': admitted, 'occupied': (occupied or {}).get(host, 0)}

    with patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'admit', side_effect=admit):
        fw.begin_pass_counts()
        return fw.issue_scan_pass(
            config, {'issue_scan_backlog_sweep_at': NOW}, NOW, list(workers),
            pr_fetch=lambda _r: [], list_issues=lambda r: lists[r],
            issue_state=issue_state or (lambda _r, _n: 'CLOSED'), gate_check=lambda _c: gate,
            start_worker=lambda _c: 0, act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'repo-id',
            pick_fn=triage.pick, list_backlog=lambda _r: 0,
        )


def lines(result, head):
    return [str(n) for n in result[0] if str(n).startswith(head)]


class BacklogFloor(unittest.TestCase):
    def low(self, *args, **kwargs):
        """The ready_supply number the pass alerts with, or None when it sends no alert."""
        result = scan(*args, **kwargs)
        found = lines(result, 'backlog_floor_low')
        bits = [b for b in result[1] if b.startswith('backlog_floor_low=')]
        self.assertEqual(len(found), len(bits), result)
        if not found:
            return None
        self.assertEqual(len(found), 1, found)
        count = int(found[0].split('ready_supply=')[1].split()[0])
        self.assertEqual(bits, ['backlog_floor_low=%d' % count])
        return count

    def test_supply_at_or_over_the_floor_is_quiet(self):
        self.assertIsNone(self.low(ready(6)))
        self.assertIsNone(self.low(ready(7)))

    def test_supply_under_the_floor_alerts(self):
        self.assertEqual(self.low(ready(5)), 5)
        self.assertEqual(self.low([]), 0)

    def test_the_line_names_the_count_the_floor_and_the_rule(self):
        line = lines(scan(ready(2)), 'backlog_floor_low')[0]
        self.assertIn('ready_supply=2 floor=6', line)
        self.assertIn('Backlog supply floor', line)

    def test_supply_is_the_total_across_repos(self):
        self.assertIsNone(self.low({REPO: ready(3), OTHER: ready(3, first=11)}))
        self.assertEqual(self.low({REPO: ready(3), OTHER: ready(2, first=11)}), 5)

    def test_ten_blocked_and_two_ready_still_alerts(self):
        self.assertEqual(self.low(ready(2) + [issue(n, 'blocked') for n in range(20, 30)]), 2)

    def test_held_and_claimed_issues_do_not_count(self):
        for label in ('ready-for-human', 'needs-triage', fw.ISSUE_CLAIM_LABEL):
            with self.subTest(label=label):
                self.assertEqual(self.low(ready(2) + [issue(n, label) for n in range(20, 30)]), 2)

    def test_a_missing_ready_label_does_not_count(self):
        bare = [dict(issue(n), labels=[{'name': 'needs-triage'}]) for n in range(20, 30)]
        self.assertEqual(self.low(ready(2) + bare), 2)

    def test_an_open_blocker_does_not_count_and_a_closed_one_does(self):
        rows = [issue(n, body='Blocked by #99\n' + row(n)['body']) for n in range(1, 7)]
        self.assertEqual(self.low(rows, issue_state=lambda _r, _n: 'OPEN'), 0)
        self.assertIsNone(self.low(rows, issue_state=lambda _r, _n: 'CLOSED'))

    def test_a_native_blocker_link_does_not_count(self):
        link = {'nodes': [{'number': 99, 'state': 'OPEN'}]}
        self.assertEqual(self.low(ready(5) + [issue(6, blockedBy=link)]), 5)

    def test_an_unreadable_list_is_no_alert(self):
        self.assertIsNone(self.low({REPO: ready(1), OTHER: None}))

    def test_a_list_cut_off_by_the_deadline_is_no_alert(self):
        with patch.object(fw, 'pass_deadline_reached', return_value=True):
            self.assertIsNone(self.low(ready(1)))

    def test_the_floor_is_configurable(self):
        self.assertIsNone(self.low(ready(2), order={'backlog_floor': 2}))
        self.assertEqual(self.low(ready(6), order={'backlog_floor': 7}), 6)
        self.assertIsNone(self.low([], order={'backlog_floor': 0}))
        self.assertIsNone(self.low([], order=False))

    def test_a_bad_floor_keeps_the_default(self):
        for bad in (-1, True, '3', None):
            with self.subTest(bad=bad), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(fw.backlog_floor({'work_order': {'backlog_floor': bad}}), 6)
        self.assertEqual(fw.backlog_floor({}), 6)


class FreeSlots(unittest.TestCase):
    CAPS = {'local': 4, 'host-b': 3}

    def slots(self, *args, **kwargs):
        return lines(scan(*args, **dict({'caps': self.CAPS}, **kwargs)), 'free slots')

    def test_free_slots_name_each_host(self):
        self.assertEqual(self.slots([], occupied={'local': 1, 'host-b': 1}), [
            'free slots: 5 under target 18 (at pass start: local 3, host-b 2; started since: 0), backfill now in queue order'])

    def test_starts_of_this_pass_come_off_the_total(self):
        line, = self.slots(ready(2))
        self.assertIn('free slots: 5 under', line)
        self.assertIn('started since: 2', line)

    def test_a_full_host_is_left_out_and_full_hosts_print_nothing(self):
        line, = self.slots([], occupied={'local': 4, 'host-b': 2})
        self.assertIn('(at pass start: host-b 1;', line)
        self.assertEqual(self.slots([], occupied={'local': 4, 'host-b': 3}), [])

    def test_the_real_inventory_gives_the_free_seats(self):
        live = triage.TriageWorker.live(None, 3, title='#99|fullstack-dev')
        with patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'coordinator_load_per_core', return_value=0.1), \
                patch.object(fw, 'coordinator_free_gb', return_value=64), patch.object(fw, 'head_checks_gate_lock', return_value=None):
            fw.begin_pass_counts()
            line = fw.free_slots_line({'host_caps': self.CAPS, 'work_order': {}}, live, [])
        self.assertIn('free slots: 4 under target 18 (at pass start: local 1, host-b 3;', line)

    def test_a_host_that_admits_nothing_has_no_free_slot(self):
        self.assertEqual(self.slots([], admitted=False), [])

    def test_the_fleet_target_bounds_the_total(self):
        live = triage.TriageWorker.live(None, 2, title='#99|fullstack-dev')
        line, = self.slots([], order={'target_workers': 3}, workers=live)
        self.assertIn('free slots: 1 under target 3', line)
        self.assertEqual(self.slots([], order={'target_workers': 2}, workers=live), [])

    def test_no_line_when_no_worker_may_start(self):
        self.assertEqual(self.slots([], gate=False), [])
        self.assertEqual(self.slots([], enabled=False), [])
        self.assertEqual(self.slots([], order=False), [])


if __name__ == '__main__':
    unittest.main()
