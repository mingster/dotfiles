"""#3339 (Slice A3): auto-close needs-redesign PRs in reconcile under five guards,
keep the branch, link failed Reviews/Verdicts on PR and issue, move issue to needs-triage
through issue_state.py, send one three-strikes coordinator notice, fail closed on unreadable
guards or close failures, and drop the rework_cap needs-redesign notice."""
from __future__ import annotations

import datetime as dt
import json
import os
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'script'))
import issue_state  # noqa: E402

from test_fleet_watch_1788 import BRIEF  # noqa: E402
from test_fleet_watch_reconcile import apply_edits, make_config  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402

HEAD_A = 'a' * 40
HEAD_B = 'b' * 40
HEAD_OLD = '9' * 40


def iso_at(epoch):
    return dt.datetime.fromtimestamp(epoch, tz=dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def redesign_pr(
    pr_num=501,
    *,
    head=HEAD_A,
    branch='dev/issue-42',
    body='Closes #42\n',
    labels=('needs-redesign',),
    state='OPEN',
):
    return {
        'number': pr_num,
        'title': 'feat: attempt %d' % pr_num,
        'state': state,
        'isDraft': False,
        'headRefOid': head,
        'headRefName': branch,
        'body': body,
        'labels': [{'name': lbl} for lbl in labels],
    }


def clean_timeline(*, labeled_at=NOW - 600, committed_at=NOW - 1200, head=HEAD_A, label='needs-redesign'):
    return [
        {
            'event': 'committed',
            'sha': head,
            'committer': {'date': iso_at(committed_at)},
        },
        {
            'event': 'labeled',
            'label': {'name': label},
            'created_at': iso_at(labeled_at),
        },
    ]


def fail_comments(pr_num=501, *, head1=HEAD_OLD, head2=HEAD_A):
    return [
        {
            'body': 'Review: FAIL head=%s model=opus\nClass: design agent=claude\nBroken.' % head1,
            'createdAt': iso_at(NOW - 1800),
            'url': 'https://github.com/%s/pull/%d#issuecomment-1001' % (REPO, pr_num),
            'isMinimized': False,
        },
        {
            'body': 'Verdict: FAIL head=%s verifier=v1 author=b1\nStill broken.' % head2,
            'createdAt': iso_at(NOW - 700),
            'url': 'https://github.com/%s/pull/%d#issuecomment-1002' % (REPO, pr_num),
            'isMinimized': False,
        },
    ]


def run_reconcile(
    *,
    issues=None,
    prs=None,
    workers=(),
    state=None,
    now=NOW,
    inventory_ok=True,
    terminal_list_ok=True,
    terminal_titles=None,
    terminal_branches=None,
    timeline=None,
    pr_comments=None,
    issue_comments=None,
    issue_meta=None,
    act=None,
):
    acts = []
    notices = []
    state = {} if state is None else state
    runner = act if act is not None else (lambda cmd: acts.append(cmd) or 0)
    tl_fn = timeline if callable(timeline) else (lambda _r, _n: clean_timeline() if timeline is None else timeline)
    pc_fn = pr_comments if callable(pr_comments) else (lambda _r, n: fail_comments(n) if pr_comments is None else pr_comments)
    ic_fn = issue_comments if callable(issue_comments) else (lambda _r, _n: [] if issue_comments is None else issue_comments)
    im_fn = issue_meta if callable(issue_meta) else (lambda _r, _n: None)
    bits, changed = fw.reconcile_pass(
        make_config(),
        state,
        now,
        workers,
        list_open=lambda _r: list(issues) if issues is not None else [issue(42, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF)],
        list_prs=lambda _r: list(prs) if prs is not None else [redesign_pr()],
        act=runner,
        inventory_ok=inventory_ok,
        terminal_list_ok=terminal_list_ok,
        terminal_titles=terminal_titles,
        terminal_branches=terminal_branches,
        pr_timeline=tl_fn,
        pr_comments=pc_fn,
        issue_comments=ic_fn,
        issue_meta=im_fn,
        notices_out=notices,
    )
    return bits, changed, acts, notices, state


class RedesignAutoCloseHappyPathTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_pr_passing_every_guard_closes_once_keeps_branch_and_moves_issue_to_needs_triage(self):
        bits, changed, acts, notices, _state = run_reconcile()

        self.assertIn('redesign_closed=501', bits)
        self.assertIn(REPO, changed)
        self.assertEqual(notices, [])

        closes = [c for c in acts if c[:3] == ['gh', 'pr', 'close']]
        self.assertEqual(len(closes), 1, acts)
        close_cmd = closes[0]
        self.assertEqual(close_cmd[3], '501')
        self.assertNotIn('--delete-branch', close_cmd)
        pr_comment = close_cmd[close_cmd.index('--comment') + 1]
        self.assertIn('https://github.com/%s/pull/501#issuecomment-1001' % REPO, pr_comment)
        self.assertIn('https://github.com/%s/pull/501#issuecomment-1002' % REPO, pr_comment)

        issue_comments = [c for c in acts if c[:3] == ['gh', 'issue', 'comment'] and c[3] == '42']
        self.assertEqual(len(issue_comments), 1, acts)
        issue_body = issue_comments[0][issue_comments[0].index('--body') + 1]
        self.assertIn('https://github.com/%s/pull/501#issuecomment-1001' % REPO, issue_body)
        self.assertIn('https://github.com/%s/pull/501#issuecomment-1002' % REPO, issue_body)

        final_labels = apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts, 42)
        self.assertEqual(issue_state.current_states(final_labels), ['needs-triage'])
        self.assertIn('P1', final_labels)

    def test_multiple_closing_issues_all_updated_and_refs_ignored_when_closing_present(self):
        pr_row = redesign_pr(body='Closes #42\nFixes #43\nRefs #99\n')
        issues = [
            issue(42, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF),
            issue(43, [fw.ISSUE_CLAIM_LABEL, 'P2'], BRIEF),
            issue(99, ['tracking', 'P1'], BRIEF),
        ]
        bits, _changed, acts, _notices, _state = run_reconcile(issues=issues, prs=[pr_row])
        self.assertIn('redesign_closed=501', bits)
        self.assertEqual(issue_state.current_states(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts, 42)), ['needs-triage'])
        self.assertEqual(issue_state.current_states(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P2'], acts, 43)), ['needs-triage'])
        self.assertEqual(issue_state.current_states(apply_edits(['tracking', 'P1'], acts, 99)), ['tracking'])
        commented = {c[3] for c in acts if c[:3] == ['gh', 'issue', 'comment']}
        self.assertEqual(commented, {'42', '43'})

    def test_falls_back_to_first_refs_issue_when_pr_closes_none(self):
        pr_row = redesign_pr(body='Refs #42, #99\nAlso Refs #100\n')
        issues = [
            issue(42, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF),
            issue(99, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF),
        ]
        bits, _changed, acts, _notices, _state = run_reconcile(issues=issues, prs=[pr_row])
        self.assertIn('redesign_closed=501', bits)
        self.assertEqual(issue_state.current_states(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts, 42)), ['needs-triage'])
        commented = {c[3] for c in acts if c[:3] == ['gh', 'issue', 'comment']}
        self.assertEqual(commented, {'42'})

    def test_closed_pr_is_not_reprocessed_after_leaving_open_list(self):
        state = {}
        bits1, _c1, acts1, _n1, state = run_reconcile(state=state)
        self.assertIn('redesign_closed=501', bits1)
        self.assertEqual(len([c for c in acts1 if c[:3] == ['gh', 'pr', 'close']]), 1)

        bits2, _c2, acts2, _n2, state = run_reconcile(
            issues=[issue(42, ['needs-triage', 'P1'], BRIEF)],
            prs=[],
            state=state,
        )
        self.assertEqual(bits2, [])
        self.assertEqual(acts2, [])


class RedesignGuardsTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_guard_label_younger_than_10_minutes_holds(self):
        bits, _c, acts, _n, _s = run_reconcile(
            timeline=clean_timeline(labeled_at=NOW - 599, committed_at=NOW - 900),
        )
        self.assertIn('redesign_hold=501:wait', bits)
        self.assertEqual(acts, [])

    def test_guard_push_committed_after_label_holds(self):
        tl = [
            {'event': 'committed', 'sha': HEAD_OLD, 'committer': {'date': iso_at(NOW - 1200)}},
            {'event': 'labeled', 'label': {'name': 'needs-redesign'}, 'created_at': iso_at(NOW - 900)},
            {'event': 'committed', 'sha': HEAD_A, 'committer': {'date': iso_at(NOW - 300)}},
        ]
        bits, _c, acts, _n, _s = run_reconcile(timeline=tl)
        self.assertIn('redesign_hold=501:push', bits)
        self.assertEqual(acts, [])

    def test_guard_force_push_after_label_holds(self):
        tl = [
            {'event': 'committed', 'sha': HEAD_OLD, 'committer': {'date': iso_at(NOW - 1200)}},
            {'event': 'labeled', 'label': {'name': 'needs-redesign'}, 'created_at': iso_at(NOW - 900)},
            {'event': 'head_ref_force_pushed', 'after_commit': {'sha': HEAD_A}, 'created_at': iso_at(NOW - 200)},
        ]
        bits, _c, acts, _n, _s = run_reconcile(timeline=tl)
        self.assertIn('redesign_hold=501:push', bits)
        self.assertEqual(acts, [])

    def test_guard_head_sha_absent_from_pre_label_commits_holds(self):
        tl = clean_timeline(labeled_at=NOW - 900, committed_at=NOW - 1200, head=HEAD_OLD)
        bits, _c, acts, _n, _s = run_reconcile(prs=[redesign_pr(head=HEAD_A)], timeline=tl)
        self.assertIn('redesign_hold=501:push', bits)
        self.assertEqual(acts, [])

    def test_guard_countersign_at_current_head_holds(self):
        comments = fail_comments() + [{
            'body': 'Countersign: Elon head=%s reason=owner requested merge' % HEAD_A,
            'createdAt': iso_at(NOW - 300),
            'url': 'https://github.com/%s/pull/501#issuecomment-2001' % REPO,
            'isMinimized': False,
        }]
        bits, _c, acts, _n, _s = run_reconcile(pr_comments=comments)
        self.assertIn('redesign_hold=501:countersign', bits)
        self.assertEqual(acts, [])

    def test_countersign_for_older_head_does_not_hold(self):
        comments = fail_comments() + [{
            'body': 'Countersign: Elon head=%s reason=older head' % HEAD_OLD,
            'createdAt': iso_at(NOW - 1500),
            'url': 'https://github.com/%s/pull/501#issuecomment-2001' % REPO,
            'isMinimized': False,
        }]
        bits, _c, acts, _n, _s = run_reconcile(pr_comments=comments)
        self.assertIn('redesign_closed=501', bits)
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'close'] for c in acts))

    def test_guard_live_worker_on_pr_holds(self):
        worker = {
            'dispatchId': 'disp_pr_501',
            'dispatchStatus': 'running',
            'terminalState': 'active',
            '_task_title': '#501|qa-sdet',
            '_repo': REPO,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }
        bits, _c, acts, _n, _s = run_reconcile(workers=[worker])
        self.assertIn('redesign_hold=501:live_worker', bits)
        self.assertEqual(acts, [])

    def test_guard_live_worker_on_branch_holds(self):
        worker = {
            'dispatchId': 'disp_branch_42',
            'dispatchStatus': 'running',
            'terminalState': 'active',
            'branch': 'dev/issue-42',
            '_repo': REPO,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }
        bits, _c, acts, _n, _s = run_reconcile(workers=[worker])
        self.assertIn('redesign_hold=501:live_worker', bits)
        self.assertEqual(acts, [])

    def test_guard_live_worker_via_terminal_branch_map_holds(self):
        worker = {
            'dispatchId': 'disp_term_42',
            'dispatchStatus': 'running',
            'terminalState': 'active',
            'terminal': 'term_42',
            '_repo': REPO,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }
        bits, _c, acts, _n, _s = run_reconcile(
            workers=[worker],
            terminal_branches={'term_42': 'dev/issue-42'},
        )
        self.assertIn('redesign_hold=501:live_worker', bits)
        self.assertEqual(acts, [])

    def test_completed_worker_on_branch_does_not_hold(self):
        worker = {
            'dispatchId': 'disp_done_42',
            'dispatchStatus': 'completed',
            'terminalState': 'closed',
            'branch': 'dev/issue-42',
            '_repo': REPO,
        }
        bits, _c, acts, _n, _s = run_reconcile(workers=[worker])
        self.assertIn('redesign_closed=501', bits)
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'close'] for c in acts))

    def test_guard_remote_issue_titled_builder_without_branch_holds(self):
        worker = {
            'dispatchId': 'disp_remote_42',
            'dispatchStatus': 'running',
            'terminalState': 'active',
            '_task_title': '#42|fullstack-dev',
            '_repo': REPO,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'remote-mac'}},
        }
        bits, _c, acts, _n, _s = run_reconcile(workers=[worker])
        self.assertIn('redesign_hold=501:live_worker', bits)
        self.assertEqual(acts, [])

    def test_guard_live_terminal_title_for_target_issue_holds(self):
        bits, _c, acts, _n, _s = run_reconcile(terminal_titles=['#42|fullstack-dev'])
        self.assertIn('redesign_hold=501:live_worker', bits)
        self.assertEqual(acts, [])

    def test_remote_issue_titled_builder_in_other_repo_does_not_hold(self):
        worker = {
            'dispatchId': 'disp_other_42',
            'dispatchStatus': 'running',
            'terminalState': 'active',
            '_task_title': '#42|fullstack-dev',
            '_repo': OTHER_REPO,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'remote-mac'}},
        }
        bits, _c, acts, _n, _s = run_reconcile(workers=[worker])
        self.assertIn('redesign_closed=501', bits)
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'close'] for c in acts))

    def test_guard_unreadable_terminal_list_fails_closed(self):
        bits, _c, acts, _n, _s = run_reconcile(terminal_list_ok=False)
        self.assertIn('redesign_hold=501:terminals', bits)
        self.assertEqual(acts, [])

    def test_guard_pr_owner_label_holds(self):
        bits, _c, acts, _n, _s = run_reconcile(
            prs=[redesign_pr(labels=('needs-redesign', 'owner'))],
        )
        self.assertIn('redesign_hold=501:owner_label', bits)
        self.assertEqual(acts, [])

    def test_guard_issue_owner_label_holds(self):
        bits, _c, acts, _n, _s = run_reconcile(
            issues=[issue(42, ['owner', 'P1'], BRIEF)],
        )
        self.assertIn('redesign_hold=501:owner_label', bits)
        self.assertEqual(acts, [])

    def test_guard_open_owner_question_on_pr_holds(self):
        comments = fail_comments() + [{
            'body': 'Context line.\nOwner question: should we keep this UI?',
            'createdAt': iso_at(NOW - 400),
            'isMinimized': False,
        }]
        bits, _c, acts, _n, _s = run_reconcile(pr_comments=comments)
        self.assertIn('redesign_hold=501:owner_question', bits)
        self.assertEqual(acts, [])

    def test_answered_owner_question_on_pr_allows_close(self):
        comments = fail_comments() + [
            {'body': 'Owner question: keep or drop?', 'createdAt': iso_at(NOW - 500), 'isMinimized': False},
            {'body': 'Owner decision 2026-12-30: drop it.', 'createdAt': iso_at(NOW - 200), 'isMinimized': False},
        ]
        bits, _c, acts, _n, _s = run_reconcile(pr_comments=comments)
        self.assertIn('redesign_closed=501', bits)
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'close'] for c in acts))

    def test_guard_open_owner_question_on_issue_holds(self):
        icomments = [
            {'body': 'Owner decision: earlier choice', 'createdAt': iso_at(NOW - 1000), 'isMinimized': False},
            {'body': 'Owner question: new open question', 'createdAt': iso_at(NOW - 300), 'isMinimized': False},
        ]
        bits, _c, acts, _n, _s = run_reconcile(issue_comments=icomments)
        self.assertIn('redesign_hold=501:owner_question', bits)
        self.assertEqual(acts, [])

    def test_answered_owner_question_on_issue_allows_close(self):
        icomments = [
            {'body': 'Owner question: pick A or B', 'createdAt': iso_at(NOW - 500), 'isMinimized': False},
            {'body': 'Owner decision: pick A.', 'createdAt': iso_at(NOW - 200), 'isMinimized': False},
        ]
        bits, _c, acts, _n, _s = run_reconcile(issue_comments=icomments)
        self.assertIn('redesign_closed=501', bits)
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'close'] for c in acts))


class RedesignFailurePathsTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_unreadable_timeline_keeps_pr_open(self):
        bits, _c, acts, _n, _s = run_reconcile(timeline=lambda _r, _n: None)
        self.assertIn('redesign_hold=501:timeline', bits)
        self.assertEqual(acts, [])

    def test_timeline_without_needs_redesign_event_keeps_pr_open(self):
        bits, _c, acts, _n, _s = run_reconcile(timeline=[{'event': 'committed', 'sha': HEAD_A, 'committer': {'date': iso_at(NOW - 1000)}}])
        self.assertIn('redesign_hold=501:timeline', bits)
        self.assertEqual(acts, [])

    def test_unreadable_pr_comments_keeps_pr_open(self):
        bits, _c, acts, _n, _s = run_reconcile(pr_comments=lambda _r, _n: None)
        self.assertIn('redesign_hold=501:comments', bits)
        self.assertEqual(acts, [])

    def test_unreadable_issue_comments_keeps_pr_open(self):
        bits, _c, acts, _n, _s = run_reconcile(issue_comments=lambda _r, _n: None)
        self.assertIn('redesign_hold=501:issue_comments', bits)
        self.assertEqual(acts, [])

    def test_unreadable_cross_repo_issue_keeps_pr_open(self):
        bits, _c, acts, _n, _s = run_reconcile(
            prs=[redesign_pr(body='Closes %s#77\n' % OTHER_REPO)],
            issue_meta=lambda _r, _n: None,
        )
        self.assertIn('redesign_hold=501:issue', bits)
        self.assertEqual(acts, [])

    def test_unreadable_worker_list_keeps_pr_open(self):
        for workers, inv_ok in ((None, True), ([], False)):
            with self.subTest(workers=workers, inv_ok=inv_ok):
                bits, _c, acts, _n, _s = run_reconcile(workers=workers, inventory_ok=inv_ok)
                self.assertIn('reconcile_skipped=inventory', bits)
                self.assertEqual(acts, [])

    def test_failed_close_leaves_issue_unchanged_and_retries_next_pass(self):
        state = {}
        acts1 = []

        def fail_close(cmd):
            acts1.append(cmd)
            return 1 if cmd[:3] == ['gh', 'pr', 'close'] else 0

        bits1, changed1, _a, notices1, state = run_reconcile(state=state, act=fail_close)
        self.assertIn('redesign_hold=501:close_failed', bits1)
        self.assertEqual(changed1, set())
        self.assertEqual(notices1, [])
        self.assertEqual([c for c in acts1 if c[:3] == ['gh', 'issue', 'edit']], [])
        self.assertEqual([c for c in acts1 if c[:3] == ['gh', 'issue', 'comment']], [])
        self.assertEqual(state.get('reconcile_redesign_closed', {}), {})

        # Next pass succeeds.
        bits2, changed2, acts2, _n2, state = run_reconcile(state=state)
        self.assertIn('redesign_closed=501', bits2)
        self.assertIn(REPO, changed2)
        self.assertEqual(issue_state.current_states(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts2, 42)), ['needs-triage'])

    def test_failed_issue_move_after_close_retries_and_blocks_orphan_requeue(self):
        state = {}
        acts1 = []

        def fail_edit(cmd):
            acts1.append(cmd)
            return 1 if cmd[:3] == ['gh', 'issue', 'edit'] else 0

        # Pass 1: PR closes, gh issue edit fails -> no premature comment, pending state recorded.
        bits1, _c1, _a1, _n1, state = run_reconcile(state=state, act=fail_edit)
        self.assertIn('redesign_closed=501', bits1)
        self.assertIn('reconcile_fail=42:redesign:needs-triage', bits1)
        self.assertEqual([c for c in acts1 if c[:3] == ['gh', 'issue', 'comment']], [])
        self.assertTrue(state.get('reconcile_redesign_pending', {}).get(REPO, {}).get('42'))

        # Passes 2 and 3: PR 501 is now closed (not in open_prs), gh issue edit keeps failing.
        # Orphan requeue must NOT move issue 42 to ready-for-agent while redesign move is pending.
        for step in (2, 3):
            step_acts = []
            bits_s, _cs, _as, _ns, state = run_reconcile(
                prs=[],
                state=state,
                now=NOW + step * 300,
                act=lambda c, _a=step_acts: _a.append(c) or (1 if c[:3] == ['gh', 'issue', 'edit'] else 0),
            )
            self.assertIn('reconcile_fail=42:redesign:needs-triage', bits_s)
            self.assertFalse(any('ready-for-agent' in b for b in bits_s), bits_s)
            self.assertEqual([c for c in step_acts if c[:3] == ['gh', 'issue', 'comment']], [])

        # Pass 4: gh issue edit recovers -> issue 42 moves to needs-triage, comment posts, pending clears.
        bits4, changed4, acts4, _n4, state = run_reconcile(prs=[], state=state, now=NOW + 1200)
        self.assertIn('reconcile=42:redesign:needs-triage', bits4)
        self.assertIn(REPO, changed4)
        self.assertEqual(issue_state.current_states(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts4, 42)), ['needs-triage'])
        comments4 = [c for c in acts4 if c[:3] == ['gh', 'issue', 'comment'] and c[3] == '42']
        self.assertEqual(len(comments4), 1, acts4)
        self.assertIn('moved this issue to `needs-triage`', comments4[0][comments4[0].index('--body') + 1])
        self.assertIn('https://github.com/%s/pull/501#issuecomment-1001' % REPO, comments4[0][comments4[0].index('--body') + 1])
        self.assertEqual(state.get('reconcile_redesign_pending'), {})

    def test_failed_issue_comment_after_move_retries_comment_only_on_next_pass(self):
        state = {}
        acts1 = []

        def fail_comment(cmd):
            acts1.append(cmd)
            return 1 if cmd[:3] == ['gh', 'issue', 'comment'] else 0

        bits1, _c1, _a1, _n1, state = run_reconcile(state=state, act=fail_comment)
        self.assertIn('redesign_closed=501', bits1)
        self.assertIn('reconcile=42:redesign:needs-triage', bits1)
        self.assertIn('redesign_comment_fail=501:42', bits1)
        pending = state.get('reconcile_redesign_pending', {}).get(REPO, {}).get('42')
        self.assertEqual(len(pending), 1)
        self.assertFalse(pending[0]['need_move'])
        self.assertTrue(pending[0]['need_comment'])

        # Next pass: issue already moved; only the missing comment is retried, no duplicate label edit.
        bits2, _c2, acts2, _n2, state = run_reconcile(
            issues=[issue(42, ['needs-triage', 'P1'], BRIEF)],
            prs=[],
            state=state,
            now=NOW + 300,
        )
        self.assertEqual([c for c in acts2 if c[:3] == ['gh', 'issue', 'edit']], [])
        comments2 = [c for c in acts2 if c[:3] == ['gh', 'issue', 'comment'] and c[3] == '42']
        self.assertEqual(len(comments2), 1, acts2)
        self.assertIn('moved this issue to `needs-triage`', comments2[0][comments2[0].index('--body') + 1])
        self.assertEqual(state.get('reconcile_redesign_pending'), {})

    def test_closed_target_issue_comment_does_not_claim_move_to_needs_triage(self):
        bits, _c, acts, _n, state = run_reconcile(
            issues=[],
            prs=[redesign_pr(body='Closes #42\n')],
            issue_meta=lambda _r, _n: {'number': 42, 'state': 'CLOSED', 'labels': []},
        )
        self.assertIn('redesign_closed=501', bits)
        self.assertEqual([c for c in acts if c[:3] == ['gh', 'issue', 'edit']], [])
        comments = [c for c in acts if c[:3] == ['gh', 'issue', 'comment'] and c[3] == '42']
        self.assertEqual(len(comments), 1, acts)
        body = comments[0][comments[0].index('--body') + 1]
        self.assertNotIn('moved this issue to `needs-triage`', body)
        self.assertIn('https://github.com/%s/pull/501#issuecomment-1001' % REPO, body)
        self.assertEqual(state.get('reconcile_redesign_pending'), {})

    def test_rework_cap_label_failure_does_not_mark_escalated_and_retries(self):
        state = {'issue_scan_rework_rounds': {REPO: {'10': 2}}}
        pr_row = {
            'number': 10,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': HEAD_A,
            'headRefName': 'dev/issue-10',
            'body': 'Closes #10\n',
            'labels': [],
            'comments': [{'body': 'Checks: FAIL head=%s' % HEAD_A}],
        }
        cfg = make_config()
        notices1, bits1 = fw.issue_scan_pass(
            cfg, state, NOW, [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=lambda _c: 1,
        )
        self.assertEqual([n for n in notices1 if isinstance(n, fw.Urgent)], [])
        self.assertIn('rework_cap_label_fail=10', bits1)
        self.assertNotIn('rework_cap=10', bits1)
        self.assertFalse(state.get('issue_scan_rework_escalated', {}).get(REPO, {}).get('10'))

        edits = []
        notices2, bits2 = fw.issue_scan_pass(
            cfg, state, NOW + 300, [],
            pr_fetch=lambda _r: [pr_row],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=lambda c: edits.append(c) or 0,
        )
        self.assertEqual([n for n in notices2 if isinstance(n, fw.Urgent)], [])
        self.assertIn('rework_cap=10', bits2)
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'edit'] and 'needs-redesign' in c for c in edits))
        self.assertTrue(state['issue_scan_rework_escalated'][REPO]['10'])


class RedesignThreeStrikesTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_third_closed_pr_for_same_issue_sends_exactly_one_notice_with_links(self):
        state = {}
        all_notices = []

        for idx, pr_num in enumerate((501, 502, 503, 504), start=1):
            bits, _c, _acts, notices, state = run_reconcile(
                prs=[redesign_pr(pr_num=pr_num, branch='dev/issue-42-%d' % idx)],
                state=state,
                now=NOW + idx * 1000,
                timeline=clean_timeline(labeled_at=NOW + idx * 1000 - 700, committed_at=NOW + idx * 1000 - 900),
            )
            self.assertIn('redesign_closed=%d' % pr_num, bits)
            if idx < 3:
                self.assertEqual(notices, [], 'no notice before 3rd close')
                self.assertNotIn('redesign_three_strikes=42', bits)
            elif idx == 3:
                self.assertEqual(len(notices), 1, notices)
                self.assertIn('redesign_three_strikes=42', bits)
                self.assertIn('%s#42' % REPO, notices[0])
                for n in (501, 502, 503):
                    self.assertIn('#%d' % n, notices[0])
                    self.assertIn('https://github.com/%s/pull/%d#issuecomment-1001' % (REPO, n), notices[0])
            else:
                self.assertEqual(notices, [], 'no duplicate notice after 3rd close')
            all_notices.extend(notices)

        self.assertEqual(len(all_notices), 1)


class RedesignFetchHelperTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_fetch_pr_timeline_flattens_slurp_and_returns_none_on_error(self):
        def ok_run(_cmd, **_kw):
            return SimpleNamespace(returncode=0, stdout=json.dumps([[{'event': 'committed'}], [{'event': 'labeled'}]]))

        self.assertEqual(
            fw.fetch_pr_timeline(REPO, 12, run=ok_run),
            [{'event': 'committed'}, {'event': 'labeled'}],
        )

        def fail_run(_cmd, **_kw):
            return SimpleNamespace(returncode=1, stdout='', stderr='boom')

        self.assertIsNone(fw.fetch_pr_timeline(REPO, 12, run=fail_run))

    def test_fetch_issue_or_pr_comments_normalizes_and_returns_none_on_error(self):
        def ok_run(_cmd, **_kw):
            payload = [[{'body': 'hi', 'created_at': '2026-12-30T00:00:00Z', 'html_url': 'https://example/c1'}]]
            return SimpleNamespace(returncode=0, stdout=json.dumps(payload))

        rows = fw.fetch_issue_or_pr_comments(REPO, 12, run=ok_run)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]['url'], 'https://example/c1')
        self.assertEqual(rows[0]['createdAt'], '2026-12-30T00:00:00Z')

        def fail_run(_cmd, **_kw):
            return SimpleNamespace(returncode=1, stdout='', stderr='boom')

        self.assertIsNone(fw.fetch_issue_or_pr_comments(REPO, 12, run=fail_run))


if __name__ == '__main__':
    unittest.main()
