"""#2610: the issue scan swaps `blocked` for `ready-for-agent` once every blocker the body names is closed."""
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_1788 import BRIEF, CONFIG, blocked_body  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402

EDIT = ['gh', 'issue', 'edit', '7', '--repo', REPO, '--remove-label', 'blocked', '--add-label', 'ready-for-agent']


class Scan:
    """One issue_scan_pass with fakes. `states` maps (repo, number) to OPEN, CLOSED or None (unreadable)."""

    def __init__(self, blocked, states=None, fail=(), ready=()):
        self.blocked = blocked  # rows, or a dict of repo to rows
        self.states = states or {}
        self.fail = fail  # gh issue verbs that fail
        self.ready = list(ready)
        self.acts, self.starts, self.listed = [], [], []
        self.state = {'issue_scan_backlog_sweep_at': NOW}
        self.notices = []  # of the last run

    def act(self, command):
        self.acts.append(command)
        return 1 if command[2] in self.fail else 0

    def acts_on(self, number):
        return [command for command in self.acts if command[3] == number]

    def list_blocked(self, repo):
        self.listed.append(repo)
        return self.blocked.get(repo, []) if isinstance(self.blocked, dict) else self.blocked

    def run(self, config=CONFIG):
        self.notices, log = fw.issue_scan_pass(
            config, self.state, NOW, [],
            list_issues=lambda repo: self.ready if repo == REPO else [], list_blocked=self.list_blocked,
            pr_fetch=lambda _repo: [], gate_check=lambda _cfg: True,
            admit_fn=lambda _host, _cfg, _workers: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: self.starts.append(command) or 0,
            start_detached=lambda command, extra_env=None: 0,
            issue_state=lambda repo, number: self.states.get((repo, number), 'CLOSED'),
            act=self.act, inventory_ok=True, persist_state=lambda: None,
            pick_fn=lambda role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
        )
        return ','.join(log)


class Unblocks(unittest.TestCase):
    def test_all_blockers_closed_gets_one_edit_then_one_comment(self):
        scan = Scan([issue(7, ['blocked', 'P1'], blocked_body('Blocked by: #5', 'Blocked by: owner/other#6'))])
        log = scan.run()
        self.assertEqual(len(scan.acts), 2, scan.acts)
        self.assertEqual(scan.acts[0], EDIT)
        self.assertEqual(scan.acts[1][:6], ['gh', 'issue', 'comment', '7', '--repo', REPO])
        self.assertIn('#5, owner/other#6', scan.acts[1][-1])
        self.assertIn('issue_unblocked=7', log)

    def test_a_gate_code_or_an_owner_repo_ref_is_not_a_person(self):  # #2943
        for text in ('#12 (G1)', 'owner/other#12'):
            with self.subTest(text=text):
                scan = Scan([issue(7, ['blocked'], blocked_body('Blocked by: ' + text))])
                scan.run()
                self.assertEqual(scan.acts[0], EDIT)

    def test_section_items_are_read(self):
        scan = Scan([issue(7, ['blocked'], blocked_body('## Blocked by', '', '- #5', '- #6'))])
        scan.run()
        self.assertEqual(scan.acts[0], EDIT)

    def test_merged_pr_blocker_counts_as_closed_through_the_default_lookup(self):
        def fake_gh(args, **_kw):
            # `gh issue view` refuses a PR number. The REST issues route answers it.
            ok = args[:3] == ['gh', 'api', 'repos/%s/issues/5' % REPO]
            return subprocess.CompletedProcess(args, 0 if ok else 1, 'closed\n' if ok else '', '')

        row = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
        default = fw.fetch_ref_state
        self.assertIsNone(fw.unblock_refusal(row, REPO, lambda repo, n: default(repo, n, run=fake_gh), {}))

    def test_closed_github_link_does_not_hold(self):
        scan = Scan([issue(7, ['blocked'], blocked_body('Blocked by: #5'), blocked=True, blocker_state='CLOSED')])
        scan.run()
        self.assertEqual(scan.acts[0], EDIT)

    def test_failed_comment_is_logged(self):
        scan = Scan([issue(7, ['blocked'], blocked_body('Blocked by: #5'))], fail=('comment',))
        log = scan.run()
        self.assertIn('issue_unblocked=7', log)
        self.assertIn('issue_unblock_comment_fail=7', log)


class KeepsTheHold(unittest.TestCase):
    def assert_held(self, row, reason, states=None):
        scan = Scan([row], states)
        log = scan.run()
        self.assertEqual(scan.acts, [])
        self.assertIn('issue_unblock_skip=7:%s' % reason, log)

    def test_one_open_blocker(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5', 'Blocked by: #6')),
                         'open #6', {(REPO, 6): 'OPEN'})

    def test_one_unreadable_blocker(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5', 'Blocked by: #6')),
                         'unreadable #6', {(REPO, 6): None})

    def test_open_github_link(self):
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5'), blocked=True), 'GitHub blocked-by link open')

    def test_other_hold_or_claim_label(self):
        for label in ('owner', 'deferred', 'tracking', 'needs-triage', 'needs-elon', 'needs-redesign', fw.ISSUE_CLAIM_LABEL):
            with self.subTest(label=label):
                self.assert_held(issue(7, ['blocked', label], blocked_body('Blocked by: #5')), 'label %s' % label)

    def test_no_blocker_reference(self):
        self.assert_held(issue(7, ['blocked'], BRIEF), 'no blocker number')
        self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: the vendor')), 'no blocker number')

    def test_one_blocker_line_without_a_number(self):
        for lines in (('Blocked by: #5', 'Blocked by: the vendor'), ('## Blocked by', '- #5', '- the vendor')):
            with self.subTest(lines=lines):
                self.assert_held(issue(7, ['blocked'], blocked_body(*lines)), 'blocker line without a number')

    def test_body_that_fails_lint(self):
        self.assert_held(issue(7, ['blocked'], 'Blocked by: #5\n\n## Acceptance\n- [ ] prove it\n'), 'lint fail')

    def test_size_l(self):
        self.assert_held(issue(7, ['blocked', 'size:L'], blocked_body('Blocked by: #5')), 'lint fail size:L')

    def test_lint_tool_error(self):
        with patch.object(fw, 'lint_issue_body', return_value=('tool_error', [])):
            self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: #5')), 'lint tool_error')

    def test_a_blocker_line_that_asks_for_a_person(self):  # #2943
        for text in ("#5 and the owner's approval", '#5, Elon says go', '#5 plus sign-off', '#5 (signed off by QA)',
                     '#5 and a written answer from the bank', '#5, then set by hand', '#5 approved by legal'):
            with self.subTest(text=text):
                self.assert_held(issue(7, ['blocked'], blocked_body('Blocked by: ' + text)), 'blocker line needs a person')
        self.assert_held(issue(7, ['blocked'], blocked_body('## Blocked by', '- #5', '- #6 and owner approval')),
                         'blocker line needs a person: owner')

    def test_a_gate_named_only_in_words(self):
        self.assert_held(issue(7, ['blocked'], blocked_body("Blocked by: the owner's approval")), 'no blocker number')


class NamesTheRefusal(unittest.TestCase):
    """#2943: a refusal the step can never clear gives one notice per issue body."""

    def refused(self, scan):
        scan.run()
        self.assertEqual(scan.acts, [])
        return [str(n) for n in scan.notices if str(n).startswith('unblock refused')]

    def test_each_body_refusal_gives_one_notice_until_the_body_changes(self):
        bodies = {
            'no blocker number': blocked_body('Blocked by: None'),
            'blocker line without a number': blocked_body('Blocked by: #5', 'Blocked by: the vendor'),
            'lint fail': 'Blocked by: #5\n\n## Acceptance\n- [ ] prove it\n',
        }
        for reason, body in bodies.items():
            with self.subTest(reason=reason):
                scan = Scan([issue(7, ['blocked'], body)])
                line, = self.refused(scan)
                self.assertIn('%s #7: %s' % (REPO, reason), line)
                scan.state = json.loads(json.dumps(scan.state))  # the state file round trip
                self.assertEqual([self.refused(scan) for _ in range(3)], [[], [], []])
                scan.blocked = [issue(7, ['blocked'], body + '\nedited\n')]
                self.assertEqual(len(self.refused(scan)), 1)
                self.assertEqual(self.refused(scan), [])

    def test_a_refusal_that_can_clear_itself_gives_no_notice(self):
        row = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
        self.assertEqual(self.refused(Scan([row], {(REPO, 5): 'OPEN'})), [])
        self.assertEqual(self.refused(Scan([row], {(REPO, 5): None})), [])
        self.assertEqual(self.refused(Scan([issue(7, ['blocked', 'owner'], BRIEF)])), [])
        with patch.object(fw, 'lint_issue_body', return_value=('tool_error', [])):
            self.assertEqual(self.refused(Scan([row])), [])

    def test_a_failed_list_keeps_the_book_and_a_gone_issue_leaves_it(self):
        scan = Scan({REPO: [issue(7, ['blocked'], blocked_body('Blocked by: None'))]})
        self.assertEqual(len(self.refused(scan)), 1)
        rows, scan.blocked = scan.blocked, {REPO: None}
        self.assertEqual(self.refused(scan), [])
        scan.blocked = rows
        self.assertEqual(self.refused(scan), [])
        scan.blocked = {REPO: []}
        scan.run()
        self.assertEqual(scan.state['issue_unblock_refused'], {REPO: {}})


class FailuresAndLimits(unittest.TestCase):
    ROW = issue(7, ['blocked'], blocked_body('Blocked by: #5'))
    TWO_REPOS = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repos=[OTHER_REPO, REPO]))

    def test_failed_edit_posts_no_comment_and_the_next_pass_tries_again(self):
        scan = Scan([self.ROW], fail=('edit',), ready=[issue(8, ['ready-for-agent'], BRIEF)])
        log = scan.run()
        self.assertEqual(scan.acts_on('7'), [EDIT])  # starting #8 edits its own labels
        self.assertIn('issue_unblock_fail=7', log)
        self.assertNotIn('issue_unblocked=', log)
        self.assertEqual(len(scan.starts), 1)  # the rest of the pass still ran
        scan.fail = ()
        self.assertIn('issue_unblocked=7', scan.run())

    def test_failed_list_is_logged_and_the_other_repo_and_the_scan_go_on(self):
        scan = Scan({OTHER_REPO: None, REPO: [self.ROW]}, ready=[issue(8, ['ready-for-agent'], BRIEF)])
        log = scan.run(self.TWO_REPOS)
        self.assertIn('issue_unblock_list_failed=%s' % OTHER_REPO, log)
        self.assertEqual([command[2] for command in scan.acts_on('7')], ['edit', 'comment'])
        self.assertEqual(len(scan.starts), 1)

    def test_deadline_before_the_step_lists_nothing(self):
        scan = Scan([self.ROW])
        with patch.object(fw, 'pass_deadline_reached', return_value=True):
            log = scan.run()
        self.assertEqual((scan.listed, scan.acts), ([], []))
        self.assertIn('issue_scan_deadline', log)

    def test_deadline_between_two_issues_stops_the_step(self):
        acts, log = [], []
        rows = [self.ROW, dict(self.ROW, number=9)]
        with patch.object(fw, 'pass_deadline_reached', side_effect=lambda: bool(acts)):
            fw.unblock_issues([REPO], lambda _repo: rows, lambda _repo, _n: 'CLOSED', {},
                              lambda command: acts.append(command) or 0, log)
        self.assertEqual({command[3] for command in acts}, {'7'})
        self.assertIn('issue_scan_deadline', log)

    def test_issue_scan_off_does_nothing(self):
        scan = Scan([self.ROW])
        log = scan.run(dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], enabled=False)))
        self.assertEqual((scan.listed, scan.acts), ([], []))
        self.assertIn('issue_scan_off', log)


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
