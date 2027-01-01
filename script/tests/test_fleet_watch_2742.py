"""#2742: wake existing builder dispatch on rework, auto-unpark transient overlaps, and skip status:進行中 issues."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: E402, F401

spec = importlib.util.spec_from_file_location('fleet_watch_2742', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import REPO, HEAD, HEAD_B, failing_review_pr, issue_row, scan_config  # noqa: E402

REVIEW_FAIL = {'body': 'Review: FAIL head=%s\nmissing empty-case test' % HEAD, 'createdAt': '2026-12-20T09:00:00Z'}
BODY_GATE_COMMENT = {
    'body': 'pr-body-gate: PR body needs ## Self-check with a command and its output',
    'createdAt': '2026-12-20T09:05:00Z',
}
VALID_PR_BODY = (
    'Summary\n\nCloses #14181\n\nBuilder: agent=claude model=sonnet\n\n'
    '## Self-check\n```sh\npytest\n```\nOK\n'
)


def builder(dispatch='ctx_b1', **extra):
    row = {
        'dispatchId': dispatch,
        'terminal': 'term_b1',
        'prNumber': 9,
        'role': 'fullstack-dev',
        'workerState': 'running',
        '_repo': REPO,
    }
    row.update(extra)
    return row


def make_rpc(sent, fail=False):
    def _rpc(*args):
        if args[:2] == ('repo', 'list'):
            return fake_rpc(*args)
        if args[:2] == ('orchestration', 'send'):
            if fail:
                raise fw.OrcaReadError('dispatch unreachable')
            sent.append(args)
            return {'ok': True}
        return fake_rpc(*args)
    return _rpc


def run_scan(root, prs=(), issues=(), workers=(), state=None, sent=None, send_fail=False, start_result=0,
             notify=None, act_log=None):
    starts = []
    sent = [] if sent is None else sent
    state = {'issue_scan_backlog_sweep_at': 1} if state is None else state
    with patch.object(fw, 'rpc', side_effect=make_rpc(sent, fail=send_fail)):
        notices, bits = fw.issue_scan_pass(
            scan_config(root), state, 100, list(workers),
            pr_fetch=lambda _r: list(prs),
            list_issues=lambda _r: list(issues),
            gate_check=lambda _c: True,
            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: starts.append(cmd) or start_result,
            start_detached=lambda *_a, **_k: 0,
            checks_lock_live=lambda _root: False,
            notify_worker=notify,
            act=(lambda cmd: act_log.append(cmd) or 0) if act_log is not None else (lambda _c: 0),
        )
    return starts, sent, notices, bits, state


def checks_fail_pr(number=9, head=HEAD, body='', branch='feature/x', comments=None):
    pr = failing_review_pr(number, head)
    pr['body'] = body
    pr['headRefName'] = branch
    if comments is not None:
        pr['comments'] = list(comments)
    return pr


class WakeExistingDispatch(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_checks_fail_wakes_live_builder_dispatch_without_spawning(self):
        with tempfile.TemporaryDirectory() as root:
            state = {'issue_scan_backlog_sweep_at': 1}
            starts, sent, _n, bits, state = run_scan(root, prs=[checks_fail_pr()], workers=[builder()], state=state)
            self.assertEqual(starts, [])
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0][sent[0].index('--to') + 1], 'dispatch:ctx_b1')
            self.assertEqual(sent[0][sent[0].index('--from') + 1], 'term_coord')
            self.assertIn('Checks: FAIL', sent[0][sent[0].index('--body') + 1])
            self.assertIn('rework_wake_dispatch=9:ctx_b1', bits)
            # Same head does not wake again.
            starts2, sent2, _n2, _b2, _s2 = run_scan(root, prs=[checks_fail_pr()], workers=[builder()], state=state)
            self.assertEqual((starts2, sent2), ([], []))
            # New failing head wakes the dispatch again.
            _s3, sent3, _n3, _b3, _s3t = run_scan(root, prs=[checks_fail_pr(head=HEAD_B)], workers=[builder()], state=state)
            self.assertEqual(len(sent3), 1)

    def test_checks_fail_wakes_reopenable_settled_builder_dispatch(self):
        settled = builder(dispatch='ctx_settled', workerState='succeeded', dispatchStatus='completed', terminal='')
        with tempfile.TemporaryDirectory() as root:
            starts, sent, _n, bits, _st = run_scan(root, prs=[checks_fail_pr()], workers=[settled])
            self.assertEqual(starts, [])
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0][sent[0].index('--to') + 1], 'dispatch:ctx_settled')
            self.assertIn('rework_wake_dispatch=9:ctx_settled', bits)

    def test_checks_fail_matches_builder_by_closing_issue_title(self):
        issue_builder = builder(dispatch='ctx_14181', prNumber=None, branch='', _task_title='#14181|fullstack-dev')
        pr = checks_fail_pr(number=15029, body='Fixes #14181\n')
        with tempfile.TemporaryDirectory() as root:
            starts, sent, _n, bits, _st = run_scan(root, prs=[pr], workers=[issue_builder])
            self.assertEqual(starts, [])
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0][sent[0].index('--to') + 1], 'dispatch:ctx_14181')
            self.assertIn('rework_wake_dispatch=15029:ctx_14181', bits)

    def test_released_builder_is_not_woken_and_spawns_rework(self):
        released = builder(dispatch='ctx_rel', released=True, terminalState='released')
        with tempfile.TemporaryDirectory() as root:
            starts, sent, _n, _b, _st = run_scan(root, prs=[checks_fail_pr()], workers=[released])
            self.assertEqual(sent, [])
            self.assertEqual(len(starts), 1)

    def test_failed_dispatch_wake_falls_back_to_spawning_for_non_live_builder(self):
        settled = builder(dispatch='ctx_bad', workerState='succeeded', dispatchStatus='completed', terminal='')
        with tempfile.TemporaryDirectory() as root:
            starts, sent, _n, _b, _st = run_scan(root, prs=[checks_fail_pr()], workers=[settled], send_fail=True)
            self.assertEqual(sent, [])
            self.assertEqual(len(starts), 1)

    def test_review_fail_prefers_dispatch_send_over_terminal_mail(self):
        mails = []
        pr = {'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'feature/x',
              'body': '', 'comments': [REVIEW_FAIL], 'statusCheckRollup': [], 'labels': []}
        settled = builder(dispatch='ctx_rev', workerState='succeeded', dispatchStatus='completed', terminal='')
        with tempfile.TemporaryDirectory() as root:
            starts, sent, _n, bits, _st = run_scan(
                root, prs=[pr], workers=[settled], notify=lambda t, m: mails.append((t, m)) or True)
            self.assertEqual(starts, [])
            self.assertEqual(mails, [])
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0][sent[0].index('--to') + 1], 'dispatch:ctx_rev')
            self.assertIn('rework_wake_dispatch=9:ctx_rev', bits)
            self.assertIn('rework_fail_builder=9', bits)

    def test_body_gate_comment_wakes_builder_dispatch_once_per_head(self):
        for comment in (
            BODY_GATE_COMMENT,
            {'body': 'PR body gate: FAIL head=%s\nPR body fails pr-body-gate: missing Self-check' % HEAD,
             'createdAt': '2026-12-20T09:05:00Z'},
        ):
            pr = {
                'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'feature/x',
                'body': 'Closes #14181\nmissing self check',
                'comments': [comment],
                'statusCheckRollup': [{'name': 'ci', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
                'labels': [],
            }
            with tempfile.TemporaryDirectory() as root:
                state = {'issue_scan_backlog_sweep_at': 1}
                starts, sent, _n, bits, state = run_scan(root, prs=[pr], workers=[builder()], state=state)
                self.assertEqual(starts, [])
                self.assertEqual(len(sent), 1, comment['body'])
                self.assertEqual(sent[0][sent[0].index('--to') + 1], 'dispatch:ctx_b1')
                self.assertIn('body-gate', sent[0][sent[0].index('--body') + 1].lower())
                self.assertIn('rework_wake_dispatch=9:ctx_b1', bits)
                # Second pass at same head does not wake again.
                _s2, sent2, _n2, _b2, _st2 = run_scan(root, prs=[pr], workers=[builder()], state=state)
                self.assertEqual(sent2, [])

    def test_stale_body_gate_comment_does_not_wake_when_body_is_valid(self):
        for comment in (
            BODY_GATE_COMMENT,
            {'body': 'pr-body-gate: PR body needs ## Self-check head=%s' % HEAD[:8],
             'createdAt': '2026-12-20T09:05:00Z'},
            {'body': 'Checks: PASS head=%s\nran test_pr_body_gate_builder.py (pr-body-gate ok)' % HEAD,
             'createdAt': '2026-12-20T09:06:00Z'},
            {'body': 'Review: PASS head=%s\nchecked body-gate and pr-body-gate logic' % HEAD,
             'createdAt': '2026-12-20T09:07:00Z'},
        ):
            pr = {
                'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'feature/x',
                'body': VALID_PR_BODY,
                'comments': [comment],
                'statusCheckRollup': [{'name': 'ci', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
                'labels': [],
            }
            with tempfile.TemporaryDirectory() as root:
                _starts, sent, _n, _bits, _st = run_scan(root, prs=[pr], workers=[builder()])
                self.assertEqual(sent, [], comment['body'])

    def test_pass_receipt_mentioning_body_gate_does_not_wake_even_with_incomplete_body(self):
        for comment in (
            {'body': 'Checks: PASS head=%s\npr-body-gate: checked' % HEAD,
             'createdAt': '2026-12-20T09:06:00Z'},
            {'body': 'Review: PASS head=%s\nbody-gate: note in review' % HEAD,
             'createdAt': '2026-12-20T09:07:00Z'},
        ):
            pr = {
                'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'feature/x',
                'body': 'Closes #14181\nmissing self check',
                'comments': [comment],
                'statusCheckRollup': [{'name': 'ci', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
                'labels': [],
            }
            with tempfile.TemporaryDirectory() as root:
                _starts, sent, _n, _bits, _st = run_scan(root, prs=[pr], workers=[builder()])
                self.assertEqual(sent, [], comment['body'])

    def test_builder_dispatch_for_pr_ignores_non_builder_roles(self):
        pr = checks_fail_pr(number=9, branch='feature/x')
        for bad_worker in (
            builder(dispatch='ctx_sec', role='secops-finops'),
            builder(dispatch='ctx_pm', role='architect-pm'),
            builder(dispatch='ctx_qa', role='', _task_title='#9|qa-sdet'),
        ):
            self.assertIsNone(fw.builder_dispatch_for_pr([bad_worker], pr), bad_worker)

    def test_body_gate_blocks_verifier_ignores_other_repo_builder(self):
        pr = {'number': 7, 'headRefName': 'mingster/b7', 'body': 'Builder: agent=claude model=sonnet\nno check'}
        other = {'dispatchId': 'ctx_other', 'dispatchStatus': 'completed', 'workerState': 'succeeded',
                 'branch': 'mingster/b7', '_repo': 'other/repo'}
        dispatched, mailed, lines, bits, state = [], [], [], [], {}
        blocked = fw.body_gate_blocks_verifier(
            pr, [other], state, REPO, False,
            lambda t, m: mailed.append((t, m)) or True,
            lines, 'abc', bits,
            config=scan_config('/work/app'),
            dispatch_send=lambda did, subj, body: dispatched.append((did, subj, body)) or True,
        )
        self.assertFalse(blocked)
        self.assertEqual((dispatched, mailed), ([], []))

    def test_checks_fail_wake_increments_rounds_and_live_worker_blocks_early_redesign(self):
        with tempfile.TemporaryDirectory() as root:
            state = {'issue_scan_backlog_sweep_at': 1}
            run_scan(root, prs=[checks_fail_pr(head=HEAD)], workers=[builder()], state=state)
            self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
            run_scan(root, prs=[checks_fail_pr(head=HEAD_B)], workers=[builder()], state=state)
            self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 2)
            # With live builder still running at round 2, a third failing head waits instead of escalating.
            head_c = 'e' * 40
            edits = []
            _s, sent3, _n3, bits3, state = run_scan(
                root, prs=[checks_fail_pr(head=head_c)], workers=[builder()], state=state, act_log=edits)
            self.assertEqual(sent3, [])
            self.assertEqual(edits, [])
            self.assertIn('rework_live=9', bits3)
            self.assertFalse(state.get('issue_scan_rework_escalated', {}).get(REPO, {}).get('9'))
            # Once that builder settles, the round cap escalates to needs-redesign.
            _s4, _sent4, _n4, bits4, state = run_scan(
                root, prs=[checks_fail_pr(head=head_c)], workers=[], state=state, act_log=edits)
            self.assertIn('rework_cap=9', bits4)

    def test_body_gate_blocks_verifier_prefers_dispatch_send_for_reopenable_builder(self):
        pr = {'number': 7, 'headRefName': 'mingster/b7', 'body': 'Builder: agent=claude model=sonnet\nno check'}
        settled = {'dispatchId': 'ctx_b7', 'dispatchStatus': 'completed', 'workerState': 'succeeded',
                   'branch': 'mingster/b7'}
        dispatched, mailed, lines, bits, state = [], [], [], [], {}
        blocked = fw.body_gate_blocks_verifier(
            pr, [settled], state, REPO, False,
            lambda t, m: mailed.append((t, m)) or True,
            lines, 'abc', bits,
            dispatch_send=lambda did, subj, body: dispatched.append((did, subj, body)) or True,
        )
        self.assertTrue(blocked)
        self.assertEqual(mailed, [])
        self.assertEqual(len(dispatched), 1)
        self.assertEqual(dispatched[0][0], 'ctx_b7')
        self.assertIn('body_gate=7', bits)


class TransientOverlapAutoUnpark(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_rework_overlap_refusal_defers_and_does_not_park(self):
        overlap = fw.BabysitStartResult(1, 'worker-startup: refused: o/r#9 overlaps other work in flight')
        live_dup = fw.BabysitStartResult(1, 'worker-startup: refused: o/r#9 already has live builder ctx_x')
        for refusal in (overlap, live_dup):
            with tempfile.TemporaryDirectory() as root:
                state = {'issue_scan_backlog_sweep_at': 1}
                starts, _s, notices, bits, state = run_scan(
                    root, prs=[checks_fail_pr()], start_result=refusal, state=state)
                self.assertEqual(len(starts), 1)
                self.assertEqual(notices, [])
                self.assertTrue(any(b.startswith('rework_deferred=9:') for b in bits), bits)
                self.assertFalse(state.get('parked'), state)
                # Next pass retries instead of staying parked.
                starts2, _s2, _n2, _b2, _st2 = run_scan(
                    root, prs=[checks_fail_pr()], start_result=0, state=state)
                self.assertEqual(len(starts2), 1)

    def test_park_is_active_auto_unparks_transient_overlap_and_already_has_live(self):
        for reason in (
            'worker-startup: refused: #15055 overlaps other work in flight',
            'worker-startup: refused: o/r#15060 already has live fullstack-dev worker ctx_1',
        ):
            key = fw.park_id('rework', REPO, 15029, HEAD, 1)
            state = {'parked': {key: {'reason': reason, 'config_mtime': 10}}}
            self.assertFalse(fw.park_is_active(state, key, {'config_mtime': 10}), reason)
            self.assertNotIn(key, state['parked'])

    def test_park_failure_does_not_park_transient_overlap_refusals(self):
        state = {}
        key = fw.park_id('rework', REPO, 15029, HEAD, 1)
        self.assertFalse(fw.park_failure(state, key, 'refused: overlaps other work in flight', {'config_mtime': 10}))
        self.assertFalse(fw.park_failure(state, key, 'refused: already has live worker ctx_1', {'config_mtime': 10}))
        self.assertFalse(state.get('parked'))

    def test_pre_parked_rework_with_overlap_auto_unparks_and_wakes_builder(self):
        key = fw.park_id('rework', REPO, 9, HEAD, 1)
        state = {
            'issue_scan_backlog_sweep_at': 1,
            'parked': {key: {'reason': 'overlaps other work in flight', 'config_mtime': 10}},
        }
        with tempfile.TemporaryDirectory() as root:
            starts, sent, _n, bits, state = run_scan(root, prs=[checks_fail_pr()], workers=[builder()], state=state)
            self.assertNotIn(key, state.get('parked', {}))
            self.assertEqual(starts, [])
            self.assertEqual(len(sent), 1)
            self.assertIn('rework_wake_dispatch=9:ctx_b1', bits)

    def test_pre_parked_issue_with_overlap_auto_unparks_and_retries(self):
        updated = '2026-12-20T00:00:00Z'
        key = fw.park_id('issue', REPO, 5, updated)
        state = {
            'issue_scan_backlog_sweep_at': 1,
            'parked': {key: {'reason': 'already has live worker ctx_old', 'config_mtime': 10}},
        }
        with tempfile.TemporaryDirectory() as root:
            starts, _sent, _n, bits, state = run_scan(
                root, issues=[issue_row(5, updated)], start_result=0, state=state)
            self.assertNotIn(key, state.get('parked', {}))
            self.assertEqual(len(starts), 1)
            self.assertIn('issue_start=5', bits)

    def test_overlap_check_could_not_run_retries_without_parking_while_true_overlap_holds(self):
        err_msg = 'worker-startup: refused: overlap check for acme/app#1 could not run (exit 2); fix the check, or pass --allow-overlap REASON'
        self.assertTrue(fw.transient_overlap_refusal(err_msg))
        self.assertTrue(fw.start_gate_refusal(err_msg))

        # park_failure does not park it, and park_is_active auto-unparks an older parked entry.
        st_park = {}
        key = fw.park_id('issue', REPO, 1, '2026-12-20T00:00:00Z')
        self.assertFalse(fw.park_failure(st_park, key, err_msg, {'config_mtime': 10}))
        self.assertFalse(st_park.get('parked'))
        st_park = {'parked': {key: {'reason': err_msg, 'config_mtime': 10}}}
        self.assertFalse(fw.park_is_active(st_park, key, {'config_mtime': 10}))
        self.assertNotIn(key, st_park['parked'])

        # Issue start refusal from overlap-check error is deferred without parking or overlap_hold, and retries next pass.
        updated = '2026-12-20T00:00:00Z'
        with tempfile.TemporaryDirectory() as root:
            state = {'issue_scan_backlog_sweep_at': 1}
            edits = []
            starts1, _s1, _n1, bits1, state = run_scan(
                root, issues=[issue_row(1, updated)],
                start_result=fw.BabysitStartResult(1, err_msg), state=state, act_log=edits,
            )
            self.assertEqual(len(starts1), 1)
            self.assertFalse(state.get('parked'), state)
            self.assertFalse(state.get('issue_scan_overlap'), state)
            self.assertEqual(edits, [])
            self.assertTrue(any(b.startswith('issue_start_deferred=1:') for b in bits1), bits1)

            starts2, _s2, _n2, bits2, state = run_scan(
                root, issues=[issue_row(1, updated)], start_result=0, state=state,
            )
            self.assertEqual(len(starts2), 1)
            self.assertIn('issue_start=1', bits2)

        # True overlap refusal still records issue_scan_overlap hold and does not retry while unchanged.
        true_overlap = fw.BabysitStartResult(1, 'worker-startup: refused: acme/app#2 overlaps other work in flight')
        with tempfile.TemporaryDirectory() as root:
            state = {'issue_scan_backlog_sweep_at': 1}
            starts1, _s1, _n1, _b1, state = run_scan(
                root, issues=[issue_row(2, updated)], start_result=true_overlap, state=state,
            )
            self.assertEqual(len(starts1), 1)
            self.assertFalse(state.get('parked'), state)
            self.assertIn('2', state.get('issue_scan_overlap', {}).get(REPO, {}))

            starts2, _s2, _n2, _b2, state = run_scan(
                root, issues=[issue_row(2, updated)], start_result=0, state=state,
            )
            self.assertEqual(starts2, [])


class ClaimedIssueDedup(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_issue_scan_eligible_rejects_status_in_progress_label(self):
        row = issue_row(14181, '2026-12-20T00:00:00Z')
        row['labels'] = [{'name': 'ready-for-agent'}, {'name': fw.ISSUE_CLAIM_LABEL}]
        self.assertFalse(fw.issue_scan_eligible(row))

    def test_issue_scan_skips_issue_with_status_in_progress_label(self):
        row = issue_row(14181, '2026-12-20T00:00:00Z')
        row['labels'] = [{'name': 'ready-for-agent'}, {'name': fw.ISSUE_CLAIM_LABEL}]
        edits = []
        with tempfile.TemporaryDirectory() as root:
            starts, _sent, _n, bits, _st = run_scan(root, issues=[row], act_log=edits)
            self.assertEqual(starts, [])
            self.assertEqual(edits, [])
            self.assertIn('issue_claimed=14181', bits)

    def test_issue_scan_skips_issue_with_open_pr_referencing_it(self):
        row = issue_row(14181, '2026-12-20T00:00:00Z')
        pr = {
            'number': 15059, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD,
            'headRefName': 'feat/x', 'body': 'Closes #14181\n', 'comments': [],
            'statusCheckRollup': [], 'labels': [],
        }
        with tempfile.TemporaryDirectory() as root:
            starts, _sent, _n, bits, _st = run_scan(root, prs=[pr], issues=[row])
            self.assertEqual(starts, [])
            self.assertIn('issue_open_pr=14181', bits)


if __name__ == '__main__':
    unittest.main()
