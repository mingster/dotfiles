"""#2260: the issue scan records why it did not start each ready issue, in state['issue_scan_deferred'], for elon-tick to print."""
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


def row(number, body=None, labels=('ready-for-agent',), **extra):
    out = issue_row(number, '2026-01-02T00:00:00Z')
    out['labels'] = [{'name': name} for name in labels]
    if body is not None:
        out['body'] = body
    out.update(extra)
    return out


def scan(issues, state=None, start=0, prs=(), gate=lambda _c: True, issue_state=None, pick_fn=None, lint=None, fits=True):
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state
    starts = []
    kwargs = {} if issue_state is None else {'issue_state': issue_state}
    if pick_fn is not None:
        kwargs['pick_fn'] = pick_fn
    patches = [patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'start_fits_pass', return_value=fits)]
    if lint is not None:
        patches.append(patch.object(fw, 'brief_lint_missing', return_value=lint))
    for p in patches:
        p.start()
    try:
        fw.begin_pass_counts()
        notices, bits = fw.issue_scan_pass(
            scan_config('/work/app'), state, NOW, [],
            pr_fetch=lambda _r: list(prs), list_issues=lambda _r: list(issues), list_claimed=lambda _r: [],
            gate_check=gate, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: starts.append(command) or start, act=lambda _c: 0,
            **kwargs,
        )
    finally:
        for p in patches:
            p.stop()
    return state, notices, bits, starts


def reason(state, number):
    entry = (state.get('issue_scan_deferred') or {}).get(REPO, {}).get(str(number))
    return entry and entry['reason']


class RecordedReasons(unittest.TestCase):
    def test_brief_lint_names_the_missing_sections(self):
        state, _n, _b, starts = scan([row(1)], lint=['Allowed files', 'Grill approved'])
        self.assertEqual(reason(state, 1), 'brief_lint: missing Allowed files and Grill approved')
        self.assertEqual(state['issue_scan_deferred'][REPO]['1']['at'], NOW)
        self.assertEqual(starts, [])

    def test_no_acceptance_anywhere(self):
        state, *_ = scan([row(2, body='just words')])
        self.assertEqual(reason(state, 2), 'brief_lint: missing Acceptance')

    def test_blocked_same_repo(self):
        state, *_ = scan([row(3, body='Blocked by #9\n## Acceptance\n- x')], issue_state=lambda _r, _n: 'OPEN')
        self.assertEqual(reason(state, 3), 'blocked by #9')

    def test_blocked_cross_repo_is_not_a_host_cap(self):
        state, *_ = scan([row(4, body='## Acceptance\n- x\n\nBlocked by acme/web#5')], issue_state=lambda _r, _n: 'OPEN')
        self.assertEqual(reason(state, 4), 'blocked by acme/web#5')

    def test_native_blocked_by_link(self):
        blocked = {'nodes': [{'number': 7, 'state': 'OPEN'}]}
        state, *_ = scan([row(5, blockedBy=blocked)])
        self.assertEqual(reason(state, 5), 'blocked by #7')

    def test_blocker_unreadable(self):
        state, *_ = scan([row(6, body='Blocked by acme/web#5\n## Acceptance\n- x')], issue_state=lambda _r, _n: None)
        self.assertEqual(reason(state, 6), 'blocker unreadable acme/web#5')

    def test_guard_refusal_keeps_its_token(self):
        state, *_ = scan([row(7)], start=fw.BabysitStartResult(
            1, 'worker-startup: refused: o/r#7 already delivered by merged PR #10 close the issue or pass --allow-delivered REASON'))
        self.assertEqual(reason(state, 7), 'delivered by merged PR #10')

    def test_host_cap(self):
        config = scan_config('/work/app')
        config['host_caps'] = {'local': 0}
        state = {'issue_scan_backlog_sweep_at': 1}
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.issue_scan_pass(config, state, NOW, [], pr_fetch=lambda _r: [], list_issues=lambda _r: [row(8)],
                               list_claimed=lambda _r: [], gate_check=lambda _c: True,
                               admit_fn=lambda *_a: {'admitted': True, 'occupied': 0}, start_worker=lambda _c: 0, act=lambda _c: 0)
        self.assertEqual(reason(state, 8), 'host_cap')

    def test_usage_gate_stop_after_a_start(self):
        calls = []

        def gate(_c):
            calls.append(1)
            if len(calls) == 1:
                return True
            fw.USAGE_GATE_REFUSALS.append({'provider': 'claude', 'verdict': 'blocked', 'reason': 'weekly limit'})
            return False
        state, _n, _b, starts = scan([row(9), row(10)], gate=gate)
        self.assertEqual(len(starts), 1)
        self.assertTrue(reason(state, 10).startswith('usage_gate:'), reason(state, 10))

    def test_parked(self):
        state = {'issue_scan_backlog_sweep_at': 1,
                 'parked': {fw.park_id('issue', REPO, 11, '2026-01-02T00:00:00Z'): {'reason': 'consumer_fenced', 'config_mtime': 1}}}
        state, *_ = scan([row(11)], state=state)
        self.assertEqual(reason(state, 11), 'parked consumer_fenced')

    def test_no_route(self):
        state, *_ = scan([row(12, labels=('ready-for-agent', 'role:qa'))], pick_fn=lambda *_a, **_k: {'selected': []})
        self.assertEqual(reason(state, 12), 'no_route qa-sdet')

    def test_start_budget(self):
        state, _n, bits, _s = scan([row(13)], fits=False)
        self.assertEqual(reason(state, 13), 'start_budget')
        self.assertIn('issue_start_budget=13', bits)

    def test_already_claimed(self):
        state = {'issue_scan_backlog_sweep_at': 1, 'issue_scan_pending': {REPO: [14]}}
        state, *_ = scan([row(14)], state=state)
        self.assertEqual(reason(state, 14), 'claimed')

    def test_open_pr(self):
        pr = {'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': 'c' * 40, 'headRefName': 'x',
              'body': 'Closes #15', 'comments': [], 'statusCheckRollup': [], 'labels': []}
        state, *_ = scan([row(15)], prs=[pr])
        self.assertEqual(reason(state, 15), 'open_pr')

    def test_hold_label_records_nothing(self):
        state, *_ = scan([row(16, labels=('ready-for-agent', 'blocked'))])
        self.assertIsNone(reason(state, 16))

    def test_a_started_issue_clears_its_entry(self):
        state = {'issue_scan_backlog_sweep_at': 1,
                 'issue_scan_deferred': {REPO: {'17': {'reason': 'host_cap', 'passes': 1, 'at': NOW - 5}}}}
        state, _n, _b, starts = scan([row(17)], state=state)
        self.assertEqual(len(starts), 1)
        self.assertIsNone(reason(state, 17))

    def test_held_reasons_never_escalate_or_hold_dotfiles(self):
        state = {'issue_scan_backlog_sweep_at': 1}
        for _ in range(4):
            state, notices, *_ = scan([row(18, body='Blocked by #9\n## Acceptance\n- x')], state=state, issue_state=lambda _r, _n: 'OPEN')
        self.assertFalse([n for n in notices if 'deferred' in str(n)])
        self.assertNotIn('dotfiles_deferred', state)


if __name__ == '__main__':
    unittest.main()
