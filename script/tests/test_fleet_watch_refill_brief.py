"""#3337, #3394, #3486: PM briefs, owner-only transitions, Jobs 1a/1b/1c/1d/2, fold rule, and unreadable-brief failure path."""
import importlib.util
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
DAILY_RUN_DOC = ROOT / 'templates/agent-team/docs/agents/daily-run.md'
PM_WORK_DOC = ROOT / 'templates/agent-team/docs/agents/architect-pm-work.md'
UX_WALK_SKILL = ROOT / '.agents/skills/ux-ui-walk/SKILL.md'
OWNER_BRIEF_FILES = (REFILL_TEMPLATE, TRIAGE_TEMPLATE, DAILY_RUN_DOC, PM_WORK_DOC, UX_WALK_SKILL)
RETIRED_LABELS = ('ready-for-human', 'needs-info', 'deferred', 'needs-elon')
LINT = ROOT / 'script/brief-lint.sh'
PICK = {'selected': {'provider': 'antigravity', 'model': 'gemini-m', 'eligible': True}}

_RETIRED_ALT = '|'.join(re.escape(lbl) for lbl in RETIRED_LABELS)
BANNED_ADD_RETIRED_PATTERNS = (
    re.compile(r'--add-label\s+[^\s`"\']*?(?:' + _RETIRED_ALT + r')\b', re.I),
    re.compile(r'also\s+tagged\s+`?(?:' + _RETIRED_ALT + r')`?', re.I),
    re.compile(r'(?<!remove-label\s)owner,(?:' + _RETIRED_ALT + r')\b', re.I),
    re.compile(r'keep\s+off\s+`ready-for-agent`\s*\(`ready-for-human`\)', re.I),
    re.compile(r'posted\s+on\s+`(?:' + _RETIRED_ALT + r')`', re.I),
    re.compile(r'\b(?:label|tag|add|assign|apply)\b[^\n.;]*\b(?:and|or|as|with)\s+`(?:' + _RETIRED_ALT + r')`', re.I),
    re.compile(r'\b(?:add|assign|apply|tag)\s+(?:the\s+)?`(?:' + _RETIRED_ALT + r')`', re.I),
    re.compile(r'\blabel\s+(?:it\s+)?`(?:' + _RETIRED_ALT + r')`', re.I),
    re.compile(r'\b(?:to|into)\s+(?:`[^`]+`,?\s*(?:or\s+)?)*`(?:' + _RETIRED_ALT + r')`', re.I),
    re.compile(r'until\s+the\s+board\s+migration\s+retires\s+`ready-for-human`', re.I),
)


def _load_issue_state():
    spec = importlib.util.spec_from_file_location('issue_state_brief_test', ROOT / 'script/issue_state.py')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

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
        built = fw.backlog_sweep_brief({'work_order': {'ready_floor': 12, 'min_active': 8}}, 4)
        self.assertIsNotNone(built)
        self.assertNotIn('{', built)
        self.assertNotIn('}', built)
        self.assertNotIn('under the floor', built)
        self.assertIn('Ready supply is 4 (floor 12). The target is 20, so make at most 16 tickets ready.', built)
        self.assertIn('Keep at least 12 `ready-for-agent` issues', built)
        # Opening line stays true when supply is at or above the floor (#3486).
        for supply, expected_room in ((12, 8), (15, 5)):
            with self.subTest(supply=supply):
                at_or_above = fw.backlog_sweep_brief({'work_order': {'ready_floor': 12, 'min_active': 8}}, supply)
                self.assertIsNotNone(at_or_above)
                self.assertNotIn('{', at_or_above)
                self.assertNotIn('}', at_or_above)
                self.assertNotIn('under the floor', at_or_above)
                self.assertIn(
                    f'Ready supply is {supply} (floor 12). The target is 20, so make at most {expected_room} tickets ready.',
                    at_or_above,
                )
        # When work_order is null, floor falls back to _BACKLOG_SWEEP_QUEUE_MAX (3).
        fallback = fw.backlog_sweep_brief({'work_order': None}, 1)
        self.assertIn('Ready supply is 1 (floor 3).', fallback)
        self.assertNotIn('under the floor', fallback)
        self.assertNotIn('{', fallback)

    def test_built_brief_passes_brief_lint_and_has_jobs_1a_1b_1c_1d_2_and_fold(self):
        built = fw.backlog_sweep_brief({'work_order': {'ready_floor': 12}}, 3)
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
        for heading in ('## Job 1a:', '## Job 1b:', '## Job 1c:', '## Job 1d:', '## Job 2:'):
            self.assertIn(heading, built)
        self.assertIn('Jobs 1a, 1b, 1c and 1d share that one limit of 21.', built)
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
        job1c = built.split('## Job 1c:')[1].split('## Job 1d:')[0]
        for snippet in ('only when ready supply is still under 24', 'git log origin/main',
                        'closed issues', 'tick the item', 'file nothing',
                        'check-issue-overlap.sh', 'new child issue number beside the item',
                        'one `owner` child issue per parent'):
            self.assertIn(snippet, job1c)
        # Job 1d passing Review notes defect harvesting and negative path (#3486)
        job1d = built.split('## Job 1d:')[1].split('## Job 2:')[0]
        for snippet in ('only when ready supply is still under 24 after Job 1c',
                        '`Review: PASS` comments on PRs merged in the last 7 days in this repo',
                        'defect confirmed in the code on the default branch',
                        'source PR and the confirmed file and line',
                        'brief-lint.sh --issue-body', 'check-issue-overlap.sh',
                        'counts against 21',
                        'open or closed issue already covers',
                        'main already fixes',
                        'style opinion', 'file nothing for it'):
            self.assertIn(snippet, job1d)
        # Job 2 owner question split between answerable now and Waiting on: outside party (#3486)
        job2 = built.split('## Job 2:')[1].split('## Acceptance')[0]
        for snippet in ('split them into two lists in `worker_done`',
                        'the `owner` issues the owner can answer now',
                        'lettered question and recommended option',
                        '`Waiting on:` body line separately as waiting on an outside party'):
            self.assertIn(snippet, job2)
        # Refill: nothing left requires Job 1d to find nothing and one reason per open non-ready, non-in-progress issue
        self.assertIn('Refill: nothing left', built)
        self.assertIn('Jobs 1a, 1b, 1c, 1d and 2', built)
        self.assertIn('unfiled confirmed defect from passing `Review: PASS` notes (Job 1d)', built)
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

    def test_no_file_tells_agent_to_add_retired_labels(self):
        # Guard patterns must catch every retired-label add form (#3394).
        for bad_sample in (
            'bash ~/dotfiles/script/issue-label-gate.sh --add-label ready-for-human',
            'bash ~/dotfiles/script/issue-label-gate.sh --add-label owner,ready-for-human',
            'bash ~/dotfiles/script/issue-label-gate.sh --add-label needs-info',
            'bash ~/dotfiles/script/issue-label-gate.sh --add-label deferred',
            'bash ~/dotfiles/script/issue-label-gate.sh --add-label needs-elon',
            'also tagged `ready-for-human` and listed in `worker_done`',
            'move to `needs-triage`, or `owner,ready-for-human`',
            'keep off `ready-for-agent` (`ready-for-human`)',
            'lettered questions posted on `ready-for-human`',
            'Label `ready-for-agent` when clear and `ready-for-human` when the owner must choose.',
            'Label `ready-for-human` when unclear.',
            'add `needs-info` and wait for a reply',
            'triages `needs-triage` to `ready-for-agent`, `ready-for-human`, or `needs-info`',
            'until the board migration retires `ready-for-human`',
        ):
            with self.subTest(sample=bad_sample):
                self.assertTrue(
                    any(p.search(bad_sample) for p in BANNED_ADD_RETIRED_PATTERNS),
                    'guard pattern missed bad sample: %s' % bad_sample,
                )

        # Every file in scope must pass all banned-add patterns and never pass a retired label to --add-label.
        add_label_re = re.compile(r'--add-label\s+([^\s`"\']+)')
        for path in OWNER_BRIEF_FILES:
            text = path.read_text(encoding='utf-8')
            for pattern in BANNED_ADD_RETIRED_PATTERNS:
                with self.subTest(file=path.name, pattern=pattern.pattern):
                    self.assertIsNone(
                        pattern.search(text),
                        '%s still tells an agent to add a retired label (%s)' % (path.name, pattern.pattern),
                    )
            for match in add_label_re.finditer(text):
                added = [lbl.strip() for lbl in match.group(1).split(',') if lbl.strip()]
                for lbl in added:
                    self.assertNotIn(lbl, RETIRED_LABELS, '%s passes retired label %s to --add-label' % (path.name, lbl))

        # daily-run.md, architect-pm-work.md, and ux-ui-walk/SKILL.md have no retired labels at all.
        for path in (DAILY_RUN_DOC, PM_WORK_DOC, UX_WALK_SKILL):
            text = path.read_text(encoding='utf-8')
            for retired in RETIRED_LABELS:
                with self.subTest(file=path.name, retired=retired):
                    self.assertNotIn(retired, text, '%s still mentions retired label %s' % (path.name, retired))

        daily_text = DAILY_RUN_DOC.read_text(encoding='utf-8')
        self.assertIn('to `ready-for-agent` or `owner`', daily_text)
        self.assertIn('keep on `needs-triage` when the PM can find the answer', daily_text)

        pm_work_text = PM_WORK_DOC.read_text(encoding='utf-8')
        self.assertIn(
            'workflow state labels: `ready-for-agent`, `needs-triage`, `status:進行中`, `blocked`, `owner`, `tracking`',
            pm_work_text,
        )

        ux_text = UX_WALK_SKILL.read_text(encoding='utf-8')
        self.assertIn('Label `ready-for-agent` when the correct result is clear and `owner` when the owner must choose.', ux_text)

    def test_triage_and_refill_label_moves_align_with_issue_state_table(self):
        # Verify every transition prescribed by triage-worker-brief.md and backlog-refill-brief.md
        # is accepted for pm by issue_state.check_transition, and legacy ready-for-human issues have
        # a written path to one of the six canonical states.
        issue_state = _load_issue_state()

        # Direct ready-for-human -> ready-for-agent is refused; two-step via needs-triage succeeds.
        ok_direct, _ = issue_state.check_transition(['ready-for-human'], 'ready-for-agent', 'pm')
        self.assertFalse(ok_direct)

        # Every PM transition prescribed by triage-worker-brief.md and backlog-refill-brief.md.
        for current, target in (
            (['needs-triage'], 'ready-for-agent'),
            (['needs-triage'], 'owner'),
            (['needs-triage'], 'blocked'),
            (['needs-triage'], 'closed'),
            (['ready-for-human'], 'needs-triage'),
            (['ready-for-human'], 'owner'),
            (['ready-for-human'], 'closed'),
            (['needs-triage', 'ready-for-human'], 'owner'),
            (['owner', 'ready-for-human'], 'owner'),
            (['owner', 'ready-for-human'], 'needs-triage'),
            (['blocked'], 'ready-for-agent'),
            (['blocked'], 'needs-triage'),
            (['blocked'], 'owner'),
            (['blocked'], 'closed'),
            (['owner'], 'needs-triage'),
            (['owner'], 'closed'),
            (['deferred'], 'needs-triage'),
            (['deferred'], 'blocked'),
            (['tracking'], 'needs-triage'),
            (['tracking'], 'closed'),
        ):
            with self.subTest(current=current, target=target):
                allowed, note = issue_state.check_transition(current, target, 'pm')
                self.assertTrue(allowed, note)

        # Failure path: a legacy ready-for-human issue transitions cleanly to a canonical state with ready-for-human removed.
        for target in ('needs-triage', 'owner'):
            with self.subTest(legacy_target=target):
                self.assertIn(target, issue_state.STATES)
                allowed, note = issue_state.check_transition(['ready-for-human'], target, 'pm')
                self.assertTrue(allowed, note)
                to_add, to_remove = issue_state.plan_edit(['ready-for-human'], target, remove_labels=['ready-for-human'])
                self.assertEqual(to_add, [target])
                self.assertEqual(to_remove, ['ready-for-human'])

        triage_text = TRIAGE_TEMPLATE.read_text(encoding='utf-8')
        self.assertIn('--add-label needs-triage --remove-label ready-for-human', triage_text)
        self.assertIn('--add-label owner --remove-label ready-for-human', triage_text)
        self.assertNotIn('keep off `ready-for-agent` (`ready-for-human`)', triage_text)
        self.assertRegex(triage_text, r'Never answer an owner question')

        refill_text = REFILL_TEMPLATE.read_text(encoding='utf-8')
        self.assertIn('--add-label needs-triage --remove-label owner,ready-for-human', refill_text)
        self.assertIn('--add-label owner --remove-label ready-for-human', refill_text)
        self.assertIn('--remove-label deferred', refill_text)
        self.assertIn('Skip one that also carries `ready-for-human`', refill_text)
        self.assertIn('counts against the {room} limit', refill_text)
        self.assertNotIn('also tagged `ready-for-human`', refill_text)
        self.assertNotIn('until the board migration retires', refill_text)
        self.assertRegex(refill_text, r'Never answer an owner question')

    def test_priority_accuracy_and_worker_effective_packaging_rules(self):
        # #3501: keep filing every confirmed real bug, with priority accuracy and worker-effective packaging.
        text = REFILL_TEMPLATE.read_text(encoding='utf-8')
        # Positive: strict priority accuracy
        for snippet in (
            'Priority accuracy',
            '`P1` and `P2` for bugs that hurt the active release priority',
            '`P3` to real bugs in parked batches, secondary markets, internal admin, or minor visual polish',
            'drain high impact bugs first',
        ):
            self.assertIn(snippet, text)
        # Positive: worker-effective packaging before ready-for-agent
        for snippet in (
            'Worker effective packaging',
            'sharing a file or screen into one ticket',
            '1 PR, 1 Checks, 1 Verify',
            'grep the repo and include affected caller and UI test files',
            'smoke or contract tests asserting changed copy or symbols',
            'in `Allowed files` upfront',
            'check sibling platforms (Web, iOS, Android) before marking a bug single platform',
        ):
            self.assertIn(snippet, text)
        # Negative: still forbids dropping real bugs or inventing work
        self.assertIn('Keep filing every confirmed real bug', text)
        self.assertIn('Never drop a confirmed real bug', text)
        self.assertRegex(text, r'[Nn]ever invent work to reach the target')
        # Style guard: no dashes used as punctuation
        self.assertIsNone(re.search(r'[\u2013\u2014]|[ \t]-[ \t]', text), 'template must not use dashes as punctuation')


if __name__ == '__main__':
    unittest.main()
