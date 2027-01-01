#!/usr/bin/env python3
"""#3478: open_pr_pileup builder-pause exemptions for under-ceiling verifying PRs and P0 issues."""
from __future__ import annotations

import datetime
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
sys.path.insert(0, str(TESTS_DIR))
import fleet_watch_test_env  # noqa: E402, F401

spec = importlib.util.spec_from_file_location('fleet_watch_3478_pileup', SCRIPT_DIR / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'o/r'
HEAD = 'b' * 40
NOW = 1_767_225_600.0  # 2026-01-01T00:00:00Z


def _iso_ago(minutes):
    dt = datetime.datetime.fromtimestamp(NOW - minutes * 60, datetime.timezone.utc)
    return dt.strftime('%Y-%m-%dT%H:%M:%SZ')


def _green_rollup():
    return [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}]


def _pending_rollup():
    return [{'name': 'head-checks', 'status': 'IN_PROGRESS', 'conclusion': '', 'isRequired': True}]


def _pr(
    number,
    *,
    age_min=5,
    files=None,
    comments=None,
    rollup=None,
):
    pr_files = [{'path': p} if isinstance(p, str) else p for p in (files if files is not None else ['src/app_%d.py' % number])]
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': HEAD,
        'headRefName': 'mingster/issue-%d' % number,
        'mergeable': 'MERGEABLE',
        'mergeStateStatus': 'CLEAN',
        'createdAt': _iso_ago(age_min),
        'body': 'Closes #%d\nBuilder: agent=claude model=opus\n## Verification\nexit 0\n' % number,
        'files': pr_files,
        'labels': [],
        'comments': list(comments if comments is not None else []),
        'statusCheckRollup': list(rollup if rollup is not None else _green_rollup()),
    }


def _ready_issue(number, *, priority='P1', title=None, files=None):
    paths = files or ['src/new_%d.py' % number]
    allowed = '\n'.join('- %s' % p for p in paths)
    return {
        'number': number,
        'title': title or ('feat: task %d' % number),
        'body': (
            'Grill approved: owner 2027-01-01\n\n'
            '## Acceptance\n- [ ] done\n\n'
            '## Out of scope\n- none\n\n'
            '## Verify\n- bash script/checks-local.sh\n\n'
            '## Allowed files\n%s\n' % allowed
        ),
        'comments': [],
        'labels': [{'name': 'ready-for-agent'}, {'name': priority}],
        'createdAt': _iso_ago(60),
        'updatedAt': _iso_ago(60),
    }


def _verifier_worker(pr_number):
    return {
        'dispatchId': 'ctx_v%d' % pr_number,
        'title': '#%d|qa-sdet' % pr_number,
        'state': 'running',
        'liveness': 'live',
        'terminalState': 'active',
    }


def _rework_worker(
    pr_number,
    *,
    role='fullstack-dev',
    name=None,
    title=None,
    pr_field=True,
    repo=None,
    state='running',
    liveness='live',
    terminal_state='active',
    released=False,
):
    w = {
        'dispatchId': 'ctx_rw%d' % pr_number,
        'title': title or ('#%d|%s' % (pr_number, role)),
        'name': name if name is not None else ('rework-%d' % pr_number),
        'state': state,
        'liveness': liveness,
        'terminalState': terminal_state,
    }
    if pr_field:
        w['prNumber'] = pr_number
    if repo is not None:
        w['_repo'] = repo
    if released:
        w['released'] = True
    return w


def _verdict_fail_pr(number, *, age_min=25, body_extra=''):
    pr_row = _pr(number, age_min=age_min, comments=[
        {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(age_min - 2)},
        {'body': 'Verdict: FAIL head=%s verifier=qa author=dev\n- defect' % HEAD, 'createdAt': _iso_ago(age_min - 4)},
    ])
    if body_extra:
        pr_row['body'] = pr_row['body'] + body_extra
    return pr_row


def _scan_config(root, *, open_pr_ceiling=4, open_pr_age_sla_min=15, open_pr_inflight_headroom=None, repos=None):
    work_order = {
        'ready_floor': 0,
        'min_active': 2,
        'target_workers': 12,
        'open_pr_ceiling': open_pr_ceiling,
        'open_pr_age_sla_min': open_pr_age_sla_min,
    }
    if open_pr_inflight_headroom is not None:
        work_order['open_pr_inflight_headroom'] = open_pr_inflight_headroom
    repo_list = list(repos) if repos else [REPO]
    roots = {r: str(root) for r in repo_list}
    return {
        'runs': [{'id': 'run_1', 'terminal': 'term_1'}],
        'host_caps': {'local': 12},
        'work_order': work_order,
        'issue_scan': {
            'enabled': True,
            'run': 'run_1',
            'from_terminal': 'term_1',
            'repos': repo_list,
            'pr_repos': repo_list,
            'repo_roots': roots,
        },
        'babysit': {'repos': repo_list, 'repo_roots': roots},
    }


def _builder_worker(issue_number, *, repo=None, state='running', liveness='live', terminal_state='active'):
    w = {
        'dispatchId': 'ctx_b%d' % issue_number,
        'title': '#%d|fullstack-dev' % issue_number,
        'state': state,
        'liveness': liveness,
        'terminalState': terminal_state,
    }
    if repo is not None:
        w['_repo'] = repo
    return w


class OpenPrPileupBuilderPauseTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def _run_scan(self, prs, issues, *, workers=None, cfg_kw=None, prs_by_repo=None, issues_by_repo=None, max_starts=None):
        started_cmds = []

        def fake_start(cmd):
            started_cmds.append(cmd)
            return fw.BabysitStartResult(0, '', 'ctx_new_%d' % len(started_cmds))

        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root, **(cfg_kw or {}))
            if max_starts is not None:
                cfg['issue_scan']['max_starts_per_pass'] = max_starts
            state = {'issue_scan_backlog_sweep_at': NOW}
            list_fn = (lambda r: list((issues_by_repo or {}).get(r, []))) if issues_by_repo is not None else (lambda _r: list(issues))
            pr_fn = (lambda r: list((prs_by_repo or {}).get(r, []))) if prs_by_repo is not None else (lambda _r: list(prs))
            with patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                 patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg,
                    state,
                    NOW,
                    list(workers or []),
                    list_issues=list_fn,
                    pr_fetch=pr_fn,
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 12},
                    start_worker=fake_start,
                    act=lambda _c: 0,
                    owner_check=lambda _pr, **_kw: None,
                    ship_drain_done=True,
                )
        return notices, bits, started_cmds

    def test_under_ceiling_with_all_overdue_prs_verifying_does_not_pause_builders(self):
        # 2 open PRs (< ceiling=4): #41 fresh checks-pending, #42 overdue 25m actively verifying.
        prs = [
            _pr(41, age_min=5, rollup=_pending_rollup()),
            _pr(42, age_min=25, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(22)},
            ]),
        ]
        workers = [_verifier_worker(42)]
        pileup = fw.evaluate_open_pr_pileup(
            {REPO: prs}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        self.assertTrue(pileup['breached'])
        self.assertFalse(pileup['pause_builders'])
        self.assertFalse(fw.open_pr_pileup_pauses_builders(pileup))
        self.assertIn('builders not paused', fw.format_open_pr_pileup_line(pileup))

        issues = [_ready_issue(101, priority='P1')]
        _notices, bits, started = self._run_scan(prs, issues, workers=workers)
        self.assertFalse(any(b.startswith('pr_drain_backpressure=') for b in bits), bits)
        self.assertIn('issue_start=101', bits)
        self.assertEqual(len(started), 1, bits)

    def test_at_or_above_ceiling_still_pauses_non_p0_builders(self):
        # Negative path (a1): open == ceiling (4) with 1 overdue verifying PR -> non-P0 still pauses.
        prs_at_ceiling = [
            _pr(1, age_min=5, rollup=_pending_rollup()),
            _pr(2, age_min=5, rollup=_pending_rollup()),
            _pr(3, age_min=5, rollup=_pending_rollup()),
            _pr(4, age_min=25, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(22)},
            ]),
        ]
        workers = [_verifier_worker(4)]
        pileup_at = fw.evaluate_open_pr_pileup(
            {REPO: prs_at_ceiling}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        self.assertTrue(pileup_at['pause_builders'])
        _n1, bits1, started1 = self._run_scan(prs_at_ceiling, [_ready_issue(101, priority='P1')], workers=workers)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:4:1', bits1)
        self.assertIn('issue_start_pr_drain=101', bits1)
        self.assertEqual(started1, [], bits1)

        # Negative path (a2): open > ceiling (5 fresh PRs) -> non-P0 still pauses.
        prs_over = [_pr(n, age_min=5, rollup=_pending_rollup()) for n in range(10, 15)]
        _n2, bits2, started2 = self._run_scan(prs_over, [_ready_issue(102, priority='P1')])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:5:0', bits2)
        self.assertIn('issue_start_pr_drain=102', bits2)
        self.assertEqual(started2, [], bits2)

    def test_under_ceiling_with_stuck_non_verifying_overdue_pr_still_pauses_non_p0(self):
        # Negative path (a3): every non-verifying overdue stage under ceiling still pauses non-P0 builders.
        stuck_cases = [
            ('needs-rework', _pr(51, age_min=20, comments=[
                {'body': 'Review: FAIL head=%s model=claude\nbug' % HEAD, 'createdAt': _iso_ago(18)},
            ])),
            ('pass-notes-refused', _pr(52, age_min=20, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
                {'body': 'Verdict: PASS+NOTES head=%s verifier=qa author=dev\n## Notes\n- unresolved note' % HEAD, 'createdAt': _iso_ago(16)},
            ])),
            ('needs-ship', _pr(53, age_min=20, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
                {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % HEAD, 'createdAt': _iso_ago(16)},
            ])),
            ('needs-verifier', _pr(54, age_min=20, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            ])),
            ('needs-secops', _pr(55, age_min=20, files=['web/src/actions/stripe/charge.ts'], comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            ])),
            ('checks-pending', _pr(56, age_min=20, rollup=_pending_rollup())),
        ]
        for expected_stage, pr_row in stuck_cases:
            with self.subTest(stage=expected_stage):
                pileup = fw.evaluate_open_pr_pileup(
                    {REPO: [pr_row]}, {}, NOW, owner_check=lambda _pr, **_kw: None,
                )
                self.assertEqual(pileup['items'][0]['stage'], expected_stage)
                self.assertTrue(pileup['pause_builders'])
                _n, bits, started = self._run_scan([pr_row], [_ready_issue(110, priority='P1')])
                self.assertIn('pr_drain_backpressure=open_pr_pileup:1:1', bits)
                self.assertIn('issue_start_pr_drain=110', bits)
                self.assertEqual(started, [], bits)

        # Mixed overdue PRs (1 verifying + 1 needs-rework) under ceiling -> STILL pauses non-P0.
        pr_verifying = _pr(60, age_min=25, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(22)},
        ])
        pr_rework = _pr(61, age_min=20, comments=[
            {'body': 'Review: FAIL head=%s model=claude\nbug' % HEAD, 'createdAt': _iso_ago(18)},
        ])
        _n_mix, bits_mix, started_mix = self._run_scan(
            [pr_verifying, pr_rework],
            [_ready_issue(111, priority='P1')],
            workers=[_verifier_worker(60)],
        )
        self.assertIn('pr_drain_backpressure=open_pr_pileup:2:2', bits_mix)
        self.assertIn('issue_start_pr_drain=111', bits_mix)
        self.assertEqual(started_mix, [], bits_mix)

    def test_p0_issues_bypass_drain_pause_even_when_open_at_or_above_ceiling(self):
        # Negative path (c): 5 open PRs (>= ceiling=4) pauses P1 #201 but ALWAYS starts P0 #200.
        prs_over = [_pr(n, age_min=25, rollup=_pending_rollup()) for n in range(1, 6)]
        p0_issue = _ready_issue(200, priority='P0', title='main red: fix broken check', files=['src/main_fix.py'])
        p1_issue = _ready_issue(201, priority='P1', title='feat: normal work', files=['src/normal.py'])

        _notices, bits, started = self._run_scan(prs_over, [p0_issue, p1_issue])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:5:5', bits)
        self.assertIn('issue_start=200', bits)
        self.assertIn('issue_start_pr_drain=201', bits)
        self.assertEqual(len(started), 1, bits)
        self.assertEqual(started[0][started[0].index('--title') + 1], '#200|fullstack-dev')

        # Also bypasses when open == ceiling (4 ready-to-verify PRs) triggers open_prs:4 / open_pr_pileup.
        prs_at_ceiling = [
            _pr(n, age_min=20, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            ])
            for n in range(11, 15)
        ]
        _n2, bits2, started2 = self._run_scan(prs_at_ceiling, [p0_issue, p1_issue])
        self.assertTrue(any(b.startswith('pr_drain_backpressure=') for b in bits2), bits2)
        self.assertIn('issue_start=200', bits2)
        self.assertIn('issue_start_pr_drain=201', bits2)
        self.assertEqual(len(started2), 1, bits2)

        # Auto-filed `main red:` CI fix (filed with P1 by main_red_create_issue) also bypasses drain pause.
        main_red_p1 = _ready_issue(202, priority='P1', title='main red: 123456', files=['src/ci_fix.py'])
        _n3, bits3, started3 = self._run_scan(prs_over, [main_red_p1, p1_issue])
        self.assertIn('issue_start=202', bits3)
        self.assertIn('issue_start_pr_drain=201', bits3)
        self.assertEqual(len(started3), 1, bits3)

    def test_under_ceiling_overdue_verdict_fail_with_live_rework_builder_does_not_pause(self):
        pr_fail = _verdict_fail_pr(71, age_min=25)
        workers = [_rework_worker(71)]
        pileup = fw.evaluate_open_pr_pileup(
            {REPO: [pr_fail]}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        self.assertTrue(pileup['breached'])
        self.assertEqual(pileup['items'][0]['stage'], 'reworking')
        self.assertFalse(pileup['pause_builders'])
        self.assertFalse(fw.open_pr_pileup_pauses_builders(pileup))
        self.assertIn(
            'all overdue PRs are actively verifying or reworking under ceiling (builders not paused)',
            fw.format_open_pr_pileup_line(pileup),
        )
        _n, bits, started = self._run_scan([pr_fail], [_ready_issue(301, priority='P1')], workers=workers)
        self.assertFalse(any(b.startswith('pr_drain_backpressure=') for b in bits), bits)
        self.assertIn('issue_start=301', bits)
        self.assertEqual(len(started), 1, bits)

    def test_under_ceiling_overdue_verdict_fail_without_live_worker_pauses(self):
        pr_fail = _verdict_fail_pr(72, age_min=25)
        for label, workers in (
            ('none', []),
            ('released', [_rework_worker(72, released=True)]),
            ('completed', [_rework_worker(72, state='completed')]),
            ('exited', [_rework_worker(72, liveness='exited')]),
            ('verifier_only', [_verifier_worker(72)]),
            ('secops_only', [_rework_worker(72, role='secops-finops', title='#72|secops-finops', name='secops-72')]),
            ('release_manager', [_rework_worker(72, role='release-manager', title='#72|release-manager', name='rel-72')]),
            ('ux_uat', [_rework_worker(72, role='ux-uat', title='#72|ux-uat', name='uat-72')]),
            ('other_repo', [_rework_worker(72, repo='other/repo')]),
        ):
            with self.subTest(case=label):
                pileup = fw.evaluate_open_pr_pileup(
                    {REPO: [pr_fail]}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
                )
                self.assertEqual(pileup['items'][0]['stage'], 'needs-rework')
                self.assertTrue(pileup['pause_builders'])
                self.assertTrue(fw.open_pr_pileup_pauses_builders(pileup))
        # A builder on issue #72 does not match PR #72 when the PR closes a different issue (#999).
        pr_other_issue = _verdict_fail_pr(72, age_min=25)
        pr_other_issue['body'] = 'Closes #999\nBuilder: agent=claude model=opus\n## Verification\nexit 0\n'
        pileup_unrelated = fw.evaluate_open_pr_pileup(
            {REPO: [pr_other_issue]}, {}, NOW,
            workers=[_rework_worker(72, name='issue-72', pr_field=False)],
            owner_check=lambda _pr, **_kw: None,
        )
        self.assertEqual(pileup_unrelated['items'][0]['stage'], 'needs-rework')
        self.assertTrue(pileup_unrelated['pause_builders'])
        # A builder on another issue whose brief mentions #3478 on Refs/Issues lines must not match a PR closing #3478.
        pr_refs_target = _verdict_fail_pr(99, age_min=25)
        pr_refs_target['body'] = 'Closes #3478\nBuilder: agent=claude model=opus\n## Verification\nexit 0\n'
        refs_worker = {
            'dispatchId': 'ctx_other_3507',
            '_task_title': '#3507|fullstack-dev',
            '_task_spec': 'Refs: #3459, #3478\nIssues: #3478\n',
            'name': 'issue-3507',
            'state': 'running',
            'liveness': 'live',
            'terminalState': 'active',
        }
        pileup_refs = fw.evaluate_open_pr_pileup(
            {REPO: [pr_refs_target]}, {}, NOW, workers=[refs_worker], owner_check=lambda _pr, **_kw: None,
        )
        self.assertEqual(pileup_refs['items'][0]['stage'], 'needs-rework')
        self.assertTrue(pileup_refs['pause_builders'])
        # A rework worker for PR #500 does not match PR #96 merely because PR #96 closes #500.
        pr_closes_500 = _verdict_fail_pr(96, age_min=25)
        pr_closes_500['body'] = 'Closes #500\nBuilder: agent=claude model=opus\n## Verification\nexit 0\n'
        rework_500 = _rework_worker(500, role='fullstack-dev', title='#500|fullstack-dev', name='rework-500', pr_field=False)
        pileup_rw500 = fw.evaluate_open_pr_pileup(
            {REPO: [pr_closes_500]}, {}, NOW, workers=[rework_500], owner_check=lambda _pr, **_kw: None,
        )
        self.assertEqual(pileup_rw500['items'][0]['stage'], 'needs-rework')
        self.assertTrue(pileup_rw500['pause_builders'])
        _n, bits, started = self._run_scan([pr_fail], [_ready_issue(302, priority='P1')], workers=[])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:1:1', bits)
        self.assertIn('issue_start_pr_drain=302', bits)
        self.assertEqual(started, [], bits)

    def test_at_or_over_ceiling_overdue_verdict_fail_with_live_rework_builder_pauses(self):
        prs_at_ceiling = [
            _pr(81, age_min=5, rollup=_pending_rollup()),
            _pr(82, age_min=5, rollup=_pending_rollup()),
            _pr(83, age_min=5, rollup=_pending_rollup()),
            _verdict_fail_pr(84, age_min=25),
        ]
        workers = [_rework_worker(84)]
        pileup = fw.evaluate_open_pr_pileup(
            {REPO: prs_at_ceiling}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        overdue_item = [it for it in pileup['items'] if it['number'] == 84][0]
        self.assertEqual(overdue_item['stage'], 'reworking')
        self.assertTrue(pileup['pause_builders'])
        _n, bits, started = self._run_scan(prs_at_ceiling, [_ready_issue(303, priority='P1')], workers=workers)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:4:1', bits)
        self.assertIn('issue_start_pr_drain=303', bits)
        self.assertEqual(started, [], bits)

    def test_mixed_verifying_and_reworking_under_ceiling_does_not_pause(self):
        pr_verifying = _pr(91, age_min=25, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(22)},
        ])
        pr_reworking = _verdict_fail_pr(92, age_min=22)
        workers = [_verifier_worker(91), _rework_worker(92)]
        pileup = fw.evaluate_open_pr_pileup(
            {REPO: [pr_verifying, pr_reworking]}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        stages = {it['number']: it['stage'] for it in pileup['items']}
        self.assertEqual(stages, {91: 'verifying', 92: 'reworking'})
        self.assertFalse(pileup['pause_builders'])
        self.assertFalse(fw.open_pr_pileup_pauses_builders(pileup))
        self.assertIn(
            'all overdue PRs are actively verifying or reworking under ceiling (builders not paused)',
            fw.format_open_pr_pileup_line(pileup),
        )
        _n, bits, started = self._run_scan([pr_verifying, pr_reworking], [_ready_issue(304, priority='P1')], workers=workers)
        self.assertFalse(any(b.startswith('pr_drain_backpressure=') for b in bits), bits)
        self.assertIn('issue_start=304', bits)
        self.assertEqual(len(started), 1, bits)

    def test_mixed_reworking_and_needs_verifier_under_ceiling_pauses(self):
        pr_reworking = _verdict_fail_pr(93, age_min=25)
        pr_needs_verifier = _pr(94, age_min=20, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
        ])
        workers = [_rework_worker(93)]
        pileup = fw.evaluate_open_pr_pileup(
            {REPO: [pr_reworking, pr_needs_verifier]}, {}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        stages = {it['number']: it['stage'] for it in pileup['items']}
        self.assertEqual(stages, {93: 'reworking', 94: 'needs-verifier'})
        self.assertTrue(pileup['pause_builders'])
        self.assertTrue(fw.open_pr_pileup_pauses_builders(pileup))
        _n, bits, started = self._run_scan([pr_reworking, pr_needs_verifier], [_ready_issue(305, priority='P1')], workers=workers)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:2:2', bits)
        self.assertIn('issue_start_pr_drain=305', bits)
        self.assertEqual(started, [], bits)

    def test_linked_issue_architect_pm_rework_worker_marks_reworking(self):
        pr_fail = _verdict_fail_pr(95, age_min=25)
        pm_worker = _rework_worker(95, role='architect-pm', title='#95|architect-pm', name='fail-pm-95', pr_field=False)
        pileup_pm = fw.evaluate_open_pr_pileup(
            {REPO: [pr_fail]}, {}, NOW, workers=[pm_worker], owner_check=lambda _pr, **_kw: None,
        )
        self.assertEqual(pileup_pm['items'][0]['stage'], 'reworking')
        self.assertFalse(pileup_pm['pause_builders'])

        linked_pm = _rework_worker(95, role='architect-pm', title='#500|architect-pm', name='pm-linked', pr_field=False)
        pr_fail_linked = _verdict_fail_pr(96, age_min=25, body_extra='Closes #500\n')
        pileup_linked = fw.evaluate_open_pr_pileup(
            {REPO: [pr_fail_linked]}, {}, NOW, workers=[linked_pm], owner_check=lambda _pr, **_kw: None,
        )
        self.assertEqual(pileup_linked['items'][0]['stage'], 'reworking')
        self.assertFalse(pileup_linked['pause_builders'])

        branch_worker = {
            'dispatchId': 'ctx_b500',
            'name': 'issue-500',
            'branch': 'mingster/b500',
            'state': 'running',
            'liveness': 'live',
            'terminalState': 'active',
        }
        pileup_branch = fw.evaluate_open_pr_pileup(
            {REPO: [pr_fail_linked]}, {}, NOW, workers=[branch_worker], owner_check=lambda _pr, **_kw: None,
        )
        self.assertEqual(pileup_branch['items'][0]['stage'], 'reworking')
        self.assertFalse(pileup_branch['pause_builders'])


class OpenPrInflightWipCapTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def _run_scan(self, prs, issues, *, workers=None, cfg_kw=None, prs_by_repo=None, issues_by_repo=None, max_starts=12):
        started_cmds = []

        def fake_start(cmd):
            started_cmds.append(cmd)
            return fw.BabysitStartResult(0, '', 'ctx_new_%d' % len(started_cmds))

        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root, **(cfg_kw or {}))
            if max_starts is not None:
                cfg['issue_scan']['max_starts_per_pass'] = max_starts
            state = {'issue_scan_backlog_sweep_at': NOW}
            list_fn = (lambda r: list((issues_by_repo or {}).get(r, []))) if issues_by_repo is not None else (lambda _r: list(issues))
            pr_fn = (lambda r: list((prs_by_repo or {}).get(r, []))) if prs_by_repo is not None else (lambda _r: list(prs))
            with patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                 patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg,
                    state,
                    NOW,
                    list(workers or []),
                    list_issues=list_fn,
                    pr_fetch=pr_fn,
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 12},
                    start_worker=fake_start,
                    act=lambda _c: 0,
                    owner_check=lambda _pr, **_kw: None,
                    ship_drain_done=True,
                )
        return notices, bits, started_cmds

    def test_inflight_headroom_and_cap_config_defaults_and_overrides(self):
        self.assertEqual(fw.open_pr_inflight_headroom({}), 2)
        self.assertEqual(fw.open_pr_inflight_cap({}), 6)
        self.assertEqual(fw.open_pr_inflight_headroom({'work_order': {'open_pr_inflight_headroom': 0}}), 0)
        self.assertEqual(fw.open_pr_inflight_cap({'work_order': {'open_pr_ceiling': 4, 'open_pr_inflight_headroom': 0}}), 4)
        self.assertEqual(fw.open_pr_inflight_cap({'work_order': {'open_pr_ceiling': 4, 'open_pr_inflight_headroom': 3}}), 7)
        self.assertIsNone(fw.open_pr_inflight_cap({'work_order': {'open_pr_ceiling': 0}}))
        self.assertIsNone(fw.open_pr_inflight_headroom({'work_order': None}))
        self.assertIsNone(fw.open_pr_inflight_cap({'work_order': False}))
        # Invalid values fall back to default 2.
        self.assertEqual(fw.open_pr_inflight_headroom({'work_order': {'open_pr_inflight_headroom': -1}}), 2)
        self.assertEqual(fw.open_pr_inflight_headroom({'work_order': {'open_pr_inflight_headroom': True}}), 2)
        self.assertEqual(fw.open_pr_inflight_headroom({'work_order': {'open_pr_inflight_headroom': 'bad'}}), 2)

    def test_count_open_non_draft_prs_and_active_repo_builders(self):
        draft_pr = dict(_pr(1), isDraft=True)
        closed_pr = dict(_pr(2), state='CLOSED')
        merged_pr = dict(_pr(3), mergedAt=_iso_ago(1))
        owner_pr = _pr(4, files=['docs/intent/foo/intent.md'])
        open_pr = _pr(5)
        self.assertEqual(
            fw.count_open_non_draft_prs(REPO, [draft_pr, closed_pr, merged_pr, owner_pr, open_pr], {}),
            1,
        )
        self.assertIsNone(fw.count_open_non_draft_prs(REPO, None, {}))
        self.assertIsNone(fw.count_open_non_draft_prs(REPO, [open_pr], {}, owner_check=lambda _p, **_kw: 'error'))

        workers = [
            _builder_worker(101, repo=REPO),
            _builder_worker(102, repo='other/repo'),
            _builder_worker(103, repo=REPO, state='completed'),
            _verifier_worker(104),
            {'dispatchId': 'ctx_pm', 'title': '#0|architect-pm', 'state': 'running', 'liveness': 'live', 'terminalState': 'active'},
            _builder_worker(105),  # no repo identity
        ]
        # Multi-repo mode ignores unattributed worker #105; deduplicates #101 with in_flight_issues/extra_issue_numbers.
        self.assertEqual(
            fw.count_active_repo_builders(
                REPO, workers, single_repo=False,
                in_flight_issues={(REPO.lower(), 101), (REPO.lower(), 106)},
                extra_issue_numbers={106, 107},
            ),
            3,  # 101, 106, 107
        )
        # Single-repo mode includes unattributed live builder #105.
        self.assertEqual(
            fw.count_active_repo_builders(REPO, workers, single_repo=True),
            2,  # 101, 105
        )

    def test_open_zero_with_six_active_builders_pauses_seventh_non_p0(self):
        # Negative path (a): open=0, active_builders=6 (ceiling=4, headroom=2) pauses 7th non-P0 builder.
        workers = [_builder_worker(300 + i, repo=REPO) for i in range(6)]
        issues = [_ready_issue(401, priority='P1')]
        _notices, bits, started = self._run_scan([], issues, workers=workers)
        self.assertIn('issue_start_wip_cap=401', bits)
        self.assertNotIn('issue_start=401', bits)
        self.assertEqual(started, [], bits)

    def test_open_zero_with_five_active_builders_starts_sixth_and_pauses_seventh(self):
        workers = [_builder_worker(300 + i, repo=REPO) for i in range(5)]
        issues = [_ready_issue(401, priority='P1'), _ready_issue(402, priority='P1')]
        _notices, bits, started = self._run_scan([], issues, workers=workers)
        self.assertIn('issue_start=401', bits)
        self.assertIn('issue_start_wip_cap=402', bits)
        self.assertEqual(len(started), 1, bits)

    def test_burst_of_ten_small_issues_caps_at_ceiling_plus_headroom(self):
        # 10 ready non-P0 issues with open=0 only start 6 (ceiling=4 + headroom=2), pausing the rest.
        issues = [_ready_issue(500 + i, priority='P1') for i in range(10)]
        _notices, bits, started = self._run_scan([], issues, workers=[], max_starts=12)
        started_ids = [b for b in bits if b.startswith('issue_start=')]
        paused_ids = [b for b in bits if b.startswith('issue_start_wip_cap=')]
        self.assertEqual(len(started), 6, bits)
        self.assertEqual(len(started_ids), 6, bits)
        self.assertEqual(len(paused_ids), 4, bits)

    def test_p0_and_main_red_bypass_inflight_wip_cap(self):
        # Negative path (b): P0 and main red: start even when at/above cap and queued after paused non-P0.
        workers = [_builder_worker(300 + i, repo=REPO) for i in range(6)]
        p1_issue = _ready_issue(601, priority='P1', title='feat: regular work', files=['src/reg.py'])
        p0_issue = _ready_issue(602, priority='P0', title='fix: urgent outage', files=['src/p0.py'])
        main_red_p1 = _ready_issue(603, priority='P1', title='main red: 999999', files=['src/ci.py'])
        _notices, bits, started = self._run_scan([], [p1_issue, p0_issue, main_red_p1], workers=workers)
        self.assertIn('issue_start_wip_cap=601', bits)
        self.assertIn('issue_start=602', bits)
        self.assertIn('issue_start=603', bits)
        self.assertEqual(len(started), 2, bits)

    def test_verifiers_do_not_count_toward_active_builders_and_headroom_zero_caps_at_ceiling(self):
        # 6 live verifiers should not block non-P0 builders.
        verifiers = [_verifier_worker(700 + i) for i in range(6)]
        issues = [_ready_issue(710, priority='P1')]
        _n1, bits1, started1 = self._run_scan([], issues, workers=verifiers)
        self.assertIn('issue_start=710', bits1)
        self.assertEqual(len(started1), 1, bits1)

        # headroom=0 with ceiling=4 caps open + active_builders at 4.
        six_issues = [_ready_issue(720 + i, priority='P1') for i in range(6)]
        _n2, bits2, started2 = self._run_scan(
            [], six_issues, workers=[], cfg_kw={'open_pr_ceiling': 4, 'open_pr_inflight_headroom': 0}, max_starts=10,
        )
        self.assertEqual(len(started2), 4, bits2)
        self.assertEqual(sum(1 for b in bits2 if b.startswith('issue_start_wip_cap=')), 2, bits2)

    def test_inflight_wip_cap_is_per_repo_and_disabled_when_ceiling_zero(self):
        other = 'o/other'
        workers = [_builder_worker(800 + i, repo=REPO) for i in range(6)]
        _n1, bits1, started1 = self._run_scan(
            [], [],
            workers=workers,
            cfg_kw={'repos': [REPO, other]},
            prs_by_repo={REPO: [], other: []},
            issues_by_repo={REPO: [_ready_issue(810, priority='P1')], other: [_ready_issue(811, priority='P1')]},
        )
        self.assertIn('issue_start_wip_cap=810', bits1)
        self.assertIn('issue_start=811', bits1)
        self.assertEqual(len(started1), 1, bits1)

        # open_pr_ceiling=0 disables the in-flight WIP cap.
        _n2, bits2, started2 = self._run_scan(
            [], [_ready_issue(820, priority='P1')],
            workers=workers,
            cfg_kw={'open_pr_ceiling': 0},
        )
        self.assertIn('issue_start=820', bits2)
        self.assertEqual(len(started2), 1, bits2)

    def test_real_orca_worker_projection_role_worker_counts_by_task_title(self):
        def orca_row(num, role):
            return {
                '_repo': REPO,
                '_task_title': '#%d|%s' % (num, role),
                'dispatchStatus': 'dispatched',
                'terminalState': 'active',
                'projection': {
                    'role': 'worker',
                    'outcome': 'in_progress',
                    'liveness': {'verdict': 'live'},
                },
            }

        builders = [orca_row(n, 'fullstack-dev') for n in range(1, 7)]
        verifiers = [orca_row(n, 'qa-sdet') for n in range(1, 7)]
        self.assertEqual(fw.count_active_repo_builders(REPO, builders, {}, single_repo=True), 6)
        self.assertEqual(fw.count_active_repo_builders(REPO, verifiers, {}, single_repo=True), 0)

        # Negative path: open=0, ceiling=4, headroom=2 with 6 real-shaped live builders holds 7th non-P0 issue.
        _notices, bits, started = self._run_scan(
            [], [_ready_issue(901, priority='P1')],
            workers=builders,
            cfg_kw={'open_pr_ceiling': 4, 'open_pr_inflight_headroom': 2},
        )
        self.assertIn('issue_start_wip_cap=901', bits)
        self.assertNotIn('issue_start=901', bits)
        self.assertEqual(started, [], bits)


if __name__ == '__main__':
    unittest.main()
