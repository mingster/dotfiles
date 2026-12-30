"""#2610, #2943, #3338: reconcile unblocks `blocked` issues when every typed blocker is satisfied and moves
untyped, human-gated, or lint-failing blocked issues to `needs-triage` with a comment (no coordinator refusal notice)."""
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_1788 import BRIEF, CONFIG, blocked_body  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402

UNBLOCK_EDIT = [
    'gh', 'issue', 'edit', '7', '--repo', REPO,
    '--add-label', 'ready-for-agent', '--remove-label', 'blocked',
]
TRIAGE_EDIT = [
    'gh', 'issue', 'edit', '7', '--repo', REPO,
    '--add-label', 'needs-triage', '--remove-label', 'blocked',
]


class ReconcileRun:
    """One reconcile_pass with fakes. `states` maps (repo, number) to OPEN, CLOSED or None (unreadable)."""

    def __init__(self, issues, states=None, fail=(), prs=None):
        self.issues = issues  # rows, or dict of repo -> rows
        self.states = states or {}
        self.fail = fail  # gh issue verbs that fail ('edit', 'comment')
        self.prs = {} if prs is None else prs
        self.acts = []
        self.listed = []
        self.state = {}

    def act(self, command):
        self.acts.append(command)
        return 1 if len(command) > 2 and command[2] in self.fail else 0

    def acts_on(self, number):
        return [command for command in self.acts if len(command) > 3 and command[3] == number]

    def list_open(self, repo):
        self.listed.append(repo)
        return self.issues.get(repo, []) if isinstance(self.issues, dict) else self.issues

    def pr_fetch(self, repo):
        if isinstance(self.prs, dict):
            return self.prs.get(repo, [])
        return self.prs

    def run(self, config=CONFIG, deadline=None, now=NOW):
        log = fw.reconcile_pass(
            config, self.state, now, [],
            list_open=self.list_open,
            pr_fetch=self.pr_fetch,
            issue_state=lambda repo, number: self.states.get((repo, number), 'CLOSED'),
            act=self.act,
            inventory_ok=True,
            deadline=deadline,
        )
        return ','.join(log)


class Unblocks(unittest.TestCase):
    def test_all_blockers_closed_gets_one_edit_then_one_comment(self):
        rec = ReconcileRun([issue(7, ['blocked', 'P1'], blocked_body('Blocked by: #5', 'Blocked by: owner/other#6'))])
        log = rec.run()
        self.assertEqual(len(rec.acts), 2, rec.acts)
        self.assertEqual(rec.acts[0], UNBLOCK_EDIT)
        self.assertEqual(rec.acts[1][:6], ['gh', 'issue', 'comment', '7', '--repo', REPO])
        self.assertIn('#5, owner/other#6', rec.acts[1][-1])
        self.assertIn('reconcile=7:blocked:ready-for-agent', log)

    def test_a_gate_code_or_an_owner_repo_ref_is_not_a_person(self):  # #2943
        for text in ('#12 (G1)', 'owner/other#12'):
            with self.subTest(text=text):
                rec = ReconcileRun([issue(7, ['blocked'], blocked_body('Blocked by: ' + text))])
                rec.run()
                self.assertEqual(rec.acts[0], UNBLOCK_EDIT)

    def test_section_items_are_read(self):
        rec = ReconcileRun([issue(7, ['blocked'], blocked_body('## Blocked by', '', '- #5', '- #6'))])
        rec.run()
        self.assertEqual(rec.acts[0], UNBLOCK_EDIT)

    def test_merged_pr_blocker_counts_as_closed_through_the_default_lookup(self):
        def fake_gh(args, **_kw):
            # `gh issue view` refuses a PR number. The REST issues route answers it.
            ok = args[:3] == ['gh', 'api', 'repos/%s/issues/5' % REPO]
            return subprocess.CompletedProcess(args, 0 if ok else 1, 'closed\n' if ok else '', '')

        row = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
        default = fw.fetch_ref_state
        ev = fw.evaluate_blocked_issue(row, REPO, NOW, lambda repo, n: default(repo, n, run=fake_gh), {})
        self.assertEqual(ev.action, 'unblock')

    def test_closed_github_link_does_not_hold(self):
        rec = ReconcileRun([issue(7, ['blocked'], blocked_body('Blocked by: #5'), blocked=True, blocker_state='CLOSED')])
        rec.run()
        self.assertEqual(rec.acts[0], UNBLOCK_EDIT)

    def test_failed_comment_is_logged(self):
        rec = ReconcileRun([issue(7, ['blocked'], blocked_body('Blocked by: #5'))], fail=('comment',))
        log = rec.run()
        self.assertIn('reconcile=7:blocked:ready-for-agent', log)
        self.assertIn('reconcile_comment_fail=7', log)


class KeepsTheHold(unittest.TestCase):
    def assert_held(self, row, states=None):
        rec = ReconcileRun([row], states)
        rec.run()
        self.assertEqual(rec.acts, [])

    def test_one_open_blocker(self):
        self.assert_held(
            issue(7, ['blocked'], blocked_body('Blocked by: #5', 'Blocked by: #6')),
            {(REPO, 6): 'OPEN'},
        )

    def test_one_unreadable_blocker(self):
        self.assert_held(
            issue(7, ['blocked'], blocked_body('Blocked by: #5', 'Blocked by: #6')),
            {(REPO, 6): None},
        )

    def test_open_github_link(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5'), blocked=True))

    def test_old_hold_labels_are_skipped(self):
        for label in ('deferred', 'ready-for-human', 'needs-elon', 'needs-redesign'):
            with self.subTest(label=label):
                self.assert_held(issue(7, ['blocked', label], blocked_body('Blocked by: #5')))

    def test_lint_tool_error_keeps_blocked(self):
        with patch.object(fw, 'lint_issue_body', return_value=('tool_error', [])):
            self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5')))


class MovesToNeedsTriageInsteadOfRefusalNotice(unittest.TestCase):
    """#3338: untyped blockers, human gates, and lint failures move blocked -> needs-triage with a comment."""

    def assert_triage(self, row, expected_reason_fragment, states=None):
        rec = ReconcileRun([row], states)
        log = rec.run()
        self.assertEqual(len(rec.acts), 2, rec.acts)
        self.assertEqual(rec.acts[0], TRIAGE_EDIT)
        self.assertEqual(rec.acts[1][:6], ['gh', 'issue', 'comment', '7', '--repo', REPO])
        self.assertIn(expected_reason_fragment, rec.acts[1][-1])
        self.assertIn('reconcile=7:blocked:needs-triage', log)

    def test_no_blocker_reference_moves_to_needs_triage(self):
        self.assert_triage(issue(7, ['blocked'], BRIEF), 'no typed blocker line')
        self.assert_triage(issue(7, ['blocked'], blocked_body('Blocked by: the vendor')), 'no typed blocker line')

    def test_one_blocker_line_without_a_number_moves_to_needs_triage(self):
        for lines in (('Blocked by: #5', 'Blocked by: the vendor'), ('## Blocked by', '- #5', '- the vendor')):
            with self.subTest(lines=lines):
                self.assert_triage(issue(7, ['blocked'], blocked_body(*lines)), 'blocker line without a number')

    def test_body_that_fails_lint_moves_to_needs_triage(self):
        self.assert_triage(
            issue(7, ['blocked'], 'Blocked by: #5\n\n## Acceptance\n- [ ] prove it\n'),
            'lint fail',
        )

    def test_size_l_moves_to_needs_triage(self):
        self.assert_triage(issue(7, ['blocked', 'size:L'], blocked_body('Blocked by: #5')), 'size:L')

    def test_a_blocker_line_that_asks_for_a_person_never_leads_to_ready(self):  # #2943, #3338
        for text in (
            "#5 and the owner's approval", '#5, Elon says go', '#5 plus sign-off', '#5 (signed off by QA)',
            '#5 and a written answer from the bank', '#5, then set by hand', '#5 approved by legal',
        ):
            with self.subTest(text=text):
                self.assert_triage(issue(7, ['blocked'], blocked_body('Blocked by: ' + text)), 'blocker line needs a person')
        self.assert_triage(
            issue(7, ['blocked'], blocked_body('## Blocked by', '- #5', '- #6 and owner approval')),
            'blocker line needs a person: owner',
        )

    def test_a_gate_named_only_in_words_moves_to_needs_triage(self):
        self.assert_triage(
            issue(7, ['blocked'], blocked_body("Blocked by: the owner's approval")),
            'blocker line needs a person',
        )

    def test_issue_scan_emits_no_unblock_refused_notice(self):
        notices, _bits = fw.issue_scan_pass(
            CONFIG, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda _r: [],
            pr_fetch=lambda _r: [],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 0,
            act=lambda _c: 0,
            inventory_ok=True,
            pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
        )
        self.assertFalse(any(str(n).startswith('unblock refused') for n in notices), notices)


class FailuresAndLimits(unittest.TestCase):
    ROW = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
    TWO_REPOS = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repos=[OTHER_REPO, REPO]))

    def test_failed_edit_posts_no_comment_and_the_next_pass_tries_again(self):
        rec = ReconcileRun([self.ROW], fail=('edit',))
        log = rec.run()
        self.assertEqual(rec.acts_on('7'), [UNBLOCK_EDIT])
        self.assertIn('reconcile_fail=7:blocked:ready-for-agent', log)
        self.assertNotIn('reconcile=7:', log)
        rec.fail = ()
        self.assertIn('reconcile=7:blocked:ready-for-agent', rec.run())

    def test_failed_list_is_logged_and_the_other_repo_goes_on(self):
        rec = ReconcileRun({OTHER_REPO: None, REPO: [self.ROW]})
        log = rec.run(self.TWO_REPOS)
        self.assertIn('reconcile_list_failed=%s:issues' % OTHER_REPO, log)
        self.assertEqual([command[2] for command in rec.acts_on('7')], ['edit', 'comment'])

    def test_expired_early_recovery_deadline_lists_nothing(self):
        rec = ReconcileRun([self.ROW])
        with patch.object(fw.time, 'time', return_value=NOW + 100.0):
            log = rec.run(deadline=NOW)
        self.assertEqual((rec.listed, rec.acts), ([], []))
        self.assertIn('early_recovery_deadline=reconcile', log)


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
