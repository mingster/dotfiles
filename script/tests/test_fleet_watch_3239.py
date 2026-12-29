"""#3239: planned fix rounds start via the issue path with --pr, rework spills to remote hosts, and local load counts only when unplaced."""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parent.parent.parent
spec = importlib.util.spec_from_file_location('fleet_watch', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402

REPO = 'owner/app'
NOW = 1_700_000_000.0
HEAD = 'c' * 40
HEAD2 = 'd' * 40
HEAD3 = 'e' * 40
OLD = 'a' * 40

BASE_BODY = (
    '## Acceptance\n'
    '- [ ] fix the bug\n\n'
    '## Out of scope\n'
    'other files\n\n'
    '## Allowed files\n'
    '- src/foo.sh\n\n'
    'Grill approved: fixture\n\n'
    '## Verify\n'
    'bash script/checks-local.sh\n'
)
FIX_ROUND_BODY = (
    BASE_BODY
    + '\n## Fix round\n'
    '- [ ] fail-first test for empty input\n'
)
LOCAL_OVERLOAD = {'admitted': False, 'reason': 'coordinator 1m load 12.0 >= 8.0', 'occupied': 0}
LOCAL_FULL = {'admitted': True, 'occupied': 4}
FREE = {'admitted': True, 'occupied': 0}
REMOTE_FULL = {'admitted': False, 'reason': 'host cap exceeded: hostC 4/4', 'occupied': 4}


def make_config(host_caps=None):
    return {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_x',
            'from_terminal': 'term_coord',
            'host': 'local',
            'role': 'fullstack-dev',
            'agent': 'claude',
            'model': 'opus',
            'repo_roots': {REPO: '/work/app'},
        },
        'host_caps': dict(host_caps) if host_caps is not None else {'local': 4},
        'work_order': None,
    }


def make_issue(number=5, labels=('ready-for-agent',), body=FIX_ROUND_BODY, updated='2026-12-29T00:00:00Z'):
    return {
        'number': number,
        'title': 'issue %d' % number,
        'body': body,
        'labels': [{'name': name} for name in labels],
        'comments': [],
        'createdAt': '2026-12-28T00:00:00Z',
        'updatedAt': updated,
    }


def make_pr(
    number=9,
    head=HEAD,
    body='Closes #5\nBuilder: agent=claude model=opus',
    comments=(),
    labels=(),
    draft=False,
    branch='me/issue-5',
    files=None,
    checks=(),
):
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': draft,
        'headRefOid': head,
        'headRefName': branch,
        'body': body,
        'comments': list(comments),
        'labels': [{'name': name} for name in labels],
        'statusCheckRollup': list(checks),
        'files': list(files) if files is not None else [{'path': 'src/foo.sh'}],
    }


def review_fail(head=HEAD, label='Review', extra=''):
    return {
        'body': '%s: FAIL head=%s%s\nmissing empty-input check' % (label, head, extra),
        'createdAt': '2026-12-29T01:00:00Z',
        'url': 'https://github.com/%s/pull/9#issuecomment-1' % REPO,
    }


def review_pass(head=HEAD, label='Review', extra=''):
    return {
        'body': '%s: PASS head=%s%s' % (label, head, extra),
        'createdAt': '2026-12-29T02:00:00Z',
        'url': 'https://github.com/%s/pull/9#issuecomment-2' % REPO,
    }


def checks_fail(head=HEAD):
    return {
        'body': 'Checks: FAIL head=%s\nsrc/foo.sh: step failed' % head,
        'createdAt': '2026-12-29T01:00:00Z',
        'url': 'https://github.com/%s/pull/10#issuecomment-3' % REPO,
    }


def arg(command, flag):
    return command[command.index(flag) + 1]


class FleetWatch3239Base(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.USAGE_GATE_REFUSALS.clear()
        fw.USAGE_GATE_CALLS[0] = 0
        fw.begin_pass_counts()

    def run_pass(
        self,
        issues=(),
        prs=(),
        state=None,
        workers=(),
        host_caps=None,
        admit_by_host=None,
        repo_ids=None,
        start_result=None,
        now=NOW,
    ):
        state = {'issue_scan_backlog_sweep_at': now} if state is None else state
        admit_by_host = admit_by_host or {'local': FREE}
        repo_ids = {} if repo_ids is None else repo_ids
        starts, acts = [], []

        def start_worker(command):
            starts.append(list(command))
            if callable(start_result):
                return start_result(command)
            if start_result is not None:
                return start_result
            return fw.BabysitStartResult(0, '', 'ctx_builder_%d' % len(starts))

        def admit_fn(host, _cfg, _workers):
            return admit_by_host[host]

        def lookup(host, _repo):
            return repo_ids.get(host)

        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            notices, bits = fw.issue_scan_pass(
                make_config(host_caps=host_caps),
                state,
                now,
                list(workers),
                list_issues=lambda _r: list(issues),
                pr_fetch=lambda _r: list(prs),
                gate_check=lambda _c: True,
                admit_fn=admit_fn,
                start_worker=start_worker,
                act=lambda cmd: acts.append(list(cmd)) or 0,
                start_detached=lambda _cmd: fw.BabysitStartResult(0),
                list_backlog=lambda _r: [],
                repo_id_lookup=lookup,
                pick_fn=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high'}},
            )
        return starts, [str(n) for n in notices], bits, state, acts


class FixRoundStarts(FleetWatch3239Base):
    def test_due_fix_round_starts_exactly_one_builder_with_pr_flag(self):
        for label in ('Review', 'Verdict'):
            with self.subTest(label=label):
                fw.begin_pass_counts()
                starts, notices, bits, state, acts = self.run_pass(
                    issues=[make_issue()],
                    prs=[make_pr(comments=[review_fail(label=label)])],
                )
                self.assertEqual(len(starts), 1, (notices, bits))
                self.assertEqual(arg(starts[0], '--title'), '#5|fullstack-dev')
                self.assertIn('--pr', starts[0])
                self.assertEqual(arg(starts[0], '--pr'), '9')
                self.assertTrue(state['issue_scan_rework'][REPO].get(HEAD))
                self.assertEqual(state['issue_scan_rework_rounds'][REPO].get('9'), 1)
                self.assertNotIn(HEAD, state.get('issue_scan_rework_pending', {}).get(REPO, {}))
                self.assertIn(
                    ['gh', 'issue', 'edit', '5', '--repo', REPO, '--remove-label', 'ready-for-agent'],
                    acts,
                )

    def test_due_fix_round_works_for_tagged_verdict_fail(self):
        starts, _notices, bits, state, _acts = self.run_pass(
            issues=[make_issue()],
            prs=[make_pr(comments=[review_fail(label='Verdict', extra=' role=secops-finops')])],
        )
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(arg(starts[0], '--pr'), '9')
        self.assertEqual(state['issue_scan_rework_rounds'][REPO].get('9'), 1)

    def test_second_pass_at_same_head_starts_nothing_more(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        pr = make_pr(comments=[review_fail()])
        starts1, *_ = self.run_pass(issues=[make_issue()], prs=[pr], state=state)
        self.assertEqual(len(starts1), 1)

        starts2, _notices2, bits2, _state2, _acts2 = self.run_pass(
            issues=[make_issue()], prs=[pr], state=state,
        )
        self.assertEqual(starts2, [], bits2)
        self.assertEqual(state['issue_scan_rework_rounds'][REPO].get('9'), 1)

    def test_second_head_starts_round_two_and_third_head_hits_two_round_cap(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        starts1, *_ = self.run_pass(
            issues=[make_issue()], prs=[make_pr(head=HEAD, comments=[review_fail(head=HEAD)])], state=state,
        )
        self.assertEqual(len(starts1), 1)
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)

        starts2, *_ = self.run_pass(
            issues=[make_issue()], prs=[make_pr(head=HEAD2, comments=[review_fail(head=HEAD2)])], state=state,
        )
        self.assertEqual(len(starts2), 1)
        self.assertEqual(arg(starts2[0], '--pr'), '9')
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 2)

        starts3, _n3, bits3, _st3, _a3 = self.run_pass(
            issues=[make_issue()], prs=[make_pr(head=HEAD3, comments=[review_fail(head=HEAD3)])], state=state,
        )
        self.assertEqual(starts3, [], bits3)
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 2)

    def test_fix_round_for_previously_started_issue_ignores_restart_grace(self):
        state = {
            'issue_scan_backlog_sweep_at': NOW,
            'issue_scan_started': {REPO: [5]},
            'issue_scan_started_at': {REPO: {'5': NOW - 5}},
        }
        starts, notices, bits, _st, _acts = self.run_pass(
            issues=[make_issue()], prs=[make_pr(comments=[review_fail()])], state=state,
        )
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(arg(starts[0], '--pr'), '9')
        self.assertFalse(any('restarted: no open PR' in n for n in notices), notices)
        self.assertEqual(state['issue_scan_started'][REPO].count(5), 1)

    def test_fix_round_does_not_overlap_with_own_branch_matched_pr(self):
        own_pr = make_pr(number=9, body='no issue ref here', branch='me/issue-5', comments=[review_fail()])
        starts, _n, bits, _st, _a = self.run_pass(issues=[make_issue()], prs=[own_pr])
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(arg(starts[0], '--pr'), '9')

        other_pr = make_pr(number=11, body='Closes #99', branch='me/issue-99', files=[{'path': 'src/foo.sh'}])
        starts2, _n2, bits2, _st2, _a2 = self.run_pass(issues=[make_issue()], prs=[own_pr, other_pr])
        self.assertEqual(starts2, [], bits2)
        self.assertIn('issue_start_overlap=11', bits2)


class RemotePlacementAndRefusalCounts(FleetWatch3239Base):
    def test_coordinator_overload_places_fix_round_and_checks_rework_on_remote_host(self):
        caps = {'local': 4, 'hostB': 4}
        admit = {'local': LOCAL_OVERLOAD, 'hostB': FREE}
        repo_ids = {'hostB': 'id-hostB'}

        fw.begin_pass_counts()
        starts_fix, _n, bits_fix, _st, _a = self.run_pass(
            issues=[make_issue()],
            prs=[make_pr(number=9, comments=[review_fail()])],
            host_caps=caps,
            admit_by_host=admit,
            repo_ids=repo_ids,
        )
        self.assertEqual(len(starts_fix), 1, bits_fix)
        self.assertEqual(arg(starts_fix[0], '--on'), 'hostB')
        self.assertEqual(arg(starts_fix[0], '--pr'), '9')
        self.assertEqual(arg(starts_fix[0], '--repo'), REPO)
        self.assertFalse(arg(starts_fix[0], '--repo').startswith('id:'))
        self.assertIn('refused=0', fw.pass_counts_line())

        fw.begin_pass_counts()
        starts_rework, _n2, bits_rw, _st2, _a2 = self.run_pass(
            issues=[],
            prs=[make_pr(number=10, body='Closes #99', branch='me/issue-99', comments=[checks_fail()])],
            host_caps=caps,
            admit_by_host=admit,
            repo_ids=repo_ids,
        )
        self.assertEqual(len(starts_rework), 1, bits_rw)
        self.assertEqual(arg(starts_rework[0], '--on'), 'hostB')
        self.assertEqual(arg(starts_rework[0], '--pr'), '10')
        self.assertNotIn('--base-branch', starts_rework[0])
        self.assertEqual(arg(starts_rework[0], '--repo'), REPO)
        self.assertFalse(arg(starts_rework[0], '--repo').startswith('id:'))
        self.assertIn('refused=0', fw.pass_counts_line())

    def test_coordinator_full_spills_failed_checks_rework_to_remote_host(self):
        fw.begin_pass_counts()
        starts, _n, bits, _st, _a = self.run_pass(
            issues=[],
            prs=[make_pr(number=10, body='Closes #99', branch='me/issue-99', comments=[checks_fail()])],
            host_caps={'local': 4, 'hostB': 4},
            admit_by_host={'local': LOCAL_FULL, 'hostB': FREE},
            repo_ids={'hostB': 'id-hostB'},
        )
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(arg(starts[0], '--on'), 'hostB')
        self.assertEqual(arg(starts[0], '--pr'), '10')
        self.assertNotIn('--base-branch', starts[0])
        self.assertEqual(arg(starts[0], '--repo'), REPO)
        self.assertIn('refused=0', fw.pass_counts_line())

    def test_remote_placement_of_normal_issue_adds_nothing_to_refused(self):
        fw.begin_pass_counts()
        starts, _n, bits, _st, _a = self.run_pass(
            issues=[make_issue(body=BASE_BODY)],
            prs=[],
            host_caps={'local': 4, 'hostC': 4, 'hostB': 4},
            admit_by_host={'local': LOCAL_OVERLOAD, 'hostC': REMOTE_FULL, 'hostB': FREE},
            repo_ids={'hostC': 'id-hostC', 'hostB': 'id-hostB'},
        )
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(arg(starts[0], '--on'), 'hostB')
        self.assertIn('started=1', fw.pass_counts_line())
        self.assertIn('refused=0', fw.pass_counts_line())

    def test_when_no_host_has_room_nothing_starts_issue_deferred_and_refused_nonzero(self):
        for label, caps, admit, rids in (
            ('no_remote_hosts', {'local': 4}, {'local': LOCAL_OVERLOAD}, {}),
            ('all_remotes_full', {'local': 4, 'hostC': 4}, {'local': LOCAL_OVERLOAD, 'hostC': REMOTE_FULL}, {'hostC': 'id-c'}),
        ):
            with self.subTest(case=label):
                fw.begin_pass_counts()
                starts, _n, bits, state, _a = self.run_pass(
                    issues=[make_issue()],
                    prs=[make_pr(comments=[review_fail()])],
                    host_caps=caps,
                    admit_by_host=admit,
                    repo_ids=rids,
                )
                self.assertEqual(starts, [], bits)
                self.assertIn('5', state.get('issue_scan_skips', {}).get(REPO, {}), bits)
                self.assertGreater(fw._PASS.refused, 0, fw.pass_counts_line())


class NegativePaths(FleetWatch3239Base):
    def test_negative_paths_start_nothing(self):
        cases = {
            'live_builder_on_pr': (
                [make_issue()],
                [make_pr(comments=[review_fail()])],
                [{'dispatchId': 'ctx_b', 'prNumber': 9, 'role': 'fullstack-dev', 'workerState': 'running', '_repo': REPO}],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'live_verifier_on_pr': (
                [make_issue()],
                [make_pr(comments=[review_fail()])],
                [{'dispatchId': 'ctx_v', 'prNumber': 9, 'role': 'qa-sdet', 'workerState': 'running', '_repo': REPO, '_task_title': '#9|qa-sdet'}],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'draft_pr': (
                [make_issue()],
                [make_pr(draft=True, comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'needs_redesign_pr': (
                [make_issue()],
                [make_pr(labels=('needs-redesign',), comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'needs_elon_pr': (
                [make_issue()],
                [make_pr(labels=('needs-elon',), comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'two_rounds_used': (
                [make_issue()],
                [make_pr(comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_rework_rounds': {REPO: {'9': 2}}},
            ),
            'no_fix_round_heading': (
                [make_issue(body=BASE_BODY)],
                [make_pr(comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_fail_noted': {REPO: {HEAD: True}}},
            ),
            'not_ready_for_agent': (
                [make_issue(labels=('needs-triage',))],
                [make_pr(comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_fail_noted': {REPO: {HEAD: True}}},
            ),
            'hold_label_on_issue': (
                [make_issue(labels=('ready-for-agent', 'blocked'))],
                [make_pr(comments=[review_fail()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_fail_noted': {REPO: {HEAD: True}}},
            ),
            'answered_review_fail': (
                [make_issue()],
                [make_pr(comments=[review_fail(), review_pass()])],
                [],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'answered_verdict_fail': (
                [make_issue()],
                [make_pr(comments=[review_fail(label='Verdict'), review_pass(label='Verdict')])],
                [],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
            'fail_only_at_older_head': (
                [make_issue()],
                [make_pr(head=HEAD, comments=[review_fail(head=OLD)])],
                [],
                {'issue_scan_backlog_sweep_at': NOW},
            ),
        }
        for name, (issues, prs, workers, state) in cases.items():
            with self.subTest(case=name):
                starts, _n, bits, _st, _a = self.run_pass(
                    issues=issues, prs=prs, workers=workers, state=dict(state),
                )
                self.assertEqual(starts, [], (name, bits))

    def test_open_pr_without_fail_still_skips_with_open_pr(self):
        for body in (BASE_BODY, FIX_ROUND_BODY):
            with self.subTest(has_heading=(body == FIX_ROUND_BODY)):
                starts, _n, bits, state, _a = self.run_pass(
                    issues=[make_issue(body=body)],
                    prs=[make_pr(comments=[review_pass()])],
                )
                self.assertEqual(starts, [], bits)
                self.assertIn('issue_open_pr=5', bits)
                self.assertEqual(state['issue_scan_skips'][REPO]['5']['reason'], 'open_pr')


class RefusedStartRules(FleetWatch3239Base):
    def test_deferred_refusal_does_not_count_round_and_allows_retry(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        pr = make_pr(comments=[review_fail()])
        starts1, _n1, bits1, _st1, acts1 = self.run_pass(
            issues=[make_issue()],
            prs=[pr],
            state=state,
            start_result=fw.BabysitStartResult(3, 'refused by usage gate'),
        )
        self.assertEqual(len(starts1), 1)
        self.assertTrue(any(b.startswith('issue_start_deferred=5') for b in bits1), bits1)
        self.assertEqual(state.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('9', 0), 0)
        self.assertFalse(state.get('issue_scan_rework', {}).get(REPO, {}).get(HEAD))
        self.assertNotIn(HEAD, state.get('issue_scan_rework_pending', {}).get(REPO, {}))
        self.assertFalse(any('needs-triage' in cmd for cmd in acts1), acts1)

        starts2, _n2, bits2, _st2, _a2 = self.run_pass(
            issues=[make_issue()], prs=[pr], state=state,
        )
        self.assertEqual(len(starts2), 1, bits2)
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
        self.assertTrue(state['issue_scan_rework'][REPO][HEAD])

    def test_fatal_refusal_does_not_count_round_and_parks_issue(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        pr = make_pr(comments=[review_fail()])
        starts1, _n1, bits1, _st1, acts1 = self.run_pass(
            issues=[make_issue()],
            prs=[pr],
            state=state,
            start_result=fw.BabysitStartResult(1, 'fatal brief failure'),
        )
        self.assertEqual(len(starts1), 1)
        self.assertTrue(any(b.startswith('issue_start_fail=5') for b in bits1), bits1)
        self.assertEqual(state.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('9', 0), 0)
        self.assertFalse(state.get('issue_scan_rework', {}).get(REPO, {}).get(HEAD))
        self.assertNotIn(HEAD, state.get('issue_scan_rework_pending', {}).get(REPO, {}))
        self.assertTrue(any('needs-triage' in cmd for cmd in acts1), acts1)

        # Parked for this updatedAt: next pass does not retry until updated.
        starts2, _n2, bits2, _st2, _a2 = self.run_pass(
            issues=[make_issue()], prs=[pr], state=state,
        )
        self.assertEqual(starts2, [], bits2)
        self.assertIn('issue_parked=5', bits2)

    def test_branch_already_checked_out_tries_next_free_host_for_fix_round(self):
        reason = 'worker-startup: refused: PR #9 branch me/issue-5 is already checked out at /work/wt'
        state = {'issue_scan_backlog_sweep_at': NOW}

        def start_cb(cmd):
            if '--on' not in cmd:
                return fw.BabysitStartResult(2, reason)
            return fw.BabysitStartResult(0, '', 'ctx_remote_ok')

        starts, _n, bits, _st, acts = self.run_pass(
            issues=[make_issue()],
            prs=[make_pr(comments=[review_fail()])],
            state=state,
            host_caps={'local': 4, 'hostB': 4},
            admit_by_host={'local': FREE, 'hostB': FREE},
            repo_ids={'hostB': 'id-hostB'},
            start_result=start_cb,
        )
        self.assertEqual(len(starts), 2, bits)
        self.assertNotIn('--on', starts[0])
        self.assertEqual(arg(starts[1], '--on'), 'hostB')
        self.assertEqual(arg(starts[1], '--pr'), '9')
        self.assertEqual(arg(starts[1], '--repo'), REPO)
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
        self.assertTrue(state['issue_scan_rework'][REPO][HEAD])
        self.assertFalse(any('needs-triage' in cmd for cmd in acts), acts)
        self.assertIn(
            ['gh', 'issue', 'edit', '5', '--repo', REPO, '--remove-label', 'ready-for-agent'],
            acts,
        )

    def test_branch_already_checked_out_defers_without_parking_or_counting_when_no_other_host(self):
        reason = 'worker-startup: refused: PR #9 branch me/issue-5 is already checked out at /work/wt'
        state = {'issue_scan_backlog_sweep_at': NOW}
        pr = make_pr(comments=[review_fail()])

        starts1, _n1, bits1, _st1, acts1 = self.run_pass(
            issues=[make_issue()],
            prs=[pr],
            state=state,
            start_result=fw.BabysitStartResult(2, reason),
        )
        self.assertEqual(len(starts1), 1, bits1)
        self.assertTrue(any(b.startswith('issue_start_deferred=5') for b in bits1), bits1)
        self.assertFalse(any(b.startswith('issue_start_fail') for b in bits1), bits1)
        self.assertEqual(state.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('9', 0), 0)
        self.assertFalse(state.get('issue_scan_rework', {}).get(REPO, {}).get(HEAD))
        self.assertNotIn(HEAD, state.get('issue_scan_rework_pending', {}).get(REPO, {}))
        self.assertEqual(acts1, [])
        self.assertFalse(state.get('parked'))

        # A later pass succeeds once the checkout clears.
        starts2, _n2, bits2, _st2, acts2 = self.run_pass(
            issues=[make_issue()], prs=[pr], state=state,
        )
        self.assertEqual(len(starts2), 1, bits2)
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
        self.assertIn(
            ['gh', 'issue', 'edit', '5', '--repo', REPO, '--remove-label', 'ready-for-agent'],
            acts2,
        )

    def test_branch_already_checked_out_on_remote_rework_falls_back_to_next_host_or_defers(self):
        reason = 'worker-startup: refused: PR #10 branch me/issue-99 is already checked out at /work/wt'
        pr = make_pr(number=10, body='Closes #99', branch='me/issue-99', comments=[checks_fail()])

        def start_cb(cmd):
            if arg(cmd, '--on') == 'hostB':
                return fw.BabysitStartResult(2, reason)
            return fw.BabysitStartResult(0, '', 'ctx_rw_c')

        state = {'issue_scan_backlog_sweep_at': NOW}
        starts, _n, bits, _st, _a = self.run_pass(
            issues=[],
            prs=[pr],
            state=state,
            host_caps={'local': 4, 'hostB': 4, 'hostC': 4},
            admit_by_host={'local': LOCAL_OVERLOAD, 'hostB': FREE, 'hostC': FREE},
            repo_ids={'hostB': 'id-hostB', 'hostC': 'id-hostC'},
            start_result=start_cb,
        )
        self.assertEqual(len(starts), 2, bits)
        self.assertEqual(arg(starts[0], '--on'), 'hostB')
        self.assertEqual(arg(starts[1], '--on'), 'hostC')
        self.assertEqual(arg(starts[1], '--pr'), '10')
        self.assertEqual(arg(starts[1], '--repo'), REPO)
        self.assertNotIn('--base-branch', starts[1])
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['10'], 1)

        # When every free host refuses with already checked out, defer without parking or counting a round.
        state2 = {'issue_scan_backlog_sweep_at': NOW}
        starts2, _n2, bits2, _st2, _a2 = self.run_pass(
            issues=[],
            prs=[pr],
            state=state2,
            host_caps={'local': 4, 'hostB': 4},
            admit_by_host={'local': LOCAL_OVERLOAD, 'hostB': FREE},
            repo_ids={'hostB': 'id-hostB'},
            start_result=fw.BabysitStartResult(2, reason),
        )
        self.assertEqual(len(starts2), 1, bits2)
        self.assertTrue(any(b.startswith('rework_deferred=10') for b in bits2), bits2)
        self.assertEqual(state2.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('10', 0), 0)
        self.assertFalse(state2.get('parked'))

    def test_killed_pass_stale_pending_mark_recovers_after_expiry(self):
        """A pass killed mid-start leaves only issue_scan_pending (not rework_pending); after 600s it recovers."""
        state = {'issue_scan_backlog_sweep_at': NOW}
        pr = make_pr(comments=[review_fail()])

        def crash_mid_start(_cmd):
            raise RuntimeError('simulated pass kill')

        with self.assertRaises(RuntimeError):
            self.run_pass(issues=[make_issue()], prs=[pr], state=state, start_result=crash_mid_start)
        # No permanent rework_pending mark was written, and error cleanup cleared issue_scan_pending.
        self.assertNotIn(HEAD, state.get('issue_scan_rework_pending', {}).get(REPO, {}))
        self.assertEqual(state.get('issue_scan_rework_rounds', {}).get(REPO, {}).get('9', 0), 0)

        # Simulate a hard SIGTERM kill that persisted issue_scan_pending before exit without running cleanup.
        state['issue_scan_pending'] = {REPO: [5]}
        state['issue_scan_pending_at'] = {REPO: {'5': NOW}}

        # Within the 600s pending window, the issue is held as claimed.
        starts_during, _n1, bits1, _st1, _a1 = self.run_pass(
            issues=[make_issue()], prs=[pr], state=state, now=NOW + 60,
        )
        self.assertEqual(starts_during, [], bits1)
        self.assertEqual(state['issue_scan_skips'][REPO]['5']['reason'], 'claimed')

        # After 600s, issue_scan_pending expires and the fix round starts automatically.
        starts_after, _n2, bits2, _st2, _a2 = self.run_pass(
            issues=[make_issue()], prs=[pr], state=state, now=NOW + fw.ISSUE_PENDING_STALE_SECONDS + 1,
        )
        self.assertEqual(len(starts_after), 1, bits2)
        self.assertEqual(arg(starts_after[0], '--pr'), '9')
        self.assertEqual(state['issue_scan_rework_rounds'][REPO]['9'], 1)
        self.assertTrue(state['issue_scan_rework'][REPO][HEAD])


if __name__ == '__main__':
    unittest.main()
