"""#2920: the issue scan tells the coordinator when ready supply is under the floor and when host slots are free."""
import contextlib
import importlib.util
import io
import re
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
    """A ready-for-agent issue with its own allowed file, plus any extra labels and fields."""
    out = row(number)
    out['body'] = out['body'].replace('src/foo.sh', 'src/file_%d.sh' % number)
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
        self.assertIsNone(self.low(ready(12)))
        self.assertIsNone(self.low(ready(13)))

    def test_supply_under_the_floor_alerts(self):
        self.assertEqual(self.low(ready(11)), 11)
        self.assertEqual(self.low([]), 0)

    def test_the_line_names_the_count_the_floor_and_the_rule(self):
        line = lines(scan(ready(2)), 'backlog_floor_low')[0]
        self.assertIn('ready_supply=2 floor=12', line)
        self.assertIn('Backlog supply floor', line)

    def test_supply_is_the_total_across_repos(self):
        self.assertIsNone(self.low({REPO: ready(6), OTHER: ready(6, first=11)}))
        self.assertEqual(self.low({REPO: ready(6), OTHER: ready(5, first=11)}), 11)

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
        rows = [issue(n, body='Blocked by #99\n' + issue(n)['body']) for n in range(1, 13)]
        self.assertEqual(self.low(rows, issue_state=lambda _r, _n: 'OPEN'), 0)
        self.assertIsNone(self.low(rows, issue_state=lambda _r, _n: 'CLOSED'))

    def test_a_native_blocker_link_does_not_count(self):
        link = {'nodes': [{'number': 99, 'state': 'OPEN'}]}
        self.assertEqual(self.low(ready(11) + [issue(12, blockedBy=link)]), 11)

    def test_an_unreadable_list_is_no_alert(self):
        result = scan({REPO: ready(1), OTHER: None})
        self.assertEqual(lines(result, 'backlog_floor_low'), [])
        self.assertIn('ready_supply_partial=1', result[1])
        self.assertIn('issue_scan_list_failed_repo=%s' % OTHER, result[1])
        self.assertTrue(any('supply_degraded' in str(n) for n in result[0]), result[0])

    def test_open_pr_and_live_claimed_overlap_reduce_ready_supply_below_floor(self):
        prs = [{'number': 501, 'state': 'OPEN', 'isDraft': False, 'headRefOid': '1' * 40,
                'headRefName': 'dev/501', 'body': '', 'files': [{'path': 'src/file_1.sh'}], 'comments': [], 'statusCheckRollup': []}]
        claimed = [issue(99, fw.ISSUE_CLAIM_LABEL, body='## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/file_2.sh\n')]
        live_worker = triage.TriageWorker.live(None, 1, title='#99|fullstack-dev')[0]
        config = scan_config('/work/app')
        config['work_order'] = {}
        config['host_caps'] = {'local': 4}
        config['issue_scan'].update({'repos': [REPO], 'pr_repos': [REPO], 'repo_roots': {REPO: '/work/app'}})
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.begin_pass_counts()
            result = fw.issue_scan_pass(
                config, {'issue_scan_backlog_sweep_at': NOW}, NOW, [live_worker],
                pr_fetch=lambda _r: prs, list_issues=lambda _r: ready(12), list_claimed=lambda _r: claimed,
                issue_state=lambda _r, _n: 'CLOSED', gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0}, start_worker=lambda _c: 0,
                act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'repo-id', pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )
        self.assertIn('backlog_floor_low=10', result[1])

    def test_stale_claim_does_not_hold_issue_but_unreadable_workers_fails_closed(self):
        stale_claim = issue(99, fw.ISSUE_CLAIM_LABEL, body='## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/file_2.sh\n')
        cand = issue(2)
        # Readable empty worker list and no open PR: stale claim does NOT block.
        self.assertIsNone(fw.cross_pass_overlap_blocker(REPO, cand, claimed_issues=[stale_claim], pr_rows=[], workers=[]))
        # Claim backed by an open PR DOES block even with no live worker.
        backing_pr = [{'number': 502, 'state': 'OPEN', 'body': 'Closes #99', 'headRefName': 'dev/99', 'files': []}]
        self.assertEqual(fw.cross_pass_overlap_blocker(REPO, cand, claimed_issues=[stale_claim], pr_rows=backing_pr, workers=[]), 99)
        # Claim backed by a live worker DOES block.
        live_worker = triage.TriageWorker.live(None, 1, title='#99|fullstack-dev')[0]
        self.assertEqual(fw.cross_pass_overlap_blocker(REPO, cand, claimed_issues=[stale_claim], pr_rows=[], workers=[live_worker]), 99)
        # Failure path: unreadable worker list (workers=None or inventory_ok=False) fails closed and holds the issue.
        self.assertEqual(fw.cross_pass_overlap_blocker(REPO, cand, claimed_issues=[stale_claim], pr_rows=[], workers=None), 99)
        self.assertEqual(
            fw.cross_pass_overlap_blocker(REPO, cand, claimed_issues=[stale_claim], pr_rows=[], workers=[], inventory_ok=False),
            99,
        )

    def test_shared_changelog_path_does_not_collapse_ready_supply(self):
        rows = [issue(n, body='## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/file_%d.sh\n- changelog.d/\n' % n)
                for n in range(1, 13)]
        self.assertIsNone(self.low(rows))

    def test_a_list_cut_off_by_the_deadline_is_no_alert(self):
        with patch.object(fw, 'pass_deadline_reached', return_value=True):
            self.assertIsNone(self.low(ready(1)))

    def test_the_floor_is_configurable_via_ready_floor_and_min_active_defaults_to_it(self):
        self.assertIsNone(self.low(ready(2), order={'ready_floor': 2}))
        self.assertEqual(self.low(ready(6), order={'ready_floor': 7}), 6)
        self.assertIsNone(self.low([], order={'ready_floor': 0}))
        self.assertIsNone(self.low([], order=False))
        # Empty work_order -> ready_floor=12, min_active=12, refill target=24.
        self.assertEqual(fw.ready_floor({'work_order': {}}), 12)
        self.assertEqual(fw.work_order_limits({'work_order': {}})[0], 12)
        self.assertEqual(fw.backlog_refill_target({'work_order': {}}), 24)
        # min_active defaults to ready_floor; refill target is ready_floor + min_active.
        self.assertEqual(fw.work_order_limits({'work_order': {'ready_floor': 8}})[0], 8)
        self.assertEqual(fw.backlog_refill_target({'work_order': {'ready_floor': 8}}), 16)
        self.assertEqual(fw.backlog_refill_target({'work_order': {'ready_floor': 8, 'min_active': 6}}), 14)

    def test_legacy_backlog_floor_and_refill_target_warn_once_and_are_ignored(self):
        fw._WORK_ORDER_WARNED.clear()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(fw.ready_floor({'work_order': {'backlog_floor': 15}}), 12)
            self.assertEqual(fw.ready_floor({'work_order': {'backlog_floor': 15}}), 12)
        warn_lines = [line for line in err.getvalue().splitlines() if 'ready_floor' in line]
        self.assertEqual(len(warn_lines), 1, err.getvalue())

        fw._WORK_ORDER_WARNED.clear()
        err2 = io.StringIO()
        with contextlib.redirect_stderr(err2):
            self.assertEqual(fw.backlog_refill_target({'issue_scan': {'backlog_refill_target': 40}}), 24)
            self.assertEqual(fw.backlog_refill_target({'issue_scan': {'backlog_refill_target': 40}}), 24)
        warn_lines2 = [line for line in err2.getvalue().splitlines() if 'ready_floor' in line]
        self.assertEqual(len(warn_lines2), 1, err2.getvalue())

    def test_a_bad_floor_keeps_the_default(self):
        for bad in (-1, True, '3', None):
            with self.subTest(bad=bad), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(fw.ready_floor({'work_order': {'ready_floor': bad}}), 12)
        self.assertEqual(fw.ready_floor({}), 12)

    def test_the_scripts_share_one_default(self):  # #2943, #3340
        scripts = Path(__file__).parent.parent
        sla = re.search(r'^DEFAULT_FLOOR = (\d+)$', (scripts / 'check-pipeline-sla.py').read_text(encoding='utf-8'), re.M)
        shell = re.search(r'raw_floor >= 0 else (\d+)$', (scripts / 'check-backlog-floor.sh').read_text(encoding='utf-8'), re.M)
        brief = re.search(r'^READY_FLOOR = (\d+)$', (scripts / 'self-regression-daily-brief.py').read_text(encoding='utf-8'), re.M)
        self.assertEqual(
            (int(sla.group(1)), int(shell.group(1)), int(brief.group(1))),
            (fw.READY_FLOOR, fw.READY_FLOOR, fw.READY_FLOOR),
        )
        self.assertEqual(fw.READY_FLOOR, 12)


def flag(command, name):
    return command[command.index(name) + 1]


class Refill(unittest.TestCase):
    """#2943: supply under the floor starts one architect-pm after the pass's issue starts, on any host with a seat."""
    CAPS = {'local': 4, 'host-b': 6, 'host-c': 6}

    def setUp(self):
        fw.end_pass_clock()
        self.state = {}

    def run_pass(self, issues, order=None, workers=(), occupied=None, refused=(), caps=None, rc=0, now=NOW, gate=None, lookup=None):
        """(start commands, log bits) of one pass. `refused` hosts admit nothing; rc is the refill's exit code."""
        lists = issues if isinstance(issues, dict) else {REPO: issues}
        config = scan_config('/work/app')
        config.update({'work_order': {} if order is None else order, 'host_caps': caps or self.CAPS})
        config['issue_scan'].update({'repos': list(lists), 'pr_repos': list(lists), 'repo_roots': {r: '/work/app' for r in lists}})
        starts = []

        def start(command):
            starts.append(command)
            return rc if '#0|architect-pm' in command else 0

        def admit(host, *_a):
            return {'admitted': host not in refused, 'reason': 'load', 'occupied': (occupied or {}).get(host, 0)}

        with patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'admit', side_effect=admit):
            fw.begin_pass_counts()
            _, log = fw.issue_scan_pass(
                config, self.state, now, list(workers), pr_fetch=lambda _r: [], list_issues=lambda r: lists[r],
                issue_state=lambda _r, _n: 'CLOSED', gate_check=gate or (lambda _c: True), start_worker=start,
                act=lambda _c: 0, repo_id_lookup=lookup or (lambda _h, _r: 'repo-id'), admit_fn=admit,
                pick_fn=triage.pick, list_backlog=lambda _r: 0)
        return starts, log

    def refills(self, starts):
        return [c for c in starts if flag(c, '--name') == 'backlog-architect-pm']

    def test_supply_eleven_refills_last_with_issues_left_over_and_twelve_does_not(self):
        for refused in ((), ('local',)):
            with self.subTest(refused=refused):
                self.state = {}
                starts, log = self.run_pass(ready(11), refused=refused)
                self.assertIn('backlog_floor_low=11', log)
                self.assertEqual(len(starts), 11, log)  # 10 issues (the per pass limit) plus 1 refill
                self.assertEqual(len(self.refills(starts)), 1, starts)
                self.state = {}
                starts, log = self.run_pass(ready(12), refused=refused)
                self.assertEqual((self.refills(starts), [b for b in log if 'floor_low' in b]), ([], []))

    def test_no_ready_issue_and_a_refused_local_host_refills_on_a_remote_one(self):
        starts, _log = self.run_pass([], refused=('local', 'host-b'))
        self.assertEqual(len(starts), 1)
        self.assertEqual((flag(starts[0], '--on'), flag(starts[0], '--repo')), ('host-c', 'id:repo-id'))

    def test_a_host_without_the_repo_is_passed_over(self):
        starts, _log = self.run_pass([], refused=('local',), lookup=lambda h, _r: 'id-c' if h == 'host-c' else None)
        self.assertEqual((flag(starts[0], '--on'), flag(starts[0], '--repo')), ('host-c', 'id:id-c'))

    def test_a_free_local_seat_is_used_first(self):
        starts, _log = self.run_pass([])
        self.assertEqual(len(starts), 1)
        self.assertNotIn('--on', starts[0])

    def test_ready_issues_take_the_last_seats_and_the_interval_does_not_begin(self):
        full = {'local': 4, 'host-b': 6, 'host-c': 4}  # two seats left in the fleet
        starts, log = self.run_pass(ready(2), occupied=full)
        self.assertEqual((len(starts), self.refills(starts)), (2, []), log)
        self.assertNotIn('issue_scan_backlog_sweep_repo_at', self.state)
        self.state = {}
        self.assertEqual(len(self.refills(self.run_pass(ready(1), occupied=full)[0])), 1)

    def test_the_fleet_ceilings_hold_the_refill(self):
        live = triage.TriageWorker.live(None, 2, title='#99|fullstack-dev')
        for order in ({'max_workers': 3}, {'target_workers': 3}):
            with self.subTest(order=order):
                self.state = {}
                starts, log = self.run_pass(ready(1), order=order, workers=live)
                self.assertEqual((len(starts), self.refills(starts)), (1, []), log)
                self.assertNotIn('issue_scan_backlog_sweep_repo_at', self.state)

    def test_one_refill_in_ten_minutes_and_one_live_worker_per_repo(self):
        self.assertEqual(len(self.refills(self.run_pass(ready(1))[0])), 1)
        self.assertEqual(self.refills(self.run_pass(ready(1, first=50), now=NOW + 599)[0]), [])
        live = triage.TriageWorker.live(None, 1, title='#0|architect-pm')
        starts, log = self.run_pass(ready(1, first=60), now=NOW + 600, workers=live)
        self.assertEqual(self.refills(starts), [])
        self.assertIn('backlog_sweep_skip_live', log)
        self.assertEqual(len(self.refills(self.run_pass(ready(1, first=70), now=NOW + 600)[0])), 1)

    def test_two_repos_run_concurrent_live_refills_and_one_repo_never_runs_two(self):
        config = scan_config('/work/app')
        config.update({'work_order': {}, 'host_caps': self.CAPS})
        config['issue_scan'].update({
            'repos': [REPO, OTHER],
            'pr_repos': [REPO, OTHER],
            'repo_roots': {REPO: '/work/app', OTHER: '/work/other'},
        })
        triage_work = {
            REPO: {'1': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['needs-triage']}},
            OTHER: {
                '2': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['needs-triage']},
                '3': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['tracking']},
            },
        }
        starts = []

        def run_step(now_ts, workers, dispatch_id):
            step_starts = []
            with patch.object(fw, 'rpc', side_effect=fake_rpc), \
                    patch.object(fw, 'local_repo_selector', side_effect=lambda root: 'id:' + Path(root).name):
                fw.begin_pass_counts()
                _, log = fw.issue_scan_pass(
                    config, self.state, now_ts, list(workers),
                    pr_fetch=lambda _r: [], list_issues=lambda _r: [],
                    issue_state=lambda _r, _n: 'CLOSED', gate_check=lambda _c: True,
                    start_worker=lambda cmd: (step_starts.append(cmd), starts.append(cmd), fw.BabysitStartResult(0, '', dispatch_id))[2],
                    act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'id:' + _r.rsplit('/', 1)[-1],
                    admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                    pick_fn=triage.pick, list_needs_triage=lambda r: dict(triage_work[r]),
                )
            return step_starts, log

        # Pass 1: OTHER has more untriaged + unsliced work (2 vs 1), so OTHER refills first.
        s1, log1 = run_step(NOW, [], 'ctx_other')
        self.assertEqual(len(s1), 1, log1)
        self.assertEqual(flag(s1[0], '--repo'), 'id:other')

        # Pass 2 (300s later, while OTHER refill is STILL live!): REPO is due and starts concurrently!
        live_other = {
            'dispatchId': 'ctx_other', 'dispatchStatus': 'running', 'terminalState': 'active',
            '_task_title': '#0|architect-pm', '_repo': OTHER,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }
        s2, log2 = run_step(NOW + 300, [live_other], 'ctx_repo')
        self.assertEqual(len(s2), 1, log2)
        self.assertEqual(flag(s2[0], '--repo'), 'id:app')

        # Pass 3 (700s later, BOTH refills STILL live!): neither repo gets a second concurrent refill.
        live_repo = {
            'dispatchId': 'ctx_repo', 'dispatchStatus': 'running', 'terminalState': 'active',
            '_task_title': '#0|architect-pm', '_repo': REPO,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }
        s3, log3 = run_step(NOW + 700, [live_other, live_repo], 'ctx_dup')
        self.assertEqual(s3, [], log3)
        self.assertIn('backlog_sweep_skip_live', log3)

    def test_floor_zero_turns_the_refill_off(self):
        starts, log = self.run_pass([], order={'ready_floor': 0})
        self.assertEqual((starts, [b for b in log if 'floor_low' in b]), ([], []))

    def test_no_work_order_keeps_the_old_trigger(self):
        self.assertEqual(self.refills(self.run_pass(ready(1), order=False)[0]), [])
        self.assertEqual(len(self.refills(self.run_pass([], order=False)[0])), 1)
        self.state = {}
        self.assertEqual(self.run_pass([], order=False, occupied={'local': 4})[0], [])  # never on another host

    def test_an_unreadable_list_starts_no_refill_and_gives_no_number(self):
        for rows in ([], ready(1)):
            with self.subTest(rows=len(rows)):
                self.state = {}
                starts, log = self.run_pass({REPO: rows, OTHER: None})
                self.assertEqual((self.refills(starts), [b for b in log if 'floor_low' in b]), ([], []))
                self.assertIn('backlog_sweep_list_failed', log)

    def test_a_failed_start_is_tried_again_on_the_next_pass(self):
        starts, log = self.run_pass([], refused=('local',), rc=1)
        self.assertEqual(len(starts), 1)
        self.assertIn('backlog_sweep_fail=architect-pm', log)
        self.assertNotIn('issue_scan_backlog_sweep_at', self.state)
        self.assertEqual(len(self.run_pass([], refused=('local',), now=NOW + 300)[0]), 1)

    def test_a_usage_gate_that_closes_after_the_issue_starts_holds_the_refill(self):
        answers = iter([True])
        starts, log = self.run_pass(ready(1), gate=lambda _c: next(answers, False))
        self.assertEqual((len(starts), self.refills(starts)), (1, []))
        self.assertIn('backlog_sweep_gate', log)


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
