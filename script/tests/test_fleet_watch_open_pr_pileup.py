#!/usr/bin/env python3
"""Unit tests for #3478: P0 and active-verifying exemptions in open_pr_pileup builder-pause checks."""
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

FW_SPEC = importlib.util.spec_from_file_location('fleet_watch_3478_pileup', SCRIPT_DIR / 'fleet-watch.py')
fw = importlib.util.module_from_spec(FW_SPEC)
FW_SPEC.loader.exec_module(fw)

REPO = 'o/r'
HEAD = 'b' * 40
NOW = 1_767_225_600.0


def _iso_ago(minutes):
    dt = datetime.datetime.fromtimestamp(NOW - minutes * 60, datetime.timezone.utc)
    return dt.strftime('%Y-%m-%dT%H:%M:%SZ')


def _green_rollup():
    return [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}]


def _pending_rollup():
    return [{'name': 'head-checks', 'status': 'IN_PROGRESS', 'conclusion': '', 'isRequired': True}]


def _pr(number, *, age_min=25, comments=None, rollup=None, files=None):
    pr_files = [{'path': p} if isinstance(p, str) else p for p in (files or ['src/pr_%d.py' % number])]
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


def _ready_issue(number, priority='P1', files=None):
    paths = files or ['src/task_%d.py' % number]
    allowed = '\n'.join('- %s' % p for p in paths)
    return {
        'number': number,
        'title': 'fix: task %d' % number,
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


def _started_issue_numbers(started_cmds):
    nums = []
    for cmd in started_cmds:
        if '--title' in cmd:
            title = cmd[cmd.index('--title') + 1]
            if title.startswith('#') and '|' in title:
                nums.append(int(title[1:].split('|', 1)[0]))
    return nums


class OpenPrPileupBuilderPauseTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def _run_scan(self, prs, issues, *, workers=None, open_pr_ceiling=4):
        started_cmds = []

        def fake_start(cmd):
            started_cmds.append(cmd)
            return fw.BabysitStartResult(0, '', 'ctx_new_%d' % len(started_cmds))

        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root, open_pr_ceiling=open_pr_ceiling)
            state = {'issue_scan_backlog_sweep_at': NOW}
            with patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                 patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg, state, NOW, list(workers or ()),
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

    def test_overdue_verifying_prs_below_ceiling_do_not_pause_builders(self):
        # 2 open PRs (< ceiling 4): PR #42 is 30m old and actively verifying; PR #43 is fresh (5m).
        prs = [
            _pr(42, age_min=30, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(25)},
            ]),
            _pr(43, age_min=5, rollup=_pending_rollup()),
        ]
        issues = [_ready_issue(101, priority='P1')]
        notices, bits, started = self._run_scan(prs, issues, workers=[_verifier_worker(42)])
        # Pileup visibility remains reported, while builder-pause backpressure does NOT fire.
        self.assertIn('open_pr_pileup=2:1', bits)
        self.assertFalse(any(b.startswith('pr_drain_backpressure=') for b in bits), bits)
        self.assertEqual(_started_issue_numbers(started), [101], (notices, bits))

    def test_negative_at_or_above_ceiling_non_p0_builders_still_pause(self):
        # Case A: open == ceiling (4) with 1 overdue PR even though that PR is actively verifying.
        prs_at_ceiling = [
            _pr(42, age_min=30, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(25)},
            ]),
            _pr(43, age_min=5, rollup=_pending_rollup()),
            _pr(44, age_min=5, rollup=_pending_rollup()),
            _pr(45, age_min=5, rollup=_pending_rollup()),
        ]
        issues = [_ready_issue(101, priority='P1')]
        _n1, bits1, started1 = self._run_scan(prs_at_ceiling, issues, workers=[_verifier_worker(42)])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:4:1', bits1)
        self.assertIn('issue_start_pr_drain=101', bits1)
        self.assertEqual(started1, [], bits1)

        # Case B: open > ceiling (5 fresh PRs).
        prs_over = [_pr(n, age_min=5, rollup=_pending_rollup()) for n in range(50, 55)]
        _n2, bits2, started2 = self._run_scan(prs_over, issues)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:5:0', bits2)
        self.assertIn('issue_start_pr_drain=101', bits2)
        self.assertEqual(started2, [], bits2)

    def test_negative_overdue_stuck_stages_below_ceiling_still_pause_non_p0_builders(self):
        cases = (
            (
                'needs-rework',
                _pr(61, age_min=25, comments=[
                    {'body': 'Review: FAIL head=%s model=claude\nbug' % HEAD, 'createdAt': _iso_ago(20)},
                ]),
                [],
            ),
            (
                'pass-notes-refused',
                _pr(62, age_min=25, comments=[
                    {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(22)},
                    {'body': 'Verdict: PASS+NOTES head=%s verifier=qa author=dev\n## Notes\n- fix edge case' % HEAD,
                     'createdAt': _iso_ago(20)},
                ]),
                [],
            ),
            (
                'needs-ship',
                _pr(63, age_min=25, comments=[
                    {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(22)},
                    {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % HEAD, 'createdAt': _iso_ago(20)},
                ]),
                [],
            ),
            (
                'needs-verifier',
                _pr(64, age_min=25, comments=[
                    {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(20)},
                ]),
                [],
            ),
            (
                'needs-secops',
                _pr(65, age_min=25, files=['web/src/actions/stripe/charge.ts'], comments=[
                    {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(20)},
                ]),
                [],
            ),
            (
                'checks-pending',
                _pr(66, age_min=25, rollup=_pending_rollup()),
                [],
            ),
        )
        for stage_name, stuck_pr, workers in cases:
            with self.subTest(stage=stage_name):
                self.assertEqual(fw.classify_open_pr_pileup_stage(REPO, stuck_pr, workers=workers), stage_name)
                issues = [_ready_issue(101, priority='P1')]
                _notices, bits, started = self._run_scan([stuck_pr], issues, workers=workers)
                self.assertIn('pr_drain_backpressure=open_pr_pileup:1:1', bits)
                self.assertIn('issue_start_pr_drain=101', bits)
                self.assertEqual(started, [], bits)

    def test_mixed_overdue_verifying_and_stuck_below_ceiling_pauses_non_p0(self):
        prs = [
            _pr(71, age_min=30, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(25)},
            ]),
            _pr(72, age_min=20, comments=[
                {'body': 'Review: FAIL head=%s model=claude\nfix' % HEAD, 'createdAt': _iso_ago(18)},
            ]),
        ]
        issues = [_ready_issue(101, priority='P1')]
        _notices, bits, started = self._run_scan(prs, issues, workers=[_verifier_worker(71)])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:2:2', bits)
        self.assertEqual(started, [], bits)

    def test_p0_bypasses_drain_pause_even_when_open_at_or_above_ceiling(self):
        # 5 open PRs (>= ceiling 4) + an overdue needs-rework PR: P0 starts while P1 stays paused.
        prs = [
            _pr(81, age_min=25, comments=[
                {'body': 'Review: FAIL head=%s model=claude\nmain red' % HEAD, 'createdAt': _iso_ago(20)},
            ]),
            _pr(82, age_min=5, rollup=_pending_rollup()),
            _pr(83, age_min=5, rollup=_pending_rollup()),
            _pr(84, age_min=5, rollup=_pending_rollup()),
            _pr(85, age_min=5, rollup=_pending_rollup()),
        ]
        issues = [_ready_issue(200, priority='P0'), _ready_issue(201, priority='P1')]
        notices, bits, started = self._run_scan(prs, issues)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:5:1', bits)
        self.assertEqual(_started_issue_numbers(started), [200], (notices, bits))
        self.assertIn('issue_start_pr_drain=201', bits)
        self.assertNotIn('issue_start_pr_drain=200', bits)

    def test_p0_bypasses_drain_pause_at_exact_ceiling_with_overdue_pr(self):
        # open == ceiling (4) with 1 overdue PR: P0 still starts while P1 pauses.
        prs = [
            _pr(91, age_min=30, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(25)},
            ]),
            _pr(92, age_min=5, rollup=_pending_rollup()),
            _pr(93, age_min=5, rollup=_pending_rollup()),
            _pr(94, age_min=5, rollup=_pending_rollup()),
        ]
        issues = [_ready_issue(300, priority='P0'), _ready_issue(301, priority='P1')]
        notices, bits, started = self._run_scan(prs, issues, workers=[_verifier_worker(91)])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:4:1', bits)
        self.assertEqual(_started_issue_numbers(started), [300], (notices, bits))
        self.assertIn('issue_start_pr_drain=301', bits)


if __name__ == '__main__':
    unittest.main()
