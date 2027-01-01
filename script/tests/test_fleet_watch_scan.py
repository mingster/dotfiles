import importlib.util
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
_env_spec = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
fleet_env = importlib.util.module_from_spec(_env_spec)
_env_spec.loader.exec_module(fleet_env)

REPO = 'owner/app'
OTHER_REPO = 'owner/other'
NOW = 1_700_000_000.0
FIXTURE = Path(__file__).parent / 'fixtures' / 'gh_issue_list_ready.json'


def issue(number, labels=None, body='', comments=None, created=None, blocked=False, blocker_state='OPEN'):
    labels = labels or []
    created = created or '2026-01-01T00:00:00Z'
    row = {
        'number': number,
        'title': 'ticket %d' % number,
        'body': body,
        'labels': [{'name': n} for n in labels],
        'comments': comments or [],
        'createdAt': created,
    }
    if blocked:
        row['blockedBy'] = {
            'nodes': [{'number': 99, 'state': blocker_state}],
            'totalCount': 1,
        }
    return row


def pr(number, head='a' * 40, checks=(), comments=(), branch='feature/pr', labels=(), draft=False):
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': draft,
        'headRefOid': head,
        'headRefName': branch,
        'statusCheckRollup': list(checks),
        'comments': list(comments),
        'labels': [{'name': n} for n in labels],
    }


def author_worker(number, branch, worktree='/tmp/wt', dispatch='ctx_author'):
    return {
        'dispatchId': dispatch,
        'githubPullRequestNumber': number,
        'headRefName': branch,
        'projection': {
            'provider': {'id': 'claude', 'model': 'sonnet'},
            'workspace': {'path': worktree},
            'runId': 'run_x',
        },
    }


class IssueEligibility(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_ready_label_and_acceptance_required(self):
        good = issue(1, ['ready-for-agent'], '## Acceptance criteria\n- x')
        self.assertTrue(fw.issue_scan_eligible(good))
        self.assertFalse(fw.issue_scan_eligible(issue(2, ['ready-for-agent'], 'no criteria')))
        self.assertFalse(fw.issue_scan_eligible(issue(3, [], '## Acceptance criteria\n- x')))

    def test_acceptance_may_live_in_comments(self):
        self.assertTrue(fw.issue_scan_eligible(issue(1, ['ready-for-agent'], '', comments=[{'body': '## Acceptance criteria\n- y'}])))

    def test_blocked_issues_never_eligible(self):
        self.assertFalse(fw.issue_scan_eligible(issue(1, ['ready-for-agent'], '## Acceptance criteria\n- x', blocked=True)))

    def test_closed_blocker_does_not_block(self):
        row = issue(1, ['ready-for-agent'], '## Acceptance criteria\n- x', blocked=True, blocker_state='CLOSED')
        self.assertTrue(fw.issue_scan_eligible(row))


class FetchReadyIssues(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_command_requests_blocked_by_not_is_blocked(self):
        calls = []

        def fake_run(command, **kwargs):
            calls.append(command)
            return subprocess.CompletedProcess(command, 0, stdout='[]')

        fw.fetch_ready_issues(REPO, run=fake_run)
        json_fields = calls[0][calls[0].index('--json') + 1]
        self.assertIn('blockedBy', json_fields)
        self.assertNotIn('isBlocked', json_fields)

    def test_parses_recorded_live_list_json(self):
        raw = FIXTURE.read_text(encoding='utf-8')
        rows = json.loads(raw)
        self.assertTrue(rows)
        self.assertIn('blockedBy', rows[0])

        def fake_run(command, **kwargs):
            return subprocess.CompletedProcess(command, 0, stdout=raw)

        result = fw.fetch_ready_issues(REPO, run=fake_run)
        self.assertEqual(len(result), 1)
        self.assertTrue(fw.issue_scan_eligible(result[0]))


class ReceiptAtHead(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_checks_fail_then_pass_with_main(self):
        head = '0' * 40
        main = '1' * 40
        row = pr(1, head=head, comments=[
            {'body': 'Checks: FAIL head=%s' % head, 'createdAt': '2026-11-05T10:00:00Z'},
            {'body': 'Checks: PASS head=%s main=%s' % (head, main), 'createdAt': '2026-11-05T10:05:00Z'},
        ])
        self.assertFalse(fw.checks_fail_at_head(row))
        self.assertTrue(fw.checks_pass_at_head(row))

    def test_checks_pass_then_fail_with_main(self):
        head = '2' * 40
        main = '3' * 40
        row = pr(2, head=head, comments=[
            {'body': 'Checks: PASS head=%s main=%s' % (head, main), 'createdAt': '2026-11-05T10:00:00Z'},
            {'body': 'Checks: FAIL head=%s' % head, 'createdAt': '2026-11-05T10:05:00Z'},
        ])
        self.assertTrue(fw.checks_fail_at_head(row))
        self.assertFalse(fw.checks_pass_at_head(row))

    def test_review_fail_then_pass_by_created_at(self):
        head = '4' * 40
        row = pr(3, head=head, comments=[
            {'body': 'Review: FAIL head=%s' % head, 'createdAt': '2026-11-05T10:05:00Z'},
            {'body': 'Review: PASS head=%s' % head, 'createdAt': '2026-11-05T10:00:00Z'},
        ])
        self.assertTrue(fw.review_failed_at_head(row))

    def test_review_pass_then_fail_by_created_at(self):
        head = '5' * 40
        row = pr(4, head=head, comments=[
            {'body': 'Review: PASS head=%s' % head, 'createdAt': '2026-11-05T10:00:00Z'},
            {'body': 'Review: FAIL head=%s' % head, 'createdAt': '2026-11-05T10:05:00Z'},
        ])
        self.assertTrue(fw.review_failed_at_head(row))


class ReviewAtHead(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_later_pass_verdict_cancels_rework(self):
        head = 'e' * 40
        row = pr(3, head=head, comments=[
            {'body': 'Verdict: FAIL head=%s x' % head, 'createdAt': '2026-11-05T10:00:00Z'},
            {'body': 'Verdict: PASS head=%s y' % head, 'createdAt': '2026-11-05T10:05:00Z'},
        ])
        self.assertFalse(fw.review_failed_at_head(row))

    def test_verdict_pass_does_not_clear_review_fail(self):
        head = 'd' * 40
        row = pr(3, head=head, comments=[
            {'body': 'Checks: PASS head=%s' % head, 'createdAt': '2026-11-08T09:00:00Z'},
            {'body': 'Review: FAIL head=%s' % head, 'createdAt': '2026-11-08T10:00:00Z'},
            {'body': 'Verdict: PASS head=%s verifier=x author=y' % head, 'createdAt': '2026-11-08T11:00:00Z'},
        ])
        self.assertTrue(fw.review_failed_at_head(row))
        self.assertTrue(fw.rework_needed_at_head(row, {}, REPO))

    def test_review_check_success_cancels_failure(self):
        head = 'f' * 40
        row = pr(4, head=head, checks=[
            {'context': 'review', 'conclusion': 'FAILURE'},
            {'context': 'review', 'conclusion': 'SUCCESS'},
        ])
        self.assertFalse(fw.review_failed_at_head(row))

    def test_checks_receipt_does_not_hide_verdict(self):
        head = 'a' * 40
        other = 'b' * 40
        row = pr(5, head=head, comments=[
            {'body': 'Verdict: PASS head=%s' % head},
            {'body': 'Checks: PASS head=%s main=%s' % (head, other)},
        ])
        self.assertTrue(fw.review_verdict_at_head(row))

    def test_review_fail_comment_triggers_rework(self):
        head = 'c' * 40
        row = pr(5, head=head, comments=[
            {'body': 'Checks: PASS head=%s' % head},
            {'body': 'Review: FAIL head=%s' % head},
        ])
        self.assertTrue(fw.review_failed_at_head(row))

    def test_review_pass_cancels_fail(self):
        head = 'h' * 40
        row = pr(6, head=head, comments=[
            {'body': 'Review: FAIL head=%s' % head},
            {'body': 'Review: PASS head=%s' % head},
        ])
        self.assertFalse(fw.review_failed_at_head(row))


class FetchPrsFields(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_json_includes_head_ref_and_labels(self):
        calls = []

        def fake_run(command, **kwargs):
            calls.append(command)
            return subprocess.CompletedProcess(command, 0, stdout='[]')

        orig = fw.subprocess.run
        fw.subprocess.run = fake_run
        try:
            fw.fetch_prs(REPO)
            fields = calls[0][calls[0].index('--json') + 1]
            self.assertIn('headRefName', fields)
            self.assertIn('labels', fields)
            self.assertIn('isDraft', fields)
        finally:
            fw.subprocess.run = orig


class BuildReworkCommand(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    CONFIG = {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_x',
            'from_terminal': 'term_coord',
            'host': 'local',
            'repo_roots': {REPO: '/tmp/app'},
        },
    }

    def test_base_branch_and_failure_excerpt(self):
        head = 'a' * 40
        row = pr(8, head=head, branch='mingster/issue-677', comments=[
            {'body': 'Checks: FAIL head=%s\nlint broke' % head},
        ])
        row['files'] = [{'path': 'script/x.sh'}]
        cmd = fw.build_rework_start_command(self.CONFIG, REPO, row)
        self.assertIn('--base-branch', cmd)
        self.assertIn('origin/mingster/issue-677', cmd)
        spec = cmd[cmd.index('--spec') + 1]
        text = Path(spec).read_text(encoding='utf-8')
        self.assertIn('lint broke', text)
        self.assertIn('the failing check passes', text)
        self.assertIn('files outside this PR', text)
        self.assertIn('worker_done', text)
        lint = Path(__file__).parent.parent / 'brief-lint.sh'
        proc = subprocess.run(['bash', str(lint), spec], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


class ReworkBriefKeepsFailure(unittest.TestCase):
    """#1684: a long Verdict FAIL or Checks FAIL keeps its failure section and step name in the brief."""
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    CONFIG = BuildReworkCommand.CONFIG
    HEAD = 'b' * 40

    def brief(self, body, url='https://github.com/o/r/pull/9#issuecomment-1'):
        row = pr(9, head=self.HEAD, branch='mingster/issue-1', comments=[{'body': body, 'url': url}])
        cmd = fw.build_rework_start_command(self.CONFIG, REPO, row)
        return Path(cmd[cmd.index('--spec') + 1]).read_text(encoding='utf-8')

    def test_long_verdict_fail_keeps_failure_section_and_link(self):
        body = 'Verdict: FAIL head=%s\n' % self.HEAD + 'finding line\n' * 1500 + '## Failure\nREAL ERROR LINE\n'
        self.assertGreater(len(body), 8000)
        text = self.brief(body)
        self.assertIn('REAL ERROR LINE', text)
        self.assertIn('issuecomment-1', text)

    def test_checks_fail_names_step_and_last_40_lines(self):
        noise = ''.join('noise %d\n' % i for i in range(3000))
        body = ('Checks: FAIL head=%s\n\nCommand: bash ok.sh\nResult: exit 0\nDuration: 1s\n\n'
                'Command: bash script/broken-step.sh\n%sREAL ERROR LINE\nResult: exit 1; remaining checks stopped\n'
                % (self.HEAD, noise))
        text = self.brief(body)
        self.assertIn('Failing step: bash script/broken-step.sh', text)
        self.assertIn('REAL ERROR LINE', text)
        self.assertNotIn('noise 100\n', text.split('Failing step:')[1].split('\n\n')[0])
        self.assertIn('noise 2999', text)


    def test_cut_receipt_and_retried_step(self):
        cut = ('Checks: FAIL head=%s\n\nResult: exit 1; remaining checks stopped\nDuration: 3s\n'
               'Command: bash first.sh\nCommand: bash last-step.sh\nREAL ERROR LINE\n[... 9 lines omitted]\n'
               'Total: 9s\n' % self.HEAD)
        text = self.brief(cut)
        self.assertIn('Failing step: bash last-step.sh', text)
        self.assertIn('REAL ERROR LINE', text)
        retried = ('Checks: FAIL head=%s\n\nCommand: tsc\nkilled\nResult: exit 137; retryable infra failure; '
                   'retrying once when load drops\nDuration: 1s\nResult: exit 0\nDuration: 2s\n\n'
                   'Command: bash real-fail.sh\nboom\nResult: exit 1; remaining checks stopped\n' % self.HEAD)
        self.assertIn('Failing step: bash real-fail.sh', self.brief(retried))


class IssueScanOrder(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    def test_p0_before_p1_before_oldest(self):
        rows = [
            issue(3, ['ready-for-agent', 'P1'], '## Acceptance criteria\n- x', created='2026-01-03T00:00:00Z'),
            issue(1, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x', created='2026-01-01T00:00:00Z'),
            issue(2, ['ready-for-agent'], '## Acceptance criteria\n- x', created='2026-01-02T00:00:00Z'),
            issue(4, ['ready-for-agent', 'P1'], '## Acceptance criteria\n- x', created='2026-01-01T12:00:00Z'),
        ]
        ordered = fw.issue_scan_sorted_eligible(rows)
        self.assertEqual([r['number'] for r in ordered], [1, 4, 3, 2])

    def test_p0_unblock_count_beats_older_leaf_p0(self):
        leaf_old = issue(18673, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x', created='2026-01-01T00:00:00Z')
        unblocker = issue(18685, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x', created='2026-01-02T00:00:00Z')
        dep1 = issue(18683, ['ready-for-agent', 'P0'], 'Blocked by: #18685\n## Acceptance criteria\n- x', created='2026-01-03T00:00:00Z')
        dep2 = issue(18684, ['ready-for-agent', 'P0'], 'Blocked by: #18685\n## Acceptance criteria\n- x', created='2026-01-04T00:00:00Z')
        closed_dep = dict(
            issue(18690, ['P0'], 'Blocked by: #18673\n## Acceptance criteria\n- x', created='2026-01-05T00:00:00Z'),
            state='CLOSED',
        )
        deploy_dep = issue(18691, ['P0'], 'Blocked by deploy: owner/repo@abcdef1\nBlocked by: #18673', created='2026-01-06T00:00:00Z')
        all_rows = [leaf_old, unblocker, dep1, dep2, closed_dep, deploy_dep]
        counts = fw.issue_unblock_counts(all_rows, repo=REPO)
        self.assertEqual(counts[(REPO, 18685)], 2)
        self.assertEqual(counts[(REPO, 18673)], 1)
        ordered = fw.issue_scan_sorted_eligible(all_rows)
        self.assertEqual([r['number'] for r in ordered], [18685, 18673, 18683, 18684])
        queue = fw.order_candidates_multilane(
            [(REPO, leaf_old), (REPO, unblocker)], {}, [REPO], unblock_counts=counts,
        )
        self.assertEqual([r['number'] for _repo, r in queue], [18685, 18673])

    def test_non_p0_ignores_unblock_count(self):
        old_p1 = issue(10, ['ready-for-agent', 'P1'], '## Acceptance criteria\n- x', created='2026-01-01T00:00:00Z')
        new_p1 = issue(11, ['ready-for-agent', 'P1'], '## Acceptance criteria\n- x', created='2026-01-02T00:00:00Z')
        dep = issue(12, ['ready-for-agent', 'P1'], 'Blocked by: #11\n## Acceptance criteria\n- x', created='2026-01-03T00:00:00Z')
        ordered = fw.issue_scan_sorted_eligible([old_p1, new_p1, dep])
        self.assertEqual([r['number'] for r in ordered], [10, 11, 12])

    def test_p0_routes_to_strong_on_attempt_one(self):
        self.assertEqual(
            fw.issue_scan_route(issue(1, ['ready-for-agent', 'P0'])),
            ('fullstack-dev', 'fullstack-dev', 'strong'),
        )
        self.assertEqual(
            fw.issue_scan_route(issue(2, ['ready-for-agent', 'P0', 'size:S'])),
            ('fullstack-dev', 'fullstack-dev', 'strong'),
        )
        self.assertEqual(
            fw.issue_scan_route(issue(3, ['ready-for-agent', 'bug'])),
            ('fullstack-dev', 'fullstack-dev', 'strong'),
        )
        self.assertEqual(
            fw.issue_scan_route(issue(4, ['ready-for-agent', 'size:S'])),
            ('fullstack-dev-small', 'fullstack-dev-small', None),
        )
        with tempfile.TemporaryDirectory() as root:
            cfg = {'issue_scan': {'run': 'r1', 'repos': [REPO], 'repo_roots': {REPO: root}}}
            p0_issue = issue(77, ['ready-for-agent', 'P0', 'size:S'], '## Acceptance criteria\n- x')
            with patch.object(fw, '_issue_scan_repo_root', return_value=root), \
                 patch.object(fw, '_write_issue_scan_spec', return_value=os.path.join(root, 'spec.md')):
                cmd = fw.build_issue_start_command(cfg, REPO, p0_issue)
        self.assertIn('--tier', cmd)
        self.assertEqual(cmd[cmd.index('--tier') + 1], 'strong')
        self.assertNotIn('--bounded', cmd)

    def test_rework_needs_strong_on_p0_round_one(self):
        p0_pr = {'number': 9, 'body': '', 'labels': [{'name': 'P0'}]}
        bug_pr = {'number': 10, 'body': '', 'labels': [{'name': 'bug'}]}
        plain_pr = {'number': 11, 'body': '', 'labels': [{'name': 'P2'}]}
        self.assertTrue(fw.rework_needs_strong(REPO, p0_pr, 0))
        self.assertTrue(fw.rework_needs_strong(REPO, bug_pr, 0))
        self.assertFalse(fw.rework_needs_strong(REPO, plain_pr, 0))


class IssueScanPass(unittest.TestCase):
    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)

    CONFIG = {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_x',
            'from_terminal': 'term_coord',
            'host': 'local',
            'agent': 'cursor',
            'model': 'm1',
            'rework_agent': 'cursor',
            'rework_model': 'm1',
            'repo_roots': {REPO: '/tmp/app'},
        },
        'host_caps': {'local': 4},
        'work_order': None,  # off: these scans test other behaviour, not the 12 / 18 / 18 defaults (#2695)
    }

    def run_pass(
        self, state, issues_by_repo=None, starts=None, gate_ok=True, admitted=True,
        prs_by_repo=None, inventory_ok=True, start_rc=0, workers=None, persist=None,
        admit_occupied=0, host_cap=4, detached=None, checks_locked=False, config=None,
        workflow_watch_prior=None, suppress_backlog_sweep=True,
    ):
        cfg = config or self.CONFIG
        issues_by_repo = issues_by_repo or {}
        if suppress_backlog_sweep and 'issue_scan_backlog_sweep_at' not in state:
            state['issue_scan_backlog_sweep_at'] = NOW
        prs_by_repo = prs_by_repo or {}
        starts = starts if starts is not None else []
        persists = persist if persist is not None else []
        workers = [] if workers is None else workers

        def list_issues(repo):
            return issues_by_repo.get(repo, [])

        def fetch_prs(repo):
            return prs_by_repo.get(repo, [])

        def gate_check(_cfg):
            return gate_ok

        def admit(_host, _cfg, _workers):
            return {
                'admitted': admitted,
                'occupied': admit_occupied,
            }

        detached_starts = []

        def start_worker(command):
            starts.append(command)
            return start_rc

        def start_detached(command, extra_env=None):
            if detached is True:
                detached_starts.append((command, extra_env))
            return 0

        def persist_state():
            persists.append(True)

        notices, log = fw.issue_scan_pass(
            cfg, state, NOW, workers,
            list_issues=list_issues, pr_fetch=fetch_prs,
            gate_check=gate_check, admit_fn=admit, start_worker=start_worker,
            inventory_ok=inventory_ok, persist_state=persist_state,
            start_detached=start_detached,
            checks_lock_live=(lambda _root: True) if checks_locked else None,
            workflow_watch_prior=workflow_watch_prior,
            pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
        )
        if detached is True:
            starts.extend([row[0] for row in detached_starts])
        return notices, log, starts, persists

    def test_disabled_starts_nothing(self):
        cfg = {'issue_scan': {'enabled': False}}
        notices, log = fw.issue_scan_pass(cfg, {}, NOW, [])
        self.assertEqual(notices, [])
        self.assertEqual(log, ['issue_scan_off'])

    def test_enabled_false_checks_and_ships_without_starting_issues(self):
        head = 'f' * 40
        ship_head = '9' * 40
        issues = {REPO: [issue(4, ['ready-for-agent'], self.VALID_BRIEF)]}
        ship_row = {
            'number': 8, 'state': 'OPEN', 'isDraft': False, 'headRefOid': ship_head, 'headRefName': 'ship',
            'statusCheckRollup': [{'name': 'checks', 'conclusion': 'SUCCESS', 'status': 'COMPLETED'}],
            'comments': [{'body': 'Review: PASS head=%s model=opus' % ship_head}],
            'labels': [], 'mergeable': 'MERGEABLE',
            'files': [{'path': 'script/tests/test_x.py', 'additions': 20, 'deletions': 0}],
            'body': '## Self-check\n$ bash script/checks-local.sh\nexit 0\nBuilder: agent=claude model=sonnet',
        }
        with tempfile.TemporaryDirectory() as td:
            wt = os.path.join(td, 'wt')
            subprocess.run(['git', 'init', '-q', wt], check=True)
            cfg = json.loads(json.dumps(self.CONFIG))
            cfg['issue_scan']['enabled'] = False
            cfg['issue_scan']['repo_roots'] = {REPO: wt}
            _, log, starts, _ = self.run_pass(
                {}, issues, prs_by_repo={REPO: [pr(33, head=head), ship_row]}, detached=True, config=cfg,
            )
        joined = ','.join(log)
        self.assertIn('head_checks_start=' + head[:8], joined)
        self.assertIn('ship_start=' + ship_head[:8], joined)
        self.assertIn('issue_scan_off', log)
        self.assertFalse([bit for bit in log if bit.startswith('issue_start=')], log)
        self.assertTrue(any('head-checks.sh' in ' '.join(cmd) for cmd in starts), starts)
        self.assertTrue(any('ship.sh' in ' '.join(cmd) for cmd in starts), starts)
        self.assertFalse(any('--spec' in cmd and 'issue' in ' '.join(cmd) for cmd in starts), starts)

    def test_a_drain_starts_no_rework_worker(self):
        head = '1' * 40
        prs = {REPO: [pr(9, head=head, comments=[{'body': 'Checks: FAIL head=%s' % head}])]}
        for enabled, started in ((True, 1), (False, 0)):
            cfg = json.loads(json.dumps(self.CONFIG))
            cfg['issue_scan']['enabled'] = enabled
            state = {}
            _, log, starts, _ = self.run_pass(state, prs_by_repo=prs, config=cfg)
            self.assertEqual(len(starts), started, (enabled, log))
            self.assertEqual('rework_drained=9' in log, not enabled, log)
        # Nothing is recorded during the drain, so the rework starts once it ends.
        _, log, starts, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(len(starts), 1, log)

    def test_a_drain_keeps_tier_0_and_small_prs_waiting_for_the_auto_ship(self):
        from test_fleet_watch_1730 import PICK, SMALL_CODE, TEST_FILES, pr as tier_pr, scan_config
        from test_fleet_watch_1730 import REPO as TIER_REPO
        small = tier_pr(2, SMALL_CODE)
        small['body'] += '\nCloses #5'  # the size comes from the closing issue's labels
        starts = []
        sized = patch.object(fw, 'issue_label_names_or_none', return_value=['size:S'])
        with tempfile.TemporaryDirectory() as root, sized:
            config = scan_config(root)
            config['issue_scan']['enabled'] = False
            self.assertTrue(fw.tier0_auto_ship_on(config, TIER_REPO))
            _n, lines, _log = fw.babysit_pass(
                config, {}, [], pr_fetch=lambda _r: [tier_pr(1, TEST_FILES), small],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
                pick=PICK, owner_check=lambda _pr, **_kw: None,
            )
        self.assertEqual(starts, [], lines)
        self.assertTrue(any('tier0-ship' in line for line in lines), lines)
        self.assertTrue(any('skip' in line and 'size-s' in line for line in lines), lines)

    def test_a_scan_with_no_enabled_key_does_not_auto_ship(self):
        self.assertFalse(fw.tier0_auto_ship_on({'issue_scan': {'repos': [REPO]}}, REPO))

    def test_no_config_starts_nothing(self):
        notices, log = fw.issue_scan_pass({}, {}, NOW, [])
        self.assertEqual(notices, [])
        self.assertEqual(log, ['issue_scan_off'])

    def test_empty_queue_starts_one_backlog_sweep(self):
        state = {}
        _, log, starts, _ = self.run_pass(state, {REPO: []}, suppress_backlog_sweep=False)
        self.assertEqual([cmd[cmd.index('--title') + 1] for cmd in starts], ['#0|architect-pm'])
        self.assertIn('backlog sweep', Path(starts[0][starts[0].index('--spec') + 1]).read_text(encoding='utf-8'))
        self.assertIn('backlog_sweep_start=architect-pm', log)
        self.assertNotIn('sales-marketing', ','.join(log))

    def test_queue_of_three_skips_backlog_sweep(self):
        state = {}
        issues = {
            REPO: [
                issue(i, ['ready-for-agent'], 'no acceptance') for i in range(1, 4)
            ],
        }
        _, log, starts, _ = self.run_pass(state, issues, suppress_backlog_sweep=False)
        self.assertEqual(starts, [])
        self.assertIn('backlog_sweep_skip_queue', ','.join(log))

    def test_queue_of_two_with_pending_builder_starts_backlog_sweep_when_seat_is_free(self):
        state = {'issue_scan_pending': {REPO: [99]}}
        issues = {
            REPO: [
                issue(i, ['ready-for-agent'], 'no acceptance') for i in range(1, 3)
            ],
        }
        cfg_two = {**self.CONFIG, 'host_caps': {'local': 2}}
        _, log, starts, _ = self.run_pass(state, issues, config=cfg_two, suppress_backlog_sweep=False)
        self.assertEqual([cmd[cmd.index('--title') + 1] for cmd in starts], ['#0|architect-pm'])
        self.assertIn('backlog_sweep_start=architect-pm', log)

        state_full = {'issue_scan_pending': {REPO: [99]}}
        cfg_one = {**self.CONFIG, 'host_caps': {'local': 1}}
        _, log_full, starts_full, _ = self.run_pass(state_full, issues, config=cfg_one, suppress_backlog_sweep=False)
        self.assertEqual(starts_full, [])
        self.assertIn('backlog_sweep_skip_load', ','.join(log_full))

    def test_recent_backlog_sweep_skips_a_second_one(self):
        state = {'issue_scan_backlog_sweep_at': NOW - 300}
        _, log, starts, _ = self.run_pass(state, {REPO: []}, suppress_backlog_sweep=False)
        self.assertEqual(starts, [])
        self.assertIn('backlog_sweep_skip_recent', ','.join(log))

    def test_empty_queue_lists_issues_once_for_backlog_sweep(self):
        calls = []

        def list_issues(repo):
            calls.append(repo)
            return []

        state = {}
        fw.issue_scan_pass(
            self.CONFIG, state, NOW, [],
            list_issues=list_issues,
            gate_check=lambda _cfg: True,
            admit_fn=lambda _host, _cfg, _workers: {'admitted': True, 'occupied': 0},
            start_worker=lambda _cmd: 0,
            inventory_ok=True,
            pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
        )
        self.assertEqual(calls, [REPO])

    def test_failed_backlog_sweep_retries_on_the_next_pass(self):
        state = {}
        _, log, starts, _ = self.run_pass(state, {REPO: []}, start_rc=1, suppress_backlog_sweep=False)
        self.assertEqual(len(starts), 1)
        self.assertIn('backlog_sweep_fail=architect-pm', log)
        self.assertNotIn('issue_scan_backlog_sweep_at', state)
        _, log, starts, _ = self.run_pass(state, {REPO: []}, suppress_backlog_sweep=False)
        self.assertEqual(len(starts), 1)
        self.assertIn('backlog_sweep_start=architect-pm', log)
        self.assertEqual(state['issue_scan_backlog_sweep_at'], NOW)

    VALID_BRIEF = (
        'Refs owner/app#9\n\n'
        '## Acceptance\n'
        '- [ ] prove it\n\n'
        '## Out of scope\n'
        'other files\n\n## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n'
        '## Verify\n'
        'bash script/checks-local.sh\n\n'
        '## Finish\n'
        'Self-review, run orca worktree set --worktree active --workspace-status in-review, then worker_done.\n'
    )

    def test_eligible_issue_starts_once(self):
        state = {}
        issues = {
            REPO: [issue(9, ['ready-for-agent'], self.VALID_BRIEF)],
        }
        _, log, starts, _ = self.run_pass(state, issues)
        self.assertEqual(len(starts), 1)
        joined = ' '.join(starts[0])
        self.assertIn('worker-startup', joined)
        self.assertIn('--run', starts[0])
        self.assertIn('run_x', starts[0])
        spec_path = starts[0][starts[0].index('--spec') + 1]
        self.assertIn(self.VALID_BRIEF.rstrip(), Path(spec_path).read_text(encoding='utf-8'))
        _, log2, starts2, _ = self.run_pass(state, issues)
        self.assertEqual(starts2, [])
        self.assertIn('issue_scan_none', log2)

    def test_incomplete_issue_brief_comments_once_and_relabels_each_pass(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        bad_issue = issue(19, ['ready-for-agent'], '## Acceptance criteria\n- prove it')
        issues = {REPO: [bad_issue]}
        starts = []
        gh_calls = []

        def act(command):
            gh_calls.append(command)
            return 0

        for _ in range(2):
            fw.issue_scan_pass(
                self.CONFIG, state, NOW, [],
                list_issues=lambda repo: issues.get(repo, []),
                pr_fetch=lambda _repo: [],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                act=act,
            )
        self.assertEqual(starts, [])
        edits = [c for c in gh_calls if c[:3] == ['gh', 'issue', 'edit']]
        comments = [c for c in gh_calls if c[:3] == ['gh', 'issue', 'comment']]
        self.assertEqual(len(edits), 2, gh_calls)
        self.assertIn('needs-triage', edits[0])
        self.assertIn('needs-triage', edits[1])
        self.assertEqual(len(comments), 1, gh_calls)
        body = comments[0][comments[0].index('--body') + 1]
        self.assertTrue(body.splitlines()[0].startswith('brief-lint: '), body)
        self.assertIn('Out of scope', body.splitlines()[0])
        for present in ('Refs', 'Acceptance', 'Finish'):
            self.assertNotIn(present, body.splitlines()[0])

    def test_agent_brief_template_issue_starts(self):
        body = (
            '## Agent Brief\n\n'
            '**Category:** bug\n'
            '**Summary:** fix it\n\n'
            '**Acceptance criteria:**\n'
            '- [ ] it is fixed\n\n'
            '**Done condition:** command output\n\n'
            '**Out of scope:**\n'
            '- other files\n'
            '**Allowed files:** src/x.sh\n'
            'Grill approved: fixture\n'
        )
        state = {}
        issues = {REPO: [issue(21, ['ready-for-agent'], body)]}
        _, _, starts, _ = self.run_pass(state, issues)
        self.assertEqual(len(starts), 1)
        spec = Path(starts[0][starts[0].index('--spec') + 1]).read_text(encoding='utf-8')
        self.assertRegex(spec.splitlines()[0], r'^Read .+poteto-mode/worker\.md before anything else\.$')
        self.assertIn('\nRead these files before any work:\n', spec)
        self.assertIn('Refs %s#21\n' % REPO, spec)
        self.assertLess(spec.find('Read these files'), spec.find('Refs %s#21' % REPO))
        self.assertIn('## Verify\n', spec)
        self.assertIn('## Finish\n', spec)

    def test_agent_brief_comment_is_the_worker_brief(self):
        row = issue(22, ['ready-for-agent'], 'original report, no criteria')
        row['comments'] = [
            {'body': 'old\n**Acceptance criteria:**\n- [ ] old item\n**Out of scope:**\n- x'},
            {'body': '## Agent Brief\n**Acceptance criteria:**\n- [ ] new item\n**Out of scope:**\n- y\n**Allowed files:** src/x.sh\nGrill approved: fixture'},
        ]
        _, _, starts, _ = self.run_pass({}, {REPO: [row]})
        self.assertEqual(len(starts), 1)
        spec = Path(starts[0][starts[0].index('--spec') + 1]).read_text(encoding='utf-8')
        self.assertIn('new item', spec)
        self.assertNotIn('old item', spec)
        self.assertNotIn('original report', spec)

    def test_ineligible_never_starts(self):
        state = {}
        issues = {
            REPO: [
                issue(1, ['ready-for-agent'], 'no section'),
                issue(2, [], '## Acceptance criteria\n- x'),
                issue(3, ['ready-for-agent'], '## Acceptance criteria\n- x', blocked=True),
            ],
        }
        _, _, starts, _ = self.run_pass(state, issues)
        self.assertEqual(starts, [])

    def test_gate_refusal_starts_nothing(self):
        state = {}
        issues = {REPO: [issue(1, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x')]}
        _, log, starts, _ = self.run_pass(state, issues, gate_ok=False)
        self.assertEqual(starts, [])
        self.assertTrue(any(str(bit).startswith('issue_scan_gate=') for bit in log), log)
        self.assertNotIn('issue_scan_gate', log)

    def test_load_refusal_starts_nothing(self):
        state = {}
        issues = {REPO: [issue(1, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x')]}
        _, log, starts, _ = self.run_pass(state, issues, admitted=False)
        self.assertEqual(starts, [])
        self.assertIn('issue_scan_load', log)

    def test_priority_order_starts_best_first(self):
        state = {}
        issues = {
            REPO: [
                issue(2, ['ready-for-agent'], self.VALID_BRIEF, created='2026-01-02T00:00:00Z'),
                issue(1, ['ready-for-agent', 'P0'], self.VALID_BRIEF, created='2026-01-03T00:00:00Z'),
            ],
        }
        _, _, starts, _ = self.run_pass(state, issues)
        self.assertEqual(len(starts), 2)
        self.assertIn('#1', ' '.join(starts[0]))
        self.assertIn('#2', ' '.join(starts[1]))

    def test_failed_inventory_refuses_start(self):
        state = {}
        issues = {REPO: [issue(1, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x')]}
        _, log, starts, _ = self.run_pass(state, issues, inventory_ok=False)
        self.assertEqual(starts, [])
        self.assertIn('issue_scan_inventory_failed', log)

    def test_failed_inventory_with_live_worker_refuses_not_empty_fleet(self):
        state = {}
        issues = {REPO: [issue(1, ['ready-for-agent', 'P0'], '## Acceptance criteria\n- x')]}
        live = [{'dispatchId': 'd1', 'status': 'running', 'host': 'local'}]
        _, log, starts, _ = self.run_pass(state, issues, inventory_ok=False, workers=live)
        self.assertEqual(starts, [])
        self.assertIn('issue_scan_inventory_failed', log)

    def test_pending_latch_before_start_blocks_second_pass(self):
        state = {'issue_scan_pending': {REPO: [8]}}
        issues = {REPO: [issue(8, ['ready-for-agent'], self.VALID_BRIEF)]}
        _, log2, starts2, _ = self.run_pass(state, issues, start_rc=0)
        self.assertEqual(starts2, [])
        self.assertIn('issue_scan_none', log2)

    def test_start_failure_parks_and_does_not_retry(self):
        state = {}
        issues = {REPO: [issue(5, ['ready-for-agent'], self.VALID_BRIEF)]}
        _, _, starts1, _ = self.run_pass(state, issues, start_rc=1)
        self.assertEqual(len(starts1), 1)
        self.assertNotIn(5, state.get('issue_scan_started', {}).get(REPO, []))
        self.assertNotIn(5, state.get('issue_scan_pending', {}).get(REPO, []))
        _, _, starts2, _ = self.run_pass(state, issues, start_rc=0)
        self.assertEqual(starts2, [])

    def test_cap_one_allows_only_one_rework_in_pass(self):
        state = {}
        head_a, head_b = 'a' * 40, 'b' * 40
        prs = {
            REPO: [
                pr(1, head=head_a, comments=[{'body': 'Checks: FAIL head=%s' % head_a}]),
                pr(2, head=head_b, comments=[{'body': 'Checks: FAIL head=%s' % head_b}]),
            ],
        }
        cfg = dict(self.CONFIG)
        cfg['host_caps'] = {'local': 1}
        starts = []

        def fetch_prs(repo):
            return prs.get(repo, [])

        def admit(_host, _cfg, _workers):
            return {'admitted': True, 'occupied': 0}

        def start_worker(command):
            starts.append(command)
            return 0

        _, log = fw.issue_scan_pass(
            cfg, state, NOW, [],
            pr_fetch=fetch_prs,
            gate_check=lambda _c: True,
            admit_fn=admit,
            start_worker=start_worker,
        )
        self.assertEqual(len(starts), 1)
        self.assertIn('rework_start=', ','.join(log))

    def test_persisted_head_checks_started_does_not_block_retry_without_receipt(self):
        head = 'd' * 40
        state = {'head_checks_started': {REPO: {head: True}}}
        with tempfile.TemporaryDirectory() as td:
            wt = os.path.join(td, 'wt')
            subprocess.run(['git', 'init', '-q', wt], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.email', 't@example.com'], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.name', 't'], check=True)
            subprocess.run(['git', '-C', wt, 'commit', '--allow-empty', '-m', 'init', '-q'], check=True)
            prs = {REPO: [pr(33, head=head)]}
            cfg = json.loads(json.dumps(self.CONFIG))
            cfg['issue_scan']['repo_roots'] = {REPO: wt}
            _, log, starts, _ = self.run_pass(
                state, prs_by_repo=prs, detached=True, config=cfg,
            )
            self.assertEqual(len(starts), 1, log)
            self.assertTrue(any('head-checks.sh' in ' '.join(cmd) for cmd in starts))
            self.assertIn('head_checks_start=' + head[:8], ','.join(log))

    def test_head_checks_retries_after_lock_dropped_without_receipt(self):
        head = 'e' * 40
        state = {}
        lock_held = [True]
        starts = []

        def lock_live(_root):
            return lock_held[0]

        def start_detached(command, extra_env=None):
            starts.append(command)
            return 0

        with tempfile.TemporaryDirectory() as td:
            wt = os.path.join(td, 'wt')
            subprocess.run(['git', 'init', '-q', wt], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.email', 't@example.com'], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.name', 't'], check=True)
            subprocess.run(['git', '-C', wt, 'commit', '--allow-empty', '-m', 'init', '-q'], check=True)
            prs = {REPO: [pr(34, head=head)]}
            cfg = json.loads(json.dumps(self.CONFIG))
            cfg['issue_scan']['repo_roots'] = {REPO: wt}
            common = dict(
                pr_fetch=lambda repo: prs.get(repo, []),
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
                start_detached=start_detached,
                checks_lock_live=lock_live,
            )
            fw.issue_scan_pass(cfg, state, NOW, [], **common)
            self.assertEqual(starts, [])
            lock_held[0] = False
            _, log = fw.issue_scan_pass(cfg, state, NOW, [], **common)
            self.assertEqual(len(starts), 1, log)
            self.assertIn('head_checks_start=' + head[:8], ','.join(log))

    def test_ship_command_runs_from_the_repo_root(self):
        with tempfile.TemporaryDirectory() as td:
            command = fw.build_ship_command(REPO, {'number': 40}, td)
            idx = command.index('bash', 4)  # the wrapped ship.sh command follows the root argument
            probe = command[:idx] + ['pwd', '-P']
            out = subprocess.run(probe, capture_output=True, text=True, cwd='/', check=True).stdout.strip()
            self.assertEqual(out, os.path.realpath(td))
        self.assertEqual(fw.build_ship_command(REPO, {'number': 40})[0:3:2][0], 'bash')
        self.assertNotIn('-c', fw.build_ship_command(REPO, {'number': 40}))

    def test_babysit_class_a_ready_starts_ship_once_without_retry(self):
        state = {}
        head = 'a' * 40
        checks = [
            {'name': 'script-tests', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'},
            {'name': 'shellcheck', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'},
        ]
        ready_pr = pr(
            40, head=head, checks=checks,
            comments=[{'body': 'Verdict: PASS head=%s verifier=ctx_verifier author=ctx_author' % head}],
        )
        self.assertEqual(fw.classify_open_pr(ready_pr, {}, REPO), 'ready')
        _, log, starts, _ = self.run_pass(state, prs_by_repo={REPO: [ready_pr]}, start_rc=1)
        self.assertEqual(len(starts), 1, log)
        self.assertTrue(any('ship.sh' in p for p in starts[0]))
        self.assertEqual(starts[0][-4:], ['--repo', REPO, '--pr', '40'])
        # ship.sh refuses a cwd that is not the repo checkout (#1326): it starts from the repo_roots path.
        self.assertIn('/tmp/app', starts[0])
        self.assertEqual(starts[0][:2], ['bash', '-c'])
        _, _, starts2, _ = self.run_pass(state, prs_by_repo={REPO: [ready_pr]}, start_rc=0)
        self.assertEqual(starts2, [])
        with tempfile.TemporaryDirectory() as td:
            wt = os.path.join(td, 'wt')
            subprocess.run(['git', 'init', '-q', '-b', 'main', wt], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.email', 't@example.com'], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.name', 't'], check=True)
            Path(wt, 'a.txt').write_text('1\n', encoding='utf-8')
            subprocess.run(['git', '-C', wt, 'add', 'a.txt'], check=True)
            subprocess.run(['git', '-C', wt, 'commit', '-q', '-m', 'init'], check=True)
            subprocess.run(['git', '-C', wt, 'checkout', '-q', '-b', 'feat'], check=True)
            Path(wt, 'b.txt').write_text('feat\n', encoding='utf-8')
            subprocess.run(['git', '-C', wt, 'add', 'b.txt'], check=True)
            subprocess.run(['git', '-C', wt, 'commit', '-q', '-m', 'feat'], check=True)
            old_h = subprocess.check_output(['git', '-C', wt, 'rev-parse', 'HEAD'], text=True).strip()
            subprocess.run(['git', '-C', wt, 'checkout', '-q', 'main'], check=True)
            Path(wt, 'a.txt').write_text('2\n', encoding='utf-8')
            subprocess.run(['git', '-C', wt, 'commit', '-q', '-am', 'main'], check=True)
            subprocess.run(['git', '-C', wt, 'checkout', '-q', 'feat'], check=True)
            subprocess.run(['git', '-C', wt, 'rebase', '-q', 'main'], check=True)
            new_h = subprocess.check_output(['git', '-C', wt, 'rev-parse', 'HEAD'], text=True).strip()
            rebased_pr = pr(
                49, head=new_h, checks=checks,
                comments=[{'body': 'Verdict: PASS+NOTES head=%s verifier=ctx_v author=ctx_a' % old_h}],
            )
            self.assertEqual(fw.classify_open_pr(rebased_pr, {}, REPO, repo_root=wt), 'ready')

    def test_babysit_class_b_needs_fix_variants_start_fix_worker(self):
        head = 'b' * 40
        conflict_pr = pr(41, head=head)
        conflict_pr['mergeable'] = 'CONFLICTING'
        thread_pr = pr(42, head=head)
        thread_pr['reviewThreads'] = [{'isResolved': False}]
        diff_fail_pr = pr(
            43, head=head,
            checks=[{'name': 'script-tests', 'conclusion': 'FAILURE', 'file': 'script/fleet-watch.py'}],
        )
        diff_fail_pr['files'] = [{'path': 'script/fleet-watch.py'}]
        outside_fail_pr = pr(
            44, head=head,
            checks=[{'name': 'script-tests', 'conclusion': 'FAILURE', 'file': 'script/other.py'}],
        )
        outside_fail_pr['files'] = [{'path': 'script/fleet-watch.py'}]

        for row in (conflict_pr, thread_pr, diff_fail_pr):
            self.assertEqual(fw.classify_open_pr(row, {}, REPO), 'needs_fix')
            _, _, starts, _ = self.run_pass({}, prs_by_repo={REPO: [row]})
            self.assertEqual(len(starts), 1)
            self.assertIn('worker-startup.sh', ' '.join(starts[0]))

        self.assertEqual(fw.classify_open_pr(outside_fail_pr, {}, REPO), 'waiting')
        _, _, starts_out, _ = self.run_pass({}, prs_by_repo={REPO: [outside_fail_pr]})
        self.assertEqual(starts_out, [])

        with tempfile.TemporaryDirectory() as td:
            wt = os.path.join(td, 'wt')
            subprocess.run(['git', 'init', '-q', '-b', 'main', wt], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.email', 't@example.com'], check=True)
            subprocess.run(['git', '-C', wt, 'config', 'user.name', 't'], check=True)
            Path(wt, 'f.txt').write_text('base\n', encoding='utf-8')
            subprocess.run(['git', '-C', wt, 'add', 'f.txt'], check=True)
            subprocess.run(['git', '-C', wt, 'commit', '-q', '-m', 'base'], check=True)
            subprocess.run(['git', '-C', wt, 'checkout', '-q', '-b', 'feat'], check=True)
            Path(wt, 'f.txt').write_text('feat\n', encoding='utf-8')
            subprocess.run(['git', '-C', wt, 'commit', '-q', '-am', 'feat'], check=True)
            feat_head = subprocess.check_output(['git', '-C', wt, 'rev-parse', 'HEAD'], text=True).strip()
            subprocess.run(['git', '-C', wt, 'checkout', '-q', 'main'], check=True)
            Path(wt, 'f.txt').write_text('main-change\n', encoding='utf-8')
            subprocess.run(['git', '-C', wt, 'commit', '-q', '-am', 'main'], check=True)
            behind_conflict_pr = pr(45, head=feat_head, branch='feat')
            self.assertEqual(fw.classify_open_pr(behind_conflict_pr, {}, REPO, repo_root=wt), 'needs_fix')

    def test_babysit_class_c_waiting_starts_nothing(self):
        head = 'c' * 40
        pending_checks = pr(
            46, head=head,
            checks=[{'name': 'script-tests', 'status': 'IN_PROGRESS', 'conclusion': None}],
        )
        no_verdict = pr(
            47, head=head,
            checks=[{'name': 'script-tests', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
        )
        for row in (pending_checks, no_verdict):
            self.assertEqual(fw.classify_open_pr(row, {}, REPO), 'waiting')
        _, _, starts, _ = self.run_pass({}, prs_by_repo={REPO: [pending_checks, no_verdict]})
        self.assertEqual(starts, [])

    def test_one_fix_worker_per_pr_limit_skips_when_live(self):
        head = 'f' * 40
        branch = 'mingster/fix-48'
        row = pr(48, head=head, branch=branch)
        row['mergeable'] = 'CONFLICTING'
        live_workers = [author_worker(48, branch)]
        _, log, starts, _ = self.run_pass({}, prs_by_repo={REPO: [row]}, workers=live_workers)
        self.assertEqual(starts, [], log)
        done_worker = author_worker(48, branch)
        done_worker['status'] = 'completed'
        done_worker['released'] = True
        _, _, starts2, _ = self.run_pass({}, prs_by_repo={REPO: [row]}, workers=[done_worker])
        self.assertEqual(len(starts2), 1)

    def test_no_reviewer_is_started_by_scan(self):
        head = '9' * 40
        branch = 'mingster/build-683'
        row = pr(
            20, head=head, branch=branch,
            checks=[{'name': 'script-tests', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
        )
        workers = [author_worker(20, branch)]
        _, log, starts, _ = self.run_pass({}, prs_by_repo={REPO: [row]}, workers=workers, detached=True)
        self.assertFalse(any('on-worker-done.sh' in ' '.join(cmd) for cmd in starts))
        self.assertNotIn('reviewer_start=', ','.join(log))
        self.assertFalse(hasattr(fw, 'build_on_worker_done_command'))

    def test_locked_checks_skips_second_head_checks_spawn(self):
        state = {}
        head = '8' * 40
        prs = {REPO: [pr(21, head=head)]}
        _, log, starts, _ = self.run_pass(state, prs_by_repo=prs, detached=True, checks_locked=True)
        self.assertEqual(starts, [])
        self.assertNotIn('head_checks_start=', ','.join(log))

    def test_failed_review_starts_one_rework_per_head(self):
        state = {}
        head = 'c' * 40
        prs = {
            REPO: [
                pr(7, head=head, comments=[{'body': 'Checks: FAIL head=%s' % head}]),
            ],
        }
        _, log, starts, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(len(starts), 1)
        self.assertIn('rework', ' '.join(starts[0]).lower())
        _, _, starts2, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(starts2, [])
        other = 'd' * 40
        prs[REPO][0]['headRefOid'] = other
        prs[REPO][0]['comments'] = [{'body': 'Checks: FAIL head=%s' % other}]
        _, _, starts3, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(len(starts3), 1)

    def test_review_fail_status_context_or_comment_digests_without_rework_or_head_checks(self):
        head = 'e' * 40
        status_fail = pr(
            17, head=head,
            checks=[
                {'name': 'checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'},
                {'context': 'review', 'state': 'FAILURE', 'description': 'review failed'},
            ],
        )
        comment_fail = pr(
            18, head=head,
            checks=[{'name': 'checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
            comments=[{'body': 'Review: FAIL head=%s\nmissing test' % head}],
        )
        for row in (status_fail, comment_fail):
            with self.subTest(pr=row['number']):
                self.assertTrue(fw.review_failed_at_head(row))
                notices, log, starts, _ = self.run_pass({}, prs_by_repo={REPO: [row]}, detached=True)
                self.assertEqual(starts, [], log)
                self.assertTrue(any(str(n).startswith('FAIL: send to architect-pm') for n in notices), notices)

    def test_checks_fail_starts_rework(self):
        state = {}
        head = '1' * 40
        prs = {REPO: [pr(9, head=head, comments=[{'body': 'Checks: FAIL head=%s' % head}])]}
        _, _, starts, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(len(starts), 1)

    def test_rework_cap_labels_needs_redesign(self):
        state = {'issue_scan_rework_rounds': {REPO: {'10': 2}}}
        head = '2' * 40
        prs = {REPO: [pr(10, head=head, comments=[
            {'body': 'Checks: FAIL head=%s' % head},
        ])]}
        edits = []

        def act(command):
            edits.append(command)
            return 0

        notices, _ = fw.issue_scan_pass(
            self.CONFIG, state, NOW, [],
            pr_fetch=lambda repo: prs.get(repo, []),
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=act,
        )
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'edit'] for c in edits))
        self.assertIn('needs-redesign', edits[0])
        self.assertFalse(any('needs redesign' in str(n) for n in notices))

    def test_rework_cap_label_failure_retries_next_pass(self):
        state = {'issue_scan_rework_rounds': {REPO: {'10': 2}}}
        head = '2' * 40
        prs = {REPO: [pr(10, head=head, comments=[
            {'body': 'Checks: FAIL head=%s' % head},
        ])]}
        notices, bits = fw.issue_scan_pass(
            self.CONFIG, state, NOW, [],
            pr_fetch=lambda repo: prs.get(repo, []),
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=lambda _c: 1,
        )
        self.assertFalse(any('needs redesign' in str(n) for n in notices))
        self.assertIn('rework_cap_label_fail=10', bits)
        self.assertIn('rework_cap=10', bits)
        self.assertFalse(state.get('issue_scan_rework_escalated', {}).get(REPO, {}).get('10'))
        edits = []
        fw.issue_scan_pass(
            self.CONFIG, state, NOW + 300, [],
            pr_fetch=lambda repo: prs.get(repo, []),
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _c: 1,
            act=lambda c: edits.append(c) or 0,
        )
        self.assertTrue(any(c[:3] == ['gh', 'pr', 'edit'] and 'needs-redesign' in c for c in edits))
        self.assertTrue(state['issue_scan_rework_escalated'][REPO]['10'])

    def test_needs_redesign_label_skips_rework(self):
        state = {}
        head = '3' * 40
        prs = {REPO: [pr(11, head=head, labels=['needs-redesign'], comments=[
            {'body': 'Checks: FAIL head=%s' % head},
        ])]}
        _, _, starts, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(starts, [])

    def test_needs_elon_label_skips_rework(self):
        state = {}
        head = '3' * 40
        prs = {REPO: [pr(11, head=head, labels=['needs-elon'], comments=[
            {'body': 'Checks: FAIL head=%s' % head},
        ])]}
        _, _, starts, _ = self.run_pass(state, prs_by_repo=prs)
        self.assertEqual(starts, [])

    def test_rollup_failure_without_prior_watch_starts_nothing(self):
        state = {'workflow_watch': {REPO: {'77': 'rerun'}}}
        head = '4' * 40
        prs = {REPO: [pr(12, head=head, checks=[{'context': 'ShellCheck', 'conclusion': 'FAILURE'}])]}
        _, _, starts, _ = self.run_pass(state, prs_by_repo=prs, workflow_watch_prior={})
        self.assertEqual(starts, [])

    def test_rollup_failure_unrelated_rerun_does_not_start_rework(self):
        head = '4' * 40
        fail_run = '42420403371'
        checks = [{
            'context': 'Script tests',
            'conclusion': 'FAILURE',
            'detailsUrl': 'https://github.com/%s/actions/runs/%s/job/1' % (REPO, fail_run),
        }]
        prs = {REPO: [pr(14, head=head, checks=checks)]}
        prior = {REPO: {'11111111111': 'rerun'}}
        _, _, starts, _ = self.run_pass({}, prs_by_repo=prs, workflow_watch_prior=prior)
        self.assertEqual(starts, [])

    def test_status_rollup_failure_after_rerun_keys_on_failing_run(self):
        head = '5' * 40
        run_id = '42420403371'
        pr_row = pr(15, head=head, checks=[{
            'context': 'Script tests',
            'conclusion': 'FAILURE',
            'detailsUrl': 'https://github.com/%s/actions/runs/%s/job/1' % (REPO, run_id),
        }])
        self.assertFalse(fw.status_rollup_failure_after_rerun(
            pr_row, {REPO: {'11111111111': 'rerun'}}, REPO))
        self.assertTrue(fw.status_rollup_failure_after_rerun(
            pr_row, {REPO: {run_id: 'rerun'}}, REPO))

    def test_rollup_failure_with_prior_watch_starts_rework(self):
        state = {}
        head = '4' * 40
        run_id = '77'
        prs = {REPO: [pr(13, head=head, checks=[{
            'context': 'ShellCheck',
            'conclusion': 'FAILURE',
            'detailsUrl': 'https://github.com/%s/actions/runs/%s/job/1' % (REPO, run_id),
        }])]}
        prior = {REPO: {run_id: 'rerun'}}
        _, _, starts, _ = self.run_pass(state, prs_by_repo=prs, workflow_watch_prior=prior)
        self.assertEqual(len(starts), 1)

    def test_dotfiles_skips_head_checks_and_reworks_on_actions_plus_review_fail(self):
        head = '9' * 40
        row = pr(21, head=head, checks=[
            {'context': 'script-tests', 'conclusion': 'SUCCESS'},
            {'context': 'shellcheck', 'conclusion': 'SUCCESS'},
            {'context': 'review', 'conclusion': 'FAILURE'},
        ])
        self.assertIsNone(fw.build_head_checks_command(
            {'issue_scan': {'repo_roots': {'owner/dotfiles': '/tmp/dotfiles'}}},
            'owner/dotfiles', row,
        ))
        self.assertTrue(fw.checks_pass_at_head(row))
        self.assertTrue(fw.rework_needed_at_head(row, {}, 'owner/dotfiles'))


class IssueScanAgySignin(unittest.TestCase):
    """1966: remote placement asks usable(agent, host) and skips a host signed out of agy."""
    BRIEF = ('Refs owner/app#9\n\n## Acceptance\n- [ ] prove it\n\n## Out of scope\nother files\n\n## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n'
             '## Verify\nbash script/checks-local.sh\n\n## Finish\nSelf-review, run orca worktree set '
             '--worktree active --workspace-status in-review, then worker_done.\n')

    def setUp(self):
        fleet_env.guard_gh_writes(self)
        gh = patch.object(fw, 'run_gh', return_value=0)
        gh.start()
        self.addCleanup(gh.stop)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state_file = Path(tmp.name) / 'agy-unavailable.json'
        env = patch.dict(os.environ, {'AGY_UNAVAILABLE_STATE': str(self.state_file),
                                      'FLEET_WATCH_CONFIG': str(Path(tmp.name) / 'none.json')})
        env.start()
        self.addCleanup(env.stop)

    def run_scan(self, issues, marked):
        for host in marked:
            fw._agy_signin().mark(host, path=self.state_file, config={})
        config = {
            'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_coord',
                           'host': 'local', 'agent': 'antigravity', 'model': 'gemini-m',
                           'repo_roots': {REPO: '/tmp/app'}},
            'host_caps': {'local': 1, 'hostb': 4, 'hostc': 4},
            'worker_placement': {'repos': {'hostb': {REPO: 'id:b'}, 'hostc': {REPO: 'id:c'}}},
        }
        starts = []
        _notices, log = fw.issue_scan_pass(
            config, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda _repo: issues, pr_fetch=lambda _repo: [], gate_check=lambda _c: True,
            admit_fn=lambda host, _c, _w: (
                {'admitted': False, 'occupied': 1, 'reason': 'host cap exceeded: local 1/1'}
                if host == 'local' else {'admitted': True, 'occupied': 0}),
            start_worker=lambda cmd: starts.append(cmd) or 0,
            repo_id_lookup=lambda host, _repo: 'id-%s' % host,
            pick_fn=lambda _role, **_kw: {'selected': {'provider': 'antigravity', 'model': 'gemini-m', 'eligible': True}},
        )
        return starts, log

    def test_antigravity_skips_the_marked_host_and_starts_on_the_free_one(self):
        # Non-builder role:qa picks antigravity before placement and skips the host signed out of agy.
        starts, log = self.run_scan([issue(1, ['ready-for-agent', 'role:qa'], body=self.BRIEF)], ['hostb'])
        self.assertEqual(len(starts), 1, log)
        self.assertEqual(starts[0][starts[0].index('--on') + 1], 'hostc')
        self.assertEqual(starts[0][starts[0].index('--agent') + 1], 'antigravity')
        self.assertIn('issue_scan_agy_hostb', log)

    def test_a_later_non_agy_issue_still_starts_when_every_host_is_signed_out(self):
        # When every host is signed out of agy, the antigravity role:qa issue defers while the builder still starts
        # on hostb (worker-startup.sh picks a non-antigravity provider after placement, #2374).
        starts, log = self.run_scan([
            issue(1, ['ready-for-agent', 'role:qa'], body=self.BRIEF, created='2026-01-01T00:00:00Z'),
            issue(2, ['ready-for-agent', 'size:S'], body=self.BRIEF, created='2026-01-02T00:00:00Z'),
        ], ['hostb', 'hostc'])
        self.assertIn('issue_deferred=1:agy_signin', log)
        self.assertEqual(len(starts), 1, log)
        self.assertNotIn('--agent', starts[0])
        self.assertIn('--bounded', starts[0])
        self.assertEqual(starts[0][starts[0].index('--on') + 1], 'hostb')

    def test_freest_remote_host_wins_and_tie_keeps_config_order(self):
        config = {
            'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_coord',
                           'host': 'local', 'agent': 'claude', 'model': 'opus',
                           'repo_roots': {REPO: '/tmp/app'}},
            'host_caps': {'local': 1, 'hostb': 4, 'hostc': 4},
            'worker_placement': {'repos': {'hostb': {REPO: 'id:b'}, 'hostc': {REPO: 'id:c'}}},
        }
        starts = []
        fw.begin_pass_counts()
        self.addCleanup(setattr, fw, '_PASS', None)
        _notices, log = fw.issue_scan_pass(
            config, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda _repo: [issue(1, ['ready-for-agent'], body=self.BRIEF)],
            pr_fetch=lambda _repo: [], gate_check=lambda _c: True,
            admit_fn=lambda host, _c, _w: (
                {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'}
                if host == 'local' else {'admitted': True, 'occupied': 3 if host == 'hostb' else 1, 'cap': 4}
            ),
            start_worker=lambda cmd: starts.append(cmd) or 0,
            repo_id_lookup=lambda host, _repo: 'id-%s' % host,
        )
        self.assertEqual(len(starts), 1, log)
        self.assertEqual(starts[0][starts[0].index('--on') + 1], 'hostc', log)


class LiveDuplicateRefusalDefers(unittest.TestCase):
    """worker-startup refuse_live_duplicate exits 2 (#1839). The issue defers and keeps its labels, it is not parked (#1838)."""

    LIVE_DUPLICATE = 'worker-startup: refused: %s already has live builder worker d1' % REPO
    UNREADABLE_LIST = 'worker-startup: refused: cannot read the live task list of run_x; pass --allow-overlap REASON on a hand start'

    def setUp(self):
        fleet_env.guard_gh_writes(self)

    def _scan(self, reason):
        edits = []
        starts = []

        def start_worker(command):
            starts.append(command)
            return fw.BabysitStartResult(2, reason)

        notices, log = fw.issue_scan_pass(
            IssueScanPass.CONFIG, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda repo: [issue(1, ['ready-for-agent'], IssueScanPass.VALID_BRIEF)] if repo == REPO else [],
            pr_fetch=lambda _repo: [],
            gate_check=lambda _cfg: True,
            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=start_worker,
            inventory_ok=True,
            persist_state=None,
            start_detached=lambda *_a, **_k: 0,
            act=lambda argv: edits.append(argv),
        )
        return notices, log, starts, edits

    UNREADABLE_LABELS = ('worker-startup: refused: could not read the labels of %s#1; fix gh, or pass --allow-large REASON'
                         % REPO)

    def test_start_gate_refusal_matches_both_live_duplicate_messages(self):
        self.assertTrue(fw.start_gate_refusal(self.LIVE_DUPLICATE))
        self.assertTrue(fw.start_gate_refusal(self.UNREADABLE_LIST))
        self.assertTrue(fw.start_gate_refusal(self.UNREADABLE_LABELS))

    def test_start_gate_refusal_still_rejects_brief_and_two_fail_refusals(self):
        self.assertFalse(fw.start_gate_refusal('brief is broken'))
        self.assertFalse(fw.start_gate_refusal(
            'worker-startup: refused: %s has two FAIL reviews; fix it first' % REPO))
        self.assertFalse(fw.start_gate_refusal('worker-startup: refused: %s#1 is size:L; slice it' % REPO))

    def test_live_duplicate_defers_without_needs_triage(self):
        for reason in (self.LIVE_DUPLICATE, self.UNREADABLE_LIST, self.UNREADABLE_LABELS):
            with self.subTest(reason=reason):
                _, log, starts, edits = self._scan(reason)
                self.assertEqual(len(starts), 1, starts)
                self.assertTrue(any(str(bit).startswith('issue_start_deferred=1') for bit in log), log)
                self.assertFalse(any(str(bit).startswith('issue_start_fail') for bit in log), log)
                self.assertFalse([e for e in edits if 'needs-triage' in e], edits)
                self.assertFalse([e for e in edits if 'ready-for-agent' in e], edits)


class BodyLintSizeLabels(unittest.TestCase):
    """#2434: labels reach brief-lint only for size:L plus ready-for-agent, and that pair is part of the cache key."""
    BODY = ('## Acceptance\n- [ ] prove it\n\n## Out of scope\nother files\n\n## Allowed files\n- src/foo.sh\n\n'
            'Grill approved: fixture\n\n## Verify\nbash script/checks-local.sh\n')

    def settle(self, state, labels, calls):
        def lint(body, labels=None):
            calls.append(labels)
            if labels and {'size:L', 'ready-for-agent'} <= set(labels):
                return 'fail', ['size:L slicing (size:L cannot be ready-for-agent)']
            return 'clean', []
        return fw.settle_body_lint(state, NOW, REPO, issue(7, list(labels), self.BODY), lambda cmd: 0, lint)

    def test_labels_passed_only_for_size_l_and_ready(self):
        for labels in (('ready-for-agent',), ('size:L',), ('needs-triage', 'size:L'), ('ready-for-agent', 'size:M')):
            with self.subTest(labels=labels):
                calls = []
                self.assertEqual(self.settle({}, labels, calls).verdict, 'clean')
                self.assertEqual(calls, [None])
        calls = []
        self.assertEqual(self.settle({}, ('ready-for-agent', 'size:L'), calls).verdict, 'fail')
        self.assertEqual(calls, [{'ready-for-agent', 'size:L'}])

    def test_cached_verdict_not_reused_after_label_pair_changes(self):
        state, calls = {}, []
        self.assertEqual(self.settle(state, ('ready-for-agent',), calls).verdict, 'clean')
        self.assertEqual(self.settle(state, ('ready-for-agent',), calls).verdict, 'clean')
        self.assertEqual(len(calls), 1, 'same body and labels reuse the cache')
        self.assertEqual(self.settle(state, ('ready-for-agent', 'size:L'), calls).verdict, 'fail')
        self.assertEqual(len(calls), 2, 'adding size:L lints again')
        self.assertEqual(self.settle(state, ('needs-triage', 'size:L'), calls).verdict, 'clean')
        self.assertEqual(len(calls), 3, 'leaving ready-for-agent lints again')

    def test_lint_issue_body_forwards_labels_to_brief_lint(self):
        seen = []

        def run(cmd, **_kw):
            seen.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, '', '')
        fw.lint_issue_body('body', run=run)
        fw.lint_issue_body('body', run=run, labels={'size:L', 'ready-for-agent'})
        self.assertNotIn('--labels', seen[0])
        self.assertEqual(seen[1][seen[1].index('--labels') + 1], 'ready-for-agent,size:L')

    def test_real_brief_lint_fails_size_l_ready(self):
        verdict, parts = fw.lint_issue_body(self.BODY, labels={'size:L', 'ready-for-agent'})
        self.assertEqual(verdict, 'fail')
        self.assertTrue(any(p.startswith('size:L slicing') for p in parts), parts)
        self.assertEqual(fw.lint_issue_body(self.BODY, labels={'size:L', 'needs-triage'}), ('clean', []))


class LintFixSweepSizeL(unittest.TestCase):
    """#2434: a fix entry whose only problem is size:L slicing is a label problem; the sweep drops it without a fetch."""

    def setUp(self):
        import sys
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import test_fleet_watch_2310 as t2310
        self.t = t2310

    def seeded(self, parts):
        t = self.t
        state = t.fresh_state()
        state['issue_scan_lint_fix'] = {t.REPO: {'1': {'hash': t.digest(t.BRIEF), 'parts': list(parts), 'at': t.NOW - 60}}}
        return state

    def run_sweep(self, state):
        fetches = []

        def fetch(_repo, number):
            fetches.append(number)
            return {'state': 'OPEN', 'body': self.t.BRIEF, 'comments': []}
        self.t.scan([], state, self.t.Lint(('clean', [])), fetch=fetch)
        return fetches

    def test_size_l_only_entry_is_dropped_without_fetch(self):
        state = self.seeded(['size:L slicing (size:L cannot be ready-for-agent)'])
        self.assertEqual(self.run_sweep(state), [])
        self.assertIsNone(self.t.fix(state))

    def test_mixed_entry_is_kept_and_fetched(self):
        state = self.seeded(['size:L slicing (size:L cannot be ready-for-agent)', 'Acceptance'])
        self.assertEqual(self.run_sweep(state), [1])
        self.assertIsNotNone(self.t.fix(state))


class UxUatRoute2794(unittest.TestCase):
    """#2794: role:ux routes ready-for-agent issues to an on-demand ux-uat worker and preset role."""

    def test_issue_role_routes_contains_role_ux(self):
        self.assertIn(('role:ux', 'ux-uat', 'ux-uat'), fw.ISSUE_ROLE_ROUTES)

    def test_issue_scan_route_maps_role_ux_and_respects_role_dev(self):
        self.assertEqual(fw.issue_scan_route(issue(1, ['ready-for-agent', 'role:ux'])), ('ux-uat', 'ux-uat', None))
        self.assertEqual(fw.issue_scan_route(issue(2, ['ready-for-agent', 'role:ux', 'size:L'])), ('ux-uat', 'ux-uat', None))
        self.assertIsNone(fw.issue_scan_route(issue(3, ['ready-for-agent', 'role:ux', 'role:dev'])))

    def test_role_ux_dispatches_ux_uat_worker(self):
        starts, picked_roles = [], []
        brief = (
            'Refs #42\n'
            'Role: ux-uat\n'
            'Grill approved: owner 2026-12-21\n'
            '## Allowed files\n- web/src/app/page.tsx\n'
            '## Acceptance\n- walk passes.\n'
            '## Out of scope\n- code edits.\n'
            '## Verify\n- `bash script/checks-local.sh`\n'
            '- Screenshot at 390x844.\n'
            'UX reviewed: Yes (ux-uat 2026-12-21)\n'
            'Mobile parity: web-only (test fixture)\n'
        )
        config = {
            'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_coord',
                           'host': 'local', 'agent': 'claude', 'model': 'opus',
                           'repo_roots': {REPO: '/tmp/app'}},
            'host_caps': {'local': 4},
        }
        _notices, log = fw.issue_scan_pass(
            config, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
            list_issues=lambda _r: [issue(42, ['ready-for-agent', 'role:ux'], body=brief)],
            pr_fetch=lambda _r: [],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: starts.append(cmd) or 0,
            repo_id_lookup=lambda _h, _r: 'id-local',
            pick_fn=lambda role, **_kw: (picked_roles.append(role) or {
                'selected': {'provider': 'claude', 'model': 'opus', 'effort': 'high', 'eligible': True}}),
        )
        self.assertEqual(picked_roles, ['ux-uat'], log)
        self.assertEqual([cmd[cmd.index('--title') + 1] for cmd in starts], ['#42|ux-uat'], log)


class MuggleHandDispatch3045(unittest.TestCase):
    """#3045: a ready role:muggle issue is started only by the coordinator, never by the scan and never as a builder."""
    BRIEF = ('Refs #43\nGrill approved: owner 2026-12-26\n## Allowed files\n- src/foo.sh\n## Acceptance\n- it works.\n'
             '## Out of scope\n- none.\n## Verify\n- `bash script/checks-local.sh`\n')
    WALK = ['ready-for-agent', 'role:muggle', 'size:S', 'P1']

    def setUp(self):
        fleet_env.guard_gh_writes(self)

    def scan(self, rows, state=None, now=NOW, repo=REPO, workers=()):
        state = {} if state is None else state
        state['issue_scan_backlog_sweep_at'] = now
        starts, picked, acts = [], [], []
        config = {
            'issue_scan': {'enabled': True, 'repos': [repo], 'run': 'run_x', 'from_terminal': 'term_coord',
                           'host': 'local', 'agent': 'claude', 'model': 'opus', 'repo_roots': {repo: '/tmp/app'}},
            'host_caps': {'local': 4},
        }
        notices, log = fw.issue_scan_pass(
            config, state, now, list(workers), list_issues=lambda _r: rows, pr_fetch=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: starts.append(cmd) or 0, repo_id_lookup=lambda _h, _r: 'id-local',
            act=lambda cmd: acts.append(cmd) or 0, issue_state=lambda _r, _n: 'OPEN',
            pick_fn=lambda role, **_kw: picked.append(role))
        return state, [n for n in notices if n.startswith('hand dispatch ')], log, starts, picked, acts

    def test_route_is_never_a_builder(self):
        for extra in ([], ['size:S'], ['size:L'], ['role:dev'], ['role:ux', 'size:S']):
            with self.subTest(extra=extra):
                row = issue(1, ['ready-for-agent', 'role:muggle'] + extra, self.BRIEF)
                self.assertFalse(fw.is_builder_scan_role(fw.issue_scan_route(row)[0]))
                self.assertFalse(fw.issue_scan_bounded(row))
                self.assertFalse(fw.issue_scan_eligible(row))

    def test_scan_leaves_the_walk_and_starts_the_rest(self):
        # The walk has no brief-lint sections on purpose: it must get no lint comment and no relabel either.
        rows = [issue(42, self.WALK, 'Walk the checkout.'), issue(43, ['ready-for-agent'], self.BRIEF)]
        state, told, log, starts, picked, acts = self.scan(rows)
        self.assertEqual([cmd[cmd.index('--title') + 1].split('|')[0] for cmd in starts], ['#43'], log)
        self.assertEqual(picked, [])
        self.assertEqual([cmd for cmd in acts if '42' in cmd], [])
        self.assertEqual(state['issue_scan_skips'][REPO]['42']['reason'], 'muggle_hand_dispatch')
        self.assertEqual(told, [fw.hand_dispatch_line(REPO, 42)])
        self.assertNotIsInstance(told[0], fw.Urgent)

    def test_notice_repeats_only_after_six_hours(self):
        rows = [issue(42, self.WALK, self.BRIEF)]
        state = self.scan(rows)[0]
        self.assertEqual(self.scan(rows, state, NOW + 300)[1], [])
        self.assertEqual(len(self.scan(rows, state, NOW + 6 * 3600)[1]), 1)

    def test_no_notice_while_blocked_or_walked(self):
        for row, workers in (
            (issue(42, self.WALK, self.BRIEF, blocked=True), ()),
            (issue(42, self.WALK, self.BRIEF + '\nBlocked by #9\n'), ()),
            (issue(42, self.WALK, self.BRIEF), [{'dispatchId': 'ctx_m', '_task_title': '#42|muggle', 'state': 'running',
                                                'dispatchStatus': 'dispatched', 'terminalState': 'active'}]),
        ):
            with self.subTest(row=row['body'][-20:], workers=len(workers)):
                state, told, log, starts, _picked, _acts = self.scan([row], workers=workers)
                self.assertEqual((told, starts), ([], []), log)
                self.assertEqual(state['issue_scan_skips'][REPO]['42']['reason'], 'muggle_hand_dispatch')

    def test_a_held_walk_records_nothing(self):
        state, told, _log, starts, _picked, _acts = self.scan([issue(42, self.WALK + ['owner'], self.BRIEF)])
        self.assertEqual((told, starts, state.get('issue_scan_skips', {})), ([], [], {}))

    def test_a_claimed_walk_is_quiet(self):
        state, told, _log, starts, _picked, _acts = self.scan([issue(42, self.WALK + [fw.ISSUE_CLAIM_LABEL], self.BRIEF)])
        self.assertEqual((told, starts), ([], []))
        self.assertEqual(state['issue_scan_skips'][REPO]['42']['reason'], 'claimed_label')

    def test_a_dotfiles_walk_does_not_hold_other_repos(self):
        repo = 'owner/dotfiles'
        self.assertTrue(fw._is_dotfiles_repo(repo))
        self.assertEqual(self.scan([issue(42, self.WALK, self.BRIEF)], repo=repo)[0]['dotfiles_deferred'], {'42': NOW})

    def test_supply_and_next_issue_leave_it_out(self):
        rows = [issue(42, self.WALK, self.BRIEF), issue(43, ['ready-for-agent'], self.BRIEF)]
        self.assertEqual(fw.ready_supply([(REPO, r) for r in rows], lambda *_a: False), 1)
        self.assertEqual(fw.next_ready_issue([REPO], lambda _r: rows)[1]['number'], 43)


class ElonTickHandDispatch3045(unittest.TestCase):
    """#3045: elon-tick names a ready role:muggle issue as the coordinator's own start, not as unhandled builder work."""

    def setUp(self):
        tick_spec = importlib.util.spec_from_file_location('elon_tick_3045', Path(__file__).parent.parent / 'elon-tick.py')
        self.tick = importlib.util.module_from_spec(tick_spec)
        tick_spec.loader.exec_module(self.tick)

    def snap(self, rows, title=None):
        workers = [] if title is None else [{'dispatchId': 'ctx_m', 'taskId': 't1', 'state': 'running',
                                             'liveness': 'live', 'workspace': 'x::/w'}]
        return {'now': NOW, 'config': {}, 'state': {}, 'fleet_watch': None, 'workers': workers,
                'tasks': {'t1': {'title': title, 'spec': ''}} if title else {},
                'repos': {REPO: {'issues': rows, 'prs': []}}}

    def test_names_the_hand_dispatch_and_not_a_builder_start(self):
        snap = self.snap([issue(42, ['ready-for-agent', 'role:muggle'], '## Acceptance\n- x')])
        self.assertEqual(self.tick.check_hand_dispatch(snap), ['[W4] ' + fw.hand_dispatch_line(REPO, 42)])
        self.assertIn(self.tick.check_hand_dispatch, self.tick.CHECKS)
        self.assertEqual(self.tick.ready_queue(snap), [])
        supply = '\n'.join(self.tick.check_supply(snap))
        self.assertIn('no ready-for-agent issue', supply)
        self.assertNotIn('#42', supply)

    def test_quiet_when_held_blocked_claimed_or_plain(self):
        snap = self.snap([
            issue(9, []), issue(41, ['ready-for-agent']), issue(42, ['ready-for-agent', 'role:muggle', 'owner']),
            issue(43, ['ready-for-agent', 'role:muggle'], blocked=True),
            issue(44, ['ready-for-agent', 'role:muggle'], 'Blocked by: #9'),
            issue(45, ['role:muggle', fw.ISSUE_CLAIM_LABEL]),
        ])
        self.assertEqual(self.tick.check_hand_dispatch(snap), [])

    def test_a_live_muggle_is_quiet_and_no_m8_mistake(self):
        snap = self.snap([issue(42, ['ready-for-agent', 'role:muggle'])], title='#42|muggle')
        self.assertTrue(self.tick.live_numbers(snap))
        self.assertEqual(self.tick.check_hand_dispatch(snap), [])
        self.assertEqual(self.tick.check_m8(snap), [])

    def test_unreadable_workers_are_not_checked(self):
        snap = dict(self.snap([]), workers=self.tick.Unreadable('down'))
        self.assertIn('NOT CHECKED', self.tick.check_hand_dispatch(snap)[0])


if __name__ == '__main__':
    unittest.main()
