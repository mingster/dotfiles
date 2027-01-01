"""Unit tests for #3459: Open-PR Ceiling (<=4), 15m close SLA, open_pr_pileup signal, and drain-first mode."""
import datetime
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
REPO_ROOT = SCRIPT_DIR.parent
sys.path.insert(0, str(TESTS_DIR))
import fleet_watch_test_env  # noqa: E402, F401

spec = importlib.util.spec_from_file_location('fleet_watch_open_pr_ceiling', SCRIPT_DIR / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'o/r'
HEAD = 'a' * 40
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
    is_draft=False,
    files=None,
    comments=None,
    rollup=None,
    mergeable='MERGEABLE',
    merge_state='CLEAN',
    head=HEAD,
    state='OPEN',
    body=None,
    labels=None,
):
    pr_files = [{'path': p} if isinstance(p, str) else p for p in (files if files is not None else ['src/app_%d.py' % number])]
    pr_labels = [
        {'name': l} if isinstance(l, str) else l
        for l in (labels if labels is not None else [])
    ]
    return {
        'number': number,
        'state': state,
        'isDraft': is_draft,
        'headRefOid': head,
        'headRefName': 'mingster/issue-%d' % number,
        'mergeable': mergeable,
        'mergeStateStatus': merge_state,
        'createdAt': _iso_ago(age_min) if age_min is not None else '',
        'body': body if body is not None else (
            'Closes #%d\nBuilder: agent=claude model=opus\n## Verification\nexit 0\n' % number
        ),
        'files': pr_files,
        'labels': pr_labels,
        'comments': list(comments if comments is not None else []),
        'statusCheckRollup': list(rollup if rollup is not None else _green_rollup()),
    }


def _ready_issue(number, files=None):
    paths = files or ['src/new_%d.py' % number]
    allowed = '\n'.join('- %s' % p for p in paths)
    return {
        'number': number,
        'title': 'feat: task %d' % number,
        'body': (
            'Grill approved: owner 2027-01-01\n\n'
            '## Acceptance\n- [ ] done\n\n'
            '## Out of scope\n- none\n\n'
            '## Verify\n- bash script/checks-local.sh\n\n'
            '## Allowed files\n%s\n' % allowed
        ),
        'comments': [],
        'labels': [{'name': 'ready-for-agent'}, {'name': 'P1'}],
        'createdAt': _iso_ago(60),
        'updatedAt': _iso_ago(60),
    }


def _scan_config(root, *, open_pr_ceiling=None, open_pr_age_sla_min=None):
    work_order = {'ready_floor': 0, 'min_active': 2, 'target_workers': 6}
    if open_pr_ceiling is not None:
        work_order['open_pr_ceiling'] = open_pr_ceiling
    if open_pr_age_sla_min is not None:
        work_order['open_pr_age_sla_min'] = open_pr_age_sla_min
    return {
        'runs': [{'id': 'run_1', 'terminal': 'term_1'}],
        'host_caps': {'local': 6},
        'work_order': work_order,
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


class OpenPrCeilingHelperTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_config_defaults_and_overrides(self):
        self.assertEqual(fw.open_pr_ceiling({}), 4)
        self.assertEqual(fw.open_pr_age_sla_min({}), 15)
        self.assertEqual(fw.open_pr_ceiling({'work_order': {'open_pr_ceiling': 6}}), 6)
        self.assertEqual(fw.open_pr_age_sla_min({'work_order': {'open_pr_age_sla_min': 20}}), 20)
        self.assertEqual(fw.open_pr_ceiling({'work_order': {'open_pr_ceiling': 0}}), 0)
        self.assertIsNone(fw.open_pr_ceiling({'work_order': None}))
        self.assertIsNone(fw.open_pr_age_sla_min({'work_order': False}))
        # Invalid values fall back to safe defaults.
        self.assertEqual(fw.open_pr_ceiling({'work_order': {'open_pr_ceiling': -1}}), 4)
        self.assertEqual(fw.open_pr_age_sla_min({'work_order': {'open_pr_age_sla_min': True}}), 15)

    def test_four_fresh_prs_emit_no_pileup(self):
        prs = [
            _pr(n, age_min=10, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(8)},
            ])
            for n in range(1, 5)
        ]
        res = fw.evaluate_open_pr_pileup({REPO: prs}, {}, NOW, owner_check=lambda _pr, **_kw: None)
        self.assertIsNotNone(res)
        self.assertFalse(res['breached'])
        self.assertEqual(res['open_count'], 4)
        self.assertEqual(res['overdue_count'], 0)
        self.assertIsNone(fw.format_open_pr_pileup_line(res))

    def test_five_fresh_prs_breach_ceiling_and_list_all_stage_tags(self):
        prs = [
            # 1: needs-ship (Review PASS + Verdict PASS + green checks)
            _pr(1, age_min=10, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(9)},
                {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % HEAD, 'createdAt': _iso_ago(8)},
            ]),
            # 2: needs-verifier (Review PASS + green checks, no verifier worker)
            _pr(2, age_min=9, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(8)},
            ]),
            # 3: needs-secops (money path + Review PASS, no secops verdict)
            _pr(3, age_min=8, files=['web/src/actions/stripe/charge.ts'], comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(7)},
            ]),
            # 4: pass-notes-refused (Verdict PASS+NOTES with unaddressed note)
            _pr(4, age_min=7, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(6)},
                {'body': 'Verdict: PASS+NOTES head=%s verifier=qa author=dev\n## Notes\n- check edge case' % HEAD, 'createdAt': _iso_ago(5)},
            ]),
            # 5: needs-rework (Review FAIL)
            _pr(5, age_min=6, comments=[
                {'body': 'Review: FAIL head=%s model=claude\nbug found' % HEAD, 'createdAt': _iso_ago(5)},
            ]),
            # 6: checks-pending (rollup IN_PROGRESS)
            _pr(6, age_min=5, rollup=_pending_rollup()),
            # 7: verifying (Review PASS + live verifier worker)
            _pr(7, age_min=4, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(3)},
            ]),
        ]
        workers = [{
            'dispatchId': 'ctx_v7',
            'title': '#7|qa-sdet',
            'state': 'running',
            'liveness': 'live',
            'terminalState': 'active',
        }]
        line = fw.open_pr_pileup_line(
            {}, {REPO: prs}, NOW, workers=workers, owner_check=lambda _pr, **_kw: None,
        )
        self.assertIsNotNone(line)
        self.assertIn('open_pr_pileup: open=7 ceiling=4 overdue_15m=0', line)
        self.assertIn('o/r#1 10m needs-ship', line)
        self.assertIn('o/r#2 9m needs-verifier', line)
        self.assertIn('o/r#3 8m needs-secops', line)
        self.assertIn('o/r#4 7m pass-notes-refused', line)
        self.assertIn('o/r#5 6m needs-rework', line)
        self.assertIn('o/r#6 5m checks-pending', line)
        self.assertIn('o/r#7 4m verifying', line)
        self.assertIn('drain open PRs before starting new builders (elon-dispatch.md, Open-PR ceiling)', line)

    def test_single_pr_at_15m_breaches_sla(self):
        pr_old = _pr(42, age_min=15, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(10)},
        ])
        res = fw.evaluate_open_pr_pileup({REPO: [pr_old]}, {}, NOW, owner_check=lambda _pr, **_kw: None)
        self.assertTrue(res['breached'])
        self.assertFalse(res['ceiling_breached'])
        self.assertTrue(res['sla_breached'])
        self.assertEqual(res['open_count'], 1)
        self.assertEqual(res['overdue_count'], 1)
        line = fw.format_open_pr_pileup_line(res)
        self.assertIn('open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/r#42 15m needs-verifier)', line)

    def test_pass_notes_addressed_resolves_to_needs_ship_and_coverage_does_not_refuse(self):
        pr_addressed = _pr(10, age_min=20, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            {'body': 'Verdict: PASS+NOTES head=%s verifier=qa author=dev\n## Notes\n- minor edge case' % HEAD, 'createdAt': _iso_ago(16)},
            {'body': 'verified safe: checked minor edge case in unit tests', 'createdAt': _iso_ago(12)},
        ])
        pr_coverage_only = _pr(11, age_min=20, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            {'body': 'Verdict: PASS+NOTES head=%s verifier=qa author=dev\n## Coverage\n- ran unit tests' % HEAD, 'createdAt': _iso_ago(16)},
        ])
        pr_partial = _pr(12, age_min=20, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            {'body': 'Verdict: PASS+NOTES head=%s verifier=qa author=dev\n## Notes\n- note one\n- note two' % HEAD, 'createdAt': _iso_ago(16)},
            {'body': 'verified safe: note one checked', 'createdAt': _iso_ago(12)},
        ])
        self.assertEqual(fw.classify_open_pr_pileup_stage(REPO, pr_addressed), 'needs-ship')
        self.assertEqual(fw.classify_open_pr_pileup_stage(REPO, pr_coverage_only), 'needs-ship')
        self.assertEqual(fw.classify_open_pr_pileup_stage(REPO, pr_partial), 'pass-notes-refused')

    def test_draft_and_owner_only_prs_excluded_from_count_and_sla(self):
        prs = [
            # 3 normal fresh PRs (<15m)
            _pr(1, age_min=5),
            _pr(2, age_min=6),
            _pr(3, age_min=7),
            # 3 old Draft PRs (>=60m) -> excluded
            _pr(10, age_min=60, is_draft=True),
            _pr(11, age_min=90, is_draft=True),
            _pr(12, age_min=120, is_draft=True),
            # 3 old owner-gated PRs (docs/intent/*, protected hooks, bin/owner-approve.sh) -> excluded
            _pr(20, age_min=60, files=['docs/intent/new-feature/intent.md']),
            _pr(21, age_min=90, files=['.claude/hooks/guard.sh']),
            _pr(22, age_min=120, files=['templates/agent-team/.claude/hooks/rule-checks.py']),
            _pr(23, age_min=150, files=['bin/owner-approve.sh']),
        ]
        res = fw.evaluate_open_pr_pileup({REPO: prs}, {}, NOW)
        self.assertIsNotNone(res)
        self.assertFalse(res['breached'])
        self.assertEqual(res['open_count'], 3)
        self.assertEqual(res['overdue_count'], 0)
        self.assertIsNone(fw.format_open_pr_pileup_line(res))

    def test_unreadable_pr_list_or_owner_check_fails_safe(self):
        # None PR list for any repo -> None (never false pileup)
        self.assertIsNone(fw.evaluate_open_pr_pileup({REPO: None}, {}, NOW))
        self.assertIsNone(fw.evaluate_open_pr_pileup({REPO: [_pr(1, age_min=60)], 'o/other': None}, {}, NOW))
        self.assertIsNone(fw.open_pr_pileup_line({}, {REPO: None}, NOW))
        # Owner check error -> None (never false pileup)
        self.assertIsNone(fw.evaluate_open_pr_pileup(
            {REPO: [_pr(1, age_min=60)]}, {}, NOW, owner_check=lambda _pr, **_kw: 'error',
        ))

    def test_unreadable_money_paths_pattern_fails_closed_as_needs_secops(self):
        pr_ready = _pr(30, age_min=20, comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % HEAD, 'createdAt': _iso_ago(16)},
        ])
        with patch.object(fw, 'secops_money_path_hit', return_value=None):
            self.assertEqual(fw.classify_open_pr_pileup_stage(REPO, pr_ready), 'needs-secops')

    def test_root_claude_hooks_path_is_excluded_without_spawning_shell(self):
        pr_hook = _pr(31, age_min=45, files=['.claude/hooks/guard.sh'])
        with patch.object(fw, 'pr_owner_only_reason', side_effect=AssertionError('should short-circuit')):
            self.assertTrue(fw._is_open_pr_owner_gated(pr_hook))

    def test_needs_redesign_and_needs_elon_prs_excluded_from_pileup_and_wip_count(self):
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nredesign' % HEAD, 'createdAt': _iso_ago(30)}]
        prs = [
            _pr(1, age_min=5),
            _pr(2, age_min=6),
            _pr(3, age_min=7),
            _pr(4, age_min=8),
            _pr(50, age_min=60, labels=['needs-redesign'], comments=fail_comment),
            _pr(51, age_min=90, labels=['needs-elon'], comments=fail_comment),
        ]
        res = fw.evaluate_open_pr_pileup({REPO: prs}, {}, NOW, owner_check=lambda _pr, **_kw: None)
        self.assertIsNotNone(res)
        self.assertFalse(res['breached'])
        self.assertEqual(res['open_count'], 4)
        self.assertEqual(res['overdue_count'], 0)
        self.assertIsNone(fw.format_open_pr_pileup_line(res))
        self.assertEqual(
            fw.count_open_non_draft_prs(REPO, prs, {}, owner_check=lambda _pr, **_kw: None),
            4,
        )

    def test_configured_hold_label_names_excluded_from_pileup_and_wip_count(self):
        cfg = {
            'worker_stall': {
                'needs_redesign_label': 'hold-redesign',
                'needs_elon_label': 'hold-elon',
            },
        }
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nredesign' % HEAD, 'createdAt': _iso_ago(20)}]
        prs_custom = [
            _pr(50, age_min=45, labels=['hold-redesign'], comments=fail_comment),
            _pr(51, age_min=50, labels=['hold-elon'], comments=fail_comment),
        ]
        res = fw.evaluate_open_pr_pileup({REPO: prs_custom}, cfg, NOW, owner_check=lambda _pr, **_kw: None)
        self.assertIsNotNone(res)
        self.assertFalse(res['breached'])
        self.assertEqual(res['open_count'], 0)
        self.assertEqual(res['overdue_count'], 0)
        self.assertEqual(
            fw.count_open_non_draft_prs(REPO, prs_custom, cfg, owner_check=lambda _pr, **_kw: None),
            0,
        )
        # Default label name is not excluded when overridden to a custom name.
        prs_default_name = [_pr(52, age_min=45, labels=['needs-redesign'], comments=fail_comment)]
        res_default = fw.evaluate_open_pr_pileup(
            {REPO: prs_default_name}, cfg, NOW, owner_check=lambda _pr, **_kw: None,
        )
        self.assertTrue(res_default['breached'])
        self.assertEqual(res_default['open_count'], 1)
        self.assertEqual(res_default['overdue_count'], 1)

    def test_elon_tick_excludes_needs_redesign_and_needs_elon_prs(self):
        et_spec = importlib.util.spec_from_file_location('elon_tick_pileup_test', SCRIPT_DIR / 'elon-tick.py')
        et = importlib.util.module_from_spec(et_spec)
        et_spec.loader.exec_module(et)
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nredesign' % HEAD, 'createdAt': _iso_ago(25)}]
        snap = {
            'config': {'issue_scan': {'repos': [REPO], 'pr_repos': [REPO]}},
            'now': NOW,
            'repos': {
                REPO: {
                    'prs': [
                        _pr(60, age_min=40, labels=['needs-redesign'], comments=fail_comment),
                        _pr(61, age_min=45, labels=['needs-elon'], comments=fail_comment),
                    ],
                    'issues': [],
                },
            },
            'workers': [],
            'tasks': {},
            'state': {},
        }
        self.assertEqual(et.check_open_pr_pileup(snap), [])
        snap['repos'][REPO]['prs'].append(_pr(62, age_min=30, comments=fail_comment))
        lines = et.check_open_pr_pileup(snap)
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('[W3] open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/r#62 30m needs-rework)', lines[0])
        self.assertNotIn('#60', lines[0])
        self.assertNotIn('#61', lines[0])


class IssueScanOpenPrCeilingIntegrationTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def _run_scan(
        self, prs, issues, *, cfg_kw=None, owner_check=None, workers=None, open_issues=None,
        fetch_issue=None, now=None, worker_stall=None,
    ):
        started_cmds = []
        pass_now = NOW if now is None else now

        def fake_start(cmd):
            started_cmds.append(cmd)
            return fw.BabysitStartResult(0, '', 'ctx_new_%d' % len(started_cmds))

        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root, **(cfg_kw or {}))
            if worker_stall is not None:
                cfg['worker_stall'] = dict(worker_stall)
            state = {'issue_scan_backlog_sweep_at': pass_now}
            with patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                 patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg,
                    state,
                    pass_now,
                    workers or [],
                    list_issues=lambda _r: list(issues),
                    list_open=(lambda _r: list(open_issues)) if open_issues is not None else None,
                    fetch_issue=fetch_issue,
                    pr_fetch=(lambda _r: None) if prs is None else (lambda _r: list(prs)),
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 6},
                    start_worker=fake_start,
                    act=lambda _c: 0,
                    owner_check=owner_check,
                    ship_drain_done=True,
                )
        return notices, bits, started_cmds

    def test_four_fresh_prs_allow_new_builder_starts(self):
        # 4 fresh PRs (at ceiling=4, <15m, checks-pending so awaiting_close=0) emit no open_pr_pileup and allow new starts.
        prs = [
            _pr(n, age_min=5, rollup=_pending_rollup())
            for n in range(1, 5)
        ]
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(prs, issues, owner_check=lambda _pr, **_kw: None)
        self.assertFalse(any('open_pr_pileup:' in str(n) for n in notices), notices)
        self.assertFalse(any(b.startswith('open_pr_pileup=') for b in bits), bits)
        self.assertEqual(len(started), 1, (notices, bits))

    def test_five_open_prs_emit_pileup_and_pause_new_builders(self):
        prs = [
            _pr(n, age_min=5, rollup=_pending_rollup())
            for n in range(1, 6)
        ]
        issues = [_ready_issue(101), _ready_issue(102)]
        notices, bits, started = self._run_scan(prs, issues, owner_check=lambda _pr, **_kw: None)
        self.assertTrue(any('open_pr_pileup: open=5 ceiling=4 overdue_15m=0' in str(n) for n in notices), notices)
        self.assertIn('open_pr_pileup=5:0', bits)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:5:0', bits)
        self.assertIn('issue_start_pr_drain=101', bits)
        self.assertIn('issue_start_pr_drain=102', bits)
        self.assertEqual(started, [], (notices, bits))

    def test_one_overdue_15m_pr_emits_pileup_and_pauses_new_builders(self):
        prs = [
            _pr(42, age_min=18, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(15)},
            ]),
        ]
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(prs, issues, owner_check=lambda _pr, **_kw: None)
        self.assertTrue(any('open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/r#42 18m needs-verifier)' in str(n) for n in notices), notices)
        self.assertIn('open_pr_pileup=1:1', bits)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:1:1', bits)
        self.assertIn('issue_start_pr_drain=101', bits)
        self.assertEqual(started, [], (notices, bits))

    def test_draft_and_owner_only_prs_do_not_pause_new_builders(self):
        prs = [
            _pr(1, age_min=5, rollup=_pending_rollup()),
            _pr(10, age_min=45, is_draft=True, rollup=_pending_rollup()),
            _pr(11, age_min=45, files=['docs/intent/foo/intent.md'], rollup=_pending_rollup()),
            _pr(12, age_min=45, files=['.claude/hooks/guard.sh'], rollup=_pending_rollup()),
        ]
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(prs, issues)
        self.assertFalse(any('open_pr_pileup:' in str(n) for n in notices), notices)
        self.assertFalse(any(b.startswith('open_pr_pileup=') for b in bits), bits)
        self.assertEqual(len(started), 1, (notices, bits))

    def test_unreadable_pr_list_emits_no_false_pileup_and_preserves_safety_gates(self):
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(None, issues, owner_check=lambda _pr, **_kw: None)
        self.assertEqual(started, [], (notices, bits))
        self.assertIn('issue_start_skipped=101:pr_list', bits)
        self.assertFalse(any('open_pr_pileup:' in str(n) for n in notices), notices)
        self.assertFalse(any(b.startswith('open_pr_pileup=') for b in bits), bits)

    def test_open_pr_pileup_never_bypasses_owner_only_or_unverified_ship_gates(self):
        # An overdue owner-only PR with Verdict PASS and an overdue unverified PR must never be auto-shipped.
        prs = [
            _pr(20, age_min=30, files=['.claude/hooks/guard.sh'], comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(25)},
                {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % HEAD, 'createdAt': _iso_ago(20)},
            ]),
            _pr(21, age_min=30, comments=[
                {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(25)},
            ]),
        ]
        started = []
        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root)
            state = {'issue_scan_backlog_sweep_at': NOW}
            notices, bits = fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: [],
                pr_fetch=lambda _r: list(prs),
                gate_check=lambda _c: True,
                admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 6},
                start_worker=lambda cmd: (started.append(cmd), 0)[1],
                ship_drain_done=False,
            )
        self.assertTrue(any('open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/r#21 30m needs-verifier)' in str(n) for n in notices), notices)
        self.assertEqual(started, [], (notices, bits))

    def test_issue_scan_classifies_small_lane_ready_and_linked_secops_required_accurately(self):
        # 1) size:S PR with green checks + cold Review PASS (no QA verdict) -> needs-ship (not needs-verifier).
        pr_small = _pr(70, age_min=20, files=['src/helper.py'], comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
        ])
        # 2) non-money-path PR whose linked issue says "Secops: required", with QA Verdict PASS but no secops verdict -> needs-secops.
        pr_secops = _pr(71, age_min=20, files=['src/normal.py'], comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(18)},
            {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % HEAD, 'createdAt': _iso_ago(16)},
        ])
        open_issues = [
            {'number': 70, 'title': 'small fix', 'body': '## Acceptance\n- [ ] ok', 'labels': [{'name': 'size:S'}]},
            {'number': 71, 'title': 'secops task', 'body': 'Secops: required\n## Acceptance\n- [ ] ok', 'labels': [{'name': 'size:M'}]},
        ]
        notices, bits, _started = self._run_scan(
            [pr_small, pr_secops], [], open_issues=open_issues, owner_check=lambda _pr, **_kw: None,
        )
        pileup_lines = [str(n) for n in notices if 'open_pr_pileup:' in str(n)]
        self.assertEqual(len(pileup_lines), 1, notices)
        self.assertIn('o/r#70 20m needs-ship', pileup_lines[0])
        self.assertIn('o/r#71 20m needs-secops', pileup_lines[0])
        self.assertIn('open_pr_pileup=2:2', bits)

    def test_one_overdue_needs_redesign_pr_does_not_fire_pileup_and_starts_new_builders(self):
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nredesign' % HEAD, 'createdAt': _iso_ago(25)}]
        prs = [_pr(80, age_min=30, labels=['needs-redesign'], comments=fail_comment)]
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(prs, issues, owner_check=lambda _pr, **_kw: None)
        self.assertFalse(any('open_pr_pileup:' in str(n) for n in notices), notices)
        self.assertFalse(any(b.startswith('open_pr_pileup=') for b in bits), bits)
        self.assertFalse(any(b.startswith('pr_drain_backpressure=') for b in bits), bits)
        self.assertIn('issue_start=101', bits)
        self.assertEqual(len(started), 1, (notices, bits))

    def test_overdue_unlabeled_needs_rework_pr_still_pauses_builders_beside_labeled_pr(self):
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nbug' % HEAD, 'createdAt': _iso_ago(25)}]
        prs = [
            _pr(81, age_min=35, labels=['needs-redesign'], comments=fail_comment),
            _pr(82, age_min=30, labels=[], comments=fail_comment),
        ]
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(prs, issues, owner_check=lambda _pr, **_kw: None)
        pileup_lines = [str(n) for n in notices if 'open_pr_pileup:' in str(n)]
        self.assertEqual(len(pileup_lines), 1, notices)
        self.assertIn('open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/r#82 30m needs-rework)', pileup_lines[0])
        self.assertNotIn('#81', pileup_lines[0])
        self.assertIn('open_pr_pileup=1:1', bits)
        self.assertIn('pr_drain_backpressure=open_pr_pileup:1:1', bits)
        self.assertIn('issue_start_pr_drain=101', bits)
        self.assertEqual(started, [], (notices, bits))

    def test_removing_hold_label_recounts_pr_with_original_age_on_next_pass(self):
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nredesign' % HEAD, 'createdAt': _iso_ago(20)}]
        pr_labeled = _pr(83, age_min=25, labels=['needs-redesign'], comments=fail_comment)
        notices_1, bits_1, started_1 = self._run_scan(
            [pr_labeled], [_ready_issue(101)], owner_check=lambda _pr, **_kw: None, now=NOW,
        )
        self.assertFalse(any('open_pr_pileup:' in str(n) for n in notices_1), notices_1)
        self.assertEqual(len(started_1), 1, (notices_1, bits_1))

        # Five minutes later the label is removed; the PR counts again with its original age (25 + 5 = 30m).
        pr_unlabeled = dict(pr_labeled, labels=[])
        notices_2, bits_2, started_2 = self._run_scan(
            [pr_unlabeled], [_ready_issue(102)], owner_check=lambda _pr, **_kw: None, now=NOW + 300,
        )
        pileup_lines = [str(n) for n in notices_2 if 'open_pr_pileup:' in str(n)]
        self.assertEqual(len(pileup_lines), 1, notices_2)
        self.assertIn('open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/r#83 30m needs-rework)', pileup_lines[0])
        self.assertIn('pr_drain_backpressure=open_pr_pileup:1:1', bits_2)
        self.assertIn('issue_start_pr_drain=102', bits_2)
        self.assertEqual(started_2, [], (notices_2, bits_2))

    def test_held_redesign_prs_do_not_consume_inflight_wip_cap(self):
        fail_comment = [{'body': 'Review: FAIL head=%s model=claude\nredesign' % HEAD, 'createdAt': _iso_ago(25)}]
        prs = [
            _pr(90 + i, age_min=30, labels=['needs-redesign'], comments=fail_comment)
            for i in range(6)
        ]
        issues = [_ready_issue(101)]
        notices, bits, started = self._run_scan(prs, issues, owner_check=lambda _pr, **_kw: None)
        self.assertFalse(any(b.startswith('issue_start_wip_cap=') for b in bits), bits)
        self.assertIn('issue_start=101', bits)
        self.assertEqual(len(started), 1, (notices, bits))

    def test_open_pr_older_than_newest_50_is_seen_by_issue_scan_and_refill_while_notices_keep_closed(self):
        """#3533: issue_scan defaults to fetch_open_prs so open PRs older than 50 newer closed PRs stay visible."""
        older_open = _pr(10, age_min=30, files=['src/new_10.py'], body='Closes #10\n', comments=[
            {'body': 'Review: PASS head=%s model=claude' % HEAD, 'createdAt': _iso_ago(20)},
        ])
        fifty_closed = [
            _pr(200 + i, age_min=1, state='MERGED', body='Closes #%d\n' % (200 + i))
            for i in range(50)
        ]
        issue_10 = _ready_issue(10, files=['src/new_10.py'])
        issue_11 = _ready_issue(11, files=['src/new_11.py'])
        started_cmds = []
        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root)
            cfg['work_order']['ready_floor'] = 2
            snap_with_old = fw.capture_refill_inputs_snapshot(
                cfg, [REPO], open_rows_by_repo={REPO: [issue_10, issue_11]}, prs_by_repo={REPO: [older_open]},
            )
            state = {
                'issue_scan_backlog_sweep_at': NOW,
                'issue_scan_backlog_sweep_exhausted': {
                    REPO: {'count': 2, 'at': NOW, 'dispatch_id': 'ctx_r1', 'snapshot': snap_with_old},
                },
            }
            with patch.object(fw, 'fetch_prs', return_value=fifty_closed), \
                    patch.object(fw, 'fetch_open_prs', return_value=[older_open]), \
                    patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                    patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda _r: [issue_10, issue_11],
                    list_open=lambda _r: [issue_10, issue_11],
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 6},
                    start_worker=lambda cmd: (started_cmds.append(cmd), 0)[1],
                    act=lambda _c: 0,
                    owner_check=lambda _pr, **_kw: None,
                    ship_drain_done=True,
                )
            # 1) Pileup sees the older open PR (#10, 30m overdue).
            self.assertIn('open_pr_pileup=1:1', bits)
            self.assertTrue(any('o/r#10 30m needs-verifier' in str(n) for n in notices), notices)
            # 2) Ready supply excludes #10 (covered by older open PR), leaving 1 < floor 2.
            self.assertIn('backlog_floor_low=1', bits)
            # 3) open_pr_for_issue blocks a second start of #10.
            self.assertIn('issue_open_pr=10', bits)
            self.assertEqual(started_cmds, [])
            # 4) Refill snapshot still sees #10 as open, so exhaustion count stays 2.
            self.assertEqual(state['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)

            # 5) Once #10 actually closes (absent from fetch_open_prs), refill snapshot detects the closed PR.
            with patch.object(fw, 'fetch_prs', return_value=fifty_closed), \
                    patch.object(fw, 'fetch_open_prs', return_value=[]), \
                    patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                    patch.object(fw, 'brief_lint_missing', return_value=[]):
                fw.issue_scan_pass(
                    cfg, state, NOW + 60, [],
                    list_issues=lambda _r: [issue_10, issue_11],
                    list_open=lambda _r: [issue_10, issue_11],
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 6},
                    start_worker=lambda _cmd: 0,
                    act=lambda _c: 0,
                    owner_check=lambda _pr, **_kw: None,
                    ship_drain_done=True,
                )
            self.assertNotIn(REPO, state.get('issue_scan_backlog_sweep_exhausted') or {})

    def test_main_passes_open_prs_to_issue_scan_and_all_prs_to_pr_notices(self):
        import contextlib
        import io
        import json
        import os

        older_open = _pr(10, age_min=30, body='Closes #10\n')
        merged_recent = dict(_pr(299, age_min=2, state='MERGED', body='Closes #299\n'), mergedAt=_iso_ago(1))
        seen_scan_prs = []
        seen_notice_prs = []

        def fake_scan(cfg, st, now_ts, workers, **kw):
            seen_scan_prs.append(kw['pr_fetch'](REPO))
            return [], []

        def fake_pr_notices(cfg, st, now_ts, fetch=None):
            seen_notice_prs.append(fetch(REPO))
            return []

        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            cfg_path = home / 'config.json'
            state_path = home / 'state.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'run_1', 'terminal': 'term_1', 'waiter_pattern': 'absent-waiter'}],
                'pr_watch': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'run': 'run_1', 'from_terminal': 'term_1', 'repos': [REPO], 'pr_repos': [REPO], 'repo_roots': {REPO: str(home)}},
                'babysit': {'repos': [REPO], 'repo_roots': {REPO: str(home)}},
            }))
            state_path.write_text('{}')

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
                    patch.object(fw, 'fetch_prs', return_value=[merged_recent]),
                    patch.object(fw, 'fetch_open_prs', return_value=[older_open]),
                    patch.object(fw, 'ship_drain_pass', return_value=([], [], {'ships_done': 0, 'merged_prs': [], 'deferred': False})),
                    patch.object(fw, 'babysit_pass', return_value=([], [], [])),
                    patch.object(fw, 'issue_scan_pass', side_effect=fake_scan),
                    patch.object(fw, 'pr_notices', side_effect=fake_pr_notices),
                    patch.object(fw, 'deliver_notices'),
                    patch.object(fw.subprocess, 'run', return_value=fw.subprocess.CompletedProcess([], 1, '', '')),
                    contextlib.redirect_stdout(io.StringIO()),
                    contextlib.redirect_stderr(io.StringIO()),
                ):
                    stack.enter_context(cm)
                self.assertEqual(fw.main(), 0)

        self.assertEqual([[p['number'] for p in rows] for rows in seen_scan_prs], [[10]])
        self.assertEqual([[p['number'] for p in rows] for rows in seen_notice_prs], [[299]])

    def test_unreadable_open_pr_list_logs_failure_and_does_not_treat_repo_as_empty(self):
        older_open = _pr(10, age_min=30, files=['src/new_101.py'], body='Closes #101\n')
        issue_101 = _ready_issue(101, files=['src/new_101.py'])
        issue_102 = _ready_issue(102, files=['src/new_102.py'])
        issue_103 = _ready_issue(103, files=['src/new_103.py'])
        started_cmds = []
        with tempfile.TemporaryDirectory() as root:
            cfg = _scan_config(root)
            cfg['work_order']['ready_floor'] = 2
            snap_with_old = fw.capture_refill_inputs_snapshot(
                cfg, [REPO], open_rows_by_repo={REPO: [issue_101, issue_102, issue_103]}, prs_by_repo={REPO: [older_open]},
            )
            state = {
                'issue_scan_backlog_sweep_at': NOW,
                'issue_scan_started': {REPO: [101]},
                'issue_scan_overlap': {REPO: {'102': {'fp': fw.overlap_fingerprint(issue_102, [older_open]), 'passes': 0}}},
                'issue_scan_backlog_sweep_exhausted': {
                    REPO: {'count': 2, 'at': NOW, 'dispatch_id': 'ctx_r1', 'snapshot': snap_with_old},
                },
            }
            with patch.object(fw, 'fetch_open_prs', return_value=None), \
                    patch.object(fw, 'pick_role', return_value={'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}}), \
                    patch.object(fw, 'brief_lint_missing', return_value=[]):
                notices, bits = fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda _r: [issue_101, issue_102, issue_103],
                    list_open=lambda _r: [issue_101, issue_102, issue_103],
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a, **_k: {'admitted': True, 'occupied': 0, 'cap': 6},
                    start_worker=lambda cmd: (started_cmds.append(cmd), 0)[1],
                    act=lambda _c: 0,
                    owner_check=lambda _pr, **_kw: None,
                    ship_drain_done=True,
                )
        self.assertIn('issue_scan_pr_list_failed=%s' % REPO, bits)
        self.assertIn('issue_restart_skipped=101:pr_list', bits)
        self.assertIn('issue_start_skipped=103:pr_list', bits)
        self.assertIn('102', state['issue_scan_overlap'][REPO])
        self.assertEqual(started_cmds, [], (notices, bits))
        self.assertEqual(state['issue_scan_backlog_sweep_exhausted'][REPO]['count'], 2)
        self.assertTrue(any('supply_degraded' in str(n) for n in notices), notices)
        self.assertFalse(any('backlog_floor_low' in str(n) for n in notices), notices)
        self.assertFalse(any('open_pr_pileup:' in str(n) for n in notices), notices)
        self.assertFalse(any(str(n).startswith('free slots:') for n in notices), notices)


class OpenPrCeilingDocTests(unittest.TestCase):
    def test_team_docs_document_process_without_dash_punctuation(self):
        for rel in (
            'templates/agent-team/docs/agents/elon-dispatch.md',
            'templates/agent-team/docs/agents/coordinator-operations.md',
            'templates/agent-team/.agents/skills/elon/SKILL.md',
        ):
            text = (REPO_ROOT / rel).read_text(encoding='utf-8')
            self.assertIn('open_pr_pileup:', text, rel)
            self.assertIn('PASS+NOTES', text, rel)
            self.assertIn('docs/intent/*', text, rel)
            self.assertNotIn('\u2014', text, '%s contains em-dash' % rel)
            self.assertNotIn('\u2013', text, '%s contains en-dash' % rel)
            for idx, line in enumerate(text.splitlines(), 1):
                self.assertNotRegex(line, r'\S\s+-\s+\S', '%s:%d contains spaced hyphen dash' % (rel, idx))

    def test_fleet_watch_doc_lists_hold_labels_excluded_from_open_pr_count(self):
        text = (REPO_ROOT / 'docs/agents/fleet-watch.md').read_text(encoding='utf-8')
        matching = [line for line in text.splitlines() if 'Open-PR ceiling and SLA:' in line]
        self.assertEqual(len(matching), 1, matching)
        line = matching[0]
        self.assertIn('needs-redesign', line)
        self.assertIn('needs-elon', line)
        self.assertNotIn('\u2014', line)
        self.assertNotIn('\u2013', line)
        self.assertNotRegex(line, r'\S\s+-\s+\S')


if __name__ == '__main__':
    unittest.main()
