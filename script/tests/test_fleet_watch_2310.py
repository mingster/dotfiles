"""#2310: a ready issue that fails brief-lint is commented at once (once per body change) and queued for an architect-pm fix.
The scan removes no label at ready time."""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2310', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import REPO, scan_config  # noqa: E402
from test_fleet_watch_2260 import FULL, row  # noqa: E402


def scan(issues, state, acts, lint=None, start=0):
    patches = [patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'start_fits_pass', return_value=True)]
    if lint is not None:
        patches.append(patch.object(fw, 'brief_lint_missing', return_value=lint))
    for p in patches:
        p.start()
    try:
        fw.begin_pass_counts()
        return fw._issue_scan_pass(
            scan_config('/work/app'), state, 1000, [],
            pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues), list_claimed=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda _command: start, act=lambda cmd: acts.append(cmd) or 0,
        )
    finally:
        for p in patches:
            p.stop()


def comments(acts):
    return [c for c in acts if c[:3] == ['gh', 'issue', 'comment']]


def fresh_state():
    return {'issue_scan_backlog_sweep_at': 1}


class ReadyTimeLint(unittest.TestCase):
    def test_missing_acceptance_is_commented_and_queued(self):
        state, acts = fresh_state(), []
        scan([row(1, body='just words')], state, acts)
        posted = comments(acts)
        self.assertEqual(len(posted), 1)
        self.assertIn('brief-lint: missing Acceptance', posted[0][-1])
        self.assertEqual(state['issue_scan_lint_fix'][REPO]['1']['missing'][0], 'Acceptance')
        self.assertEqual([c for c in acts if '--remove-label' in c], [])

    def test_one_comment_per_body_change(self):
        state, acts = fresh_state(), []
        scan([row(1, body='just words')], state, acts)
        scan([row(1, body='just words')], state, acts)
        self.assertEqual(len(comments(acts)), 1)
        scan([row(1, body='other words')], state, acts)
        self.assertEqual(len(comments(acts)), 2)

    def test_a_blocked_ready_issue_is_linted_too(self):
        state, acts = fresh_state(), []
        blocked = {'nodes': [{'number': 9, 'state': 'OPEN'}]}
        scan([row(2, body='just words', blockedBy=blocked)], state, acts)
        self.assertEqual(len(comments(acts)), 1)

    def test_a_hold_label_is_not_linted(self):
        state, acts = fresh_state(), []
        scan([row(3, body='just words', labels=('ready-for-agent', 'needs-triage'))], state, acts)
        self.assertEqual(acts, [])

    def test_a_full_brief_posts_nothing_and_clears_the_queue(self):
        state, acts = fresh_state(), []
        state['issue_scan_lint_fix'] = {REPO: {'4': {'missing': ['Acceptance'], 'body': 'old', 'at': 1}}}
        scan([row(4, body=FULL)], state, acts)
        self.assertEqual(comments(acts), [])
        self.assertNotIn('4', state['issue_scan_lint_fix'][REPO])

    def test_existing_comment_is_not_repeated(self):
        state, acts = fresh_state(), []
        said = {'body': 'brief-lint: Acceptance\nbrief-lint: missing Acceptance'}
        scan([row(5, body='just words', comments=[said])], state, acts, lint=['Acceptance'])
        self.assertEqual(comments(acts), [])
        self.assertIn('5', state['issue_scan_lint_fix'][REPO])

    def test_a_failed_comment_is_retried_next_pass(self):
        state, calls = fresh_state(), []
        issue = row(7, body='just words')
        fw.ready_time_lint(state, 1000, REPO, issue, lambda c: calls.append(c) or 1)
        fw.ready_time_lint(state, 1000, REPO, issue, lambda c: calls.append(c) or 0)
        fw.ready_time_lint(state, 1000, REPO, issue, lambda c: calls.append(c) or 0)
        self.assertEqual(len(comments(calls)), 2)

    def test_a_failed_comment_queues_nothing_until_it_lands(self):
        state, calls = fresh_state(), []
        issue = row(8, body='just words')
        fw.ready_time_lint(state, 1000, REPO, issue, lambda c: calls.append(c) or 1)
        self.assertNotIn('8', state.get('issue_scan_lint_fix', {}).get(REPO, {}))
        fw.ready_time_lint(state, 1000, REPO, issue, lambda c: calls.append(c) or 0)
        self.assertIn('8', state['issue_scan_lint_fix'][REPO])

    def test_a_passing_comment_does_not_hide_a_failing_body(self):
        state, calls = fresh_state(), []
        issue = row(9, body='just words', comments=[{'body': FULL}])
        fw.ready_time_lint(state, 1000, REPO, issue, lambda c: calls.append(c) or 0)
        self.assertEqual(len(comments(calls)), 1)
        self.assertEqual(state['issue_scan_lint_fix'][REPO]['9']['raw'], fw.issue_raw_hash(issue))

    def test_a_start_from_a_comment_brief_keeps_the_queued_body_fix(self):
        state, acts = fresh_state(), []
        scan([row(11, body='just words', comments=[{'body': FULL}])], state, acts)
        self.assertIn('11', state['issue_scan_lint_fix'][REPO])

    def test_a_lint_tool_failure_is_not_reported_as_a_missing_part(self):
        state, calls = fresh_state(), []
        with patch.object(fw, 'brief_lint_missing', return_value=['brief-lint failed']):
            fw.ready_time_lint(state, 1000, REPO, row(10, body='x'), lambda c: calls.append(c) or 0)
        self.assertEqual(calls, [])
        self.assertNotIn('10', state.get('issue_scan_lint_seen', {}).get(REPO, {}))

    def test_start_time_failure_is_queued_for_the_fix(self):
        state, acts = fresh_state(), []
        scan([row(6, body=FULL)], state, acts, lint=['Allowed files'])
        self.assertEqual(state['issue_scan_lint_fix'][REPO]['6']['missing'], ['Allowed files'])


if __name__ == '__main__':
    unittest.main()
