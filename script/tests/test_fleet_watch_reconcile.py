"""#3338 (Slice A2): reconcile phase in early recovery, issue_state.py routing, healing order,
orphan status:進行中 requeue, typed blockers (issue, Asia/Taipei date, deploy SHA), 10-move cap,
and source verification that no raw `gh issue edit` state write remains in fleet-watch.py."""
from __future__ import annotations

import ast
import contextlib
import datetime as dt
import http.server
import itertools
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = ROOT / 'script' / 'fleet-watch.py'

sys.path.insert(0, str(ROOT / 'script'))
import issue_state  # noqa: E402

from test_fleet_watch_1788 import BRIEF, blocked_body  # noqa: E402
from test_fleet_watch_scan import NOW, OTHER_REPO, REPO, fw, issue  # noqa: E402


def make_config(repos=(REPO,), deploy_build_urls=None, repo_roots=None):
    cfg = {
        'issue_scan': {
            'enabled': True,
            'repos': list(repos),
            'repo_roots': dict(repo_roots or {}),
            'run': 'run_x',
            'from_terminal': 'term_coord',
            'host': 'local',
        },
        'host_caps': {'local': 4},
    }
    if deploy_build_urls is not None:
        cfg['deploy_build_urls'] = dict(deploy_build_urls)
    return cfg


def apply_edits(initial_labels, acts, number):
    """Apply recorded `gh issue edit <number>` commands to a label set."""
    labels = set(initial_labels)
    for cmd in acts:
        if cmd[:3] != ['gh', 'issue', 'edit'] or cmd[3] != str(number):
            continue
        i = 4
        while i < len(cmd):
            if cmd[i] == '--add-label' and i + 1 < len(cmd):
                labels.update(x for x in cmd[i + 1].split(',') if x)
                i += 2
            elif cmd[i] == '--remove-label' and i + 1 < len(cmd):
                labels.difference_update(x for x in cmd[i + 1].split(',') if x)
                i += 2
            else:
                i += 1
    return labels


def live_worker_for(number, repo=REPO):
    return {
        'dispatchId': 'disp_%d' % number,
        'dispatchStatus': 'running',
        'terminalState': 'active',
        '_task_title': '#%d|fullstack-dev' % number,
        '_repo': repo,
        'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
    }


def open_pr_for(number, pr_num=500):
    return {
        'number': pr_num,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': 'a' * 40,
        'headRefName': 'dev/issue-%d' % number,
        'body': 'Closes #%d\n' % number,
        'labels': [],
    }


class HealingPairsTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_every_healing_pair_ends_with_expected_single_state_label(self):
        states = list(issue_state.HEAL_PRECEDENCE)
        # 1. With a live worker or open PR, status:進行中 beats every other state.
        for live_mode in ('worker', 'pr'):
            for a, b in itertools.combinations(states, 2):
                with self.subTest(mode=live_mode, pair=(a, b)):
                    expected = a  # HEAL_PRECEDENCE order
                    row = issue(42, [a, b, 'P1'], BRIEF)
                    acts = []
                    workers = [live_worker_for(42)] if live_mode == 'worker' else []
                    prs = [open_pr_for(42)] if live_mode == 'pr' else []
                    bits, changed = fw.reconcile_pass(
                        make_config(), {}, NOW, workers,
                        list_open=lambda _r: [row],
                        list_prs=lambda _r: prs,
                        act=lambda c: acts.append(c) or 0,
                        inventory_ok=True,
                    )
                    final = apply_edits([a, b, 'P1'], acts, 42)
                    self.assertEqual(issue_state.current_states(final), [expected])
                    self.assertIn('P1', final)
                    self.assertIn(REPO, changed)
                    self.assertTrue(any(bit.startswith('reconcile=42:') and bit.endswith(':' + expected) for bit in bits), bits)

        # 2. With NO live worker and NO open PR, owner > tracking > blocked > needs-triage > ready-for-agent > status:進行中.
        stale_order = ['owner', 'tracking', 'blocked', 'needs-triage', 'ready-for-agent', 'status:進行中']
        for a, b in itertools.combinations(stale_order, 2):
            with self.subTest(mode='no_live', pair=(a, b)):
                expected = a
                row = issue(42, [a, b, 'P2'], BRIEF)
                acts = []
                bits, _changed = fw.reconcile_pass(
                    make_config(), {}, NOW, [],
                    list_open=lambda _r: [row],
                    list_prs=lambda _r: [],
                    act=lambda c: acts.append(c) or 0,
                    inventory_ok=True,
                )
                final = apply_edits([a, b, 'P2'], acts, 42)
                self.assertEqual(issue_state.current_states(final), [expected])
                self.assertTrue(any(bit.startswith('reconcile=42:') and bit.endswith(':' + expected) for bit in bits), bits)

    def test_issue_state_heal_target_respects_in_progress_live_flag(self):
        for other in ('owner', 'tracking', 'blocked'):
            self.assertEqual(issue_state.heal_target(['status:進行中', other], in_progress_live=True), 'status:進行中')
            self.assertEqual(issue_state.heal_target(['status:進行中', other], in_progress_live=False), other)
            ok, _ = issue_state.check_transition(['status:進行中', other], other, 'cron', in_progress_live=False)
            self.assertTrue(ok)
            refused, _ = issue_state.check_transition(['status:進行中', other], 'status:進行中', 'cron', in_progress_live=False)
            self.assertFalse(refused)

    def test_issue_with_no_state_label_gets_needs_triage_and_p2_if_unprioritized(self):
        rows = [
            issue(10, [], BRIEF),
            issue(11, ['P1'], BRIEF),
        ]
        acts = []
        bits, _changed = fw.reconcile_pass(
            make_config(), {}, NOW, [],
            list_open=lambda _r: rows,
            list_prs=lambda _r: [],
            act=lambda c: acts.append(c) or 0,
            inventory_ok=True,
        )
        self.assertEqual(apply_edits([], acts, 10), {'needs-triage', 'P2'})
        self.assertEqual(apply_edits(['P1'], acts, 11), {'needs-triage', 'P1'})
        self.assertIn('reconcile=10:none:needs-triage', bits)
        self.assertIn('reconcile=11:none:needs-triage', bits)

    def test_old_hold_labels_are_skipped_for_zero_one_or_multiple_states(self):
        for hold in ('deferred', 'ready-for-human', 'needs-elon', 'needs-redesign'):
            for extra in ([], ['blocked'], ['owner', 'ready-for-agent'], [fw.ISSUE_CLAIM_LABEL]):
                with self.subTest(hold=hold, extra=extra):
                    row = issue(20, [hold] + extra, BRIEF)
                    acts = []
                    state = {}
                    for _ in range(3):
                        fw.reconcile_pass(
                            make_config(), state, NOW, [],
                            list_open=lambda _r: [row],
                            list_prs=lambda _r: [],
                            act=lambda c: acts.append(c) or 0,
                            inventory_ok=True,
                        )
                    self.assertEqual(acts, [])


class OrphanRequeueTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_orphan_requeues_to_ready_on_first_return_and_needs_triage_on_second_same_body(self):
        state = {}  # issue is NOT in issue_scan_started: covers every status:進行中 issue
        row = issue(88, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF)

        # Pass 1: 1st good inventory -> recorded, no label change yet.
        acts1 = []
        bits1, _ = fw.reconcile_pass(
            make_config(), state, NOW, [],
            list_open=lambda _r: [row], list_prs=lambda _r: [],
            act=lambda c: acts1.append(c) or 0, inventory_ok=True,
            has_unpushed_work=lambda *_a: False,
        )
        self.assertEqual(acts1, [])
        self.assertEqual(bits1, [])

        # Pass 2: 2nd consecutive good inventory -> ready-for-agent.
        acts2 = []
        bits2, _ = fw.reconcile_pass(
            make_config(), state, NOW + 300, [],
            list_open=lambda _r: [row], list_prs=lambda _r: [],
            act=lambda c: acts2.append(c) or 0, inventory_ok=True,
            has_unpushed_work=lambda *_a: False,
        )
        self.assertEqual(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts2, 88), {'ready-for-agent', 'P1'})
        self.assertIn('reconcile=88:%s:ready-for-agent' % fw.ISSUE_CLAIM_LABEL, bits2)

        # Claimed again on the SAME body, then orphaned again: Pass 3 records 1st inventory, Pass 4 -> needs-triage + comment.
        acts3 = []
        fw.reconcile_pass(
            make_config(), state, NOW + 600, [],
            list_open=lambda _r: [row], list_prs=lambda _r: [],
            act=lambda c: acts3.append(c) or 0, inventory_ok=True,
            has_unpushed_work=lambda *_a: False,
        )
        self.assertEqual(acts3, [])

        acts4 = []
        bits4, _ = fw.reconcile_pass(
            make_config(), state, NOW + 900, [],
            list_open=lambda _r: [row], list_prs=lambda _r: [],
            act=lambda c: acts4.append(c) or 0, inventory_ok=True,
            has_unpushed_work=lambda *_a: False,
        )
        self.assertEqual(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], acts4, 88), {'needs-triage', 'P1'})
        self.assertIn('reconcile=88:%s:needs-triage' % fw.ISSUE_CLAIM_LABEL, bits4)
        self.assertTrue(any(c[:3] == ['gh', 'issue', 'comment'] and c[3] == '88' for c in acts4), acts4)

    def test_edited_body_resets_second_return_counter(self):
        state = {}
        row_v1 = issue(89, [fw.ISSUE_CLAIM_LABEL], BRIEF)
        row_v2 = issue(89, [fw.ISSUE_CLAIM_LABEL], BRIEF + '\nUpdated details\n')
        for _ in range(2):
            fw.reconcile_pass(
                make_config(), state, NOW, [],
                list_open=lambda _r: [row_v1], list_prs=lambda _r: [],
                act=lambda _c: 0, inventory_ok=True, has_unpushed_work=lambda *_a: False,
            )
        acts = []
        for _ in range(2):
            bits, _ = fw.reconcile_pass(
                make_config(), state, NOW + 600, [],
                list_open=lambda _r: [row_v2], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True, has_unpushed_work=lambda *_a: False,
            )
        self.assertIn('reconcile=89:%s:ready-for-agent' % fw.ISSUE_CLAIM_LABEL, bits)

    def test_live_worker_between_passes_resets_two_in_a_row_streak(self):
        state = {}
        row = issue(90, [fw.ISSUE_CLAIM_LABEL], BRIEF)
        acts = []
        # Pass 1: absent
        fw.reconcile_pass(make_config(), state, NOW, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                          act=lambda c: acts.append(c) or 0, inventory_ok=True, has_unpushed_work=lambda *_a: False)
        # Pass 2: live worker present -> resets streak
        fw.reconcile_pass(make_config(), state, NOW + 300, [live_worker_for(90)], list_open=lambda _r: [row],
                          list_prs=lambda _r: [], act=lambda c: acts.append(c) or 0, inventory_ok=True,
                          has_unpushed_work=lambda *_a: False)
        # Pass 3: absent again -> only 1st good inventory, must NOT requeue yet
        fw.reconcile_pass(make_config(), state, NOW + 600, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                          act=lambda c: acts.append(c) or 0, inventory_ok=True, has_unpushed_work=lambda *_a: False)
        self.assertEqual(acts, [])

    def test_orphan_with_unpushed_work_is_not_requeued(self):
        with tempfile.TemporaryDirectory() as tmp:
            origin = Path(tmp) / 'origin.git'
            main_wt = Path(tmp) / 'repo'
            issue_wt = Path(tmp) / 'wt-issue-91'
            subprocess.run(['git', 'init', '--bare', '-q', str(origin)], check=True)
            subprocess.run(['git', 'clone', '-q', str(origin), str(main_wt)], check=True)
            for key, val in (('user.email', 'test@example.com'), ('user.name', 'Test')):
                subprocess.run(['git', '-C', str(main_wt), 'config', key, val], check=True)
            (main_wt / 'README.md').write_text('base\n')
            subprocess.run(['git', '-C', str(main_wt), 'add', 'README.md'], check=True)
            subprocess.run(['git', '-C', str(main_wt), 'commit', '-q', '-m', 'init'], check=True)
            subprocess.run(['git', '-C', str(main_wt), 'push', '-q', '-u', 'origin', 'HEAD'], check=True)

            # Create a worktree for issue-91 with an unpushed commit and NO worker row at all.
            subprocess.run(
                ['git', '-C', str(main_wt), 'worktree', 'add', '-q', '-b', 'dev/issue-91', str(issue_wt)],
                check=True,
            )
            (issue_wt / 'work.txt').write_text('local work\n')
            subprocess.run(['git', '-C', str(issue_wt), 'add', 'work.txt'], check=True)
            subprocess.run(['git', '-C', str(issue_wt), 'commit', '-q', '-m', 'wip'], check=True)

            cfg = make_config(repo_roots={REPO: str(main_wt)})
            row = issue(91, [fw.ISSUE_CLAIM_LABEL], BRIEF)
            state = {}
            acts = []
            for step in range(3):
                bits, _ = fw.reconcile_pass(
                    cfg, state, NOW + step * 300, [],
                    list_open=lambda _r: [row], list_prs=lambda _r: [],
                    act=lambda c: acts.append(c) or 0, inventory_ok=True,
                )
            self.assertEqual(acts, [])
            self.assertIn('reconcile_skip=91:unpushed', bits)

            # Also check exited worker row with Orca retainedReason=unpushed.
            retained_worker = {
                'dispatchId': 'd_old',
                'dispatchStatus': 'stopped',
                'terminalState': 'retained',
                '_task_title': '#92|fullstack-dev',
                '_repo': REPO,
                'resource': {'retainedReason': 'unpushed'},
                'projection': {'liveness': {'verdict': 'exited'}, 'host': {'id': 'local'}},
            }
            row92 = issue(92, [fw.ISSUE_CLAIM_LABEL], BRIEF)
            acts92 = []
            state92 = {}
            for step in range(3):
                bits92, _ = fw.reconcile_pass(
                    make_config(), state92, NOW + step * 300, [retained_worker],
                    list_open=lambda _r: [row92], list_prs=lambda _r: [],
                    act=lambda c: acts92.append(c) or 0, inventory_ok=True,
                )
            self.assertEqual(acts92, [])
            self.assertIn('reconcile_skip=92:unpushed', bits92)

    def test_started_orphan_runs_reconcile_then_issue_scan_with_unpushed_and_return_count(self):
        """Two-phase integration test: an issue in issue_scan_started past the grace period must obey
        reconcile's unpushed-work guard, two-inventory rule, and second-return-to-needs-triage rule
        even when issue_scan_pass runs right after reconcile_pass in the same pass."""
        cfg = make_config()
        stale_started_at = NOW - fw.ISSUE_RESTART_GRACE_SECONDS - 60

        def run_both(state, row, now, unpushed):
            rec_acts, scan_acts, starts = [], [], []
            rec_bits, _ = fw.reconcile_pass(
                cfg, state, now, [],
                list_open=lambda _r: [row],
                list_prs=lambda _r: [],
                act=lambda c: rec_acts.append(c) or 0,
                inventory_ok=True,
                has_unpushed_work=lambda *_a: unpushed,
            )
            # If reconcile moved the issue out of status:進行中, issue_scan sees the updated claimed list.
            still_claimed = [] if any(b.startswith('reconcile=%d:' % row['number']) for b in rec_bits) else [row]
            scan_notices, scan_bits = fw.issue_scan_pass(
                cfg, state, now, [],
                list_issues=lambda _r: [],
                list_claimed=lambda _r: still_claimed,
                pr_fetch=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda c: starts.append(c) or 0,
                act=lambda c: scan_acts.append(c) or 0,
                inventory_ok=True,
                pick_fn=lambda role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
            )
            return rec_bits, rec_acts, scan_bits, scan_acts, scan_notices, starts

        # 1. Started orphan with unpushed work: neither reconcile nor issue_scan requeues it.
        row_u = issue(95, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF)
        state_u = {
            'issue_scan_backlog_sweep_at': NOW,
            'issue_scan_started': {REPO: [95]},
            'issue_scan_started_at': {REPO: {'95': stale_started_at}},
        }
        for step in range(3):
            r_bits, r_acts, s_bits, s_acts, s_notices, starts = run_both(state_u, row_u, NOW + step * 300, unpushed=True)
            self.assertIn('reconcile_skip=95:unpushed', r_bits)
            self.assertEqual((r_acts, s_acts, starts), ([], [], []))
            self.assertFalse(any('restarted' in str(n) for n in s_notices), s_notices)
            self.assertFalse(any(b.startswith('issue_restart=95') for b in s_bits), s_bits)

        # 2. Started orphan without unpushed work: Pass 1 records absent=1 (0 edits across both phases),
        # Pass 2 moves to ready-for-agent and records return count=1; Passes 3+4 on same body move to needs-triage.
        row_r = issue(96, [fw.ISSUE_CLAIM_LABEL, 'P1'], BRIEF)
        state_r = {
            'issue_scan_backlog_sweep_at': NOW,
            'issue_scan_started': {REPO: [96]},
            'issue_scan_started_at': {REPO: {'96': stale_started_at}},
        }
        r_bits1, r_acts1, _sb1, s_acts1, _sn1, _st1 = run_both(state_r, row_r, NOW, unpushed=False)
        self.assertEqual((r_bits1, r_acts1, s_acts1), ([], [], []))
        self.assertEqual(state_r['reconcile_orphan_absent'][REPO]['96'], 1)

        r_bits2, r_acts2, _sb2, s_acts2, _sn2, _st2 = run_both(state_r, row_r, NOW + 300, unpushed=False)
        self.assertIn('reconcile=96:%s:ready-for-agent' % fw.ISSUE_CLAIM_LABEL, r_bits2)
        self.assertEqual(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], r_acts2, 96), {'ready-for-agent', 'P1'})
        self.assertEqual(s_acts2, [])
        self.assertEqual(state_r['reconcile_orphan_returns'][REPO]['96']['count'], 1)
        self.assertEqual(state_r['issue_scan_started'][REPO], [])

        # Re-started on the SAME body, then orphaned again past grace period.
        state_r['issue_scan_started'][REPO] = [96]
        state_r['issue_scan_started_at'][REPO]['96'] = NOW + 300
        r_bits3, r_acts3, _sb3, s_acts3, _sn3, _st3 = run_both(
            state_r, row_r, NOW + 300 + fw.ISSUE_RESTART_GRACE_SECONDS + 60, unpushed=False,
        )
        self.assertEqual((r_bits3, r_acts3, s_acts3), ([], [], []))

        r_bits4, r_acts4, _sb4, s_acts4, _sn4, _st4 = run_both(
            state_r, row_r, NOW + 600 + fw.ISSUE_RESTART_GRACE_SECONDS + 60, unpushed=False,
        )
        self.assertIn('reconcile=96:%s:needs-triage' % fw.ISSUE_CLAIM_LABEL, r_bits4)
        self.assertEqual(apply_edits([fw.ISSUE_CLAIM_LABEL, 'P1'], r_acts4, 96), {'needs-triage', 'P1'})
        self.assertEqual(s_acts4, [])
        self.assertEqual(state_r['reconcile_orphan_returns'][REPO]['96']['count'], 2)


class UnreadableListSafetyTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_unreadable_inventory_issue_list_or_pr_list_makes_no_label_change(self):
        unlabeled = issue(5, [], BRIEF)
        dual = issue(6, ['owner', 'ready-for-agent'], BRIEF)
        blocked = issue(7, ['blocked'], blocked_body('Blocked by: #1'))

        # 1. Unreadable worker inventory -> zero changes for all repos.
        acts = []
        bits, changed = fw.reconcile_pass(
            make_config(), {}, NOW, [],
            list_open=lambda _r: [unlabeled, dual, blocked],
            list_prs=lambda _r: [],
            issue_state=lambda _r, _n: 'CLOSED',
            act=lambda c: acts.append(c) or 0,
            inventory_ok=False,
        )
        self.assertEqual(acts, [])
        self.assertEqual(changed, set())
        self.assertIn('reconcile_skipped=inventory', bits)

        # 2. Unreadable issue list for one repo -> zero changes for that repo, other repo still runs.
        acts2 = []
        bits2, changed2 = fw.reconcile_pass(
            make_config(repos=(OTHER_REPO, REPO)), {}, NOW, [],
            list_open=lambda r: None if r == OTHER_REPO else [unlabeled],
            list_prs=lambda _r: [],
            act=lambda c: acts2.append(c) or 0,
            inventory_ok=True,
        )
        self.assertIn('reconcile_skip=%s:issue_list' % OTHER_REPO, bits2)
        self.assertEqual(changed2, {REPO})
        self.assertEqual(len(acts2), 1)
        self.assertEqual(acts2[0][5], REPO)

        # 3. Unreadable PR list for one repo -> zero changes for that repo.
        acts3 = []
        bits3, changed3 = fw.reconcile_pass(
            make_config(), {}, NOW, [],
            list_open=lambda _r: [unlabeled, dual, blocked],
            list_prs=lambda _r: None,
            issue_state=lambda _r, _n: 'CLOSED',
            act=lambda c: acts3.append(c) or 0,
            inventory_ok=True,
        )
        self.assertEqual(acts3, [])
        self.assertEqual(changed3, set())
        self.assertIn('reconcile_skip=%s:pr_list' % REPO, bits3)


class TypedBlockersTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_blocked_until_clears_on_its_taipei_day_and_not_the_day_before(self):
        row = issue(30, ['blocked'], blocked_body('Blocked until: 2026-12-31'))
        tz = dt.timezone(dt.timedelta(hours=8))
        day_before = dt.datetime(2026, 12, 30, 23, 59, 59, tzinfo=tz).timestamp()
        # 2026-12-31 00:00:00+08:00 is 2026-12-30 16:00:00 UTC -> proves Asia/Taipei, not UTC.
        on_the_day = dt.datetime(2026, 12, 31, 0, 0, 0, tzinfo=tz).timestamp()

        acts_before = []
        bits_before, _ = fw.reconcile_pass(
            make_config(), {}, day_before, [],
            list_open=lambda _r: [row], list_prs=lambda _r: [],
            act=lambda c: acts_before.append(c) or 0, inventory_ok=True,
        )
        self.assertEqual(acts_before, [])
        self.assertIn('reconcile_skip=30:until 2026-12-31', bits_before)

        acts_day = []
        bits_day, _ = fw.reconcile_pass(
            make_config(), {}, on_the_day, [],
            list_open=lambda _r: [row], list_prs=lambda _r: [],
            act=lambda c: acts_day.append(c) or 0, inventory_ok=True,
        )
        self.assertEqual(apply_edits(['blocked'], acts_day, 30), {'ready-for-agent'})
        self.assertIn('reconcile=30:blocked:ready-for-agent', bits_day)

    def test_blocked_by_deploy_clears_on_same_sha_and_descendant_only_and_ignores_unreachable(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo_dir = Path(tmp) / 'app'
            repo_dir.mkdir()
            subprocess.run(['git', 'init', '-q', str(repo_dir)], check=True)
            for key, val in (('user.email', 'test@example.com'), ('user.name', 'Test')):
                subprocess.run(['git', '-C', str(repo_dir), 'config', key, val], check=True)

            (repo_dir / 'f.txt').write_text('one\n')
            subprocess.run(['git', '-C', str(repo_dir), 'add', 'f.txt'], check=True)
            subprocess.run(['git', '-C', str(repo_dir), 'commit', '-q', '-m', 'c1'], check=True)
            sha_a = subprocess.check_output(['git', '-C', str(repo_dir), 'rev-parse', 'HEAD'], text=True).strip()

            (repo_dir / 'f.txt').write_text('two\n')
            subprocess.run(['git', '-C', str(repo_dir), 'add', 'f.txt'], check=True)
            subprocess.run(['git', '-C', str(repo_dir), 'commit', '-q', '-m', 'c2'], check=True)
            sha_b = subprocess.check_output(['git', '-C', str(repo_dir), 'rev-parse', 'HEAD'], text=True).strip()

            # Unrelated orphan commit C.
            subprocess.run(['git', '-C', str(repo_dir), 'checkout', '-q', '--orphan', 'other'], check=True)
            (repo_dir / 'other.txt').write_text('other\n')
            subprocess.run(['git', '-C', str(repo_dir), 'add', 'other.txt'], check=True)
            subprocess.run(['git', '-C', str(repo_dir), 'commit', '-q', '-m', 'c3'], check=True)
            sha_c = subprocess.check_output(['git', '-C', str(repo_dir), 'rev-parse', 'HEAD'], text=True).strip()

            live_response = {'payload': ''}

            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    if live_response['payload'] is None:
                        self.send_response(503)
                        self.end_headers()
                        return
                    body = live_response['payload'].encode('utf-8')
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/json')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def log_message(self, *_args):
                    pass

            server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            self.addCleanup(server.shutdown)
            self.addCleanup(server.server_close)

            url = f'http://127.0.0.1:{port}/build'
            cfg = make_config(deploy_build_urls={REPO: url}, repo_roots={REPO: str(repo_dir)})
            row = issue(31, ['blocked'], blocked_body(f'Blocked by deploy: {REPO}@{sha_a[:12]}'))

            # 1. Same SHA clears.
            live_response['payload'] = json.dumps({'sha': sha_a})
            acts = []
            bits, _ = fw.reconcile_pass(
                cfg, {}, NOW, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(apply_edits(['blocked'], acts, 31), {'ready-for-agent'})
            self.assertIn('reconcile=31:blocked:ready-for-agent', bits)

            # 2. Descendant SHA clears.
            live_response['payload'] = json.dumps({'commit': sha_b})
            acts = []
            bits, _ = fw.reconcile_pass(
                cfg, {}, NOW, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(apply_edits(['blocked'], acts, 31), {'ready-for-agent'})

            # 3. Unrelated SHA stays blocked.
            live_response['payload'] = json.dumps({'sha': sha_c})
            acts = []
            fw.reconcile_pass(
                cfg, {}, NOW, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(acts, [])

            # 4. Ancestor (older deploy, live=A, required=B) stays blocked.
            row_b = issue(32, ['blocked'], blocked_body(f'Blocked by deploy: {REPO}@{sha_b[:12]}'))
            live_response['payload'] = json.dumps({'sha': sha_a})
            acts = []
            fw.reconcile_pass(
                cfg, {}, NOW, [], list_open=lambda _r: [row_b], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(acts, [])

            # 5. Unreachable URL (HTTP 503 and connection refused) stays blocked.
            live_response['payload'] = None
            acts = []
            fw.reconcile_pass(
                cfg, {}, NOW, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(acts, [])

            cfg_dead = make_config(deploy_build_urls={REPO: 'http://127.0.0.1:1/unreachable'}, repo_roots={REPO: str(repo_dir)})
            acts = []
            fw.reconcile_pass(
                cfg_dead, {}, NOW, [], list_open=lambda _r: [row], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(acts, [])

            # 6. No deploy_build_urls entry -> stays blocked.
            acts = []
            fw.reconcile_pass(
                make_config(repo_roots={REPO: str(repo_dir)}), {}, NOW, [],
                list_open=lambda _r: [row], list_prs=lambda _r: [],
                act=lambda c: acts.append(c) or 0, inventory_ok=True,
            )
            self.assertEqual(acts, [])

    def test_issue_blocker_refs_never_reads_blocked_by_deploy_as_issue_number(self):
        row = issue(33, ['blocked'], (
            'Blocked by deploy: owner/app@abcdef1234 #99\n\n'
            '## Blocked by\n'
            '- Blocked by deploy: owner/app@1234567 #100\n\n'
            '## Notes\n'
            + BRIEF
        ))
        self.assertEqual(fw.issue_blocker_refs(row, REPO), [])
        parsed = fw.parse_typed_blockers(row, REPO)
        self.assertEqual(parsed.issue_refs, [])
        self.assertEqual(parsed.deploys, [('owner/app', 'abcdef1234'), ('owner/app', '1234567')])

    def test_human_gate_word_on_any_typed_blocker_line_goes_to_needs_triage_never_ready(self):
        cases = [
            'Blocked by: #5 and owner approval',
            'Blocked until: 2020-01-01 (after Elon sign-off)',
            f'Blocked by deploy: {REPO}@abcdef1234 after owner approval',
        ]
        for line in cases:
            with self.subTest(line=line):
                row = issue(34, ['blocked'], blocked_body(line))
                acts = []
                bits, _ = fw.reconcile_pass(
                    make_config(deploy_build_urls={REPO: 'https://example.invalid/build'}),
                    {}, NOW, [],
                    list_open=lambda _r: [row],
                    list_prs=lambda _r: [],
                    issue_state=lambda _r, _n: 'CLOSED',
                    fetch_deploy_sha=lambda _u: 'abcdef1234',
                    act=lambda c: acts.append(c) or 0,
                    inventory_ok=True,
                )
                final = apply_edits(['blocked'], acts, 34)
                self.assertEqual(final, {'needs-triage'})
                self.assertNotIn('ready-for-agent', final)
                self.assertIn('reconcile=34:blocked:needs-triage', bits)
                self.assertTrue(any(c[:3] == ['gh', 'issue', 'comment'] and 'person' in c[-1] for c in acts), acts)


class CapAndSourceTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_caps_at_ten_moves_per_repo_per_pass(self):
        repo_a_rows = [issue(n, [], BRIEF) for n in range(1, 16)]
        repo_b_rows = [issue(101, [], BRIEF), issue(102, [], BRIEF)]
        acts = []
        bits, changed = fw.reconcile_pass(
            make_config(repos=(REPO, OTHER_REPO)), {}, NOW, [],
            list_open=lambda r: repo_a_rows if r == REPO else repo_b_rows,
            list_prs=lambda _r: [],
            act=lambda c: acts.append(c) or 0,
            inventory_ok=True,
        )
        repo_a_edits = [c for c in acts if c[:3] == ['gh', 'issue', 'edit'] and c[5] == REPO]
        repo_b_edits = [c for c in acts if c[:3] == ['gh', 'issue', 'edit'] and c[5] == OTHER_REPO]
        self.assertEqual(len(repo_a_edits), 10)
        self.assertEqual(len(repo_b_edits), 2)
        self.assertIn('reconcile_cap=%s:10' % REPO, bits)
        self.assertEqual(changed, {REPO, OTHER_REPO})

    def test_no_raw_gh_issue_edit_state_label_write_remains_in_fleet_watch_source(self):
        """Acceptance: no raw `gh issue edit` state label write is left in script/fleet-watch.py."""
        source = SCRIPT_PATH.read_text(encoding='utf-8')
        tree = ast.parse(source, filename=str(SCRIPT_PATH))
        raw_edits = []
        for node in ast.walk(tree):
            if isinstance(node, (ast.List, ast.Tuple)):
                consts = [
                    elt.value for elt in node.elts[:4]
                    if isinstance(elt, ast.Constant) and isinstance(elt.value, str)
                ]
                if len(consts) >= 3 and consts[:3] == ['gh', 'issue', 'edit']:
                    raw_edits.append((node.lineno, consts))
        self.assertEqual(raw_edits, [], f'raw gh issue edit list literal found in fleet-watch.py: {raw_edits}')
        self.assertIsNone(
            re.search(r"""['"]gh\s+issue\s+edit\b""", source),
            'raw gh issue edit string found in fleet-watch.py',
        )

    def test_main_runs_reconcile_inside_early_recovery_before_babysit(self):
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
                'worker_stall': {'label_repo': REPO},
            }))
            ran = []
            logged_lines = []
            now_box = [1_700_000_000.0]

            def clock():
                return now_box[0]

            def rec_stub(*_a, **kwargs):
                ran.append(('reconcile', kwargs.get('deadline')))
                now_box[0] += 1.0
                return ['reconcile=7:none:needs-triage'], {REPO}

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
                stack.enter_context(patch.object(fw, 'reconcile_pass', side_effect=rec_stub))
                stack.enter_context(patch.object(fw, 'open_handoff_pass', side_effect=lambda *_a, **_k: (ran.append(('open_handoffs', _k.get('deadline'))), [])[1]))
                stack.enter_context(patch.object(fw, 'worker_stall_pass', side_effect=lambda *_a, **_k: (ran.append(('stall', _k.get('deadline'))), ([], []))[1]))
                stack.enter_context(patch.object(fw, 'babysit_pass', side_effect=lambda *_a, **_k: (ran.append(('babysit', None)), ([], [], []))[1]))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', return_value=([], [])))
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
                stack.enter_context(patch.object(fw, 'orphan_terminal_sweep', return_value=[]))
                stack.enter_context(patch.object(fw, 'idle_seat_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)

            names = [name for name, _ in ran]
            self.assertEqual(names, ['reconcile', 'open_handoffs', 'stall', 'babysit'])
            # Shared 30 s early recovery deadline across reconcile, open_handoffs and stall.
            deadlines = {dl for name, dl in ran if name in ('reconcile', 'open_handoffs', 'stall')}
            self.assertEqual(len(deadlines), 1)
            self.assertEqual(next(iter(deadlines)), 1_700_000_000.0 + fw.EARLY_RECOVERY_SECONDS)
            self.assertEqual(len(logged_lines), 1)
            self.assertIn('reconcile reconcile=7:none:needs-triage', logged_lines[0])


if __name__ == '__main__':
    unittest.main()
