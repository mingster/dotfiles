"""Unit tests for #3279: PR close-time tune-up, phase priority, parallel rework/verifier waves,
non-inverted floor-wave sizing (150-180s window), conflict-skipping wave packing, fix-round overlap
exemption, 10m rework/ship pending self-heal, babysit traps, and #3273 follow-ups."""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
sys.path.insert(0, str(TESTS_DIR))
import fleet_watch_test_env  # noqa: E402, F401

spec = importlib.util.spec_from_file_location('fleet_watch_pr_close_time', SCRIPT_DIR / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import BIG_CODE, TEST_FILES, pr as tier_pr, scan_config as tier_config  # noqa: E402
from test_fleet_watch_pass_deadline import Clock, T0  # noqa: E402

REPO = 'o/r'
HEAD = 'a' * 40
NOW = 1_700_000_000.0


def _ready_issue(number, files=None, labels=None, body_extra=''):
    paths = files or ['src/item_%d.py' % number]
    allowed = '\n'.join('- %s' % p for p in paths)
    lbls = labels or ['ready-for-agent', 'P1']
    return {
        'number': number,
        'title': 'feat: item %d' % number,
        'body': '## Acceptance\n- [ ] ok\n\n## Allowed files\n%s\n%s' % (allowed, body_extra),
        'comments': [],
        'labels': [{'name': n} for n in lbls],
        'createdAt': '2026-01-01T00:00:00Z',
        'updatedAt': '2026-01-01T00:00:00Z',
    }


def _failing_checks_pr(number, head=HEAD, comments=None, rollup=None, files=None):
    pr_files = list(files if files is not None else BIG_CODE)
    first_path = pr_files[0]['path'] if pr_files and isinstance(pr_files[0], dict) else 'src/app.py'
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'headRefName': 'dev/pr-%d' % number,
        'mergeable': 'MERGEABLE',
        'mergeStateStatus': 'CLEAN',
        'body': 'Closes #%d\nBuilder: agent=claude model=sonnet\n## Self-check\nexit 0\n' % number,
        'files': pr_files,
        'labels': [],
        'comments': list(comments if comments is not None else [
            {'body': 'Checks: FAIL head=%s\n%s failed' % (head, first_path), 'createdAt': '2026-12-30T10:00:00Z'},
        ]),
        'statusCheckRollup': list(rollup if rollup is not None else []),
    }


class PhasePriorityReorderTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_babysit_and_issue_scan_execute_before_finished_worktree_sweep_and_housekeeping(self):
        order = []
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            cfg_path = home / 'config.json'
            state_path = home / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'run_1', 'terminal': 'term_1', 'waiter_pattern': 'w1'}],
                'pr_watch': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'repo_roots': {REPO: str(home)}},
                'host_caps': {'local': 4},
            }))

            def fake_rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('orchestration', 'worker-list'):
                    return {'workers': [], 'page': {'hasMore': False}}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {}

            with contextlib.ExitStack() as stack:
                for cm in (
                    fleet_watch_test_env.redirect_main_log_under(str(home)),
                    patch.dict(os.environ, {
                        'SHIP_FLEET_PULL_LOG': str(home / 'fleet-pull.log'),
                        'TEMPLATE_SYNC_STATE': str(home / 'template-sync.json'),
                    }),
                    patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]),
                    patch.object(fw, 'bind_pass_config', return_value='ok'),
                    patch.object(fw, 'coordinator_stage', return_value=([], False)),
                    patch.object(fw, 'rpc', side_effect=fake_rpc),
                    patch.object(fw, 'github_rate_limit_remaining', return_value=4500),
                    patch.object(fw, 'fetch_prs', return_value=[]),
                    patch.object(fw, 'fetch_open_prs', return_value=[]),
                    patch.object(fw, 'babysit_pass', side_effect=lambda *a, **k: (order.append('babysit'), ([], [], []))[1]),
                    patch.object(fw, 'issue_scan_pass', side_effect=lambda *a, **k: (order.append('issue_scan'), ([], []))[1]),
                    patch.object(fw, 'pr_notices', side_effect=lambda *a, **k: (order.append('pr_notices'), [])[1]),
                    patch.object(fw, 'parked_unread_pass', side_effect=lambda *a, **k: (order.append('parked_unread'), [])[1]),
                    patch.object(fw, 'finished_worktree_sweep', side_effect=lambda *a, **k: (order.append('worktree_sweep'), [])[1]),
                    patch.object(fw, 'stale_worktree_notices', side_effect=lambda *a, **k: (order.append('stale_worktree_notices'), [])[1]),
                    patch.object(fw, 'heavy_jobs_pass', side_effect=lambda *a, **k: order.append('heavy_jobs')),
                    patch.object(fw, 'usage_notices', return_value=[]),
                    patch.object(fw, 'cancelled_checks_pass', return_value=([], [])),
                    patch.object(fw, 'workflow_notices', return_value=[]),
                    patch.object(fw, 'main_red_notices', return_value=[]),
                    patch.object(fw, 'stale_board_notices', return_value=[]),
                    patch.object(fw, 'template_pin_notices', return_value=[]),
                    patch.object(fw, 'template_sync_reconcile', return_value=[]),
                    patch.object(fw, 'orphan_reaper_notices', return_value=[]),
                    patch.object(fw, 'mailbox_alert_pass', return_value=[]),
                    patch.object(fw, 'tier0_audit_pass', return_value=([], [])),
                    patch.object(fw, 'deliver_notices'),
                    contextlib.redirect_stdout(io.StringIO()),
                    contextlib.redirect_stderr(io.StringIO()),
                ):
                    stack.enter_context(cm)
                rc = fw.main()

        self.assertEqual(rc, 0)
        for critical in ('babysit', 'issue_scan'):
            self.assertIn(critical, order)
        for housekeeping in ('pr_notices', 'stale_worktree_notices', 'parked_unread', 'worktree_sweep', 'heavy_jobs'):
            self.assertIn(housekeeping, order)
            self.assertLess(order.index('babysit'), order.index(housekeeping), order)
            self.assertLess(order.index('issue_scan'), order.index(housekeeping), order)


class ShipCapParallelWavesAndFloorTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_ship_and_babysit_caps_are_at_least_eight(self):
        self.assertGreaterEqual(fw.SHIP_PER_PASS, 8)
        self.assertGreaterEqual(fw.BABYSIT_PASS_CAP, 8)
        clock = Clock(5.0)
        shipped = []

        def start(cmd):
            shipped.append(int(cmd[cmd.index('--pr') + 1]))
            clock.now += 2.0
            return 0

        state = {'issue_scan_backlog_sweep_at': NOW}
        prs = [tier_pr(n, TEST_FILES) for n in range(1, 10)]
        with patch.object(fw.time, 'time', clock):
            fw.begin_pass_clock(now=T0)
            _n, bits = fw.issue_scan_pass(
                tier_config('/tmp/app'), state, NOW, [], list_issues=lambda _r: [],
                pr_fetch=lambda _r: list(prs),
                gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
                start_worker=start,
            )
        self.assertEqual(len(shipped), 8, bits)
        self.assertIn('ship_budget=9', bits)

    def test_rework_runs_in_parallel_wave_and_is_exempt_from_start_finish_by(self):
        barrier = threading.Barrier(2, timeout=5.0)
        started_prs = []

        def parallel_start(cmd):
            barrier.wait()
            started_prs.append(cmd)
            return fw.BabysitStartResult(0, '', 'ctx_rw_%d' % len(started_prs))

        prs = [_failing_checks_pr(10, head='1' * 40), _failing_checks_pr(11, head='2' * 40)]
        state = {'issue_scan_backlog_sweep_at': NOW}
        # 150s in: past START_FINISH_BY (140s), but within PASS_HARD_END (250s).
        with tempfile.TemporaryDirectory() as root, patch.object(fw.time, 'time', Clock(150.0)):
            fw.begin_pass_clock(now=T0)
            cfg = tier_config(root)
            cfg['host_caps'] = {'local': 4}
            cfg['work_order'] = None
            _n, bits = fw.issue_scan_pass(
                cfg, state, NOW, [], list_issues=lambda _r: [],
                pr_fetch=lambda _r: prs,
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=parallel_start, act=lambda _c: 0,
            )
        self.assertEqual(len(started_prs), 2, bits)
        self.assertEqual(len([b for b in bits if b.startswith('rework_start=')]), 2, bits)

    def test_babysit_verifiers_run_in_parallel_wave(self):
        # First verifier probes the coordinator fence (#1199); remaining verifiers run concurrently in one parallel wave (#3279).
        barrier = threading.Barrier(2, timeout=5.0)
        started = []
        lock = threading.Lock()

        def parallel_start(cmd):
            with lock:
                idx = len(started)
                started.append(cmd)
            if idx >= 1:
                barrier.wait()
            return fw.BabysitStartResult(0, '', 'ctx_v_%d' % (idx + 1), 'term_v')

        prs = [tier_pr(20, BIG_CODE), tier_pr(21, BIG_CODE), tier_pr(22, BIG_CODE)]
        with tempfile.TemporaryDirectory() as root, patch.object(fw.time, 'time', Clock(10.0)):
            fw.begin_pass_clock(now=T0)
            cfg = tier_config(root)
            cfg['babysit'].pop('per_pass_cap', None)  # uses raised default BABYSIT_PASS_CAP = 8
            _n, lines, bits = fw.babysit_pass(
                cfg, {}, [], pr_fetch=lambda _r: prs, start_worker=parallel_start,
                pick=lambda _role, **_kw: {'selected': {'provider': 'cursor', 'model': 'm', 'eligible': True}},
                owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None, now=NOW, term_times={},
            )
        self.assertEqual(len(started), 3, (lines, bits))

    def test_floor_wave_150_to_180s_window_is_never_tighter_than_above_min_active(self):
        # Fix-round Fail-first test 3b: under min_active with no fixed agent (unknown provider could be Antigravity 105s),
        # a builder starts at 145s (145+105+25=275<=280) and is held at 155s and 178s so it never risks a 280s kill.
        issues = [_ready_issue(n) for n in range(1, 10)]
        for label, elapsed, expect_start in (
            ('under_floor_145s', 145.0, True),
            ('under_floor_155s', 155.0, False),
            ('under_floor_178s', 178.0, False),
        ):
            with self.subTest(case=label), tempfile.TemporaryDirectory() as root:
                fw.begin_pass_counts()
                clock = Clock(elapsed)
                starts = []

                def start(cmd):
                    starts.append(cmd)
                    clock.now += 1.0
                    return 0

                cfg = tier_config(root)
                cfg['host_caps'] = {'local': 1, 'host-a': 18}
                cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
                with patch.object(fw.time, 'time', clock), \
                     patch.object(fw, 'run_gh', return_value=0), \
                     patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                     patch.object(fw, 'brief_lint_missing', return_value=[]), \
                     patch.object(fw, '_host_maps_repo', return_value=True), \
                     patch.dict(os.environ, {'FLEET_WATCH_TEST_LOAD_PER_CORE': '0.1', 'FLEET_WATCH_TEST_FREE_GB': '64'}):
                    fw.begin_pass_clock(now=T0)
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': T0}, T0, [],
                        list_issues=lambda _r: list(issues), pr_fetch=lambda _r: [], list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda h, _c, _w: (
                            {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'}
                            if h == 'local' else {'admitted': True, 'occupied': 0, 'cap': 18}
                        ),
                        repo_id_lookup=lambda _h, _r: 'rem-1',
                        start_worker=start, act=lambda _c: 0,
                    )
                if expect_start:
                    self.assertGreaterEqual(len(starts), 1, (label, bits))
                else:
                    self.assertEqual(starts, [], (label, bits))
                    self.assertTrue(any(b.startswith('issue_start_budget=') for b in bits), (label, bits))

    def test_pr_close_reserves_builder_wave_window_under_min_active(self):
        # Fix-round Fail-first test 3c: after one PR-close wave under min_active, a second 45s wave reserves
        # START_COST_AGY (105s) against PASS_KILL_LIMIT (280s): held at 110s (285>280), allowed at 100s (275<=280).
        cfg = {'work_order': {'min_active': 12, 'target_workers': 18, 'max_workers': 18}}
        with patch.object(fw.time, 'time', Clock(110.0)):
            fw.begin_pass_clock(now=T0)
            self.assertTrue(fw.pr_close_start_fits(45.0, cfg, [], waves_done=0))
            self.assertFalse(fw.pr_close_start_fits(45.0, cfg, [], waves_done=1))
        with patch.object(fw.time, 'time', Clock(100.0)):
            fw.begin_pass_clock(now=T0)
            self.assertTrue(fw.pr_close_start_fits(45.0, cfg, [], waves_done=1))

    def test_conflict_skipping_wave_packing_fills_disjoint_issues_in_one_wave(self):
        # P1 #4 audit fix: issue #2 conflicts with #1 on src/a.py, while #3..#7 are disjoint.
        # Wave 1 must skip #2 and pack all 6 disjoint issues [1, 3, 4, 5, 6, 7] into ONE parallel wave!
        issues = [
            _ready_issue(1, files=['src/a.py']),
            _ready_issue(2, files=['src/a.py']),
            _ready_issue(3, files=['src/b.py']),
            _ready_issue(4, files=['src/c.py']),
            _ready_issue(5, files=['src/d.py']),
            _ready_issue(6, files=['src/e.py']),
            _ready_issue(7, files=['src/f.py']),
        ]
        wave_sizes = []
        orig_wave = fw.run_start_wave

        def spy_wave(fn, cmds):
            wave_sizes.append(len(cmds))
            return orig_wave(fn, cmds)

        with tempfile.TemporaryDirectory() as root, \
             patch.object(fw, 'run_gh', return_value=0), \
             patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
             patch.object(fw, 'brief_lint_missing', return_value=[]), \
             patch.object(fw, 'local_repo_selector', return_value='id:loc'), \
             patch.object(fw, 'run_start_wave', side_effect=spy_wave):
            cfg = tier_config(root)
            cfg['host_caps'] = {'local': 10}
            cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'open_pr_ceiling': 0}
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: list(issues), pr_fetch=lambda _r: [], list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 10},
                start_worker=lambda _cmd: 0, act=lambda _c: 0,
            )
        self.assertEqual(wave_sizes[0], 6, (wave_sizes, bits))
        started = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        self.assertEqual(started[:6], [1, 3, 4, 5, 6, 7], bits)
        # Skipped conflicting #2 runs only in a subsequent wave (never overlapping #1 in wave 1).
        self.assertEqual(wave_sizes, [6, 1], (wave_sizes, bits))
        self.assertEqual(started, [1, 3, 4, 5, 6, 7, 2], bits)

    def test_fix_rounds_do_not_deadlock_each_other_on_file_overlap(self):
        # P1 #7 audit fix: two failing PRs touching src/shared.py must NOT mutually block each other's fix-rounds.
        head1, head2 = '1' * 40, '2' * 40
        pr1 = {
            'number': 51, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head1, 'headRefName': 'dev/issue-101',
            'body': 'Closes #101\n', 'files': [{'path': 'src/shared.py'}], 'labels': [],
            'comments': [{'body': 'Review: FAIL head=%s\nfix it' % head1, 'createdAt': '2026-12-30T10:00:00Z'}],
        }
        pr2 = {
            'number': 52, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head2, 'headRefName': 'dev/issue-102',
            'body': 'Closes #102\n', 'files': [{'path': 'src/shared.py'}], 'labels': [],
            'comments': [{'body': 'Review: FAIL head=%s\nfix it' % head2, 'createdAt': '2026-12-30T10:00:00Z'}],
        }
        i1 = _ready_issue(101, files=['src/shared.py'], body_extra='\n## Fix round\n- Fix review finding.\n')
        i2 = _ready_issue(102, files=['src/shared.py'], body_extra='\n## Fix round\n- Fix review finding.\n')
        starts = []
        with tempfile.TemporaryDirectory() as root, \
             patch.object(fw, 'run_gh', return_value=0), \
             patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
             patch.object(fw, 'brief_lint_missing', return_value=[]), \
             patch.object(fw, 'local_repo_selector', return_value='id:loc'):
            cfg = tier_config(root)
            cfg['host_caps'] = {'local': 4}
            cfg['work_order'] = None
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [i1, i2], pr_fetch=lambda _r: [pr1, pr2], list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
            )
        self.assertEqual(len(starts), 2, bits)
        self.assertIn('issue_start=101', bits)
        self.assertIn('issue_start=102', bits)

        # Negative path: a fix-round STILL yields to a healthy non-failing PR touching the same file.
        healthy_pr = {
            'number': 53, 'state': 'OPEN', 'isDraft': False, 'headRefOid': '3' * 40, 'headRefName': 'dev/issue-103',
            'body': 'Closes #103\n', 'files': [{'path': 'src/shared.py'}], 'labels': [], 'comments': [],
        }
        self.assertEqual(fw.cross_pass_overlap_blocker(REPO, i1, [], [pr1, healthy_pr], {}, is_fix_round=True), 53)

    def test_rework_and_ship_pending_marks_self_heal_after_10m_ttl(self):
        # P1 #8 audit fix: stale rework_pending and ship_pending flags (>10m, no live worker) self-heal.
        rw_pr = _failing_checks_pr(61, head='6' * 40)
        sh_pr = tier_pr(62, TEST_FILES)
        sh_head = sh_pr['headRefOid']
        sh_gate = fw.ship_gate_fingerprint(sh_pr)

        # Young pending marks (5m old) MUST NOT be cleared.
        young_state = {
            'issue_scan_backlog_sweep_at': NOW,
            'issue_scan_rework_pending': {REPO: {'6' * 40: True}},
            'issue_scan_rework_pending_at': {REPO: {'6' * 40: NOW - 300}},
            'issue_scan_ship': {REPO: {sh_head: sh_gate}},
            'issue_scan_ship_pending': {REPO: {sh_head: NOW - 300}},
        }
        starts = []
        with tempfile.TemporaryDirectory() as root:
            cfg = tier_config(root)
            cfg['work_order'] = None
            _n, bits = fw.issue_scan_pass(
                cfg, young_state, NOW, [], list_issues=lambda _r: [], pr_fetch=lambda _r: [rw_pr, sh_pr],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
            )
            self.assertEqual(starts, [], bits)
            self.assertNotIn('rework_pending_cleared=61', bits)
            self.assertNotIn('ship_pending_cleared=62', bits)

            # Live fix worker prevents clearing even past 10 minutes.
            live_fix = {'dispatchId': 'ctx_fix', 'role': 'fullstack-dev', 'state': 'running', 'prNumber': 61}
            stale_live = {
                'issue_scan_backlog_sweep_at': NOW,
                'issue_scan_rework_pending': {REPO: {'6' * 40: True}},
                'issue_scan_rework_pending_at': {REPO: {'6' * 40: NOW - 700}},
            }
            _n, bits = fw.issue_scan_pass(
                cfg, stale_live, NOW, [live_fix], list_issues=lambda _r: [], pr_fetch=lambda _r: [rw_pr],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
            )
            self.assertEqual(starts, [], bits)
            self.assertNotIn('rework_pending_cleared=61', bits)

            # Past 10 minutes with no live fix worker: BOTH rework_pending and ship_pending self-heal and start!
            stale_state = {
                'issue_scan_backlog_sweep_at': NOW,
                'issue_scan_rework_pending': {REPO: {'6' * 40: True}},
                'issue_scan_rework_pending_at': {REPO: {'6' * 40: NOW - 601}},
                'issue_scan_ship': {REPO: {sh_head: sh_gate}},
                'issue_scan_ship_pending': {REPO: {sh_head: NOW - 601}},
            }
            _n, bits = fw.issue_scan_pass(
                cfg, stale_state, NOW, [], list_issues=lambda _r: [], pr_fetch=lambda _r: [rw_pr, sh_pr],
                gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
            )
            self.assertIn('rework_pending_cleared=61', bits)
            self.assertIn('ship_pending_cleared=62', bits)
            self.assertEqual(len(starts), 2, bits)


class BabysitPrCloseTrapsTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_stale_checks_fail_comment_superseded_by_newer_github_success(self):
        first_path = BIG_CODE[0]['path']
        pr = _failing_checks_pr(
            18467,
            head=HEAD,
            comments=[
                {'body': 'Checks: FAIL head=%s\n%s old failure' % (HEAD, first_path), 'createdAt': '2026-12-30T10:00:00Z'},
                {'body': 'Review: PASS head=%s model=opus' % HEAD, 'createdAt': '2026-12-30T10:16:00Z'},
            ],
            rollup=[
                {'name': 'Checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS',
                 'completedAt': '2026-12-30T10:15:00Z', 'headSha': HEAD},
            ],
        )
        self.assertFalse(fw.checks_fail_at_head(pr))
        self.assertEqual(fw.head_checks_status(pr), 'SUCCESS')
        self.assertNotEqual(fw.classify_open_pr(pr), 'needs_fix')

        starts = []
        with tempfile.TemporaryDirectory() as root:
            cfg = tier_config(root)
            _n, lines, _bits = fw.babysit_pass(
                cfg, {}, [], pr_fetch=lambda _r: [pr],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0, '', 'ctx_qa', 'term_qa'))[1],
                pick=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None, now=NOW, term_times={},
            )
        self.assertEqual(len(starts), 1, lines)
        self.assertFalse(any('needs-fix' in line for line in lines), lines)

    def test_negative_path_genuinely_failing_check_or_missing_cold_review_is_not_shipped_or_verified(self):
        first_path = BIG_CODE[0]['path']
        # 1. Older SUCCESS (09:50) BEFORE Checks: FAIL (10:00) must NOT supersede the FAIL.
        older_success = _failing_checks_pr(
            18467,
            head=HEAD,
            comments=[
                {'body': 'Checks: FAIL head=%s\n%s real failure' % (HEAD, first_path), 'createdAt': '2026-12-30T10:00:00Z'},
                {'body': 'Review: PASS head=%s model=opus' % HEAD, 'createdAt': '2026-12-30T10:05:00Z'},
            ],
            rollup=[
                {'name': 'Checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS',
                 'completedAt': '2026-12-30T09:50:00Z', 'headSha': HEAD},
            ],
        )
        self.assertTrue(fw.checks_fail_at_head(older_success))
        self.assertEqual(fw.classify_open_pr(older_success), 'needs_fix')

        # 2. A genuinely failing head check (no newer SUCCESS) stays needs_fix.
        still_red = _failing_checks_pr(
            18468,
            head=HEAD,
            comments=[
                {'body': 'Checks: FAIL head=%s\n%s real failure' % (HEAD, first_path), 'createdAt': '2026-12-30T10:00:00Z'},
                {'body': 'Review: PASS head=%s model=opus' % HEAD, 'createdAt': '2026-12-30T10:05:00Z'},
            ],
            rollup=[
                {'name': 'Checks', 'status': 'COMPLETED', 'conclusion': 'FAILURE',
                 'completedAt': '2026-12-30T10:15:00Z', 'headSha': HEAD},
            ],
        )
        self.assertTrue(fw.checks_fail_at_head(still_red))
        self.assertEqual(fw.classify_open_pr(still_red), 'needs_fix')

        # 3. Missing cold Review PASS (model=none) must NOT classify as ready to ship.
        no_cold_review = tier_pr(18469, TEST_FILES)
        no_cold_review['comments'] = [
            {'body': 'Checks: PASS head=%s' % no_cold_review['headRefOid'], 'createdAt': '2026-12-30T10:00:00Z'},
            {'body': 'Review: PASS head=%s model=none' % no_cold_review['headRefOid'], 'createdAt': '2026-12-30T10:01:00Z'},
        ]
        self.assertNotEqual(fw.classify_open_pr(no_cold_review), 'ready')

    def test_dual_verdict_secops_pass_still_launches_qa_sdet_and_does_not_double_verify(self):
        money_pr = tier_pr(18484, [{'path': 'src/payments/charge.py', 'additions': 200, 'deletions': 5}])
        head = money_pr['headRefOid']
        money_pr['comments'].append({
            'body': 'Verdict: PASS head=%s verifier=ctx_sec author=ctx_b agent=antigravity model=gemini-4-neon-high role=secops-finops' % head,
            'createdAt': '2026-12-30T10:10:00Z',
        })
        state = {
            'babysit': {REPO: {'18484': {'head': head, 'action': 'verifier'}}},
            'own_dispatches': {
                'ctx_sec': {'kind': 'secops', 'repo': REPO, 'pr': 18484, 'head': head},
            },
        }
        secops_worker = {'dispatchId': 'ctx_sec', 'dispatchStatus': 'completed', 'workerState': 'succeeded'}
        starts = []
        with tempfile.TemporaryDirectory() as root, patch.object(fw, 'pr_base_ref', return_value='main'):
            cfg = tier_config(root)
            _n, lines, bits = fw.babysit_pass(
                cfg, state, [secops_worker], pr_fetch=lambda _r: [money_pr],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0, '', 'ctx_qa1', 'term_qa1'))[1],
                pick=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None, now=NOW, term_times={},
            )
            self.assertEqual(len(starts), 1, (lines, bits))
            self.assertIn('#18484|qa-sdet', starts[0])
            self.assertIn('dual_verdict_needs_qa=18484', bits)

            # Negative path: once qa-sdet IS live, a second pass must NOT double-verify.
            live_qa = {'dispatchId': 'ctx_qa1', 'dispatchStatus': 'running', 'terminalState': 'active', 'title': '#18484|qa-sdet'}
            _n2, lines2, _bits2 = fw.babysit_pass(
                cfg, state, [secops_worker, live_qa], pr_fetch=lambda _r: [money_pr],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0, '', 'ctx_qa2', 'term_qa2'))[1],
                pick=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None, now=NOW + 300, term_times={},
            )
            self.assertEqual(len(starts), 1, lines2)

    def test_parked_verifier_auto_unparks_after_cooldown_once_settled_but_never_while_running(self):
        pr = tier_pr(18441, BIG_CODE)
        head = pr['headRefOid']
        park_key = fw.park_id('verifier', REPO, 18441, head)
        state = {
            'parked': {
                park_key: {
                    'reason': 'operation_unknown on ctx_13ac689cc02c',
                    'config_mtime': 1,
                    'repo': REPO,
                    'pr': 18441,
                    'head': head,
                    'dispatch_id': 'ctx_13ac689cc02c',
                },
            },
        }
        running_worker = {
            'dispatchId': 'ctx_13ac689cc02c',
            'dispatchStatus': 'running',
            'terminalState': 'active',
            'projection': {'liveness': {'verdict': 'live'}},
        }
        settled_worker = {
            'dispatchId': 'ctx_13ac689cc02c',
            'dispatchStatus': 'failed',
            'workerState': 'failed',
            'terminalState': 'released',
        }
        starts = []
        with tempfile.TemporaryDirectory() as root:
            cfg = tier_config(root)
            cfg['config_mtime'] = 1

            def run_once(workers):
                return fw.babysit_pass(
                    cfg, state, workers, pr_fetch=lambda _r: [pr],
                    start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0, '', 'ctx_fresh', 'term_fresh'))[1],
                    pick=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                    owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                    notify_worker=lambda *_a: None, now=NOW, term_times={},
                )

            # Negative path: while dispatch is still running, never unpark (even across multiple passes).
            for _ in range(2):
                _n, lines, _bits = run_once([running_worker])
                self.assertEqual(starts, [], lines)
                self.assertTrue(any('action=skip parked' in line for line in lines), lines)

            # Cooldown pass 1 once settled: stays parked and advances cooldown_passes to 1.
            _n, lines, _bits = run_once([settled_worker])
            self.assertEqual(starts, [], lines)
            self.assertTrue(any('action=skip parked' in line for line in lines), lines)
            self.assertEqual(state['parked'][park_key]['cooldown_passes'], 1)

            # Pass 2 after cooldown: auto-unparks and starts a fresh verifier.
            _n, lines, bits = run_once([settled_worker])
            self.assertEqual(len(starts), 1, (lines, bits))
            self.assertIn('verifier_unparked=18441', bits)
            self.assertNotIn(park_key, state.get('parked', {}))


class CleanupFollowupsTests(unittest.TestCase):
    def test_issue_label_gate_overlap_refusal_removes_blocked_by_guidance(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            body = 'Cause: user-bug\nEvidence: overlap fixture repro\n\n## Allowed files\n- src/shared.py\n'
            (root / 'issue.json').write_text(json.dumps({'body': body, 'labels': [{'name': 'P1'}]}))
            (root / 'inflight.json').write_text(json.dumps([
                {'number': 55, 'body': body, 'labels': [{'name': 'status:進行中'}]},
            ]))
            (root / 'ready.json').write_text('[]')
            (root / 'prs.json').write_text('[]')
            gh = bin_dir / 'gh'
            gh.write_text(
                '#!/usr/bin/env bash\n'
                'case "$1 $2" in\n'
                '  "issue view") if printf "%s" "$*" | grep -q "\\-q \\.body"; then jq -r .body "$FAKE/issue.json"; else cat "$FAKE/issue.json"; fi ;;\n'
                '  "issue list") if printf "%s" "$*" | grep -q "ready-for-agent"; then cat "$FAKE/ready.json"; else cat "$FAKE/inflight.json"; fi ;;\n'
                '  "pr list") cat "$FAKE/prs.json" ;;\n'
                '  *) exit 0 ;;\n'
                'esac\n',
                encoding='utf-8',
            )
            gh.chmod(0o755)
            env = dict(os.environ, FAKE=str(root), FLEET_WATCH_CONFIG=str(root / 'missing.json'),
                       PATH='%s%s%s' % (bin_dir, os.pathsep, os.environ['PATH']))
            res = subprocess.run(
                ['bash', str(SCRIPT_DIR / 'issue-label-gate.sh'), '--repo', 'acme/app', '--issue', '100', '--add-label', 'ready-for-agent'],
                capture_output=True, text=True, env=env, check=False,
            )
        self.assertEqual(res.returncode, 1)
        self.assertIn('#55', res.stderr)
        self.assertNotIn('Blocked by', res.stderr)

    def test_take_over_coordinator_default_work_order_uses_auto_workers(self):
        text = (SCRIPT_DIR / 'take-over-coordinator.sh').read_text(encoding='utf-8')
        self.assertIn('"target_workers": "auto"', text)
        self.assertIn('"max_workers": "auto"', text)
        self.assertNotIn('"target_workers": 18', text)

    def test_1a_killed_housekeeping_loses_no_alert_across_two_passes(self):
        # Fix-round Fail-first test 1a: one failed dispatch, issue_scan_pass persists state, pr_notices raises
        # BaseException (standing in for 280s SIGTERM kill), then pass 2 runs. The failed-dispatch alert is sent
        # exactly once across both passes (at 0c81a2a8 it was never sent).
        class SimulatedKill(BaseException):
            pass

        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
            }))
            delivered = []

            def rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {'workers': [], 'terminals': [], 'tasks': [], 'worktrees': []}

            def fake_alerts(config, state, now, messages, workers, alive, leads):
                seen = state.setdefault('failed', [])
                if 'disp_failed_1a' not in seen:
                    seen.append('disp_failed_1a')
                    return [fw.Urgent('failed dispatch disp_failed_1a')]
                return []

            def fake_issue_scan(*_a, **kwargs):
                if kwargs.get('persist_state'):
                    kwargs['persist_state']()
                return [], []

            def fake_deliver(_cfg, _state, new_notices, *_a, **_k):
                delivered.extend(str(n) for n in new_notices)

            def run_one(kill_in_pr_notices):
                with contextlib.ExitStack() as stack:
                    stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                    stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                    stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                    stack.enter_context(patch.object(fw, 'alerts', side_effect=fake_alerts))
                    stack.enter_context(patch.object(fw, 'fetch_prs', return_value=[]))
                    stack.enter_context(patch.object(fw, 'babysit_pass', return_value=([], [], [])))
                    stack.enter_context(patch.object(fw, 'issue_scan_pass', side_effect=fake_issue_scan))
                    stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'deliver_notices', side_effect=fake_deliver))
                    stack.enter_context(patch.object(fw, 'pr_notices', side_effect=(
                        (lambda *_a, **_k: (_ for _ in ()).throw(SimulatedKill('280s kill'))) if kill_in_pr_notices else (lambda *_a, **_k: [])
                    )))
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
                    stack.enter_context(patch.object(fw, 'main_red_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'backup_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'usage_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'cancelled_checks_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'workflow_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'heavy_gate_notices', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'wrap_up_notices', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'stale_board_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'template_pin_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'template_sync_reconcile', return_value=[]))
                    stack.enter_context(patch.object(fw, 'changelog_fragment_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'stale_worktree_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'orphan_reaper_notices', return_value=[]))
                    stack.enter_context(patch.object(fw, 'mailbox_alert_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'parked_unread_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'finished_worktree_sweep', return_value=[]))
                    stack.enter_context(patch.object(fw, 'tracking_epic_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'open_handoff_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'stage_budget_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'worker_stall_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'hung_child_pass', return_value=([], None)))
                    stack.enter_context(patch.object(fw, 'worker_budget_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'sim_stall_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'heavy_jobs_pass', return_value=None))
                    stack.enter_context(patch.object(fw, 'worker_signal_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'worker_duration_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'ci_hang_pass', return_value=([], [])))
                    stack.enter_context(patch.object(fw, 'unread_nudge_pass', return_value=[]))
                    stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                    stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                    if kill_in_pr_notices:
                        with self.assertRaises(SimulatedKill):
                            fw.main()
                    else:
                        self.assertEqual(fw.main(), 0)

            run_one(kill_in_pr_notices=True)
            run_one(kill_in_pr_notices=False)
            matches = [msg for msg in delivered if 'failed dispatch disp_failed_1a' in msg]
            self.assertEqual(len(matches), 1, delivered)

    def test_1b_housekeeping_stops_at_deadline_and_runs_main_red_first(self):
        # Fix-round Fail-first test 1b: last start ends at 215s, pr_notices takes 13s, housekeeping checks take 60s
        # total (none over 20s), worktree_sweep takes 20s. Pass ends < 280s, main_red ran, and skipped checks are
        # named in pass_deadline_line(). At 0c81a2a8 the monolithic notices phase ran past 280s.
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
            }))
            clock = Clock(0.0)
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

            with contextlib.ExitStack() as stack:
                stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                stack.enter_context(patch.object(fw.time, 'time', clock))
                stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                stack.enter_context(patch.object(fw, 'alerts', return_value=[]))
                stack.enter_context(patch.object(fw, 'fetch_prs', return_value=[]))
                stack.enter_context(patch.object(fw, 'babysit_pass', return_value=([], [], [])))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', side_effect=tick('issue_scan', 215.0, ([], []))))
                stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'deliver_notices', return_value=None))
                stack.enter_context(patch.object(fw, 'finish_pass', side_effect=lambda msg: logged_lines.append(msg)))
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
                stack.enter_context(patch.object(fw, 'pr_notices', side_effect=tick('pr_notices', 13.0, [])))
                stack.enter_context(patch.object(fw, 'main_red_notices', side_effect=tick('main_red', 10.0, [])))
                stack.enter_context(patch.object(fw, 'backup_notices', side_effect=tick('backup_notices', 10.0, [])))
                stack.enter_context(patch.object(fw, 'usage_notices', side_effect=tick('usage_notices', 10.0, [])))
                stack.enter_context(patch.object(fw, 'cancelled_checks_pass', side_effect=tick('cancelled_checks', 10.0, ([], []))))
                stack.enter_context(patch.object(fw, 'workflow_notices', side_effect=tick('workflow_notices', 10.0, [])))
                stack.enter_context(patch.object(fw, 'heavy_gate_notices', side_effect=tick('heavy_gate', 10.0, ([], []))))
                stack.enter_context(patch.object(fw, 'wrap_up_notices', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'stale_board_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'template_pin_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'template_sync_reconcile', return_value=[]))
                stack.enter_context(patch.object(fw, 'changelog_fragment_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'stale_worktree_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_reaper_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'mailbox_alert_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'parked_unread_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'finished_worktree_sweep', side_effect=tick('worktree_sweep', 20.0, [])))
                stack.enter_context(patch.object(fw, 'tracking_epic_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'open_handoff_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'stage_budget_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'worker_stall_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'hung_child_pass', return_value=([], None)))
                stack.enter_context(patch.object(fw, 'worker_budget_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'sim_stall_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'heavy_jobs_pass', return_value=None))
                stack.enter_context(patch.object(fw, 'worker_signal_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'worker_duration_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'ci_hang_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'unread_nudge_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)
            elapsed = clock.now - T0
            self.assertLess(elapsed, 280.0, 'housekeeping ran past 280s kill: %.1fs (ran=%s)' % (elapsed, ran))
            self.assertIn('main_red', ran)
            self.assertNotIn('worktree_sweep', ran)
            deadline_msg = ' '.join(logged_lines)
            self.assertIn('pass deadline 250s: skipped', deadline_msg)
            self.assertIn('worktree_sweep', deadline_msg)

    def test_1c_quiet_pass_sends_each_notice_once_with_no_repeat(self):
        # Fix-round Guard test 1c: a quiet pass with pre-housekeeping and housekeeping notices sends each notice once.
        with tempfile.TemporaryDirectory() as directory:
            cfg_path = Path(directory) / 'config.json'
            state_path = Path(directory) / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r', 'terminal': 't', 'waiter_pattern': 'absent-waiter'}],
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't'},
            }))
            delivered = []

            def rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {'workers': [], 'terminals': [], 'tasks': [], 'worktrees': []}

            with contextlib.ExitStack() as stack:
                stack.enter_context(patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]))
                stack.enter_context(patch.object(fw, 'rpc', side_effect=rpc))
                stack.enter_context(patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)))
                stack.enter_context(patch.object(fw, 'alerts', return_value=['early alert alpha']))
                stack.enter_context(patch.object(fw, 'fetch_prs', return_value=[]))
                stack.enter_context(patch.object(fw, 'babysit_pass', return_value=([], [], [])))
                stack.enter_context(patch.object(fw, 'issue_scan_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'tier0_audit_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'deliver_notices', side_effect=lambda _c, _s, new, *a, **k: delivered.extend(str(x) for x in new)))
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
                stack.enter_context(patch.object(fw, 'pr_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'main_red_notices', return_value=['late housekeeping beta']))
                stack.enter_context(patch.object(fw, 'backup_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'usage_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'cancelled_checks_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'workflow_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'heavy_gate_notices', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'wrap_up_notices', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'stale_board_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'fleet_pull_after_ship_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'template_pin_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'template_sync_reconcile', return_value=[]))
                stack.enter_context(patch.object(fw, 'changelog_fragment_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'stale_worktree_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'orphan_reaper_notices', return_value=[]))
                stack.enter_context(patch.object(fw, 'mailbox_alert_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'parked_unread_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'finished_worktree_sweep', return_value=[]))
                stack.enter_context(patch.object(fw, 'tracking_epic_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'open_handoff_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'stage_budget_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'worker_stall_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'hung_child_pass', return_value=([], None)))
                stack.enter_context(patch.object(fw, 'worker_budget_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'sim_stall_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'heavy_jobs_pass', return_value=None))
                stack.enter_context(patch.object(fw, 'worker_signal_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'worker_duration_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'ci_hang_pass', return_value=([], [])))
                stack.enter_context(patch.object(fw, 'unread_nudge_pass', return_value=[]))
                stack.enter_context(patch.object(fw, 'maybe_log_hourly_metrics', return_value=None))
                stack.enter_context(patch.object(fw, 'prune_closed_issues', return_value=None))
                self.assertEqual(fw.main(), 0)
            self.assertEqual(delivered.count('early alert alpha'), 1, delivered)
            self.assertEqual(delivered.count('late housekeeping beta'), 1, delivered)

    def test_ship_fleet_pull_after_merge_runs_detached_and_coalesces_under_lock(self):
        # Cold-review Blocker 2: concurrent post-merge fleet-pull calls return immediately (0s blocking) and
        # coalesce safely under a mkdir lockfile so peak concurrency is always 1 and the latest PR still runs.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log_file = root / 'fleet-pull.log'
            lock_dir = root / 'fleet-pull.lock'
            active_dir = root / 'active'
            active_dir.mkdir()
            peak_file = root / 'peak.txt'
            runs_file = root / 'runs.txt'
            fake_pull = root / 'fake-fleet-pull.sh'
            fake_pull.write_text(
                '#!/usr/bin/env bash\n'
                'set -u\n'
                'marker="$TEST_ACTIVE/$$"\n'
                ': > "$marker"\n'
                'count=$(ls -1 "$TEST_ACTIVE" | wc -l | tr -d " ")\n'
                'echo "$count" >> "$TEST_PEAK"\n'
                'echo "run $$" >> "$TEST_RUNS"\n'
                'sleep 0.35\n'
                'rm -f "$marker"\n'
                'echo "ok local ~/dotfiles"\n',
                encoding='utf-8',
            )
            fake_pull.chmod(0o755)
            harness = root / 'invoke.sh'
            harness.write_text(
                '#!/usr/bin/env bash\n'
                'set -u\n'
                'ship_dir="$SHIP_DIR"\n'
                'eval "$(sed -n "/^fleet_pull_after_merge()/,/^}/p" "$SHIP_DIR/ship.sh")"\n'
                'fleet_pull_after_merge 101 sha101\n'
                'sleep 0.05\n'
                'fleet_pull_after_merge 102 sha102\n'
                'fleet_pull_after_merge 103 sha103\n',
                encoding='utf-8',
            )
            harness.chmod(0o755)
            env = dict(
                os.environ,
                SHIP_DIR=str(SCRIPT_DIR),
                SHIP_FLEET_PULL=str(fake_pull),
                SHIP_FLEET_PULL_LOG=str(log_file),
                SHIP_FLEET_PULL_LOCK=str(lock_dir),
                SHIP_FLEET_PULL_TIMEOUT='15',
                TEST_ACTIVE=str(active_dir),
                TEST_PEAK=str(peak_file),
                TEST_RUNS=str(runs_file),
            )
            t0 = time.monotonic()
            res = subprocess.run(['bash', str(harness)], capture_output=True, text=True, env=env, check=False)
            elapsed = time.monotonic() - t0
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertLess(elapsed, 0.30, 'fleet_pull_after_merge blocked caller instead of running detached')
            # Wait up to 4s for detached runs + lock cleanup to finish.
            deadline = time.monotonic() + 4.0
            while time.monotonic() < deadline:
                if log_file.exists() and 'pr=103 sha=sha103' in log_file.read_text(encoding='utf-8') and not lock_dir.exists():
                    break
                time.sleep(0.05)
            log_text = log_file.read_text(encoding='utf-8') if log_file.exists() else ''
            self.assertIn('pr=101 sha=sha101 exit=0', log_text)
            self.assertIn('pr=103 sha=sha103 exit=0', log_text)
            peaks = [int(x) for x in peak_file.read_text(encoding='utf-8').splitlines() if x.strip()]
            self.assertTrue(peaks)
            self.assertEqual(max(peaks), 1, 'concurrent fleet-pull runs overlapped: %s' % peaks)
            run_count = len([x for x in runs_file.read_text(encoding='utf-8').splitlines() if x.strip()])
            self.assertLessEqual(run_count, 2, '3 rapid merges should coalesce into at most 2 sequential pulls')
            self.assertFalse(lock_dir.exists(), 'lock dir was not released')


class FastPrDrain3458Tests(unittest.TestCase):
    """#3458: ship-first pass order, 30s fallback, detached babysit, WIP backpressure,
    test/locale-only secops skip, and verifier ## Coverage guidance."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_ship_drain_executes_before_babysit_and_issue_scan_and_is_not_starved_by_babysit(self):
        order = []
        clock = Clock(5.0)
        ready_pr = tier_pr(77, TEST_FILES)
        verify_pr = tier_pr(78, BIG_CODE)
        babysit_seen_prs = []

        def fake_ship_start(cmd):
            pr_n = int(cmd[cmd.index('--pr') + 1])
            order.append(('ship', pr_n))
            clock.now += 4.0
            return fw.BabysitStartResult(0)

        def fake_babysit(*args, **kwargs):
            order.append('babysit')
            babysit_seen_prs.extend(p['number'] for p in (kwargs['pr_fetch'](REPO) or []))
            clock.now += 180.0  # slow babysit must not starve ship_drain, which already ran
            return [], [], []

        def fake_issue_scan(*args, **kwargs):
            order.append('issue_scan')
            self.assertTrue(kwargs.get('ship_drain_done'))
            self.assertEqual(kwargs.get('ships_done'), 1)
            return [], []

        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            cfg_path = home / 'config.json'
            state_path = home / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'run_1', 'terminal': 'term_1', 'waiter_pattern': 'w1'}],
                'pr_watch': {'repos': [REPO]},
                'babysit': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO], 'repo_roots': {REPO: str(home)}},
                'host_caps': {'local': 4},
            }))

            def fake_rpc(*args):
                if args[:2] == ('orchestration', 'inbox'):
                    return {'messages': []}
                if args[:2] == ('orchestration', 'worker-list'):
                    return {'workers': [], 'page': {'hasMore': False}}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {}

            with contextlib.ExitStack() as stack:
                for cm in (
                    fleet_watch_test_env.redirect_main_log_under(str(home)),
                    patch.dict(os.environ, {
                        'SHIP_FLEET_PULL_LOG': str(home / 'fleet-pull.log'),
                        'TEMPLATE_SYNC_STATE': str(home / 'template-sync.json'),
                    }),
                    patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]),
                    patch.object(fw.time, 'time', clock),
                    patch.object(fw, 'bind_pass_config', return_value='ok'),
                    patch.object(fw, 'coordinator_stage', return_value=([], False)),
                    patch.object(fw, 'rpc', side_effect=fake_rpc),
                    patch.object(fw, 'github_rate_limit_remaining', return_value=4500),
                    patch.object(fw, 'fetch_prs', return_value=[ready_pr, verify_pr]),
                    patch.object(fw, 'fetch_open_prs', return_value=[verify_pr]),
                    patch.object(fw, 'default_issue_scan_start', side_effect=fake_ship_start),
                    patch.object(fw, 'babysit_pass', side_effect=fake_babysit),
                    patch.object(fw, 'issue_scan_pass', side_effect=fake_issue_scan),
                    patch.object(fw, 'pr_notices', return_value=[]),
                    patch.object(fw, 'parked_unread_pass', return_value=[]),
                    patch.object(fw, 'finished_worktree_sweep', return_value=[]),
                    patch.object(fw, 'stale_worktree_notices', return_value=[]),
                    patch.object(fw, 'heavy_jobs_pass', return_value=None),
                    patch.object(fw, 'usage_notices', return_value=[]),
                    patch.object(fw, 'cancelled_checks_pass', return_value=([], [])),
                    patch.object(fw, 'workflow_notices', return_value=[]),
                    patch.object(fw, 'main_red_notices', return_value=[]),
                    patch.object(fw, 'stale_board_notices', return_value=[]),
                    patch.object(fw, 'template_pin_notices', return_value=[]),
                    patch.object(fw, 'template_sync_reconcile', return_value=[]),
                    patch.object(fw, 'orphan_reaper_notices', return_value=[]),
                    patch.object(fw, 'mailbox_alert_pass', return_value=[]),
                    patch.object(fw, 'tier0_audit_pass', return_value=([], [])),
                    patch.object(fw, 'deliver_notices'),
                    contextlib.redirect_stdout(io.StringIO()),
                    contextlib.redirect_stderr(io.StringIO()),
                ):
                    stack.enter_context(cm)
                rc = fw.main()

        self.assertEqual(rc, 0)
        self.assertEqual(order, [('ship', 77), 'babysit', 'issue_scan'])
        self.assertEqual(babysit_seen_prs, [78], 'freshly merged PR #77 must not be passed to babysit')

    def test_ship_fallback_after_is_30s_and_negative_owner_or_unreviewed_pr_never_fast_ships(self):
        self.assertEqual(fw.SHIP_FALLBACK_AFTER, 30)
        verdict_pr = tier_pr(81, BIG_CODE, verdict=True)
        verdict_pr['comments'][-1]['createdAt'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(NOW))
        owner_pr = tier_pr(82, [{'path': '.claude/hooks/guard-bash.py', 'additions': 5, 'deletions': 1}], verdict=True)
        owner_pr['comments'][-1]['createdAt'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(NOW - 120))
        unreviewed_pr = tier_pr(83, TEST_FILES, review=False, verdict=False)

        starts = []
        state = {}
        cfg = tier_config('/tmp/app')
        _n, bits_15, meta_15 = fw.ship_drain_pass(
            cfg, state, NOW + 15, [],
            pr_fetch=lambda _r: [verdict_pr, owner_pr, unreviewed_pr],
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
        )
        self.assertEqual(starts, [], bits_15)
        self.assertIn('ship_wait=81', bits_15)
        self.assertIn('babysit_owner_skip=82', bits_15)
        self.assertEqual(meta_15['ships_done'], 0)

        _n, bits_31, meta_31 = fw.ship_drain_pass(
            cfg, state, NOW + 31, [],
            pr_fetch=lambda _r: [verdict_pr, owner_pr, unreviewed_pr],
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
        )
        self.assertEqual(len(starts), 1, bits_31)
        self.assertEqual(int(starts[0][starts[0].index('--pr') + 1]), 81)
        self.assertIn('babysit_owner_skip=82', bits_31)
        self.assertEqual(meta_31['merged_prs'], [(REPO, 81)])

    def test_detached_babysit_launches_four_verifiers_via_record_start_and_settles_next_pass(self):
        import stat as stat_mod
        rs_spec = importlib.util.spec_from_file_location('record_start_3458', SCRIPT_DIR / 'record-start.py')
        rs_mod = importlib.util.module_from_spec(rs_spec)
        rs_spec.loader.exec_module(rs_mod)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rec_dir = root / 'records'
            stub = root / 'ok-verifier.sh'
            stub.write_text(
                '#!/usr/bin/env bash\n'
                'echo \'{"dispatchId": "ctx_det_v", "terminalId": "term_det_v"}\'\n',
                encoding='utf-8',
            )
            stub.chmod(stub.stat().st_mode | stat_mod.S_IXUSR)

            cfg = tier_config(str(root))
            cfg['babysit']['startup'] = str(stub)
            cfg['babysit'].pop('per_pass_cap', None)
            prs = [tier_pr(n, BIG_CODE) for n in (91, 92, 93, 94)]
            state = {}

            t0 = time.monotonic()
            with patch.object(fw.time, 'time', Clock(185.0)):
                fw.begin_pass_clock(now=T0)
                _n1, _lines1, bits1 = fw.babysit_pass(
                    cfg, state, [],
                    pr_fetch=lambda _r: prs,
                    pick=lambda *_a, **_k: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                    owner_check=lambda _pr, **_kw: None,
                    now=NOW, term_times={},
                    records_dir=rec_dir,
                    detached_starts=True,
                )
            elapsed = time.monotonic() - t0
            self.assertLess(elapsed, 15.0)
            self.assertEqual(
                [b for b in bits1 if b.startswith('verifier_launch=')],
                ['verifier_launch=91', 'verifier_launch=92', 'verifier_launch=93', 'verifier_launch=94'],
                bits1,
            )
            self.assertFalse([b for b in bits1 if b.startswith('start_deadline=')], bits1)

            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                recs = rs_mod.list_records(rec_dir)
                if len(recs) == 4 and all(rs_mod.record_is_finished(r) for _p, r in recs):
                    break
                time.sleep(0.05)
            self.assertEqual(len(rs_mod.list_records(rec_dir)), 4)

            # _issue_scan_pass must leave finished verifier records intact for babysit_pass to settle.
            fw.issue_scan_pass(
                cfg, state, NOW + 20, [],
                list_issues=lambda _r: [], pr_fetch=lambda _r: [], list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda _c: 0, act=lambda _c: 0,
                records_dir=rec_dir,
            )
            self.assertEqual(len(rs_mod.list_records(rec_dir)), 4, 'issue_scan must not unlink verifier records')

            # Pass 2 settles all 4 verifier records, writes babysit marks, and removes record files.
            _n2, _lines2, bits2 = fw.babysit_pass(
                cfg, state, [],
                pr_fetch=lambda _r: prs,
                pick=lambda *_a, **_k: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                owner_check=lambda _pr, **_kw: None,
                now=NOW + 30, term_times={},
                records_dir=rec_dir,
                detached_starts=True,
            )
            self.assertEqual(len([b for b in bits2 if b.startswith('verifier=')]), 4, bits2)
            self.assertEqual(rs_mod.list_records(rec_dir), [])
            for n in (91, 92, 93, 94):
                self.assertEqual(state['babysit'][REPO][str(n)]['action'], 'verifier')

    def test_pr_drain_wip_backpressure_pauses_new_builders_but_allows_fix_rounds_and_ignores_owner_only(self):
        new_issues = [_ready_issue(301, files=['src/new1.py']), _ready_issue(302, files=['src/new2.py'])]

        def run_scan(prs=(), prior_bits=None, extra_issues=()):
            starts = []
            state = {'issue_scan_backlog_sweep_at': NOW}
            with tempfile.TemporaryDirectory() as root, \
                    patch.object(fw, 'run_gh', return_value=0), \
                    patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                    patch.object(fw, 'brief_lint_missing', return_value=[]), \
                    patch.object(fw, 'local_repo_selector', return_value='id:loc'):
                cfg = tier_config(root)
                cfg['host_caps'] = {'local': 8}
                cfg['work_order'] = None
                _n, bits = fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda _r: list(new_issues) + list(extra_issues),
                    pr_fetch=lambda _r: list(prs),
                    list_claimed=lambda _r: [],
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 8},
                    start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                    act=lambda _c: 0,
                    prior_pr_log_bits=prior_bits,
                )
            return starts, bits, state

        # 1. Deferred PR from babysit (start_deadline / max_workers / ship_budget) pauses net-new builders.
        for bit, want_reason in (
            ('start_deadline=21', 'start_deadline'),
            ('max_workers=22', 'max_workers'),
            ('ship_budget=23', 'ship_budget'),
        ):
            with self.subTest(bit=bit):
                starts, bits, state = run_scan(prior_bits=[bit])
                self.assertEqual(starts, [], bits)
                self.assertIn('pr_drain_backpressure=%s' % want_reason, bits)
                self.assertIn('issue_start_pr_drain=301', bits)
                self.assertEqual(state.get('issue_scan_deferred') or {}, {}, 'backpressure must not escalate deferrals')

        # 2. Four open non-draft, non-owner-only ready-to-verify PRs trigger backpressure.
        four_verify = [tier_pr(n, BIG_CODE) for n in (401, 402, 403, 404)]
        starts4, bits4, _st4 = run_scan(prs=four_verify)
        self.assertEqual(starts4, [], bits4)
        self.assertIn('pr_drain_backpressure=open_prs:4', bits4)

        # 3. Drafts and owner-only PRs do NOT count toward backpressure; owner-only deferral does not either.
        draft_pr = dict(tier_pr(405, BIG_CODE), isDraft=True)
        owner_pr = tier_pr(406, [{'path': '.claude/hooks/guard-bash.py', 'additions': 3, 'deletions': 1}])
        starts_ok, bits_ok, _st_ok = run_scan(
            prs=[tier_pr(401, BIG_CODE), tier_pr(402, BIG_CODE), draft_pr, owner_pr],
            prior_bits=['owner_only_pr=406', 'start_deadline=406'],
        )
        self.assertEqual(len(starts_ok), 2, bits_ok)
        self.assertFalse([b for b in bits_ok if b.startswith('pr_drain_backpressure=')], bits_ok)

        # 4. Under backpressure, a fix-round issue closing an existing open failing PR still starts.
        failing_pr = {
            'number': 500, 'state': 'OPEN', 'isDraft': False, 'headRefOid': '9' * 40,
            'headRefName': 'dev/issue-501', 'body': 'Closes #501\n',
            'files': [{'path': 'src/fixme.py'}], 'labels': [],
            'comments': [{'body': 'Review: FAIL head=%s\nfix it' % ('9' * 40), 'createdAt': '2026-12-30T10:00:00Z'}],
        }
        fix_issue = _ready_issue(501, files=['src/fixme.py'], body_extra='\n## Fix round\n- Address review.\n')
        starts_fx, bits_fx, _st_fx = run_scan(prs=[failing_pr], prior_bits=['start_deadline=21'], extra_issues=[fix_issue])
        self.assertIn('pr_drain_backpressure=start_deadline', bits_fx)
        self.assertIn('issue_start=501', bits_fx)
        self.assertIn('issue_start_pr_drain=301', bits_fx)
        self.assertEqual(len(starts_fx), 1, bits_fx)

    def test_pr_drain_hold_with_work_order_keeps_due_refill_running_and_emits_no_false_starvation_alarm(self):
        # #3458 Verdict fix: work_order enabled (min_active 12, target 18, max 18), 7 live workers,
        # 5 ready issues (under floor 12), 4 waiting PRs across 3 passes on shared state:
        # builders stay held, due backlog refill (#0|architect-pm) still runs, and no URGENT fleet starved fires.
        ready_issues = [_ready_issue(800 + n, files=['src/supply_%d.py' % n]) for n in range(1, 6)]
        four_waiting_prs = [tier_pr(900 + n, BIG_CODE) for n in range(1, 5)]
        live_workers = [
            {
                'dispatchId': 'd_live_%d' % i,
                'dispatchStatus': 'ready',
                'terminalState': 'active',
                '_task_title': '#%d|fullstack-dev' % (700 + i),
                'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
            }
            for i in range(7)
        ]

        def run_three_passes(prs, start_rc=0, interval=60, open_pr_ceiling=None):
            state = {}
            all_starts = []
            all_notices = []
            all_bits = []
            with tempfile.TemporaryDirectory() as root, \
                    patch.object(fw, 'run_gh', return_value=0), \
                    patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                    patch.object(fw, 'brief_lint_missing', return_value=[]), \
                    patch.object(fw, 'local_repo_selector', return_value='id:loc'), \
                    patch.object(fw, 'admit', return_value={'admitted': True, 'occupied': 7, 'cap': 18}):
                cfg = tier_config(root)
                cfg['host_caps'] = {'local': 18}
                cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
                if open_pr_ceiling is not None:
                    cfg['work_order']['open_pr_ceiling'] = open_pr_ceiling
                cfg['issue_scan']['backlog_sweep_interval_seconds'] = interval
                for pass_idx in range(3):
                    fw.begin_pass_counts()
                    pass_starts = []
                    notices, bits = fw.issue_scan_pass(
                        cfg, state, NOW + pass_idx * 300, live_workers,
                        list_issues=lambda _r: list(ready_issues),
                        pr_fetch=lambda _r: list(prs),
                        list_claimed=lambda _r: [],
                        list_needs_triage=lambda _r: [{'number': 950}],
                        list_backlog=lambda _r: 2,
                        gate_check=lambda _c: True,
                        admit_fn=lambda *_a: {'admitted': True, 'occupied': 7, 'cap': 18},
                        pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                        start_worker=lambda cmd: (pass_starts.append(cmd), start_rc)[1],
                        act=lambda _c: 0,
                    )
                    all_starts.append(pass_starts)
                    all_notices.append([str(n) for n in notices])
                    all_bits.append(bits)
            return all_starts, all_notices, all_bits, state

        # Case 1: 4 waiting PRs, due refill runs every pass, 0 builders start, 0 URGENT starvation alarms across 3 passes.
        starts_4, notices_4, bits_4, state_4 = run_three_passes(four_waiting_prs, start_rc=0, interval=60)
        for i in range(3):
            titles = [cmd[cmd.index('--title') + 1] for cmd in starts_4[i] if '--title' in cmd]
            self.assertEqual(titles, ['#0|architect-pm'], (i, titles, bits_4[i]))
            self.assertIn('pr_drain_backpressure=open_prs:4', bits_4[i])
            self.assertFalse(any(b.startswith('issue_start=') for b in bits_4[i]), bits_4[i])
            self.assertFalse(any('URGENT fleet starved' in n for n in notices_4[i]), (i, notices_4[i]))
        self.assertNotIn('issue_scan_starved_passes', state_4)

        # Case 2: 4 waiting PRs with refill on cooldown after pass 1 still emits zero URGENT alarms on passes 2 and 3.
        starts_cd, notices_cd, bits_cd, _state_cd = run_three_passes(four_waiting_prs, start_rc=0, interval=3600)
        self.assertEqual([cmd[cmd.index('--title') + 1] for cmd in starts_cd[0] if '--title' in cmd], ['#0|architect-pm'])
        self.assertEqual(starts_cd[1], [], bits_cd[1])
        self.assertEqual(starts_cd[2], [], bits_cd[2])
        for i in range(3):
            self.assertFalse(any('URGENT fleet starved' in n for n in notices_cd[i]), (i, notices_cd[i]))

        # Case 3 (negative): a real refill failure (backlog_sweep_fail) on 2 passes in a row STILL triggers URGENT alarm.
        _starts_f, notices_f, bits_f, _state_f = run_three_passes(four_waiting_prs, start_rc=1, interval=60)
        self.assertTrue(any(b.startswith('backlog_sweep_fail=') for b in bits_f[0]), bits_f[0])
        self.assertTrue(any(b.startswith('backlog_sweep_fail=') for b in bits_f[1]), bits_f[1])
        self.assertFalse(any('URGENT fleet starved' in n for n in notices_f[0]), notices_f[0])
        self.assertTrue(any('URGENT fleet starved' in n for n in notices_f[1]), notices_f[1])

        # Case 4 (control): with only 3 waiting PRs, builders and refill run normally as on base.
        starts_3, _notices_3, bits_3, _state_3 = run_three_passes(four_waiting_prs[:3], start_rc=0, interval=60, open_pr_ceiling=0)
        self.assertFalse(any(b.startswith('pr_drain_backpressure=') for b in bits_3[0]), bits_3[0])
        self.assertEqual(len([b for b in bits_3[0] if b.startswith('issue_start=')]), 5, bits_3[0])
        titles_3 = [cmd[cmd.index('--title') + 1] for cmd in starts_3[0] if '--title' in cmd]
        self.assertIn('#0|architect-pm', titles_3)

    def test_detached_failing_refill_still_emits_starvation_alarm_with_and_without_pr_drain_hold(self):
        # Cold-review blocker fix: in detached mode, when a failing refill settles (backlog_sweep_fail=)
        # and immediately re-launches (backlog_sweep_launch=) in the same pass, the launch bit must NOT
        # mask the failure; pass 3 (2nd consecutive failure settlement) must still raise URGENT fleet starved.
        import stat as stat_mod
        rs_spec = importlib.util.spec_from_file_location('record_start_3458_refill', SCRIPT_DIR / 'record-start.py')
        rs_mod = importlib.util.module_from_spec(rs_spec)
        rs_spec.loader.exec_module(rs_mod)

        ready_issues = [_ready_issue(850 + n, files=['src/det_%d.py' % n]) for n in range(1, 6)]
        four_waiting_prs = [tier_pr(960 + n, BIG_CODE) for n in range(1, 5)]
        live_workers = [
            {
                'dispatchId': 'd_det_%d' % i,
                'dispatchStatus': 'ready',
                'terminalState': 'active',
                '_task_title': '#%d|fullstack-dev' % (750 + i),
                'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
            }
            for i in range(7)
        ]

        for label, prs, issues in (
            ('with_pr_drain_hold', four_waiting_prs, ready_issues),
            ('without_pr_drain_hold', [], []),
        ):
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                rec_dir = root / 'records'
                fail_stub = root / 'fail-refill.sh'
                fail_stub.write_text('#!/usr/bin/env bash\necho "refill broke" >&2\nexit 1\n', encoding='utf-8')
                fail_stub.chmod(fail_stub.stat().st_mode | stat_mod.S_IXUSR)

                cfg = tier_config(str(root))
                cfg['issue_scan']['startup'] = str(fail_stub)
                cfg['issue_scan']['backlog_sweep_interval_seconds'] = 60
                cfg['host_caps'] = {'local': 18}
                cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
                state = {}
                pass_notices = []
                pass_bits = []

                with patch.object(fw, 'run_gh', return_value=0), \
                        patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                        patch.object(fw, 'brief_lint_missing', return_value=[]), \
                        patch.object(fw, 'local_repo_selector', return_value='id:loc'), \
                        patch.object(fw, 'admit', return_value={'admitted': True, 'occupied': 7, 'cap': 18}):
                    for pass_idx in range(3):
                        fw.begin_pass_counts()
                        notices, bits = fw.issue_scan_pass(
                            cfg, state, NOW + pass_idx * 300, live_workers,
                            list_issues=lambda _r, rows=issues: list(rows),
                            pr_fetch=lambda _r, pr_rows=prs: list(pr_rows),
                            list_claimed=lambda _r: [],
                            list_needs_triage=lambda _r: [{'number': 980}],
                            list_backlog=lambda _r: 2,
                            gate_check=lambda _c: True,
                            admit_fn=lambda *_a: {'admitted': True, 'occupied': 7, 'cap': 18},
                            pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}},
                            act=lambda _c: 0,
                            records_dir=rec_dir,
                            detached_starts=True,
                        )
                        pass_notices.append([str(n) for n in notices])
                        pass_bits.append(bits)
                        deadline = time.monotonic() + 8.0
                        while time.monotonic() < deadline:
                            recs = rs_mod.list_records(rec_dir)
                            if recs and all(rs_mod.record_is_finished(r) for _p, r in recs):
                                break
                            time.sleep(0.03)

                # Pass 1 only launches; Pass 2 settles 1st failure and re-launches; Pass 3 settles 2nd failure and alarms.
                self.assertIn('backlog_sweep_launch=architect-pm', pass_bits[0], (label, pass_bits[0]))
                self.assertFalse(any('URGENT fleet starved' in n for n in pass_notices[0]), (label, pass_notices[0]))
                self.assertTrue(any(b.startswith('backlog_sweep_fail=') for b in pass_bits[1]), (label, pass_bits[1]))
                self.assertIn('backlog_sweep_launch=architect-pm', pass_bits[1], (label, pass_bits[1]))
                self.assertFalse(any('URGENT fleet starved' in n for n in pass_notices[1]), (label, pass_notices[1]))
                self.assertTrue(any(b.startswith('backlog_sweep_fail=') for b in pass_bits[2]), (label, pass_bits[2]))
                self.assertIn('backlog_sweep_launch=architect-pm', pass_bits[2], (label, pass_bits[2]))
                self.assertTrue(
                    any('URGENT fleet starved' in n and 'backlog_sweep_fail' in n for n in pass_notices[2]),
                    (label, pass_notices[2], pass_bits[2]),
                )

    def test_secops_ignores_test_and_locale_only_money_paths_but_gates_production_renames_and_required_issues(self):
        lib_out = subprocess.run(
            ['bash', '-c', '. "$1"; printf %s "$SECOPS_MONEY_IGNORE"', 'x', str(SCRIPT_DIR / 'lib' / 'money-paths.sh')],
            capture_output=True, text=True, check=True,
        ).stdout
        self.assertEqual(fw.secops_money_ignore_regex().pattern, lib_out)

        def pr_with(files, body=''):
            return {'number': 601, 'body': body, 'headRefOid': HEAD, 'files': files}

        # Test-only and locale-only billing/payment paths do NOT require secops-finops.
        benign = pr_with([
            {'path': 'web/src/billing/__tests__/plan.test.tsx'},
            {'path': 'web/src/locales/zh-TW/billing.json'},
            {'path': 'web/src/payments/checkout.spec.ts'},
        ])
        self.assertEqual(fw.secops_required_reason(REPO, benign, issue_fetch=lambda *_: {'body': 'plain'}), '')

        # Production billing/*.ts alongside tests/locales STILL requires secops-finops.
        prod = pr_with([
            {'path': 'web/src/billing/__tests__/plan.test.tsx'},
            {'path': 'web/src/locales/zh-TW/billing.json'},
            {'path': 'web/src/billing/charge.ts'},
        ])
        self.assertEqual(
            fw.secops_required_reason(REPO, prod, issue_fetch=lambda *_: {'body': 'plain'}),
            'money path web/src/billing/charge.ts',
        )

        # Rename away from production billing/*.ts (even into __tests__/) STILL requires secops-finops.
        renamed = pr_with([
            {'path': 'web/src/billing/__tests__/charge.test.ts', 'previous_filename': 'web/src/billing/charge.ts'},
        ])
        self.assertEqual(
            fw.secops_required_reason(REPO, renamed, issue_fetch=lambda *_: {'body': 'plain'}),
            'money path web/src/billing/charge.ts',
        )

        # Test/locale-only paths on a Secops: required issue STILL require secops-finops.
        req_issue = pr_with(
            [{'path': 'web/src/billing/__tests__/plan.test.tsx'}, {'path': 'web/src/locales/en/billing.json'}],
            body='Closes #900\n',
        )
        self.assertEqual(
            fw.secops_required_reason(REPO, req_issue, issue_fetch=lambda *_: {'body': 'Secops: required\n'}),
            'issue #900 says Secops: required',
        )

    def test_verifier_kickoff_prompts_guide_coverage_vs_notes(self):
        pr = tier_pr(701, BIG_CODE)
        with tempfile.TemporaryDirectory() as root:
            qa_text = Path(fw.build_babysit_spec(REPO, pr, 'verifier', ('claude', 'opus'), root)).read_text(encoding='utf-8')
            sec_text = Path(fw.build_secops_spec(REPO, pr, ('claude', 'opus'), root)).read_text(encoding='utf-8')
            standing_text = fw.standing_prompt(REPO, pr, ('claude', 'opus'), root, 'ctx_s1', final=False)
        for label, text in (('qa-sdet', qa_text), ('secops-finops', sec_text), ('standing', standing_text)):
            self.assertIn('## Coverage', text, label)
            self.assertIn('Verdict: PASS', text, label)
            self.assertIn('## Notes', text, label)
            self.assertIn('Verdict: PASS+NOTES', text, label)
        self.assertNotIn('\n', standing_text)

    def test_same_pass_detached_verifier_counts_once_across_target_max_coordinator_and_remote_seats(self):
        # #3471 / #3462: a detached verifier launched by babysit_pass earlier in the same pass must count
        # exactly once (never twice and never zero times) in target_workers, max_workers, coordinator cap,
        # and remote host free seats.
        def run_same_pass(
            *,
            host_caps,
            work_order,
            local_host='coord',
            remote_verifier_host=None,
            local_admit=None,
            remote_admit=None,
            issues=None,
            scan_prs=None,
            issue_count=5,
        ):
            fw.begin_pass_counts()
            state = {'issue_scan_backlog_sweep_at': NOW}
            verify_pr = tier_pr(91, BIG_CODE)
            ready_list = list(issues) if issues is not None else [
                _ready_issue(500 + n, files=['src/f_%d.py' % n]) for n in range(1, issue_count + 1)
            ]
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                rec_dir = root / 'records'
                cfg = tier_config(str(root))
                cfg['local_host'] = local_host
                cfg['host_caps'] = dict(host_caps)
                cfg['work_order'] = dict(work_order) if work_order is not None else None
                cfg['babysit'].pop('per_pass_cap', None)
                picked_obj = {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}}
                remote_hit = (
                    ('antigravity', 'gemini-4-neon-high', '', picked_obj, remote_verifier_host)
                    if remote_verifier_host else None
                )

                def admit_stub(h, _c, _w):
                    if h in ('local', local_host):
                        return dict(local_admit or {'admitted': True, 'occupied': 0, 'cap': host_caps.get(local_host, host_caps.get('local', 8))})
                    return dict(remote_admit or {'admitted': True, 'occupied': 0, 'cap': host_caps.get(h, 4)})

                real_launch = fw.launch_recorded_start

                def fake_launch(*args, **kwargs):
                    kwargs['popen'] = lambda *a, **k: None
                    return real_launch(*args, **kwargs)

                with patch.object(fw, 'launch_recorded_start', side_effect=fake_launch), \
                        patch.object(fw, 'find_remote_agy_verifier', return_value=remote_hit), \
                        patch.object(fw, '_host_maps_repo', return_value=True), \
                        patch.object(fw, 'run_gh', return_value=0), \
                        patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                        patch.object(fw, 'brief_lint_missing', return_value=[]), \
                        patch.object(fw, 'local_repo_selector', return_value='id:loc'):
                    _bn, _bl, b_bits = fw.babysit_pass(
                        cfg, state, [],
                        pr_fetch=lambda _r: [verify_pr],
                        pick=lambda *_a, **_k: picked_obj,
                        owner_check=lambda _pr, **_kw: None,
                        now=NOW, term_times={},
                        records_dir=rec_dir,
                        detached_starts=True,
                        pid_alive_fn=lambda _p: True,
                    )
                    self.assertIn('verifier_launch=91', b_bits)
                    _sn, s_bits = fw.issue_scan_pass(
                        cfg, state, NOW + 5, [],
                        list_issues=lambda _r: ready_list,
                        pr_fetch=lambda _r: list(scan_prs) if scan_prs is not None else [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=admit_stub,
                        repo_id_lookup=lambda _h, _r: 'rem-1',
                        act=lambda _c: 0,
                        records_dir=rec_dir,
                        detached_starts=True,
                        pid_alive_fn=lambda _p: True,
                    )
            return s_bits

        # 1. target_workers=4 (max_workers=8, host cap 8): 1 verifier + 3 issues = 4 (N - 1, not N - 2).
        bits_target = run_same_pass(
            host_caps={'coord': 8},
            work_order={'min_active': 2, 'target_workers': 4, 'max_workers': 8},
        )
        self.assertEqual(len([b for b in bits_target if b.startswith('issue_launch=')]), 3, bits_target)

        # 2. max_workers=2 with failing-checks PRs needing rework: 1 verifier + 1 rework = 2 (N - 1, not N - 2).
        rework_prs = [_failing_checks_pr(31, head='1' * 40), _failing_checks_pr(32, head='2' * 40)]
        bits_max = run_same_pass(
            host_caps={'coord': 8},
            work_order={'min_active': 1, 'target_workers': 2, 'max_workers': 2},
            issues=[],
            scan_prs=rework_prs,
        )
        self.assertEqual(len([b for b in bits_max if b.startswith('rework_launch=')]), 1, bits_max)

        # 3. Coordinator host cap=3 alone (no spill hosts, high target/max): 1 local verifier + 2 issues = 3 (not 1 or 3).
        bits_coord = run_same_pass(
            host_caps={'coord': 3},
            work_order={'min_active': 2, 'target_workers': 10, 'max_workers': 10},
        )
        self.assertEqual(len([b for b in bits_coord if b.startswith('issue_launch=')]), 2, bits_coord)

        # 4. Remote host cap=3 (local refused, verifier on host-b): 1 remote verifier + 2 issues on host-b = 3.
        bits_remote = run_same_pass(
            host_caps={'coord': 1, 'host-b': 3},
            work_order={'min_active': 2, 'target_workers': 10, 'max_workers': 10},
            remote_verifier_host='host-b',
            local_admit={'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'},
            remote_admit={'admitted': True, 'occupied': 0, 'cap': 3},
        )
        self.assertEqual(len([b for b in bits_remote if b.startswith('issue_launch=')]), 2, bits_remote)

    def test_negative_prior_pass_record_takes_one_seat_failed_launch_takes_zero_and_same_pass_blocks_duplicate(self):
        rs_spec = importlib.util.spec_from_file_location('record_start_3462', SCRIPT_DIR / 'record-start.py')
        rs_mod = importlib.util.module_from_spec(rs_spec)
        rs_spec.loader.exec_module(rs_mod)

        def write_inflight(rec_dir, key, *, host='local', kind='verifier', issue=91):
            rec_path = rs_mod.record_path(rec_dir, key)
            rs_mod.write_record_atomic(rec_path, {
                'key': key, 'issue': issue, 'host': host, 'pid': os.getpid(),
                'begin_time': NOW - 60, 'end_time': None, 'exit_code': None,
                'reason': '', 'dispatch_id': '', 'terminal': '', 'kind': kind, 'repo': REPO,
            })

        def scan_with(rec_dir, *, host_caps, work_order, local_host='coord', local_admit=None, remote_admit=None, issues=None):
            state = {'issue_scan_backlog_sweep_at': NOW}
            ready_list = list(issues) if issues is not None else [
                _ready_issue(600 + n, files=['src/p_%d.py' % n]) for n in range(1, 5)
            ]
            with tempfile.TemporaryDirectory() as root:
                cfg = tier_config(root)
                cfg['local_host'] = local_host
                cfg['host_caps'] = dict(host_caps)
                cfg['work_order'] = dict(work_order) if work_order is not None else None

                def admit_stub(h, _c, _w):
                    if h in ('local', local_host):
                        return dict(local_admit or {'admitted': True, 'occupied': 0, 'cap': host_caps.get(local_host, 8)})
                    return dict(remote_admit or {'admitted': True, 'occupied': 0, 'cap': host_caps.get(h, 4)})

                real_launch = fw.launch_recorded_start

                def fake_launch(*args, **kwargs):
                    kwargs['popen'] = lambda *a, **k: None
                    return real_launch(*args, **kwargs)

                with patch.object(fw, 'launch_recorded_start', side_effect=fake_launch), \
                        patch.object(fw, '_host_maps_repo', return_value=True), \
                        patch.object(fw, 'run_gh', return_value=0), \
                        patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                        patch.object(fw, 'brief_lint_missing', return_value=[]), \
                        patch.object(fw, 'local_repo_selector', return_value='id:loc'):
                    _n, bits = fw.issue_scan_pass(
                        cfg, state, NOW, [],
                        list_issues=lambda _r: ready_list, pr_fetch=lambda _r: [], list_claimed=lambda _r: [],
                        gate_check=lambda _c: True, admit_fn=admit_stub,
                        repo_id_lookup=lambda _h, _r: 'rem-1', act=lambda _c: 0,
                        records_dir=rec_dir, detached_starts=True, pid_alive_fn=lambda _p: True,
                    )
            return bits

        # 1. Negative: an in-flight record from an earlier pass still takes one seat in fleet count and on its host.
        with tempfile.TemporaryDirectory() as d1:
            rec_dir = Path(d1)
            write_inflight(rec_dir, fw.start_record_key('verifier', REPO, 80, HEAD), host='local')
            fw.begin_pass_counts()
            bits_fleet = scan_with(
                rec_dir, host_caps={'coord': 8},
                work_order={'min_active': 2, 'target_workers': 3, 'max_workers': 3},
            )
            self.assertEqual(len([b for b in bits_fleet if b.startswith('issue_launch=')]), 2, bits_fleet)

        with tempfile.TemporaryDirectory() as d1b:
            rec_dir = Path(d1b)
            write_inflight(rec_dir, fw.start_record_key('verifier', REPO, 80, HEAD), host='local')
            fw.begin_pass_counts()
            bits_local = scan_with(
                rec_dir, host_caps={'coord': 3},
                work_order={'min_active': 2, 'target_workers': 10, 'max_workers': 10},
            )
            self.assertEqual(len([b for b in bits_local if b.startswith('issue_launch=')]), 2, bits_local)

        with tempfile.TemporaryDirectory() as d2:
            rec_dir = Path(d2)
            write_inflight(rec_dir, fw.start_record_key('verifier', REPO, 81, HEAD), host='host-b')
            fw.begin_pass_counts()
            bits_rem = scan_with(
                rec_dir, host_caps={'coord': 1, 'host-b': 3},
                work_order={'min_active': 2, 'target_workers': 10, 'max_workers': 10},
                local_admit={'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'},
                remote_admit={'admitted': True, 'occupied': 0, 'cap': 3},
            )
            self.assertEqual(len([b for b in bits_rem if b.startswith('issue_launch=')]), 2, bits_rem)

        # 2. Negative: a detached verifier launch that fails takes NO seat in the same pass.
        with tempfile.TemporaryDirectory() as d3:
            root = Path(d3)
            rec_dir = root / 'records'
            cfg = tier_config(str(root))
            cfg['local_host'] = 'coord'
            cfg['host_caps'] = {'coord': 3}
            cfg['work_order'] = {'min_active': 2, 'target_workers': 3, 'max_workers': 3}
            fw.begin_pass_counts()
            real_launch = fw.launch_recorded_start

            def fail_launch(*args, **kwargs):
                def boom(*_a, **_k):
                    raise OSError('spawn boom')
                kwargs['popen'] = boom
                return real_launch(*args, **kwargs)

            with patch.object(fw, 'launch_recorded_start', side_effect=fail_launch):
                _bn, _bl, b_bits = fw.babysit_pass(
                    cfg, {}, [],
                    pr_fetch=lambda _r: [tier_pr(95, BIG_CODE)],
                    pick=lambda *_a, **_k: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                    owner_check=lambda _pr, **_kw: None,
                    now=NOW, term_times={},
                    records_dir=rec_dir, detached_starts=True,
                )
            self.assertTrue(any(b.startswith('start_fail=95') for b in b_bits), b_bits)
            bits_after_fail = scan_with(
                rec_dir, host_caps={'coord': 3},
                work_order={'min_active': 2, 'target_workers': 3, 'max_workers': 3},
            )
            self.assertEqual(len([b for b in bits_after_fail if b.startswith('issue_launch=')]), 3, bits_after_fail)

        # 3. Negative: a record launched this pass still enters in_flight_keys and blocks a duplicate start of the same item.
        with tempfile.TemporaryDirectory() as d4:
            rec_dir = Path(d4)
            dup_key = fw.start_record_key('issue', REPO, 601)
            write_inflight(rec_dir, dup_key, host='local', kind='issue', issue=601)
            fw.begin_pass_counts()
            fw.count_worker_started()
            fw.count_host_started('local', {'local_host': 'coord'})
            fw.note_pass_launched_record(dup_key)
            bits_dup = scan_with(
                rec_dir, host_caps={'coord': 4},
                work_order={'min_active': 2, 'target_workers': 4, 'max_workers': 4},
                issues=[
                    _ready_issue(601, files=['src/dup_1.py']),
                    _ready_issue(602, files=['src/dup_2.py']),
                    _ready_issue(603, files=['src/dup_3.py']),
                ],
            )
            self.assertNotIn('issue_launch=601', bits_dup)
            self.assertEqual([b for b in bits_dup if b.startswith('issue_launch=')], ['issue_launch=602', 'issue_launch=603'], bits_dup)

    def test_fleet_watch_doc_records_pr_drain_starvation_exemption_with_no_dash_punctuation(self):
        doc_text = (SCRIPT_DIR.parent / 'docs' / 'agents' / 'fleet-watch.md').read_text(encoding='utf-8')
        self.assertIn('pr_drain_backpressure=', doc_text)
        marker = doc_text.index('pr_drain_backpressure=')
        snippet = doc_text[max(0, marker - 120):marker + 360]
        self.assertIn('starvation alarm', snippet)
        self.assertIn('real refill fault', snippet)
        self.assertNotIn(' — ', snippet)
        self.assertNotIn(' – ', snippet)
        self.assertNotIn(' - ', snippet)


class RemoteSameFamilyVerifier3630Tests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)

    def test_same_family_true_asks_remote_when_only_skipped_same_family_candidates_locally(self):
        cfg = {
            'local_host': 'coord',
            'host_caps': {'coord': 2, 'hostb': 2},
            'worker_placement': {'order': ['coord', 'hostb']},
        }
        avoid = ('antigravity', 'gemini-4-neon-high')
        remote_reply = {
            'selected': {
                'provider': 'antigravity', 'model': 'gemini-helium-high',
                'verdict': 'allowed', 'headroom': 70.0, 'eligible': False,
                'excluded_family': True, 'same_family_fallback': True,
            },
            'candidates': [],
        }
        cases = [
            ('same_family_fallback_only', {'selected': None, 'candidates': [
                {'provider': 'antigravity', 'model': 'gemini-helium-high',
                 'verdict': 'blocked', 'headroom': 0.0, 'eligible': False,
                 'excluded_family': True, 'same_family_fallback': True},
            ]}),
            ('excluded_family_other_model_only', {'selected': None, 'candidates': [
                {'provider': 'antigravity', 'model': 'gemini-helium-high',
                 'verdict': 'blocked', 'headroom': 0.0, 'eligible': False,
                 'excluded_family': True},
            ]}),
        ]
        for label, local_picked in cases:
            with self.subTest(case=label):
                asked_sf = []

                def fake_pick_sf(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None, avoid_model=None):
                    asked_sf.append(host)
                    return remote_reply

                hit = fw.find_remote_agy_verifier(
                    cfg, 'qa-sdet', 'gemini', None, True, avoid, set(), fake_pick_sf,
                    local_picked=local_picked, check_live_pauses=False, same_family=True,
                )
                self.assertEqual(asked_sf, ['hostb'])
                self.assertIsNotNone(hit)
                self.assertEqual((hit[0], hit[1], hit[2], hit[4]),
                                 ('antigravity', 'gemini-helium-high', 'same-family-different-model', 'hostb'))

                asked_cross = []

                def fake_pick_cross(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None, avoid_model=None):
                    asked_cross.append(host)
                    return remote_reply

                miss = fw.find_remote_agy_verifier(
                    cfg, 'qa-sdet', 'gemini', None, True, avoid, set(), fake_pick_cross,
                    local_picked=local_picked, check_live_pauses=False, same_family=False,
                )
                self.assertEqual(asked_cross, [])
                self.assertIsNone(miss)

    def test_same_family_true_unreadable_remote_returns_none(self):
        cfg = {
            'local_host': 'coord',
            'host_caps': {'coord': 2, 'hostb': 2},
            'worker_placement': {'order': ['coord', 'hostb']},
        }
        avoid = ('antigravity', 'gemini-4-neon-high')
        local_picked = {'selected': None, 'candidates': [
            {'provider': 'antigravity', 'model': 'gemini-helium-high',
             'verdict': 'blocked', 'headroom': 0.0, 'eligible': False,
             'excluded_family': True, 'same_family_fallback': True},
        ]}
        asked = []

        def unreadable_pick(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None, avoid_model=None):
            asked.append(host)
            return None

        hit = fw.find_remote_agy_verifier(
            cfg, 'qa-sdet', 'gemini', None, True, avoid, set(), unreadable_pick,
            local_picked=local_picked, check_live_pauses=False, same_family=True,
        )
        self.assertEqual(asked, ['hostb'])
        self.assertIsNone(hit)


if __name__ == '__main__':
    unittest.main()
