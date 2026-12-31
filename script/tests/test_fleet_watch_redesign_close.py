"""#3339 (Slice A3): automatic closing of `needs-redesign` PRs in `reconcile_pass` under guards,
commenting with failed Review/Verdict links, moving closing (or first Refs) issues to `needs-triage`
via `issue_state.py`, three-strikes coordinator notice, fail-closed unreadable inputs, and dropping
the legacy `needs redesign` notice in `issue_scan_pass`."""
from __future__ import annotations

import contextlib
import datetime as dt
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'script'))

from test_fleet_watch_reconcile import apply_edits, make_config  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402

HEAD_A = 'a' * 40
HEAD_B = 'b' * 40
REVIEW_FAIL_URL = 'https://github.com/%s/pull/50#issuecomment-1001' % REPO
VERDICT_FAIL_URL = 'https://github.com/%s/pull/50#issuecomment-1002' % REPO


def iso_utc(epoch: float) -> str:
    return dt.datetime.fromtimestamp(epoch, tz=dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def redesign_pr(
    number: int = 50,
    *,
    head: str = HEAD_A,
    branch: str = 'dev/issue-42',
    body: str = 'Closes #42\n',
    labels: tuple[str, ...] = ('needs-redesign',),
    state: str = 'OPEN',
    url: str | None = None,
) -> dict:
    return {
        'number': number,
        'title': 'PR #%d' % number,
        'state': state,
        'isDraft': False,
        'headRefOid': head,
        'headRefName': branch,
        'body': body,
        'labels': [{'name': lbl} for lbl in labels],
        'url': url or ('https://github.com/%s/pull/%d' % (REPO, number)),
    }


def labeled_timeline(labeled_at: float, *, label: str = 'needs-redesign', extra: list[dict] | None = None) -> list[dict]:
    events = [
        {
            'event': 'committed',
            'sha': HEAD_A,
            'committer': {'date': iso_utc(labeled_at - 120)},
        },
        {
            'event': 'labeled',
            'created_at': iso_utc(labeled_at),
            'label': {'name': label},
        },
    ]
    if extra:
        events.extend(extra)
    return events


def default_pr_comments(pr_num: int = 50, head: str = HEAD_A) -> list[dict]:
    return [
        {
            'body': 'Review: FAIL head=%s model=claude-opus\nClass: design agent=claude\n' % head,
            'createdAt': iso_utc(NOW - 1200),
            'url': 'https://github.com/%s/pull/%d#issuecomment-1001' % (REPO, pr_num),
        },
        {
            'body': 'Verdict: FAIL head=%s verifier=qa author=dev agent=claude model=opus\nFailed check.\n' % head,
            'createdAt': iso_utc(NOW - 900),
            'url': 'https://github.com/%s/pull/%d#issuecomment-1002' % (REPO, pr_num),
        },
    ]


def run_reconcile(
    *,
    prs,
    issues,
    workers=(),
    state=None,
    now=NOW,
    timeline_by_pr=None,
    comments_by_key=None,
    issue_by_key=None,
    act_rc=0,
    inventory_ok=True,
    terminal_titles=None,
    terminal_branches=None,
    terminal_list_ok=True,
    records_dir=None,
    pid_alive_fn=None,
    persist_state=None,
):
    acts: list[list[str]] = []
    notices: list = []
    st = {} if state is None else state
    tmap = {} if timeline_by_pr is None else timeline_by_pr
    cmap = {} if comments_by_key is None else comments_by_key
    imap = {} if issue_by_key is None else issue_by_key

    def act(cmd):
        acts.append(list(cmd))
        if callable(act_rc):
            return act_rc(cmd)
        return act_rc

    def fetch_tl(_repo, pr_num):
        return tmap.get(pr_num)

    def fetch_cm(repo, num):
        if (repo, num) in cmap:
            return cmap[(repo, num)]
        return cmap.get(num)

    def fetch_iss(repo, num):
        if (repo, num) in imap:
            return imap[(repo, num)]
        return imap.get(num)

    bits, changed = fw.reconcile_pass(
        make_config(),
        st,
        now,
        list(workers) if workers is not None else None,
        list_open=lambda _r: issues,
        list_prs=lambda _r: prs,
        act=act,
        inventory_ok=inventory_ok,
        terminal_titles=terminal_titles,
        terminal_branches=terminal_branches,
        terminal_list_ok=terminal_list_ok,
        notices_out=notices,
        records_dir=records_dir,
        pid_alive_fn=pid_alive_fn,
        fetch_timeline=fetch_tl,
        fetch_comments=fetch_cm,
        fetch_issue=fetch_iss,
        persist_state=persist_state,
    )
    return bits, changed, acts, notices, st


class HappyPathTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_pr_passing_all_guards_closes_once_keeps_branch_links_fails_and_moves_issue(self):
        pr_row = redesign_pr(50, body='Closes #42\nRefs: #10\n')
        iss42 = issue(42, ['status:進行中', 'P1'], '## Acceptance\n- [ ] works\n')
        iss10 = issue(10, ['tracking', 'P1'], 'Parent\n')
        bits, changed, acts, notices, state = run_reconcile(
            prs=[pr_row],
            issues=[iss42, iss10],
            timeline_by_pr={50: labeled_timeline(NOW - 600)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self.assertIn('redesign_closed=50', bits)
        self.assertIn(REPO, changed)
        self.assertEqual(notices, [])

        closes = [c for c in acts if c[:3] == ['gh', 'pr', 'close']]
        self.assertEqual(len(closes), 1)
        self.assertEqual(closes[0][3], '50')
        self.assertNotIn('--delete-branch', closes[0])
        pr_comment = closes[0][closes[0].index('--comment') + 1]
        self.assertIn(REVIEW_FAIL_URL, pr_comment)
        self.assertIn(VERDICT_FAIL_URL, pr_comment)

        # Issue #42 gets the exact same links and ends with ONLY needs-triage as state label.
        issue_comments = [c for c in acts if c[:4] == ['gh', 'issue', 'comment', '42']]
        self.assertEqual(len(issue_comments), 1)
        iss_body = issue_comments[0][issue_comments[0].index('--body') + 1]
        self.assertIn(REVIEW_FAIL_URL, iss_body)
        self.assertIn(VERDICT_FAIL_URL, iss_body)

        final_labels = apply_edits({'status:進行中', 'P1'}, acts, 42)
        self.assertEqual(final_labels, {'needs-triage', 'P1'})

        # Refs parent #10 is NOT touched because the PR had a closing ref (#42).
        self.assertFalse(any(c[:4] == ['gh', 'issue', 'comment', '10'] for c in acts))
        self.assertFalse(any(c[:4] == ['gh', 'issue', 'edit', '10'] for c in acts))
        self.assertEqual(state['reconcile_redesign_closed']['%s#42' % REPO]['prs'], [50])

    def test_falls_back_to_first_refs_issue_when_pr_closes_none(self):
        pr_row = redesign_pr(51, body='Refs #42\nRefs: #99\n')
        iss42 = issue(42, ['status:進行中', 'P2'], 'body\n')
        iss99 = issue(99, ['status:進行中', 'P2'], 'body\n')
        bits, _ch, acts, _notices, _st = run_reconcile(
            prs=[pr_row],
            issues=[iss42, iss99],
            timeline_by_pr={51: labeled_timeline(NOW - 700)},
            comments_by_key={51: default_pr_comments(51), 42: []},
        )
        self.assertIn('redesign_closed=51', bits)
        self.assertEqual(apply_edits({'status:進行中', 'P2'}, acts, 42), {'needs-triage', 'P2'})
        self.assertTrue(any(c[:4] == ['gh', 'issue', 'comment', '42'] for c in acts))
        # Second Refs (#99) is untouched.
        self.assertFalse(any(c[:4] == ['gh', 'issue', 'comment', '99'] for c in acts))
        self.assertFalse(any(c[:4] == ['gh', 'issue', 'edit', '99'] for c in acts))

    def test_multiple_closing_issues_all_get_links_and_needs_triage(self):
        pr_row = redesign_pr(52, body='Closes #42\nFixes #43\n')
        iss42 = issue(42, ['status:進行中', 'P1'], 'body\n')
        iss43 = issue(43, ['ready-for-agent', 'P2'], 'body\n')
        bits, _ch, acts, _notices, _st = run_reconcile(
            prs=[pr_row],
            issues=[iss42, iss43],
            timeline_by_pr={52: labeled_timeline(NOW - 800)},
            comments_by_key={52: default_pr_comments(52), 42: [], 43: []},
        )
        self.assertIn('redesign_closed=52', bits)
        self.assertEqual(apply_edits({'status:進行中', 'P1'}, acts, 42), {'needs-triage', 'P1'})
        self.assertEqual(apply_edits({'ready-for-agent', 'P2'}, acts, 43), {'needs-triage', 'P2'})
        for num in ('42', '43'):
            self.assertTrue(any(c[:4] == ['gh', 'issue', 'comment', num] for c in acts))

    def test_pr_without_needs_redesign_label_is_ignored(self):
        pr_row = redesign_pr(53, labels=('P1',))
        called = []
        acts = []
        bits, _ch = fw.reconcile_pass(
            make_config(), {}, NOW, [],
            list_open=lambda _r: [issue(42, ['status:進行中', 'P1'], 'b')],
            list_prs=lambda _r: [pr_row],
            act=lambda c: acts.append(c) or 0,
            fetch_timeline=lambda *_a: called.append('tl') or [],
            fetch_comments=lambda *_a: called.append('cm') or [],
        )
        self.assertEqual(called, [])
        self.assertEqual(acts, [])
        self.assertEqual(bits, [])


class GuardTests(unittest.TestCase):
    """Each guard alone keeps the PR open (one test per guard)."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def _assert_held(self, bits, acts, pr_num=50, guard=None):
        self.assertFalse(any(c[:3] == ['gh', 'pr', 'close'] for c in acts), acts)
        self.assertFalse(any(c[:3] == ['gh', 'issue', 'edit'] for c in acts), acts)
        self.assertFalse(any(c[:3] == ['gh', 'issue', 'comment'] for c in acts), acts)
        self.assertNotIn('redesign_closed=%d' % pr_num, bits)
        if guard is not None:
            self.assertIn('redesign_hold=%d:%s' % (pr_num, guard), bits)

    def test_guard_label_younger_than_10_minutes_holds(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 599)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'label_age')

    def test_guard_readded_label_uses_newest_timestamp(self):
        # Labeled 30m ago, unlabeled 20m ago, re-labeled 5m ago -> still < 10m!
        tl = [
            {'event': 'labeled', 'created_at': iso_utc(NOW - 1800), 'label': {'name': 'needs-redesign'}},
            {'event': 'unlabeled', 'created_at': iso_utc(NOW - 1200), 'label': {'name': 'needs-redesign'}},
            {'event': 'labeled', 'created_at': iso_utc(NOW - 300), 'label': {'name': 'needs-redesign'}},
        ]
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: tl},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'label_age')

    def test_guard_push_commit_after_label_holds(self):
        # Commit pushed after the label (even with an older committer date, position after label catches it).
        tl = labeled_timeline(NOW - 900, extra=[
            {'event': 'committed', 'sha': HEAD_B, 'committer': {'date': iso_utc(NOW - 1200)}},
        ])
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: tl},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'pushed')

    def test_guard_force_push_after_label_holds(self):
        tl = labeled_timeline(NOW - 900, extra=[
            {'event': 'head_ref_force_pushed', 'created_at': iso_utc(NOW - 300), 'commit_id': HEAD_B},
        ])
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: tl},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'pushed')

    def test_guard_countersign_at_current_head_holds(self):
        comments = default_pr_comments(50, head=HEAD_A) + [
            {'body': 'Countersign: Elon head=%s reason=keep PR open for follow-up' % HEAD_A, 'createdAt': iso_utc(NOW - 300)},
        ]
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, head=HEAD_A)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: comments, 42: []},
        )
        self._assert_held(bits, acts, 50, 'countersign')

    def test_countersign_at_older_head_or_minimized_does_not_hold(self):
        comments = default_pr_comments(50, head=HEAD_A) + [
            {'body': 'Countersign: Elon head=%s reason=stale head' % HEAD_B, 'createdAt': iso_utc(NOW - 400)},
            {'body': 'Countersign: Elon head=%s reason=hidden' % HEAD_A, 'createdAt': iso_utc(NOW - 300), 'isMinimized': True},
        ]
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, head=HEAD_A)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: comments, 42: []},
        )
        self.assertIn('redesign_closed=50', bits)

    def test_guard_live_worker_on_pr_or_branch_holds(self):
        cases = [
            ('by_pr_number', [{'dispatchId': 'd1', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': REPO, 'githubPullRequestNumber': 50}], None, None),
            ('by_branch', [{'dispatchId': 'd2', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': REPO, 'branch': 'dev/issue-42'}], None, None),
            ('by_terminal_branch', [{'dispatchId': 'd3', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': REPO, 'terminal': 'term_9'}], {'term_9': 'dev/issue-42'}, None),
            ('by_title', [{'dispatchId': 'd4', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': REPO, '_task_title': '#50|qa-sdet'}], None, None),
            # Blocker 1: real remote builder rows carry no PR number, branch, or local terminal — only the issue title.
            ('remote_issue_builder', [{'dispatchId': 'd5', 'dispatchStatus': 'running', 'workerState': 'running', 'server': {'id': 'remote-host'}, '_repo': REPO, '_task_title': '#42|fullstack-dev'}], None, None),
            ('local_issue_builder_no_branch', [{'dispatchId': 'd6', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': REPO, '_task_title': '#42|fullstack-dev'}], None, None),
            ('live_terminal_title_for_issue', [], None, {'#42|fullstack-dev'}),
        ]
        for label, workers, term_branches, term_titles in cases:
            with self.subTest(case=label):
                bits, _ch, acts, _n, _st = run_reconcile(
                    prs=[redesign_pr(50, branch='dev/issue-42')],
                    issues=[issue(42, ['status:進行中', 'P1'], 'b')],
                    workers=workers,
                    terminal_titles=term_titles,
                    terminal_branches=term_branches,
                    timeline_by_pr={50: labeled_timeline(NOW - 900)},
                    comments_by_key={50: default_pr_comments(50), 42: []},
                )
                self._assert_held(bits, acts, 50, 'live_worker')

    def test_guard_unreadable_terminal_list_keeps_pr_open(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, branch='dev/issue-42')],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            terminal_list_ok=False,
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'terminal_list_unreadable')

    def test_guard_in_flight_detached_rework_record_holds(self):
        with tempfile.TemporaryDirectory() as tmp:
            rec_path = Path(tmp) / 'rework-50.json'
            rec_path.write_text(json.dumps({
                'key': 'rework:%s:50:%s' % (REPO, HEAD_A),
                'kind': 'rework',
                'repo': REPO,
                'issue': 50,
                'head': HEAD_A,
                'host': 'local',
                'pid': 99999,
                'begin_time': NOW - 60,
            }))
            bits, _ch, acts, _n, _st = run_reconcile(
                prs=[redesign_pr(50)],
                issues=[issue(42, ['status:進行中', 'P1'], 'b')],
                timeline_by_pr={50: labeled_timeline(NOW - 900)},
                comments_by_key={50: default_pr_comments(50), 42: []},
                records_dir=tmp,
                pid_alive_fn=lambda _pid: True,
            )
            self._assert_held(bits, acts, 50, 'live_worker')

    def test_settled_or_other_repo_worker_does_not_hold(self):
        workers = [
            {'dispatchId': 'd_done', 'dispatchStatus': 'completed', 'terminalState': 'exited', '_repo': REPO, 'branch': 'dev/issue-42'},
            {'dispatchId': 'd_done_remote', 'dispatchStatus': 'completed', 'workerState': 'succeeded', 'server': {'id': 'remote-host'}, '_repo': REPO, '_task_title': '#42|fullstack-dev'},
            {'dispatchId': 'd_other', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': OTHER_REPO, 'githubPullRequestNumber': 50},
            {'dispatchId': 'd_other_issue', 'dispatchStatus': 'running', 'terminalState': 'active', '_repo': OTHER_REPO, '_task_title': '#42|fullstack-dev'},
        ]
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, branch='dev/issue-42')],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            workers=workers,
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self.assertIn('redesign_closed=50', bits)

    def test_guard_owner_label_on_pr_holds(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, labels=('needs-redesign', 'owner'))],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'owner_label')

    def test_guard_owner_label_on_issue_holds(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['owner', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self._assert_held(bits, acts, 50, 'owner_label')

    def test_guard_open_owner_question_on_pr_holds(self):
        comments = default_pr_comments(50) + [
            {'body': 'Context here.\nOwner question: keep screenshot layout?\n', 'createdAt': iso_utc(NOW - 500)},
        ]
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: comments, 42: []},
        )
        self._assert_held(bits, acts, 50, 'owner_question')

    def test_guard_open_owner_question_on_issue_holds(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={
                50: default_pr_comments(50),
                42: [{'body': 'Owner question: approve scope change?', 'createdAt': iso_utc(NOW - 400)}],
            },
        )
        self._assert_held(bits, acts, 50, 'owner_question')

    def test_answered_owner_question_allows_close_while_newer_question_holds(self):
        answered = [
            {'body': 'Owner question: A or B?', 'createdAt': iso_utc(NOW - 500)},
            {'body': 'Owner decision: choose A.', 'createdAt': iso_utc(NOW - 400)},
        ]
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50) + answered, 42: answered},
        )
        self.assertIn('redesign_closed=50', bits)

        # A newer question after an earlier decision holds again.
        reopened = answered + [
            {'body': 'Owner question: what about C?', 'createdAt': iso_utc(NOW - 300)},
        ]
        bits2, _ch2, acts2, _n2, _st2 = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: reopened},
        )
        self._assert_held(bits2, acts2, 50, 'owner_question')

        # Same-comment decision is NOT a later comment -> still holds.
        same_comment = [
            {'body': 'Owner decision: old\nOwner question: new?', 'createdAt': iso_utc(NOW - 300)},
        ]
        bits3, _ch3, acts3, _n3, _st3 = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50) + same_comment, 42: []},
        )
        self._assert_held(bits3, acts3, 50, 'owner_question')


class FailurePathTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_unreadable_timeline_keeps_pr_open(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: None},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self.assertIn('redesign_hold=50:timeline_unreadable', bits)
        self.assertEqual(acts, [])

    def test_missing_or_stale_label_event_on_timeline_keeps_pr_open(self):
        for case, tl in (
            ('missing_event', [{'event': 'committed', 'sha': HEAD_A}]),
            ('bad_timestamp', [{'event': 'labeled', 'created_at': 'not-a-date', 'label': {'name': 'needs-redesign'}}]),
            ('stale_unlabeled', [
                {'event': 'labeled', 'created_at': iso_utc(NOW - 1200), 'label': {'name': 'needs-redesign'}},
                {'event': 'unlabeled', 'created_at': iso_utc(NOW - 1100), 'label': {'name': 'needs-redesign'}},
            ]),
        ):
            with self.subTest(case=case):
                bits, _ch, acts, _n, _st = run_reconcile(
                    prs=[redesign_pr(50)],
                    issues=[issue(42, ['status:進行中', 'P1'], 'b')],
                    timeline_by_pr={50: tl},
                    comments_by_key={50: default_pr_comments(50), 42: []},
                )
                self.assertIn('redesign_hold=50:label_time_unknown', bits)
                self.assertEqual(acts, [])

    def test_unreadable_pr_comments_keeps_pr_open(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: None, 42: []},
        )
        self.assertIn('redesign_hold=50:comments_unreadable', bits)
        self.assertEqual(acts, [])

    def test_unreadable_issue_comments_keeps_pr_open(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: None},
        )
        self.assertIn('redesign_hold=50:issue_comments_unreadable', bits)
        self.assertEqual(acts, [])

    def test_unreadable_target_issue_keeps_pr_open(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, body='Closes #999\n')],
            issues=[],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 999: []},
            issue_by_key={999: None},
        )
        self.assertIn('redesign_hold=50:issue_unreadable', bits)
        self.assertEqual(acts, [])

    def test_unreadable_worker_list_keeps_pr_open(self):
        for inv_ok, workers in ((False, []), (True, None)):
            with self.subTest(inventory_ok=inv_ok, workers=workers):
                bits, _ch, acts, _n, _st = run_reconcile(
                    prs=[redesign_pr(50)],
                    issues=[issue(42, ['status:進行中', 'P1'], 'b')],
                    workers=workers,
                    inventory_ok=inv_ok,
                    timeline_by_pr={50: labeled_timeline(NOW - 900)},
                    comments_by_key={50: default_pr_comments(50), 42: []},
                )
                self.assertIn('reconcile_skipped=inventory', bits)
                self.assertEqual(acts, [])

    def test_missing_head_sha_keeps_pr_open(self):
        bits, _ch, acts, _n, _st = run_reconcile(
            prs=[redesign_pr(50, head='')],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
        )
        self.assertIn('redesign_hold=50:head_unreadable', bits)
        self.assertEqual(acts, [])

    def test_failed_close_leaves_issue_unchanged_and_next_pass_retries(self):
        state = {}
        # Pass 1: gh pr close fails (exit 1).
        bits1, ch1, acts1, notices1, state = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            state=state,
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
            act_rc=lambda cmd: 1 if cmd[:3] == ['gh', 'pr', 'close'] else 0,
        )
        self.assertIn('redesign_close_fail=50', bits1)
        self.assertNotIn('redesign_closed=50', bits1)
        self.assertEqual(ch1, set())
        self.assertEqual(notices1, [])
        self.assertEqual([c[:3] for c in acts1], [['gh', 'pr', 'close']])
        self.assertEqual(state.get('reconcile_redesign_closed'), {})

        # Pass 2: gh pr close succeeds -> closes PR and moves issue #42 to needs-triage.
        bits2, ch2, acts2, _notices2, state = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            state=state,
            now=NOW + 300,
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
            act_rc=0,
        )
        self.assertIn('redesign_closed=50', bits2)
        self.assertIn(REPO, ch2)
        self.assertEqual(apply_edits({'status:進行中', 'P1'}, acts2, 42), {'needs-triage', 'P1'})
        self.assertEqual(state['reconcile_redesign_closed']['%s#42' % REPO]['prs'], [50])

    def test_failed_post_close_issue_update_persists_retries_and_blocks_orphan_requeue(self):
        state = {}
        persisted = []

        # Pass 1: PR #50 closes, but both issue comment and issue label edit fail.
        def fail_issue_ops(cmd):
            if cmd[:3] in (['gh', 'issue', 'comment'], ['gh', 'issue', 'edit']):
                return 1
            return 0

        bits1, _ch1, acts1, _n1, state = run_reconcile(
            prs=[redesign_pr(50)],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            state=state,
            timeline_by_pr={50: labeled_timeline(NOW - 900)},
            comments_by_key={50: default_pr_comments(50), 42: []},
            act_rc=fail_issue_ops,
            persist_state=lambda: persisted.append(json.dumps(state, sort_keys=True)),
        )
        self.assertIn('redesign_closed=50', bits1)
        self.assertIn('redesign_comment_fail=42', bits1)
        self.assertIn('redesign_issue_move_fail=42', bits1)
        self.assertGreaterEqual(len(persisted), 2)
        pkey = '%s#42:50' % REPO
        self.assertIn(pkey, state['reconcile_redesign_pending'])
        self.assertTrue(state['reconcile_redesign_pending'][pkey]['needs_comment'])
        self.assertTrue(state['reconcile_redesign_pending'][pkey]['needs_move'])

        # Pass 2: PR #50 is now closed (prs=[]). Comment succeeds, edit still fails ->
        # issue #42 MUST NOT be requeued to ready-for-agent by the orphan step!
        bits2, _ch2, acts2, _n2, state = run_reconcile(
            prs=[],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            state=state,
            now=NOW + 300,
            act_rc=lambda cmd: 1 if cmd[:3] == ['gh', 'issue', 'edit'] else 0,
            persist_state=lambda: persisted.append(json.dumps(state, sort_keys=True)),
        )
        self.assertIn('redesign_issue_move_fail=42', bits2)
        self.assertFalse(any('ready-for-agent' in c for c in acts2), acts2)
        self.assertEqual([c[:4] for c in acts2 if c[:3] == ['gh', 'issue', 'comment']], [['gh', 'issue', 'comment', '42']])
        self.assertFalse(state['reconcile_redesign_pending'][pkey]['needs_comment'])
        self.assertTrue(state['reconcile_redesign_pending'][pkey]['needs_move'])

        # Pass 3: still no open PR; edit succeeds -> moves to needs-triage WITHOUT re-commenting and clears pending.
        bits3, ch3, acts3, _n3, state = run_reconcile(
            prs=[],
            issues=[issue(42, ['status:進行中', 'P1'], 'b')],
            state=state,
            now=NOW + 600,
            act_rc=0,
            persist_state=lambda: persisted.append(json.dumps(state, sort_keys=True)),
        )
        self.assertIn('redesign_pending_done=42', bits3)
        self.assertIn(REPO, ch3)
        self.assertFalse(any(c[:3] == ['gh', 'issue', 'comment'] for c in acts3), acts3)
        self.assertEqual(apply_edits({'status:進行中', 'P1'}, acts3, 42), {'needs-triage', 'P1'})
        self.assertEqual(state['reconcile_redesign_pending'], {})

    def test_tracking_refs_parent_logs_move_refused_and_clears_pending(self):
        state = {}
        bits, _ch, acts, _n, state = run_reconcile(
            prs=[redesign_pr(55, body='Refs #10\n')],
            issues=[issue(10, ['tracking', 'P1'], 'Parent\n')],
            state=state,
            timeline_by_pr={55: labeled_timeline(NOW - 900)},
            comments_by_key={55: default_pr_comments(55), 10: []},
        )
        self.assertIn('redesign_closed=55', bits)
        self.assertIn('redesign_issue_move_refused=10', bits)
        self.assertTrue(any(c[:4] == ['gh', 'issue', 'comment', '10'] for c in acts))
        self.assertFalse(any(c[:4] == ['gh', 'issue', 'edit', '10'] for c in acts))
        self.assertEqual(state['reconcile_redesign_pending'], {})


class ThreeStrikesTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_third_closed_pr_for_one_issue_sends_exactly_one_notice_with_links(self):
        state = {}
        all_notices = []
        for idx, pr_num in enumerate((101, 102, 103, 104), start=1):
            bits, _ch, _acts, notices, state = run_reconcile(
                prs=[redesign_pr(pr_num, branch='dev/issue-42-%d' % idx)],
                issues=[issue(42, ['status:進行中', 'P1'], 'b')],
                state=state,
                now=NOW + idx * 1000,
                timeline_by_pr={pr_num: labeled_timeline(NOW + idx * 1000 - 900)},
                comments_by_key={pr_num: default_pr_comments(pr_num), 42: []},
            )
            self.assertIn('redesign_closed=%d' % pr_num, bits)
            if idx in (1, 2):
                self.assertEqual(notices, [], 'no notice on strike %d' % idx)
            elif idx == 3:
                self.assertEqual(len(notices), 1)
                self.assertIsInstance(notices[0], fw.Urgent)
                self.assertIn('%s#42' % REPO, notices[0])
                self.assertIn('#101', notices[0])
                self.assertIn('#102', notices[0])
                self.assertIn('#103', notices[0])
                self.assertIn('pull/101#issuecomment-1001', notices[0])
                self.assertIn('pull/103#issuecomment-1002', notices[0])
                self.assertIn('redesign_three_strikes=42', bits)
            else:
                # 4th PR does not resend the three-strikes notice.
                self.assertEqual(notices, [])
            all_notices.extend(notices)
        self.assertEqual(len(all_notices), 1)


class FetcherAndLegacyNoticeTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_fetch_pr_timeline_and_comments_and_issue_cli_fallback_and_errors(self):
        # Paginated slurp output (list of pages).
        tl_pages = [[{'event': 'labeled', 'created_at': iso_utc(NOW - 900), 'label': {'name': 'needs-redesign'}}]]
        cm_pages = [[{'body': 'Review: FAIL head=%s' % HEAD_A, 'created_at': iso_utc(NOW - 1000), 'html_url': REVIEW_FAIL_URL}]]
        iss_json = {'number': 42, 'state': 'OPEN', 'body': 'b', 'labels': [{'name': 'status:進行中'}]}

        def ok_run(cmd, **_kw):
            text = ' '.join(cmd)
            if 'timeline' in text:
                return subprocess.CompletedProcess(cmd, 0, json.dumps(tl_pages), '')
            if 'comments' in text:
                return subprocess.CompletedProcess(cmd, 0, json.dumps(cm_pages), '')
            return subprocess.CompletedProcess(cmd, 0, json.dumps(iss_json), '')

        tl = fw.fetch_pr_timeline(REPO, 50, run=ok_run)
        self.assertEqual(len(tl), 1)
        cm = fw.fetch_issue_comments(REPO, 50, run=ok_run)
        self.assertEqual(len(cm), 1)
        self.assertEqual(cm[0]['url'], REVIEW_FAIL_URL)
        iss = fw.fetch_issue_row(REPO, 42, run=ok_run)
        self.assertEqual(iss['number'], 42)

        def fail_run(cmd, **_kw):
            return subprocess.CompletedProcess(cmd, 1, '', 'boom')

        self.assertIsNone(fw.fetch_pr_timeline(REPO, 50, run=fail_run))
        self.assertIsNone(fw.fetch_issue_comments(REPO, 50, run=fail_run))
        self.assertIsNone(fw.fetch_issue_row(REPO, 42, run=fail_run))

    def test_fetch_tracking_prs_requests_fields_needed_by_reconcile(self):
        seen = []

        def run(cmd, **_kw):
            seen.extend(cmd[cmd.index('--json') + 1].split(','))
            return subprocess.CompletedProcess(cmd, 0, '[]', '')

        fw.fetch_tracking_prs(REPO, run=run)
        needed = {'number', 'title', 'body', 'headRefName', 'headRefOid', 'state', 'labels', 'isDraft', 'url'}
        self.assertEqual(needed - set(seen), set())

    def test_rework_cap_adds_label_without_sending_legacy_needs_redesign_notice(self):
        state = {'issue_scan_rework_rounds': {REPO: {'10': 2}}}
        pr_row = {
            'number': 10, 'state': 'OPEN', 'isDraft': False,
            'headRefOid': HEAD_A, 'headRefName': 'dev/issue-42',
            'body': 'Closes #42\n', 'labels': [],
            'comments': [{'body': 'Checks: FAIL head=%s' % HEAD_A}],
            'statusCheckRollup': [],
        }
        edits = []
        notices, bits = fw.issue_scan_pass(
            make_config(), state, NOW, [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=lambda c: edits.append(c) or 0,
        )
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'edit'] and 'needs-redesign' in c for c in edits))
        self.assertIn('rework_cap=10', bits)
        self.assertFalse(any('needs redesign' in str(n) for n in notices))

    def test_rework_cap_label_failure_retries_on_next_pass_until_labeled(self):
        state = {'issue_scan_rework_rounds': {REPO: {'10': 2}}}
        pr_row = {
            'number': 10, 'state': 'OPEN', 'isDraft': False,
            'headRefOid': HEAD_A, 'headRefName': 'dev/issue-42',
            'body': 'Closes #42\n', 'labels': [],
            'comments': [{'body': 'Checks: FAIL head=%s' % HEAD_A}],
            'statusCheckRollup': [],
        }
        edits1, starts1 = [], []
        notices1, bits1 = fw.issue_scan_pass(
            make_config(), state, NOW, [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda c: starts1.append(c) or 0,
            act=lambda c: edits1.append(c) or 1,
        )
        self.assertEqual(starts1, [])
        self.assertEqual(len(edits1), 1)
        self.assertIn('rework_cap_label_fail=10', bits1)
        self.assertFalse(state.get('issue_scan_rework_escalated', {}).get(REPO, {}).get('10'))
        self.assertFalse(any('needs redesign' in str(n) for n in notices1))

        # Pass 2: label write succeeds -> escalated is now recorded.
        edits2, starts2 = [], []
        _notices2, bits2 = fw.issue_scan_pass(
            make_config(), state, NOW + 300, [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda c: starts2.append(c) or 0,
            act=lambda c: edits2.append(c) or 0,
        )
        self.assertEqual(starts2, [])
        self.assertEqual(len(edits2), 1)
        self.assertIn('needs-redesign', edits2[0])
        self.assertNotIn('rework_cap_label_fail=10', bits2)
        self.assertTrue(state['issue_scan_rework_escalated'][REPO]['10'])

        # Pass 3: already escalated -> no duplicate edit.
        edits3 = []
        fw.issue_scan_pass(
            make_config(), state, NOW + 600, [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=lambda c: edits3.append(c) or 0,
        )
        self.assertEqual(edits3, [])

    def test_main_forwards_reconcile_three_strikes_notice_to_deliver_notices(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'cfg.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
                'worker_stall': {'label_repo': REPO},
            }))
            delivered = []
            seen_kwargs = {}

            def rec_stub(*_a, **kwargs):
                seen_kwargs.update(kwargs)
                if kwargs.get('notices_out') is not None:
                    kwargs['notices_out'].append(fw.Urgent('Three strikes (needs-redesign): %s#42' % REPO))
                if kwargs.get('changed_out') is not None:
                    kwargs['changed_out'].add(REPO)
                return ['redesign_closed=103', 'redesign_three_strikes=42'], {REPO}

            def rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {'workers': [], 'terminals': [], 'tasks': [], 'worktrees': []}

            with fleet_watch_test_env.isolated_main_env(directory), contextlib.ExitStack() as stack:
                stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                stack.enter_context(patch.object(fw, 'alerts', return_value=[]))
                stack.enter_context(patch.object(fw, 'fetch_prs', return_value=[]))
                stack.enter_context(patch.object(fw, 'reconcile_pass', side_effect=rec_stub))
                stack.enter_context(patch.object(fw, 'open_handoff_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'worker_stall_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'babysit_pass', return_value=([], [], [])))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'deliver_notices', side_effect=lambda _c, _s, items, *_a, **_k: delivered.extend(items)))
                stack.enter_context(patch.object(fw, 'finish_pass', return_value=None))
                stack.enter_context(patch.object(fw, 'github_rate_limit_remaining', return_value=5000))
                stack.enter_context(patch.object(fw, 'agy_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_health_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'local_network_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_model_limit_detect', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'claude_model_limit_restart', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'start_unknown_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'quiet_ready_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_terminal_sweep', return_value=[]))
                stack.enter_context(patch.object(fw, 'idle_seat_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)

            self.assertTrue(any('Three strikes (needs-redesign)' in str(n) for n in delivered))
            self.assertIs(seen_kwargs.get('terminal_list_ok'), True)
            self.assertTrue(callable(seen_kwargs.get('persist_state')))


if __name__ == '__main__':
    unittest.main()
