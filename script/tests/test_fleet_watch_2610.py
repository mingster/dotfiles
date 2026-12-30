"""#2610 & #3338: reconcile unblocks `blocked` issues through `issue_state.py` once every typed blocker is satisfied,
and moves unresolvable `blocked` issues to `needs-triage` with a comment instead of coordinator notices."""
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_1788 import BRIEF, CONFIG, blocked_body  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402

EDIT_READY = ['gh', 'issue', 'edit', '7', '--repo', REPO, '--add-label', 'ready-for-agent', '--remove-label', 'blocked']
EDIT_TRIAGE = ['gh', 'issue', 'edit', '7', '--repo', REPO, '--add-label', 'needs-triage', '--remove-label', 'blocked']


class ReconcileBlocked:
    """One reconcile_pass with fakes. `states` maps (repo, number) to OPEN, CLOSED or None (unreadable)."""

    def __init__(self, blocked, states=None, fail=(), prs=None):
        self.blocked = blocked  # rows, or a dict of repo to rows
        self.states = states or {}
        self.fail = fail  # gh issue verbs that fail
        self.prs = prs
        self.acts, self.listed = [], []
        self.state = {}

    def act(self, command):
        self.acts.append(command)
        return 1 if command[2] in self.fail else 0

    def acts_on(self, number):
        return [command for command in self.acts if command[3] == number]

    def list_open(self, repo):
        self.listed.append(repo)
        return self.blocked.get(repo, []) if isinstance(self.blocked, dict) else self.blocked

    def list_prs(self, repo):
        if isinstance(self.prs, dict):
            return self.prs.get(repo, [])
        return [] if self.prs is None else self.prs

    def run(self, config=CONFIG, now=NOW, deadline=None):
        log, _changed = fw.reconcile_pass(
            config, self.state, now, [],
            list_open=self.list_open,
            list_prs=self.list_prs,
            issue_state=lambda repo, number: self.states.get((repo, number), 'CLOSED'),
            act=self.act,
            inventory_ok=True,
            deadline=deadline,
        )
        return ','.join(log)


class Unblocks(unittest.TestCase):
    def test_all_blockers_closed_gets_one_edit_then_one_comment(self):
        rec = ReconcileBlocked([issue(7, ['blocked', 'P1'], blocked_body('Blocked by: #5', 'Blocked by: owner/other#6'))])
        log = rec.run()
        self.assertEqual(len(rec.acts), 2, rec.acts)
        self.assertEqual(rec.acts[0], EDIT_READY)
        self.assertEqual(rec.acts[1][:6], ['gh', 'issue', 'comment', '7', '--repo', REPO])
        self.assertIn('#5, owner/other#6', rec.acts[1][-1])
        self.assertIn('reconcile=7:blocked:ready-for-agent', log)

    def test_a_gate_code_or_an_owner_repo_ref_is_not_a_person(self):  # #2943
        for text in ('#12 (G1)', 'owner/other#12'):
            with self.subTest(text=text):
                rec = ReconcileBlocked([issue(7, ['blocked'], blocked_body('Blocked by: ' + text))])
                rec.run()
                self.assertEqual(rec.acts[0], EDIT_READY)

    def test_section_items_are_read(self):
        rec = ReconcileBlocked([issue(7, ['blocked'], blocked_body('## Blocked by', '', '- #5', '- #6'))])
        rec.run()
        self.assertEqual(rec.acts[0], EDIT_READY)

    def test_merged_pr_blocker_counts_as_closed_through_the_default_lookup(self):
        def fake_gh(args, **_kw):
            # `gh issue view` refuses a PR number. The REST issues route answers it.
            ok = args[:3] == ['gh', 'api', 'repos/%s/issues/5' % REPO]
            return subprocess.CompletedProcess(args, 0 if ok else 1, 'closed\n' if ok else '', '')

        row = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
        default = fw.fetch_ref_state
        decision = fw.evaluate_blocked_issue(
            row, REPO, NOW, CONFIG, lambda repo, n: default(repo, n, run=fake_gh), {}, {},
        )
        self.assertEqual(decision.action, 'ready-for-agent')

    def test_closed_github_link_does_not_hold(self):
        rec = ReconcileBlocked([issue(7, ['blocked'], blocked_body('Blocked by: #5'), blocked=True, blocker_state='CLOSED')])
        rec.run()
        self.assertEqual(rec.acts[0], EDIT_READY)

    def test_failed_comment_is_logged(self):
        rec = ReconcileBlocked([issue(7, ['blocked'], blocked_body('Blocked by: #5'))], fail=('comment',))
        log = rec.run()
        self.assertIn('reconcile=7:blocked:ready-for-agent', log)
        self.assertIn('reconcile_comment_fail=7', log)


class KeepsTheHold(unittest.TestCase):
    def assert_held(self, row, reason, states=None):
        rec = ReconcileBlocked([row], states)
        log = rec.run()
        self.assertEqual(rec.acts, [])
        self.assertIn('reconcile_skip=7:%s' % reason, log)

    def test_one_open_blocker(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5', 'Blocked by: #6')),
                         'open #6', {(REPO, 6): 'OPEN'})

    def test_one_unreadable_blocker(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5', 'Blocked by: #6')),
                         'unreadable #6', {(REPO, 6): None})

    def test_open_github_link(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5'), blocked=True), 'GitHub blocked-by link open')

    def test_old_hold_labels_are_skipped(self):
        for label in ('deferred', 'ready-for-human', 'needs-elon', 'needs-redesign'):
            with self.subTest(label=label):
                rec = ReconcileBlocked([issue(7, ['blocked', label], blocked_body('Blocked by: #5'))])
                rec.run()
                self.assertEqual(rec.acts, [])

    def test_lint_tool_error_keeps_blocked(self):
        with patch.object(fw, 'lint_issue_body', return_value=('tool_error', [])):
            self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5')), 'lint tool_error')


class MovesUnresolvableToNeedsTriage(unittest.TestCase):
    """#3338: unresolvable blocked issues go to needs-triage with a comment; no coordinator unblock-refused notice."""

    def assert_moved_to_triage(self, row, states=None):
        rec = ReconcileBlocked([row], states)
        log = rec.run()
        self.assertEqual(len(rec.acts), 2, rec.acts)
        self.assertEqual(rec.acts[0], EDIT_TRIAGE)
        self.assertEqual(rec.acts[1][:6], ['gh', 'issue', 'comment', '7', '--repo', REPO])
        self.assertIn('reconcile=7:blocked:needs-triage', log)
        return rec.acts[1][-1]

    def test_no_typed_blocker_moves_to_needs_triage(self):
        self.assert_moved_to_triage(issue(7, ['blocked'], BRIEF))
        self.assert_moved_to_triage(issue(7, ['blocked'], blocked_body('Blocked by: the vendor')))
        self.assert_moved_to_triage(issue(7, ['blocked'], blocked_body('Blocked by: None')))

    def test_one_blocker_line_without_a_number_moves_to_needs_triage(self):
        for lines in (('Blocked by: #5', 'Blocked by: the vendor'), ('## Blocked by', '- #5', '- the vendor')):
            with self.subTest(lines=lines):
                self.assert_moved_to_triage(issue(7, ['blocked'], blocked_body(*lines)))

    def test_body_that_fails_lint_moves_to_needs_triage(self):
        comment = self.assert_moved_to_triage(issue(7, ['blocked'], 'Blocked by: #5\n\n## Acceptance\n- [ ] prove it\n'))
        self.assertIn('brief-lint', comment)

    def test_size_l_moves_to_needs_triage(self):
        comment = self.assert_moved_to_triage(issue(7, ['blocked', 'size:L'], blocked_body('Blocked by: #5')))
        self.assertIn('size:L', comment)

    def test_a_blocker_line_that_asks_for_a_person_never_reaches_ready(self):  # #2943, #3338
        for text in ("#5 and the owner's approval", '#5, Elon says go', '#5 plus sign-off', '#5 (signed off by QA)',
                     '#5 and a written answer from the bank', '#5, then set by hand', '#5 approved by legal'):
            with self.subTest(text=text):
                comment = self.assert_moved_to_triage(issue(7, ['blocked'], blocked_body('Blocked by: ' + text)))
                self.assertIn('person', comment)
        self.assert_moved_to_triage(issue(7, ['blocked'], blocked_body('## Blocked by', '- #5', '- #6 and owner approval')))

    def test_issue_scan_emits_no_unblock_refused_notice(self):
        notices, _log = fw.issue_scan_pass(
            CONFIG, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda _repo: [],
            pr_fetch=lambda _repo: [],
            gate_check=lambda _cfg: True,
            admit_fn=lambda _host, _cfg, _workers: {'admitted': True, 'occupied': 0},
            start_worker=lambda _cmd: 0,
            act=lambda _cmd: 0,
            inventory_ok=True,
            pick_fn=lambda role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
        )
        self.assertFalse([n for n in notices if 'unblock refused' in str(n)], notices)


class FailuresAndLimits(unittest.TestCase):
    ROW = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
    TWO_REPOS = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repos=[OTHER_REPO, REPO]))

    def test_failed_edit_posts_no_comment_and_the_next_pass_tries_again(self):
        rec = ReconcileBlocked([self.ROW], fail=('edit',))
        log = rec.run()
        self.assertEqual(rec.acts_on('7'), [EDIT_READY])
        self.assertIn('reconcile_fail=7:blocked:ready-for-agent', log)
        self.assertNotIn('reconcile=7:', log)
        rec.fail = ()
        self.assertIn('reconcile=7:blocked:ready-for-agent', rec.run())

    def test_failed_list_skips_only_that_repo(self):
        rec = ReconcileBlocked({OTHER_REPO: None, REPO: [self.ROW]})
        log = rec.run(self.TWO_REPOS)
        self.assertIn('reconcile_skip=%s:issue_list' % OTHER_REPO, log)
        self.assertEqual([command[2] for command in rec.acts_on('7')], ['edit', 'comment'])

    def test_expired_early_recovery_deadline_stops_before_listing(self):
        rec = ReconcileBlocked([self.ROW])
        log = rec.run(deadline=0.0)
        self.assertEqual((rec.listed, rec.acts), ([], []))
        self.assertIn('early_recovery_deadline=reconcile', log)

    def test_issue_scan_off_does_nothing(self):
        rec = ReconcileBlocked([self.ROW])
        log = rec.run(dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], enabled=False)))
        self.assertEqual((rec.listed, rec.acts), ([], []))
        self.assertEqual(log, '')


class BlockedList(unittest.TestCase):
    def test_lists_blocked_issues_with_the_ready_list_fields(self):
        calls = []

        def fake_run(command, **_kw):
            calls.append(command)
            return subprocess.CompletedProcess(command, 0, json.dumps([{'number': 7}]), '')

        self.assertEqual(fw.fetch_blocked_issues(REPO, run=fake_run), [{'number': 7}])
        fw.fetch_ready_issues(REPO, run=fake_run)
        blocked, ready = calls
        self.assertEqual(blocked[blocked.index('--label') + 1], 'blocked')
        self.assertEqual([a if a != 'blocked' else 'ready-for-agent' for a in blocked], ready)

    def test_failed_gh_is_none(self):
        def fail(command, **_kw):
            raise subprocess.CalledProcessError(1, command)

        self.assertIsNone(fw.fetch_blocked_issues(REPO, run=fail))


if __name__ == '__main__':
    unittest.main()
