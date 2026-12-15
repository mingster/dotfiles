"""#2610: an open `blocked` issue moves to ready-for-agent once every blocker its body names is closed."""
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_1788 import BRIEF, CONFIG, blocked_body  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402

EDIT = ['gh', 'issue', 'edit', '50', '--repo', REPO, '--add-label', 'ready-for-agent', '--remove-label', 'blocked']
CLOSED_BODY = blocked_body('Blocked by: #10', 'Blocked by: #11')


def blocked(body=CLOSED_BODY, labels=(), number=50, **kw):
    return issue(number, ['blocked', *labels], body, **kw)


class Harness:
    """One issue_scan_pass with fakes. `states` maps (repo, number) to a state; a ref not in it reads CLOSED."""

    def __init__(self, rows, states=None, fail=(), ready=()):
        self.rows, self.states, self.fail, self.ready = rows, states or {}, fail, list(ready)
        self.acts = []
        self.listed = []
        self.starts = []

    def list_blocked(self, repo):
        self.listed.append(repo)
        return self.rows(repo) if callable(self.rows) else self.rows

    def act(self, command):
        self.acts.append(command)
        return 1 if command[2] in self.fail else 0

    def run(self, config=CONFIG, **kw):
        kw.setdefault('list_issues', lambda _repo: self.ready)
        kw.setdefault('list_blocked', self.list_blocked)
        _, log = fw.issue_scan_pass(
            config, {'issue_scan_backlog_sweep_at': NOW}, NOW, [], pr_fetch=lambda _repo: [],
            gate_check=lambda _cfg: True, act=self.act,
            admit_fn=lambda _host, _cfg, _workers: {'admitted': True, 'occupied': 0},
            start_worker=lambda command: self.starts.append(command) or 0,
            start_detached=lambda command, extra_env=None: 0,
            issue_state=lambda repo, number: self.states.get((repo, number), 'CLOSED'),
            inventory_ok=True, persist_state=lambda: None,
            pick_fn=lambda role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}}, **kw)
        return log


class UnblockTest(unittest.TestCase):
    def assert_held(self, row, reason, states=None):
        h = Harness([row], states)
        log = h.run()
        self.assertEqual(h.acts, [])
        self.assertIn('issue_unblock_skip=50:%s' % reason, log)
        self.assertNotIn('issue_unblocked=50', log)

    def test_closed_blockers_get_one_edit_and_one_comment(self):
        h = Harness([blocked()])
        log = h.run()
        self.assertEqual(h.acts[0], EDIT)
        self.assertEqual(len(h.acts), 2)
        self.assertEqual(h.acts[1][:6], ['gh', 'issue', 'comment', '50', '--repo', REPO])
        self.assertIn('(#10, #11)', h.acts[1][-1])
        self.assertIn('issue_unblocked=50', log)

    def test_heading_list_and_other_repo_blockers(self):
        body = blocked_body('## Blocked by', '', '- #10', '- %s#5 (the API)' % OTHER_REPO, '', '## Context')
        h = Harness([blocked(body)])
        h.run()
        self.assertEqual(h.acts[0], EDIT)
        self.assertIn('(#10, %s#5)' % OTHER_REPO, h.acts[1][-1])

    def test_merged_pr_blocker_reads_closed_through_the_default_lookup(self):
        done = subprocess.CompletedProcess([], 0, stdout='closed\n', stderr='')
        self.assertEqual(fw.fetch_ref_state(REPO, 10, run=lambda *_a, **_k: done), 'CLOSED')

    def test_freed_issue_starts_in_the_same_pass(self):
        h = Harness([blocked()])
        # GitHub lists the issue as ready only after the edit.
        h.run(list_issues=lambda _repo: [issue(50, ['ready-for-agent'], CLOSED_BODY)] if EDIT in h.acts else [])
        self.assertEqual(len(h.starts), 1)

    def test_open_blocker_holds(self):
        self.assert_held(blocked(), 'open #11', {(REPO, 11): 'OPEN'})

    def test_unreadable_blocker_holds(self):
        self.assert_held(blocked(), 'unreadable #11', {(REPO, 11): None})

    def test_open_github_link_holds(self):
        self.assert_held(blocked(blocked=True), 'open #99')

    def test_every_other_hold_label_and_the_claim_label_hold(self):
        for label in ('owner', 'deferred', 'tracking', 'needs-triage', 'needs-elon', 'needs-redesign',
                      fw.ISSUE_CLAIM_LABEL):
            with self.subTest(label=label):
                self.assert_held(blocked(labels=[label]), 'label %s' % label)

    def test_no_reference_holds(self):
        self.assert_held(blocked(BRIEF), 'no_blocker_ref')

    def test_blocker_without_a_number_holds_beside_closed_ones(self):
        for lines in (('Blocked by: #10', 'Blocked by: the vendor'), ('Blocked by: #10', 'Blocked by:'),
                      ('## Blocked by', '- #10', '- the vendor'), ('## Blocked by the vendor', '- #10')):
            with self.subTest(lines=lines):
                self.assert_held(blocked(blocked_body(*lines)), 'blocker_without_number')

    def test_body_that_fails_lint_holds_and_names_the_part(self):
        body = CLOSED_BODY.replace('Grill approved: fixture\n', '')
        self.assert_held(blocked(body), 'brief_lint Grill approved')

    def test_size_l_holds(self):
        h = Harness([blocked(labels=['size:L'])])
        log = h.run()
        self.assertEqual(h.acts, [])
        self.assertTrue(any(bit.startswith('issue_unblock_skip=50:brief_lint size:L') for bit in log), log)

    def test_lint_tool_error_holds(self):
        with patch.object(fw, 'lint_issue_body', return_value=('tool_error', [])):
            self.assert_held(blocked(), 'brief_lint_tool_failed')

    def test_failed_edit_posts_no_comment_and_the_next_pass_retries(self):
        ready = issue(60, ['ready-for-agent'], BRIEF)
        h = Harness([blocked()], fail=('edit',), ready=[ready])
        log = h.run()
        self.assertIn('issue_unblock_fail=50', log)
        self.assertFalse([c for c in h.acts if c[2] == 'comment'])
        self.assertEqual(len(h.starts), 1)  # the rest of the pass still ran
        h.fail = ()
        self.assertIn('issue_unblocked=50', h.run())

    def test_failed_list_is_logged_and_the_next_repo_and_the_pass_go_on(self):
        config = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repos=[OTHER_REPO, REPO]))
        h = Harness(lambda repo: [blocked()] if repo == REPO else None)
        log = h.run(config, list_issues=lambda repo: [issue(60, ['ready-for-agent'], BRIEF)] if repo == REPO else [])
        self.assertIn('issue_unblock_list_failed=%s' % OTHER_REPO, log)
        self.assertIn('issue_unblocked=50', log)
        self.assertEqual(len(h.starts), 1)

    def test_failed_comment_is_logged(self):
        log = Harness([blocked()], fail=('comment',)).run()
        self.assertIn('issue_unblocked=50', log)
        self.assertIn('issue_unblock_comment_fail=50', log)

    def test_deadline_stops_before_the_list_and_between_issues(self):
        with patch.object(fw, 'pass_deadline_reached', return_value=True):
            h = Harness([blocked()])
            self.assertIn('issue_scan_deadline', h.run())
        self.assertEqual((h.listed, h.acts), ([], []))
        h = Harness([blocked(), blocked(number=51)])
        with patch.object(fw, 'pass_deadline_reached', side_effect=lambda: bool(h.acts)):
            self.assertIn('issue_scan_deadline', h.run())
        self.assertEqual([c[3] for c in h.acts], ['50', '50'])

    def test_deadline_stops_the_lookups_inside_one_issue(self):
        lookups, acts, log = [], [], []

        def issue_state(_repo, number):
            lookups.append(number)
            return 'CLOSED'

        with patch.object(fw, 'pass_deadline_reached', side_effect=lambda: bool(lookups)):
            fw.unblock_closed_issues([REPO], lambda _repo: [blocked()], issue_state, {}, acts.append, log)
        self.assertEqual(lookups, [10])  # #11 is never asked for
        self.assertEqual(acts, [])
        self.assertIn('issue_unblock_skip=50:unreadable #11', log)

    def test_scan_off_does_nothing(self):
        h = Harness([blocked()])
        h.run(dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], enabled=False)))
        self.assertEqual((h.listed, h.acts), ([], []))

    def test_injected_ready_list_means_no_real_blocked_list(self):
        with patch.object(fw, 'fetch_blocked_issues') as fetch:
            Harness([]).run(list_blocked=None)
        fetch.assert_not_called()

    def test_fetch_asks_for_open_blocked_issues_and_survives_gh_failure(self):
        commands = []

        def fake_run(command, **_kw):
            commands.append(command)
            return subprocess.CompletedProcess(command, 0, stdout='[]', stderr='')

        self.assertEqual(fw.fetch_blocked_issues(REPO, run=fake_run), [])
        fw.fetch_ready_issues(REPO, run=fake_run)
        self.assertEqual(commands[0][commands[0].index('--label') + 1], 'blocked')
        self.assertEqual([w if w != 'blocked' else 'ready-for-agent' for w in commands[0]], commands[1])

        def broken(command, **_kw):
            raise subprocess.CalledProcessError(1, command)

        self.assertIsNone(fw.fetch_blocked_issues(REPO, run=broken))


if __name__ == '__main__':
    unittest.main()
