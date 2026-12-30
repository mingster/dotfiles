"""#3337: backlog-refill-brief.md template, authority, Jobs 1a/1b/1c/2, fold rule, and unreadable-brief failure path."""
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_fleet_watch_scan import NOW, REPO, fw  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
REFILL_TEMPLATE = ROOT / 'templates/agent-team/docs/agents/backlog-refill-brief.md'
TRIAGE_TEMPLATE = ROOT / 'templates/agent-team/docs/agents/triage-worker-brief.md'
PM_WORK_DOC = ROOT / 'templates/agent-team/docs/agents/architect-pm-work.md'
LINT = ROOT / 'script/brief-lint.sh'
PICK = {'selected': {'provider': 'antigravity', 'model': 'gemini-m', 'eligible': True}}

BANNED_HOLD_PATTERNS = (
    re.compile(r'only reports', re.I),
    re.compile(r'do not change their labels', re.I),
    re.compile(r'coordinator decides each label change', re.I),
    re.compile(r'never touch issues labeled[^\n]*\bblocked\b', re.I),
    re.compile(r'no issue[^\n]*labeled[^\n]*\bblocked\b[^\n]*(?:edited|relabeled)', re.I),
    re.compile(r'issues labeled[^\n]*\bblocked\b[^\n]*deferred[^\n]*tracking', re.I),
    re.compile(r'No other issue that was open before this run was changed', re.I),
)


class BacklogRefillBrief(unittest.TestCase):
    def test_template_has_no_hardcoded_15_or_24_and_fills_all_placeholders(self):
        raw = REFILL_TEMPLATE.read_text(encoding='utf-8')
        self.assertIsNone(re.search(r'\b(15|24)\b', raw), 'template must not hardcode 15 or 24')
        for placeholder in ('{supply}', '{target}', '{room}', '{floor}'):
            self.assertIn(placeholder, raw)
        built = fw.backlog_sweep_brief({'work_order': {'backlog_floor': 12}, 'issue_scan': {'backlog_refill_target': 20}}, 4)
        self.assertIsNotNone(built)
        self.assertNotIn('{', built)
        self.assertNotIn('}', built)
        self.assertIn('Ready supply is 4, under the floor of 12. The target is 20, so make at most 16 tickets ready.', built)
        self.assertIn('Keep at least 12 `ready-for-agent` issues', built)
        # When work_order is null, floor falls back to _BACKLOG_SWEEP_QUEUE_MAX (3).
        fallback = fw.backlog_sweep_brief({'work_order': None}, 1)
        self.assertIn('under the floor of 3.', fallback)
        self.assertNotIn('{', fallback)

    def test_built_brief_passes_brief_lint_and_has_jobs_1a_1b_1c_2_and_fold(self):
        built = fw.backlog_sweep_brief({'work_order': {'backlog_floor': 12}}, 3)
        self.assertIsNotNone(built)
        with tempfile.TemporaryDirectory() as tmp:
            brief_path = Path(tmp) / 'refill.md'
            brief_path.write_text(built, encoding='utf-8')
            env = {**os.environ, 'HOME': tmp, 'FLEET_WATCH_CONFIG': str(Path(tmp) / 'none.json')}
            for target in ([], [str(ROOT)]):
                with self.subTest(target=target):
                    proc = subprocess.run(['bash', str(LINT), str(brief_path), *target],
                                          capture_output=True, text=True, env=env, check=False)
                    self.assertEqual((proc.returncode, proc.stdout, proc.stderr), (0, '', ''))
        for heading in ('## Job 1a:', '## Job 1b:', '## Job 1c:', '## Job 2:'):
            self.assertIn(heading, built)
        # Fold rule
        for snippet in ('unstarted `size:S` or copy only issues that share a file into one issue',
                        'Never fold a `P0`', 'never fold across repos'):
            self.assertIn(snippet, built)
        # Job 1b spec parity rule
        job1b = built.split('## Job 1b:')[1].split('## Job 1c:')[0]
        for snippet in ('`intent.md` is Accepted', '`2026-12-31` or later with no `open:` question',
                        'Older Proposed specs', 'not filed'):
            self.assertIn(snippet, job1b)
        # Job 1c tracking parent slicing, main/closed check, ticking, owner child
        job1c = built.split('## Job 1c:')[1].split('## Job 2:')[0]
        for snippet in ('only when ready supply is still under 24', 'git log origin/main',
                        'closed issues', 'tick the item', 'file nothing',
                        'check-issue-overlap.sh', 'new child issue number beside the item',
                        'one `owner` child issue per parent'):
            self.assertIn(snippet, job1c)
        # Refill: nothing left requires one reason per open non-ready, non-in-progress issue
        self.assertIn('Refill: nothing left', built)
        self.assertIn('one reason per open issue that is not `ready-for-agent` or `status:進行中`', built)

    def test_no_hold_ban_remains_in_refill_or_triage_brief(self):
        # Verify the guard regexes catch the removed #2943 wording.
        self.assertTrue(any(p.search('For the other holds Job 2 only reports: do not change their labels') for p in BANNED_HOLD_PATTERNS))
        self.assertTrue(any(p.search('Never start builds and never touch issues labeled `blocked`, `deferred`, or `tracking`.') for p in BANNED_HOLD_PATTERNS))
        for path in (REFILL_TEMPLATE, TRIAGE_TEMPLATE):
            text = path.read_text(encoding='utf-8')
            for pattern in BANNED_HOLD_PATTERNS:
                with self.subTest(file=path.name, pattern=pattern.pattern):
                    self.assertIsNone(pattern.search(text), '%s still matches banned hold text: %s' % (path.name, pattern.pattern))
            self.assertIn('issue-label-gate.sh', text)
            self.assertRegex(text, r'Never answer an owner question')
            self.assertRegex(text, r'never mark an intent Accepted')

    def test_architect_pm_work_is_aligned_and_has_no_hardcoded_15_or_24(self):
        text = PM_WORK_DOC.read_text(encoding='utf-8')
        self.assertIsNone(re.search(r'\b(15|24)\b', text), 'architect-pm-work.md must not hardcode 15 or 24')
        for snippet in ('backlog-refill-brief.md', 'issue-label-gate.sh', '2026-12-31',
                        'git log origin/main', 'one `owner` child per parent', 'Refill: nothing left',
                        'never answering an owner question', 'never marking an intent Accepted'):
            self.assertIn(snippet, text)

    def test_missing_or_unreadable_brief_starts_no_worker_and_logs_one_line_with_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            missing = Path(tmp) / 'missing-backlog-refill-brief.md'
            bad_utf8 = Path(tmp) / 'corrupt-backlog-refill-brief.md'
            bad_utf8.write_bytes(b'\xff\xfe\xfd')
            empty_file = Path(tmp) / 'empty-backlog-refill-brief.md'
            empty_file.write_text('   \n', encoding='utf-8')
            for label, bad_path in (('missing', missing), ('unreadable_utf8', bad_utf8), ('empty', empty_file)):
                with self.subTest(case=label):
                    fw.end_pass_clock()
                    fw.begin_pass_counts()
                    state = {}
                    starts = []
                    logged = []
                    with patch.object(fw, '_BACKLOG_REFILL_BRIEF', bad_path), \
                            patch.object(fw, 'log_fleet_watch', side_effect=logged.append):
                        self.assertIsNone(fw.build_backlog_sweep_command(
                            {'issue_scan': {'run': 'run_x', 'repo_roots': {REPO: '/tmp/app'}}},
                            REPO, 'antigravity', 'gemini-m', 0,
                        ))
                        self.assertEqual(len(logged), 1, logged)
                        self.assertIn(str(bad_path), logged[0])

                        logged.clear()
                        _notices, bits = fw.issue_scan_pass(
                            {'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_c',
                                            'host': 'local', 'agent': 'claude', 'model': 'sonnet',
                                            'repo_roots': {REPO: '/tmp/app'}},
                             'host_caps': {'local': 4}},
                            state, NOW, [],
                            list_issues=lambda _repo: [], pr_fetch=lambda _repo: [], gate_check=lambda _cfg: True,
                            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                            act=lambda _cmd: 0, inventory_ok=True, list_backlog=lambda _repo: 0,
                            pick_fn=lambda _role, **_kw: PICK,
                        )
                    self.assertEqual(starts, [])
                    self.assertEqual(len(logged), 1, logged)
                    self.assertIn(str(bad_path), logged[0])
                    self.assertIn('backlog_sweep_brief_unreadable=%s' % bad_path, bits)
                    self.assertEqual(fw._PASS.failed, 0)
                    self.assertNotIn('issue_scan_backlog_sweep_at', state)
                    self.assertNotIn('issue_scan_backlog_sweep_pending', state)

    def test_triage_and_refill_label_moves_align_with_issue_state_table(self):
        # Verify every transition prescribed by triage-worker-brief.md and backlog-refill-brief.md
        # is accepted by issue_state.py, and ready-for-human visibility is preserved.
        import importlib.util
        spec = importlib.util.spec_from_file_location('issue_state_d1', ROOT / 'script/issue_state.py')
        issue_state = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(issue_state)

        # Direct ready-for-human -> ready-for-agent is refused; two-step via needs-triage succeeds.
        ok_direct, _ = issue_state.check_transition(['ready-for-human'], 'ready-for-agent', 'pm')
        self.assertFalse(ok_direct)
        ok_step1, _ = issue_state.check_transition(['ready-for-human'], 'needs-triage', 'pm')
        ok_step2, _ = issue_state.check_transition(['needs-triage'], 'ready-for-agent', 'pm')
        self.assertTrue(ok_step1 and ok_step2)

        # All other PM moves prescribed in Job 2 and triage are allowed by issue_state.py.
        for current, target in (
            (['blocked'], 'ready-for-agent'),
            (['blocked'], 'needs-triage'),
            (['blocked'], 'owner'),
            (['owner'], 'needs-triage'),
            (['deferred'], 'needs-triage'),
            (['deferred'], 'blocked'),
            (['tracking'], 'needs-triage'),
            (['tracking'], 'closed'),
        ):
            with self.subTest(current=current, target=target):
                allowed, note = issue_state.check_transition(current, target, 'pm')
                self.assertTrue(allowed, note)

        triage_text = TRIAGE_TEMPLATE.read_text(encoding='utf-8')
        self.assertIn('keep off `ready-for-agent` (`ready-for-human`)', triage_text)
        self.assertIn('--add-label needs-triage --remove-label ready-for-human', triage_text)

        refill_text = REFILL_TEMPLATE.read_text(encoding='utf-8')
        self.assertIn('also tagged `ready-for-human`', refill_text)
        self.assertIn('--remove-label deferred', refill_text)
        self.assertIn('counts against the {room} limit', refill_text)


if __name__ == '__main__':
    unittest.main()
