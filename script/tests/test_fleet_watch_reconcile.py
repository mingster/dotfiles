"""#3338: Slice A2 reconcile phase (healing, orphan requeue, typed blockers, 10-move cap, single state writer)."""
from __future__ import annotations

import ast
import contextlib
import datetime as dt
import http.server
import importlib.util
import itertools
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)
from test_fleet_watch_1788 import BRIEF, CONFIG, blocked_body  # noqa: E402
from test_fleet_watch_phase_order import Clock, phase_order_from_line  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, issue  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
FW_PATH = ROOT / 'script' / 'fleet-watch.py'
_FW_SPEC = importlib.util.spec_from_file_location('fleet_watch_reconcile', FW_PATH)
fw = importlib.util.module_from_spec(_FW_SPEC)
_FW_SPEC.loader.exec_module(fw)
TAIPEI = dt.timezone(dt.timedelta(hours=8))


def _live_worker_for(number, repo=REPO, dispatch_id='ctx_live'):
    return {
        'dispatchId': dispatch_id,
        'dispatchStatus': 'running',
        'terminalState': 'active',
        '_repo': repo,
        '_task_title': '#%d|fullstack-dev' % number,
        'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
    }


def _open_pr_for(number, pr_num=900):
    return {
        'number': pr_num,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': 'a' * 40,
        'headRefName': 'dev/issue-%d' % number,
        'body': 'Closes #%d\n' % number,
        'labels': [],
        'comments': [],
        'statusCheckRollup': [],
    }


def _parse_edit_labels(cmd):
    """Return (added_set, removed_set) from a `gh issue edit` argv."""
    assert cmd[:3] == ['gh', 'issue', 'edit'], cmd
    added = set()
    removed = set()
    if '--add-label' in cmd:
        added = {s for s in cmd[cmd.index('--add-label') + 1].split(',') if s}
    if '--remove-label' in cmd:
        removed = {s for s in cmd[cmd.index('--remove-label') + 1].split(',') if s}
    return added, removed


def _apply_edits(initial_labels, edits):
    cur = set(initial_labels)
    for cmd in edits:
        added, removed = _parse_edit_labels(cmd)
        cur = (cur - removed) | added
    return cur


class HealingPairs(unittest.TestCase):
    """Every healing pair in section 2.3 precedence ends with the right single state label."""

    ORDER_NON_LIVE = ('owner', 'tracking', 'blocked', 'needs-triage', 'ready-for-agent')

    def _heal(self, labels, *, workers=(), prs=(), number=10):
        edits = []
        state = {}
        log = fw.reconcile_pass(
            CONFIG, state, NOW, list(workers),
            list_open=lambda _r: [issue(number, list(labels), BRIEF)],
            pr_fetch=lambda _r: list(prs),
            issue_state=lambda _r, _n: 'CLOSED',
            act=lambda cmd: edits.append(cmd) or 0,
            inventory_ok=True,
        )
        return edits, log

    def test_in_progress_with_live_worker_beats_every_other_state(self):
        for other in self.ORDER_NON_LIVE:
            with self.subTest(other=other):
                labels = [fw.ISSUE_CLAIM_LABEL, other, 'P1']
                edits, log = self._heal(labels, workers=[_live_worker_for(10)])
                self.assertEqual(len(edits), 1, edits)
                final = _apply_edits(labels, edits)
                self.assertEqual(final, {fw.ISSUE_CLAIM_LABEL, 'P1'})
                self.assertTrue(any(b.startswith('reconcile=10:') and b.endswith(':' + fw.ISSUE_CLAIM_LABEL) for b in log), log)

    def test_in_progress_with_open_pr_beats_every_other_state(self):
        for other in self.ORDER_NON_LIVE:
            with self.subTest(other=other):
                labels = [fw.ISSUE_CLAIM_LABEL, other, 'P1']
                edits, log = self._heal(labels, prs=[_open_pr_for(10)])
                self.assertEqual(len(edits), 1, edits)
                final = _apply_edits(labels, edits)
                self.assertEqual(final, {fw.ISSUE_CLAIM_LABEL, 'P1'})
                self.assertTrue(any(b.startswith('reconcile=10:') and b.endswith(':' + fw.ISSUE_CLAIM_LABEL) for b in log), log)

    def test_in_progress_without_live_worker_or_pr_loses_to_every_other_state(self):
        ist = fw._issue_state()
        for other in self.ORDER_NON_LIVE:
            with self.subTest(other=other):
                labels = [fw.ISSUE_CLAIM_LABEL, other, 'P1']
                allowed_wrong, _msg = ist.check_transition(labels, fw.ISSUE_CLAIM_LABEL, 'cron', in_progress_live=False)
                self.assertFalse(allowed_wrong)
                edits, log = self._heal(labels)
                self.assertEqual(len(edits), 1, edits)
                final = _apply_edits(labels, edits)
                self.assertEqual(final, {other, 'P1'})
                self.assertTrue(any(b.startswith('reconcile=10:') and b.endswith(':' + other) for b in log), log)

    def test_every_non_in_progress_pair_keeps_higher_precedence_label(self):
        for high, low in itertools.combinations(self.ORDER_NON_LIVE, 2):
            with self.subTest(pair=(high, low)):
                labels = [high, low, 'P2']
                edits, log = self._heal(labels)
                self.assertEqual(len(edits), 1, edits)
                final = _apply_edits(labels, edits)
                self.assertEqual(final, {high, 'P2'})
                self.assertTrue(any(b.startswith('reconcile=10:') and b.endswith(':' + high) for b in log), log)

    def test_no_state_label_gets_needs_triage_and_default_p2_only_when_priority_missing(self):
        edits_no_p, log_no_p = self._heal(['size:S'])
        self.assertEqual(len(edits_no_p), 1, edits_no_p)
        self.assertEqual(_apply_edits(['size:S'], edits_no_p), {'needs-triage', 'P2', 'size:S'})
        self.assertIn('reconcile=10:none:needs-triage', log_no_p)

        edits_has_p, log_has_p = self._heal(['P0'])
        self.assertEqual(len(edits_has_p), 1, edits_has_p)
        self.assertEqual(_apply_edits(['P0'], edits_has_p), {'needs-triage', 'P0'})
        self.assertIn('reconcile=10:none:needs-triage', log_has_p)

    def test_old_hold_labels_are_skipped_for_healing_requeue_and_unblock(self):
        for hold in ('deferred', 'ready-for-human', 'needs-elon', 'needs-redesign'):
            for combo in ([hold], [hold, 'owner', 'blocked'], [hold, fw.ISSUE_CLAIM_LABEL], [hold, 'blocked']):
                with self.subTest(hold=hold, combo=combo):
                    edits = []
                    state = {}
                    for step in range(2):
                        fw.reconcile_pass(
                            CONFIG, state, NOW + step * 300, [],
                            list_open=lambda _r: [issue(10, combo, blocked_body('Blocked by: #5'))],
                            pr_fetch=lambda _r: [],
                            issue_state=lambda _r, _n: 'CLOSED',
                            act=lambda cmd: edits.append(cmd) or 0,
                            inventory_ok=True,
                        )
                    self.assertEqual(edits, [])


class OrphanRequeue(unittest.TestCase):
    """Orphan status:進行中 requeues after 2 good inventories: ready-for-agent first, needs-triage second on same body."""

    def test_first_return_ready_second_return_needs_triage_and_body_edit_resets(self):
        state = {}
        body_v1 = BRIEF + '\n<!-- v1 -->\n'
        body_v2 = BRIEF + '\n<!-- v2 -->\n'

        def run(rows, workers=(), prs=(), now=NOW):
            acts = []
            log = fw.reconcile_pass(
                CONFIG, state, now, list(workers),
                list_open=lambda _r: list(rows),
                pr_fetch=lambda _r: list(prs),
                act=lambda cmd: acts.append(cmd) or 0,
                inventory_ok=True,
                unpushed_check=lambda _r, _n, _w: False,
            )
            return acts, log

        orphan = issue(42, [fw.ISSUE_CLAIM_LABEL, 'P1'], body_v1)

        # Pass 1 (not in issue_scan_started): miss 1 -> no edit yet.
        acts1, log1 = run([orphan], now=NOW)
        self.assertEqual(acts1, [])
        self.assertEqual(log1, [])

        # Pass 2: miss 2 -> first return goes to ready-for-agent.
        acts2, log2 = run([orphan], now=NOW + 300)
        self.assertEqual(len(acts2), 1, acts2)
        self.assertEqual(_apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts2), {'ready-for-agent', 'P1'})
        self.assertIn('reconcile=42:status:進行中:ready-for-agent', log2)

        # Issue stays open in ready-for-agent for a pass (return history MUST survive while issue is open).
        acts_mid, _ = run([issue(42, ['ready-for-agent', 'P1'], body_v1)], now=NOW + 600)
        self.assertEqual(acts_mid, [])

        # Re-claimed back into status:進行中 with same body, then orphaned again:
        acts3, _ = run([orphan], now=NOW + 900)
        self.assertEqual(acts3, [])  # miss 1
        acts4, log4 = run([orphan], now=NOW + 1200)
        edits4 = [c for c in acts4 if c[:3] == ['gh', 'issue', 'edit']]
        comments4 = [c for c in acts4 if c[:3] == ['gh', 'issue', 'comment']]
        self.assertEqual(len(edits4), 1, acts4)
        self.assertEqual(_apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], edits4), {'needs-triage', 'P1'})
        self.assertEqual(len(comments4), 1, acts4)
        self.assertIn('reconcile=42:status:進行中:needs-triage', log4)

        # After body edit, return counter resets so a fresh orphan returns to ready-for-agent.
        orphan_v2 = issue(42, [fw.ISSUE_CLAIM_LABEL, 'P1'], body_v2)
        run([orphan_v2], now=NOW + 1500)
        acts5, log5 = run([orphan_v2], now=NOW + 1800)
        self.assertEqual(len(acts5), 1, acts5)
        self.assertEqual(_apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts5), {'ready-for-agent', 'P1'})
        self.assertIn('reconcile=42:status:進行中:ready-for-agent', log5)

    def test_intervening_live_worker_or_open_pr_resets_miss_streak(self):
        state = {}
        orphan = issue(42, [fw.ISSUE_CLAIM_LABEL], BRIEF)

        def run(workers=(), prs=()):
            acts = []
            fw.reconcile_pass(
                CONFIG, state, NOW, list(workers),
                list_open=lambda _r: [orphan],
                pr_fetch=lambda _r: list(prs),
                act=lambda cmd: acts.append(cmd) or 0,
                inventory_ok=True,
                unpushed_check=lambda _r, _n, _w: False,
            )
            return acts

        self.assertEqual(run(), [])  # miss 1
        self.assertEqual(run(workers=[_live_worker_for(42)]), [])  # reset
        self.assertEqual(run(), [])  # miss 1 again, NOT 2
        self.assertEqual(run(prs=[_open_pr_for(42)]), [])  # reset by open PR
        self.assertEqual(run(), [])  # miss 1 again
        self.assertEqual(len(run()), 1)  # miss 2 -> requeue

    def test_orphan_with_unpushed_resource_is_not_requeued(self):
        state = {}
        orphan = issue(42, [fw.ISSUE_CLAIM_LABEL], BRIEF)
        exited_unpushed = {
            'dispatchId': 'ctx_dead',
            'dispatchStatus': 'stopped',
            'terminalState': 'retained',
            '_repo': REPO,
            '_task_title': '#42|fullstack-dev',
            'resource': {'worktreeId': 'r::/no/such/path', 'retainedReason': 'unpushed'},
            'projection': {'liveness': {'verdict': 'exited'}, 'host': {'id': 'local'}},
        }
        acts = []
        for step in range(2):
            log = fw.reconcile_pass(
                CONFIG, state, NOW + step * 300, [exited_unpushed],
                list_open=lambda _r: [orphan],
                pr_fetch=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0,
                inventory_ok=True,
            )
        self.assertEqual(acts, [])
        self.assertIn('reconcile_skip=42:unpushed_work', log)

    def test_remote_unreleased_worker_with_empty_resource_blocks_requeue(self):
        state = {}
        orphan = issue(42, [fw.ISSUE_CLAIM_LABEL], BRIEF)
        remote_retained = {
            'dispatchId': 'ctx_rem',
            'dispatchStatus': 'stopped',
            'terminalState': 'retained',
            '_repo': REPO,
            '_task_title': '#42|fullstack-dev',
            'projection': {'liveness': {'verdict': 'exited'}, 'host': {'id': 'overflow-host-a'}},
        }
        acts = []
        for step in range(2):
            log = fw.reconcile_pass(
                CONFIG, state, NOW + step * 300, [remote_retained],
                list_open=lambda _r: [orphan],
                pr_fetch=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0,
                inventory_ok=True,
            )
        self.assertEqual(acts, [])
        self.assertIn('reconcile_skip=42:unpushed_work', log)

    def test_issue_scan_after_reconcile_never_bypasses_unpushed_or_second_return_for_started_issue(self):
        state = {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_started': {REPO: [42]}}
        orphan = issue(42, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF)
        exited_unpushed = {
            'dispatchId': 'ctx_dead',
            'dispatchStatus': 'stopped',
            'terminalState': 'retained',
            '_repo': REPO,
            '_task_title': '#42|fullstack-dev',
            'resource': {'worktreeId': 'r::/no/such/path', 'retainedReason': 'unpushed'},
            'projection': {'liveness': {'verdict': 'exited'}, 'host': {'id': 'local'}},
        }
        acts = []
        for step in range(2):
            fw.reconcile_pass(
                CONFIG, state, NOW + step * 300, [exited_unpushed],
                list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            )
            fw.issue_scan_pass(
                CONFIG, state, NOW + step * 300, [exited_unpushed],
                list_issues=lambda _r: [], list_claimed=lambda _r: [orphan],
                pr_fetch=lambda _r: [], gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda _c: 0, act=lambda cmd: acts.append(cmd) or 0,
                inventory_ok=True,
                pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
            )
        self.assertEqual(acts, [])

    def test_unreadable_pass_between_two_misses_resets_consecutive_streak(self):
        state = {}
        orphan = issue(42, [fw.ISSUE_CLAIM_LABEL], BRIEF)
        acts = []

        # Pass 1 (good): miss 1.
        fw.reconcile_pass(
            CONFIG, state, NOW, [],
            list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            unpushed_check=lambda _r, _n, _w: False,
        )
        self.assertEqual(acts, [])
        # Pass 2 (unreadable inventory): resets consecutive streak.
        fw.reconcile_pass(
            CONFIG, state, NOW + 300, [],
            list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=False,
        )
        self.assertEqual(acts, [])
        # Pass 3 (good): must be miss 1 again, NOT miss 2.
        fw.reconcile_pass(
            CONFIG, state, NOW + 600, [],
            list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            unpushed_check=lambda _r, _n, _w: False,
        )
        self.assertEqual(acts, [])
        # Pass 4 (unreadable PR list for repo): resets repo streak again.
        fw.reconcile_pass(
            CONFIG, state, NOW + 900, [],
            list_open=lambda _r: [orphan], pr_fetch=lambda _r: None,
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
        )
        self.assertEqual(acts, [])
        # Pass 5 (good): miss 1.
        fw.reconcile_pass(
            CONFIG, state, NOW + 1200, [],
            list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            unpushed_check=lambda _r, _n, _w: False,
        )
        self.assertEqual(acts, [])
        # Pass 6 (good, second consecutive): requeues!
        log6 = fw.reconcile_pass(
            CONFIG, state, NOW + 1500, [],
            list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            unpushed_check=lambda _r, _n, _w: False,
        )
        self.assertEqual(len(acts), 1, acts)
        self.assertIn('reconcile=42:status:進行中:ready-for-agent', log6)

    def test_orphan_with_real_unpushed_commit_or_dirty_worktree_is_not_requeued_and_clean_pushed_is(self):
        with tempfile.TemporaryDirectory() as tmp:
            origin = Path(tmp) / 'origin.git'
            main_wt = Path(tmp) / 'main'
            issue_wt = Path(tmp) / 'issue-42'
            subprocess.run(['git', 'init', '--bare', '-q', str(origin)], check=True)
            subprocess.run(['git', 'clone', '-q', str(origin), str(main_wt)], check=True)
            for key, val in (('user.email', 'test@example.com'), ('user.name', 'Test')):
                subprocess.run(['git', '-C', str(main_wt), 'config', key, val], check=True)
            (main_wt / 'README.md').write_text('init\n', encoding='utf-8')
            subprocess.run(['git', '-C', str(main_wt), 'add', 'README.md'], check=True)
            subprocess.run(['git', '-C', str(main_wt), 'commit', '-q', '-m', 'init'], check=True)
            subprocess.run(['git', '-C', str(main_wt), 'push', '-q', '-u', 'origin', 'HEAD'], check=True)
            subprocess.run(
                ['git', '-C', str(main_wt), 'worktree', 'add', '-q', '-b', 'dev/issue-42', str(issue_wt)],
                check=True,
            )

            cfg = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repo_roots={REPO: str(main_wt)}))
            orphan = issue(42, [fw.ISSUE_CLAIM_LABEL], BRIEF)

            # Case 1: unpushed commit in issue-42 worktree blocks requeue.
            (issue_wt / 'work.txt').write_text('commit me\n', encoding='utf-8')
            subprocess.run(['git', '-C', str(issue_wt), 'add', 'work.txt'], check=True)
            subprocess.run(['git', '-C', str(issue_wt), 'commit', '-q', '-m', 'wip'], check=True)
            state, acts = {}, []
            for step in range(2):
                log = fw.reconcile_pass(
                    cfg, state, NOW + step * 300, [],
                    list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
                )
            self.assertEqual(acts, [])
            self.assertIn('reconcile_skip=42:unpushed_work', log)

            # Push the commit, then add an uncommitted dirty file -> still blocks requeue.
            subprocess.run(['git', '-C', str(issue_wt), 'push', '-q', '-u', 'origin', 'dev/issue-42'], check=True)
            (issue_wt / 'dirty.txt').write_text('untracked\n', encoding='utf-8')
            log_dirty = fw.reconcile_pass(
                cfg, state, NOW + 600, [],
                list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            )
            self.assertEqual(acts, [])
            self.assertIn('reconcile_skip=42:unpushed_work', log_dirty)

            # Remove dirty file -> worktree is clean and pushed -> requeue proceeds!
            (issue_wt / 'dirty.txt').unlink()
            log_clean = fw.reconcile_pass(
                cfg, state, NOW + 900, [],
                list_open=lambda _r: [orphan], pr_fetch=lambda _r: [],
                act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
            )
            self.assertEqual(len(acts), 1, acts)
            self.assertIn('reconcile=42:status:進行中:ready-for-agent', log_clean)


class UnreadableInputs(unittest.TestCase):
    """Unreadable worker inventory, terminal list, open issue list or open PR list causes no label change."""

    def test_unreadable_inventory_or_terminal_list_makes_no_change(self):
        unlabeled = issue(5, [], BRIEF)
        for inv_ok, term_ok, expected_bit in (
            (False, True, 'reconcile_skipped=inventory_unreadable'),
            (True, False, 'reconcile_skipped=terminal_list_unreadable'),
        ):
            with self.subTest(inv_ok=inv_ok, term_ok=term_ok):
                acts, state = [], {}
                log = fw.reconcile_pass(
                    CONFIG, state, NOW, [],
                    list_open=lambda _r: [unlabeled],
                    pr_fetch=lambda _r: [],
                    act=lambda cmd: acts.append(cmd) or 0,
                    inventory_ok=inv_ok,
                    terminal_list_ok=term_ok,
                )
                self.assertEqual(acts, [])
                self.assertIn(expected_bit, log)
                self.assertEqual(state, {})

    def test_unreadable_issue_list_or_pr_list_skips_only_that_repo(self):
        two_repos = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repos=[OTHER_REPO, REPO]))
        for case, list_open_map, pr_map, expected_log in (
            (
                'issues_none',
                {OTHER_REPO: None, REPO: [issue(5, [], BRIEF)]},
                {OTHER_REPO: [], REPO: []},
                f'reconcile_list_failed={OTHER_REPO}:issues',
            ),
            (
                'prs_none',
                {OTHER_REPO: [issue(4, [], BRIEF)], REPO: [issue(5, [], BRIEF)]},
                {OTHER_REPO: None, REPO: []},
                f'reconcile_list_failed={OTHER_REPO}:prs',
            ),
        ):
            with self.subTest(case=case):
                acts, state = [], {}
                log = fw.reconcile_pass(
                    two_repos, state, NOW, [],
                    list_open=lambda r: list_open_map[r],
                    pr_fetch=lambda r: pr_map[r],
                    act=lambda cmd: acts.append(cmd) or 0,
                    inventory_ok=True,
                )
                self.assertIn(expected_log, log)
                self.assertEqual(len(acts), 1, acts)
                self.assertEqual(acts[0][3], '5')
                self.assertEqual(acts[0][5], REPO)


class TypedBlockers(unittest.TestCase):
    """Blocked until (Asia/Taipei), Blocked by deploy (same/descendant/unrelated/unreachable), and human gate."""

    def test_blocked_until_clears_on_taipei_date_and_not_the_day_before(self):
        row = issue(11, ['blocked', 'P2'], blocked_body('Blocked until: 2026-12-31'))
        before_midnight = dt.datetime(2026, 12, 30, 23, 59, 59, tzinfo=TAIPEI).timestamp()
        at_midnight = dt.datetime(2026, 12, 31, 0, 0, 0, tzinfo=TAIPEI).timestamp()

        acts_before = []
        log_before = fw.reconcile_pass(
            CONFIG, {}, before_midnight, [],
            list_open=lambda _r: [row], pr_fetch=lambda _r: [],
            act=lambda cmd: acts_before.append(cmd) or 0, inventory_ok=True,
        )
        self.assertEqual(acts_before, [])
        self.assertEqual(log_before, [])

        acts_on_day = []
        log_on_day = fw.reconcile_pass(
            CONFIG, {}, at_midnight, [],
            list_open=lambda _r: [row], pr_fetch=lambda _r: [],
            act=lambda cmd: acts_on_day.append(cmd) or 0, inventory_ok=True,
        )
        self.assertEqual(len(acts_on_day), 2, acts_on_day)
        self.assertEqual(_apply_edits(['blocked', 'P2'], [acts_on_day[0]]), {'ready-for-agent', 'P2'})
        self.assertIn('reconcile=11:blocked:ready-for-agent', log_on_day)
        self.assertIn('until 2026-12-31', acts_on_day[1][-1])

    def test_blocked_until_invalid_date_moves_to_needs_triage(self):
        for line in ('Blocked until: 2026-02-30', 'Blocked until: next Monday'):
            with self.subTest(line=line):
                acts = []
                log = fw.reconcile_pass(
                    CONFIG, {}, NOW, [],
                    list_open=lambda _r: [issue(12, ['blocked'], blocked_body(line))],
                    pr_fetch=lambda _r: [],
                    act=lambda cmd: acts.append(cmd) or 0,
                    inventory_ok=True,
                )
                self.assertEqual(len(acts), 2, acts)
                self.assertEqual(_apply_edits(['blocked'], [acts[0]]), {'needs-triage'})
                self.assertIn('reconcile=12:blocked:needs-triage', log)

    def test_blocked_by_deploy_real_git_ancestry_and_live_http_server(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo_dir = Path(tmp) / 'app'
            repo_dir.mkdir()
            subprocess.run(['git', 'init', '-q'], cwd=repo_dir, check=True)
            for key, val in (('user.email', 'test@example.com'), ('user.name', 'Test')):
                subprocess.run(['git', 'config', key, val], cwd=repo_dir, check=True)

            def commit(name):
                (repo_dir / (name + '.txt')).write_text(name + '\n', encoding='utf-8')
                subprocess.run(['git', 'add', name + '.txt'], cwd=repo_dir, check=True)
                subprocess.run(['git', 'commit', '-q', '-m', name], cwd=repo_dir, check=True)
                return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo_dir, text=True).strip()

            base_sha = commit('base')
            target_sha = commit('target')
            descendant_sha = commit('descendant')
            subprocess.run(['git', 'checkout', '-q', '-b', 'side', base_sha], cwd=repo_dir, check=True)
            unrelated_sha = commit('unrelated')

            payload = {'status': 200, 'body': json.dumps({'sha': target_sha})}

            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):  # noqa: N802
                    self.send_response(payload['status'])
                    self.end_headers()
                    self.wfile.write(payload['body'].encode('utf-8'))

                def log_message(self, *_args):
                    pass

            server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                url = f'http://127.0.0.1:{port}/health'
                cfg = dict(
                    CONFIG,
                    deploy_build_urls={REPO: url},
                    issue_scan=dict(CONFIG['issue_scan'], repo_roots={REPO: str(repo_dir)}),
                )
                row = issue(15, ['blocked', 'P1'], blocked_body(f'Blocked by deploy: {REPO}@{target_sha[:12]}'))

                # 1. Same SHA -> clears!
                acts_same = []
                log_same = fw.reconcile_pass(
                    cfg, {}, NOW, [], list_open=lambda _r: [row], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts_same.append(cmd) or 0, inventory_ok=True,
                )
                self.assertEqual(len(acts_same), 2, acts_same)
                self.assertEqual(_apply_edits(['blocked', 'P1'], [acts_same[0]]), {'ready-for-agent', 'P1'})
                self.assertIn('reconcile=15:blocked:ready-for-agent', log_same)

                # 2. Descendant SHA (plain text response) -> clears!
                payload['body'] = descendant_sha + '\n'
                acts_desc = []
                log_desc = fw.reconcile_pass(
                    cfg, {}, NOW, [], list_open=lambda _r: [row], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts_desc.append(cmd) or 0, inventory_ok=True,
                )
                self.assertEqual(len(acts_desc), 2, acts_desc)
                self.assertIn('reconcile=15:blocked:ready-for-agent', log_desc)

                # 3. Unrelated SHA -> stays blocked!
                payload['body'] = json.dumps({'git_sha': unrelated_sha})
                acts_unrel = []
                fw.reconcile_pass(
                    cfg, {}, NOW, [], list_open=lambda _r: [row], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts_unrel.append(cmd) or 0, inventory_ok=True,
                )
                self.assertEqual(acts_unrel, [])

                # 4. Older ancestor SHA (target not yet deployed) -> stays blocked!
                payload['body'] = json.dumps({'sha': base_sha})
                acts_old = []
                fw.reconcile_pass(
                    cfg, {}, NOW, [], list_open=lambda _r: [row], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts_old.append(cmd) or 0, inventory_ok=True,
                )
                self.assertEqual(acts_old, [])

                # 5. HTTP 500 -> stays blocked!
                payload['status'] = 500
                payload['body'] = 'error'
                acts_500 = []
                fw.reconcile_pass(
                    cfg, {}, NOW, [], list_open=lambda _r: [row], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts_500.append(cmd) or 0, inventory_ok=True,
                )
                self.assertEqual(acts_500, [])

                # 6. No deploy_build_urls entry -> stays blocked!
                cfg_no_url = dict(CONFIG, issue_scan=dict(CONFIG['issue_scan'], repo_roots={REPO: str(repo_dir)}))
                acts_no_url = []
                fw.reconcile_pass(
                    cfg_no_url, {}, NOW, [], list_open=lambda _r: [row], pr_fetch=lambda _r: [],
                    act=lambda cmd: acts_no_url.append(cmd) or 0, inventory_ok=True,
                )
                self.assertEqual(acts_no_url, [])
            finally:
                server.shutdown()
                server.server_close()

        # 7. Unreachable URL (closed port) -> stays blocked!
        cfg_dead = dict(CONFIG, deploy_build_urls={REPO: 'http://127.0.0.1:1/health'})
        row_dead = issue(16, ['blocked'], blocked_body(f'Blocked by deploy: {REPO}@abcdef123456'))
        acts_dead = []
        fw.reconcile_pass(
            cfg_dead, {}, NOW, [], list_open=lambda _r: [row_dead], pr_fetch=lambda _r: [],
            act=lambda cmd: acts_dead.append(cmd) or 0, inventory_ok=True,
        )
        self.assertEqual(acts_dead, [])

    def test_issue_blocker_refs_ignores_blocked_by_deploy_and_until_lines(self):
        body = '\n'.join([
            f'Blocked by deploy: {REPO}@abcdef123456 (PR #999)',
            'Blocked until: 2026-12-31 (see #888)',
            '## Blocked by',
            f'- Blocked by deploy: {OTHER_REPO}@1234567 #777',
            '- #42',
            '## Details',
            BRIEF,
        ])
        self.assertEqual(fw.issue_blocker_refs({'number': 1, 'body': body}, REPO), [(REPO, 42)])

    def test_human_gate_word_on_any_typed_blocker_line_never_leads_to_ready(self):
        cases = [
            blocked_body('Blocked by: #5 and owner approval'),
            blocked_body('Blocked until: 2020-01-01 (wait for Elon sign-off)'),
            blocked_body(f'Blocked by deploy: {REPO}@abcdef123456 then approved by hand'),
        ]
        cfg = dict(CONFIG, deploy_build_urls={REPO: 'https://example.invalid/health'})
        for body in cases:
            with self.subTest(body=body.splitlines()[0]):
                acts = []
                log = fw.reconcile_pass(
                    cfg, {}, NOW, [],
                    list_open=lambda _r: [issue(20, ['blocked'], body)],
                    pr_fetch=lambda _r: [],
                    issue_state=lambda _r, _n: 'CLOSED',
                    deploy_sha_fn=lambda _u: 'abcdef123456',
                    act=lambda cmd: acts.append(cmd) or 0,
                    inventory_ok=True,
                )
                self.assertEqual(len(acts), 2, acts)
                self.assertEqual(_apply_edits(['blocked'], [acts[0]]), {'needs-triage'})
                self.assertNotIn('ready-for-agent', ' '.join(acts[0]))
                self.assertIn('reconcile=20:blocked:needs-triage', log)

    def test_lint_failure_moves_to_needs_triage_only_after_lines_are_satisfied(self):
        bad_body = 'Blocked by: #5\n\n## Acceptance\n- [ ] missing allowed files\n'
        row = issue(21, ['blocked'], bad_body)

        # While #5 is still OPEN, lint failure must NOT demote to needs-triage.
        acts_open = []
        fw.reconcile_pass(
            CONFIG, {}, NOW, [],
            list_open=lambda _r: [row], pr_fetch=lambda _r: [],
            issue_state=lambda _r, _n: 'OPEN',
            act=lambda cmd: acts_open.append(cmd) or 0, inventory_ok=True,
        )
        self.assertEqual(acts_open, [])

        # Once #5 is CLOSED, lint failure moves blocked -> needs-triage with comment.
        acts_closed = []
        log_closed = fw.reconcile_pass(
            CONFIG, {}, NOW, [],
            list_open=lambda _r: [row], pr_fetch=lambda _r: [],
            issue_state=lambda _r, _n: 'CLOSED',
            act=lambda cmd: acts_closed.append(cmd) or 0, inventory_ok=True,
        )
        self.assertEqual(len(acts_closed), 2, acts_closed)
        self.assertEqual(_apply_edits(['blocked'], [acts_closed[0]]), {'needs-triage'})
        self.assertIn('reconcile=21:blocked:needs-triage', log_closed)


class LimitsBudgetAndSourceCheck(unittest.TestCase):
    """10-move cap per repo per pass, early recovery order before babysit, and no raw gh issue edit writes."""

    def test_at_most_ten_moves_per_repo_per_pass(self):
        rows = [issue(n, [], BRIEF) for n in range(1, 16)]
        acts = []
        log = fw.reconcile_pass(
            CONFIG, {}, NOW, [],
            list_open=lambda _r: rows, pr_fetch=lambda _r: [],
            act=lambda cmd: acts.append(cmd) or 0, inventory_ok=True,
        )
        moved = [b for b in log if b.startswith('reconcile=')]
        self.assertEqual(len(moved), 10, log)
        self.assertEqual(len(acts), 10, acts)
        self.assertEqual([b.split('=', 1)[1].split(':', 1)[0] for b in moved], [str(n) for n in range(1, 11)])

    def test_reconcile_runs_before_babysit_inside_early_recovery_even_on_slow_scan(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
                'worker_stall': {'label_repo': REPO},
            }))
            clock = Clock(NOW)
            ran = []
            logged_lines = []

            def tick(name, seconds, ret):
                def _fn(*_a, **_k):
                    ran.append(name)
                    clock.now += seconds
                    return ret
                return _fn

            def rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {'workers': [], 'terminals': [], 'tasks': [], 'worktrees': []}

            with fleet_watch_test_env.isolated_main_env(directory), contextlib.ExitStack() as stack:
                stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                stack.enter_context(patch.object(fw.time, 'time', clock))
                stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                stack.enter_context(patch.object(fw, 'alerts', return_value=[]))
                stack.enter_context(patch.object(fw, 'fetch_prs', return_value=[]))
                stack.enter_context(patch.object(fw, 'reconcile_pass', side_effect=tick('reconcile', 0.5, ['reconcile=1:none:needs-triage'])))
                stack.enter_context(patch.object(fw, 'open_handoff_pass', side_effect=tick('open_handoffs', 0.5, [])))
                stack.enter_context(patch.object(fw, 'worker_stall_pass', side_effect=tick('stall', 0.5, ([], []))))
                stack.enter_context(patch.object(fw, 'babysit_pass', side_effect=tick('babysit', 1.0, ([], [], []))))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', side_effect=tick('issue_scan', 260.0, ([], []))))
                stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'deliver_notices', return_value=None))
                stack.enter_context(patch.object(fw, 'finish_pass', side_effect=logged_lines.append))
                stack.enter_context(patch.object(fw, 'github_rate_limit_remaining', return_value=5000))
                stack.enter_context(patch.object(fw, 'agy_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_health_probe_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'local_network_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'claude_model_limit_detect', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'claude_model_limit_restart', return_value={'notices': []}))
                stack.enter_context(patch.object(fw, 'start_unknown_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'quiet_ready_reaper', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_terminal_sweep', side_effect=tick('sweep', 0.5, [])))
                stack.enter_context(patch.object(fw, 'idle_seat_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)

            self.assertIn('reconcile', ran)
            phases = phase_order_from_line(logged_lines[0])
            self.assertLess(phases.index('sweep'), phases.index('reconcile'))
            self.assertLess(phases.index('reconcile'), phases.index('babysit'))
            self.assertIn('reconcile reconcile=1:none:needs-triage', logged_lines[0])

    def test_no_raw_gh_issue_edit_state_label_write_left_in_fleet_watch_source(self):
        source = FW_PATH.read_text(encoding='utf-8')
        tree = ast.parse(source, filename=str(FW_PATH))
        offenders = []
        for node in ast.walk(tree):
            if isinstance(node, (ast.List, ast.Tuple)):
                lits = [
                    elt.value for elt in node.elts
                    if isinstance(elt, ast.Constant) and isinstance(elt.value, str)
                ]
                if len(lits) >= 3 and lits[:3] == ['gh', 'issue', 'edit']:
                    offenders.append((node.lineno, lits))
        self.assertEqual(offenders, [], f'raw gh issue edit command(s) found in script/fleet-watch.py: {offenders}')
        self.assertIn("return _sibling('issue_state', 'issue_state.py')", source)
        self.assertIn('ist.move_issue(', source)

    def test_settle_logs_issue_start_label_failed_when_claim_was_missing_on_github(self):
        """When act is not injected (live path) and the issue still carries only ready-for-agent,
        cron cannot transition ready-for-agent -> status:進行中; settle() must log the refusal and not strip labels."""
        row = issue(55, ['ready-for-agent', 'P1'], BRIEF)
        gh_edits = []

        def fake_run_gh(cmd):
            gh_edits.append(cmd)
            return 0

        ist = fw._issue_state()
        refused = ist.MoveResult(
            exit_code=1, repo=REPO, issue=55, to_state=fw.ISSUE_CLAIM_LABEL,
            actor='cron', reason='issue started', refused=True,
            message='actor cron may not move ready-for-agent -> status:進行中',
        )
        with patch.object(fw, 'run_gh', side_effect=fake_run_gh), \
                patch.object(fw, 'issue_state_move', return_value=refused):
            _notices, log = fw.issue_scan_pass(
                CONFIG, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [row],
                list_claimed=lambda _r: [],
                pr_fetch=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda _c: 0,
                inventory_ok=True,
                pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
            )
        self.assertEqual(gh_edits, [])
        self.assertTrue(any(b.startswith('issue_start_label_failed=55:') for b in log), log)


if __name__ == '__main__':
    unittest.main()
