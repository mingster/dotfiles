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


def _scan_config(root, *, open_pr_ceiling=4, open_pr_age_sla_min=15):
    return {
        'runs': [{'id': 'run_1', 'terminal': 'term_1'}],
        'host_caps': {'local': 6},
        'work_order': {
            'ready_floor': 0,
            'min_active': 2,
            'target_workers': 6,
            'open_pr_ceiling': open_pr_ceiling,
            'open_pr_age_sla_min': open_pr_age_sla_min,
        },
        'issue_scan': {
            'enabled': True,
            'run': 'run_1',
            'from_terminal': 'term_1',
            'repos': [REPO],
            'pr_repos': [REPO],
            'repo_roots': {REPO: str(root)},
        },
        'babysit': {'repos': [REPO], 'repo_roots': {REPO: str(root)}},
    }


class OpenPrPileupBuilderPauseTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def _run_scan(self, prs, issues, *, workers=None, cfg_kw=None):
        started_cmds = []

        def fake_start(cmd):
            started_cmds.append(cmd)
            return fw.BabysitStartResult(0, '', 'ctx_new_%d' % len(started_cmds))

        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root, **(cfg_kw or {}))
            state = {'issue_scan_backlog_sweep_at': NOW}
            with patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                 patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg,
                    state,
                    NOW,
                    list(workers or []),
                    list_issues=lambda _r: list(issues),
                    pr_fetch=lambda _r: list(prs),
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 6},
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


if __name__ == '__main__':
    unittest.main()
