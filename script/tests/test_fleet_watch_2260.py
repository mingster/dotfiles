"""#2260: the issue scan records why it did not start each ready issue (state['issue_scan_skips']) and why a pass stopped
(state['issue_scan_stop']), for elon-tick to print. Nothing in fleet-watch reads either key."""
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import REPO, issue_row, scan_config  # noqa: E402

NOW = 1000
FULL = '## Acceptance\n- x\n\n## Out of scope\nnone\n\n## Allowed files\n- script/foo.sh\n\nGrill approved: fixture\n\n'


def row(number, body=None, labels=('ready-for-agent',), **extra):
    out = issue_row(number, '2026-01-02T00:00:00Z')
    out['labels'] = [{'name': name} for name in labels]
    if body is not None:
        out['body'] = body
    out.update(extra)
    return out


def scan(issues, state=None, start=0, prs=(), gate=lambda _c: True, issue_state=None, pick_fn=None, lint=None, fits=True,
         config=None, now=NOW, workers=(), **kwargs):
    """One real _issue_scan_pass. `lint` None runs the real brief-lint.sh."""
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state
    starts = []
    if issue_state is not None:
        kwargs['issue_state'] = issue_state
    if pick_fn is not None:
        kwargs['pick_fn'] = pick_fn
    patches = [patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'start_fits_pass', return_value=fits)]
    if lint is not None:
        patches.append(patch.object(fw, 'brief_lint_missing', return_value=lint))
    for p in patches:
        p.start()
    try:
        fw.begin_pass_counts()
        notices, bits = fw._issue_scan_pass(
            config or scan_config('/work/app'), state, now, list(workers),
            pr_fetch=lambda _r: None if prs is None else list(prs), list_issues=lambda _r: list(issues),
            list_claimed=lambda _r: [],
            gate_check=gate, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: starts.append(command) or start, act=lambda _c: 0,
            **kwargs,
        )
    finally:
        for p in patches:
            p.stop()
    return state, notices, bits, starts


def reason(state, number):
    entry = (state.get('issue_scan_skips') or {}).get(REPO, {}).get(str(number))
    return entry and entry['reason']


def stop(state):
    return (state.get('issue_scan_stop') or {}).get('reason')


class SkipReasons(unittest.TestCase):
    def test_brief_lint_names_the_missing_sections(self):
        state, _n, _b, starts = scan([row(1)], lint=['Allowed files', 'Grill approved'])
        # The body passes, so the failing start brief came from a comment (#2310 row 12).
        self.assertEqual(reason(state, 1), 'brief_lint: start brief missing Allowed files and Grill approved')
        self.assertEqual(state['issue_scan_skips'][REPO]['1']['at'], NOW)
        self.assertEqual(starts, [])

    def test_the_real_brief_lint_names_what_it_found_missing(self):
        # No mock: the brief has Acceptance but no Out of scope, and brief-lint.sh itself says so.
        state, _n, _b, starts = scan([row(2, body='## Acceptance\n- x\n')])
        self.assertEqual(reason(state, 2), 'brief_lint: missing Out of scope and Allowed files and Grill approved')
        self.assertEqual(starts, [])

    def test_the_real_brief_lint_passes_a_full_brief(self):
        state, _n, _b, starts = scan([row(3, body=FULL)])
        self.assertIsNone(reason(state, 3))
        self.assertEqual(len(starts), 1)

    def test_no_acceptance_anywhere(self):
        state, *_ = scan([row(4, body='just words')])
        self.assertEqual(reason(state, 4), 'brief_lint: missing Acceptance')

    def test_blocked_same_repo(self):
        state, *_ = scan([row(5, body='Blocked by #9\n' + FULL)], issue_state=lambda _r, _n: 'OPEN')
        self.assertEqual(reason(state, 5), 'blocked by #9')

    def test_blocked_cross_repo(self):
        state, *_ = scan([row(6, body=FULL + '\nBlocked by acme/web#5')], issue_state=lambda _r, _n: 'OPEN')
        self.assertEqual(reason(state, 6), 'blocked by acme/web#5')

    def test_native_blocked_by_link(self):
        blocked = {'nodes': [{'number': 7, 'state': 'OPEN'}]}
        state, *_ = scan([row(7, blockedBy=blocked)])
        self.assertEqual(reason(state, 7), 'blocked by #7')

    def test_blocker_unreadable(self):
        state, *_ = scan([row(8, body=FULL + '\nBlocked by acme/web#5')], issue_state=lambda _r, _n: None)
        self.assertEqual(reason(state, 8), 'blocker unreadable acme/web#5')

    def test_already_claimed(self):
        state = {'issue_scan_backlog_sweep_at': 1, 'issue_scan_pending': {REPO: [9]}}
        state, *_ = scan([row(9)], state=state)
        self.assertEqual(reason(state, 9), 'claimed')

    def test_open_pr(self):
        pr = {'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': 'c' * 40, 'headRefName': 'x',
              'body': 'Closes #10', 'comments': [], 'statusCheckRollup': [], 'labels': []}
        state, *_ = scan([row(10)], prs=[pr])
        self.assertEqual(reason(state, 10), 'open_pr')

    def test_restart_with_an_unreadable_pr_list(self):
        state = {'issue_scan_backlog_sweep_at': 1, 'issue_scan_started': {REPO: [11]}}
        state, _n, bits, _s = scan([row(11)], state=state, prs=None)
        self.assertEqual(reason(state, 11), 'pr_list_unreadable')

    def test_restart_inside_the_grace(self):
        state = {'issue_scan_backlog_sweep_at': 1, 'issue_scan_started': {REPO: [12]},
                 'issue_scan_started_at': {REPO: {'12': NOW - 5}}}
        state, *_ = scan([row(12)], state=state)
        self.assertEqual(reason(state, 12), 'starting')

    def test_parked_with_its_reason(self):
        state = {'issue_scan_backlog_sweep_at': 1,
                 'parked': {fw.park_id('issue', REPO, 13, '2026-01-02T00:00:00Z'): {'reason': 'consumer_fenced', 'config_mtime': 1}}}
        state, *_ = scan([row(13)], state=state)
        self.assertEqual(reason(state, 13), 'parked consumer_fenced')

    def test_parked_without_a_reason(self):
        state = {'issue_scan_backlog_sweep_at': 1,
                 'parked': {fw.park_id('issue', REPO, 14, '2026-01-02T00:00:00Z'): {'reason': '', 'config_mtime': 1}}}
        state, *_ = scan([row(14)], state=state)
        self.assertEqual(reason(state, 14), 'parked')

    def test_no_route(self):
        state, *_ = scan([row(15, labels=('ready-for-agent', 'role:qa'))], pick_fn=lambda *_a, **_k: {'selected': []})
        self.assertEqual(reason(state, 15), 'no_route qa-sdet')

    def test_no_checkout(self):
        with patch.object(fw, 'build_issue_start_command', return_value=None):
            state, _n, bits, starts = scan([row(16)])
        self.assertEqual(reason(state, 16), 'no_checkout')
        self.assertEqual(starts, [])

    def test_live_title(self):
        with patch.object(fw, 'live_start_title', return_value=True):
            state, *_ = scan([row(17)])
        self.assertEqual(reason(state, 17), 'live_title')

    def test_usage_gate_after_a_start_covers_this_and_every_later_issue(self):
        calls = []

        def gate(_c):
            calls.append(1)
            if len(calls) == 1:
                return True
            fw.USAGE_GATE_REFUSALS.append({'provider': 'claude', 'verdict': 'blocked', 'reason': 'weekly limit'})
            return False
        state, _n, _b, starts = scan([row(18), row(19), row(20)], gate=gate)
        self.assertEqual(len(starts), 1)
        self.assertIsNone(reason(state, 18))
        self.assertEqual(reason(state, 19), 'usage_gate: weekly limit')
        self.assertEqual(reason(state, 20), 'usage_gate: weekly limit')

    def test_start_budget(self):
        state, _n, bits, _s = scan([row(21)], fits=False)
        self.assertEqual(reason(state, 21), 'start_budget')
        self.assertIn('issue_start_budget=21', bits)

    def test_guard_refusal_goes_through_the_defer_mirror(self):
        state, *_ = scan([row(22)], start=fw.BabysitStartResult(
            1, 'worker-startup: refused: o/r#22 already delivered by merged PR #10 close the issue or pass --allow-delivered REASON'))
        self.assertEqual(reason(state, 22), 'delivered by merged PR #10')

    def test_host_cap_goes_through_the_defer_mirror(self):
        config = scan_config('/work/app')
        config['host_caps'] = {'local': 0}
        state, *_ = scan([row(23)], config=config)
        self.assertEqual(reason(state, 23), 'host_cap')

    def test_max_workers_goes_through_the_defer_mirror(self):
        with patch.object(fw, 'at_max_workers', return_value=True):
            state, *_ = scan([row(24)])
        self.assertEqual(reason(state, 24), fw.MAX_WORKERS_REASON)

    def test_a_hold_label_records_nothing(self):
        state, *_ = scan([row(25, labels=('ready-for-agent', 'blocked'))])
        self.assertIsNone(reason(state, 25))

    def test_an_issue_without_ready_for_agent_records_nothing(self):
        state, *_ = scan([row(26, labels=('bug',), body='nothing')])
        self.assertIsNone(reason(state, 26))

    def test_a_started_issue_clears_its_entry(self):
        state = {'issue_scan_backlog_sweep_at': 1,
                 'issue_scan_skips': {REPO: {'27': {'reason': 'start_budget', 'at': NOW - 5}}}}
        state, _n, _b, starts = scan([row(27, body=FULL)], state=state)
        self.assertEqual(len(starts), 1)
        self.assertIsNone(reason(state, 27))

    def test_old_entries_of_the_repo_are_pruned_on_write(self):
        state = {'issue_scan_backlog_sweep_at': 1,
                 'issue_scan_skips': {REPO: {'90': {'reason': 'old', 'at': NOW - fw.ISSUE_DEFER_GAP_SECONDS - 1}}}}
        state, *_ = scan([row(28, body='words')], state=state)
        self.assertIsNone(reason(state, 90))
        self.assertEqual(reason(state, 28), 'brief_lint: missing Acceptance')

    def test_the_reason_is_one_clean_line_of_at_most_80_characters(self):
        state = {}
        fw.note_issue_skip(state, NOW, REPO, 1, 'a, b;\n  c ' + 'x' * 200)
        text = state['issue_scan_skips'][REPO]['1']['reason']
        self.assertTrue(text.startswith('a b c x'))
        self.assertEqual(len(text), 80)


class PassStops(unittest.TestCase):
    def test_issue_scan_off(self):
        config = scan_config('/work/app')
        config['issue_scan']['enabled'] = False
        state, *_ = scan([row(1)], config=config)
        self.assertEqual(stop(state), 'issue_scan_off')
        self.assertEqual(state['issue_scan_stop']['at'], NOW)

    def test_inventory_failed(self):
        state, *_ = scan([row(1)], inventory_ok=False)
        self.assertEqual(stop(state), 'inventory_failed')

    def test_usage_gate_before_any_start(self):
        def gate(_c):
            fw.USAGE_GATE_REFUSALS.append({'provider': 'claude', 'verdict': 'blocked', 'reason': 'weekly limit'})
            return False
        state, _n, _b, starts = scan([row(1)], gate=gate)
        self.assertEqual(stop(state), 'usage_gate: weekly limit')
        self.assertEqual(starts, [])

    def test_deadline_before_the_listing(self):
        with patch.object(fw, 'pass_deadline_reached', return_value=True):
            state, _n, bits, starts = scan([row(1)])
        self.assertEqual(stop(state), 'deadline')
        self.assertEqual(starts, [])

    def test_deadline_in_the_start_loop(self):
        listed = []

        def issues(_r):
            listed.append(1)
            return [row(1, body=FULL)]
        flag = patch.object(fw, 'pass_deadline_reached', side_effect=lambda: bool(listed))
        state = {'issue_scan_backlog_sweep_at': 1}
        with patch.object(fw, 'rpc', side_effect=fake_rpc), flag:
            fw.begin_pass_counts()
            _n, bits = fw._issue_scan_pass(
                scan_config('/work/app'), state, NOW, [], pr_fetch=lambda _r: [], list_issues=issues,
                list_claimed=lambda _r: [], gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0}, start_worker=lambda _c: 0, act=lambda _c: 0)
        self.assertEqual(stop(state), 'deadline')
        self.assertIn('issue_scan_deadline', bits)

    def test_a_later_pass_clears_an_old_stop(self):
        state = {'issue_scan_backlog_sweep_at': 1, 'issue_scan_stop': {'reason': 'inventory_failed', 'at': NOW - 5}}
        state, *_ = scan([row(1, body=FULL)], state=state)
        self.assertNotIn('issue_scan_stop', state)


class Escalation(unittest.TestCase):
    def test_skips_do_not_reset_the_three_pass_escalation(self):
        # delivered on passes 1, 3 and 5 and a start_budget skip on passes 2 and 4, all inside 1800 s: the Urgent notice
        # still comes on pass 5, as on main.
        delivered = fw.BabysitStartResult(
            1, 'worker-startup: refused: o/r#7 already delivered by merged PR #10 close the issue or pass --allow-delivered REASON')
        state = {'issue_scan_backlog_sweep_at': 1}
        urgent = []
        for n in range(1, 6):
            budget_pass = n in (2, 4)
            state, notices, *_ = scan([row(7, body=FULL)], state=state, now=NOW + n, fits=not budget_pass,
                                      start=0 if budget_pass else delivered)
            urgent.append([x for x in notices if isinstance(x, fw.Urgent) and 'deferred' in str(x)])
        self.assertEqual([bool(u) for u in urgent], [False, False, False, False, True])
        self.assertEqual(state['issue_scan_deferred'][REPO]['7']['passes'], 3)


if __name__ == '__main__':
    unittest.main()
