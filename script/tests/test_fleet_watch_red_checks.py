"""Red head checks: one workflow rerun per head, then rework, then needs-redesign.

No Orca reply is built here. A gh or Orca stub replays a file under
script/tests/fixtures/fleet-watch/ when #990 has recorded that call.
"""
import importlib.util
import json
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

_env_spec = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
fleet_env = importlib.util.module_from_spec(_env_spec)
_env_spec.loader.exec_module(fleet_env)

REPO = 'mingster/dotfiles'
HEAD = 'a' * 40
OTHER = 'b' * 40
THIRD = 'c' * 40
NOW = 1_000_000.0


def recorded_reply(name):
    """One #990 recording, or None when that fixture is not on this tree yet."""
    root = Path(__file__).resolve().parent / 'fixtures' / 'fleet-watch'
    matches = sorted(root.glob('orca-*/%s.json' % name))
    if not matches:
        return None
    data = json.loads(matches[-1].read_text())
    for key in ('exit_code', 'stdout', 'stderr'):
        if key not in data:
            raise AssertionError('%s missing %s' % (matches[-1].name, key))
    return data


def run_row(run_id=1, name='Checks', attempt=1, head=HEAD, age=60):
    created = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(NOW - age))
    return {
        'databaseId': run_id,
        'workflowName': name,
        'attempt': attempt,
        'headSha': head,
        'url': 'https://example.test/runs/%s' % run_id,
        'createdAt': created,
    }


def failing_check_pr(number, head, run_id):
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'comments': [],
        'labels': [],
        'statusCheckRollup': [{
            'context': 'Script tests',
            'conclusion': 'FAILURE',
            'detailsUrl': 'https://github.com/%s/actions/runs/%s/job/1' % (REPO, run_id),
        }],
    }


def receipt_fail_pr(number, head):
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'comments': [{'body': 'Checks: FAIL head=%s' % head}],
        'labels': [],
        'statusCheckRollup': [],
    }


class RedCheckLadder(unittest.TestCase):
    CONFIG = {
        'work_order': None,  # off: the red check ladder, not the 12 / 18 / 18 defaults (#2695)
        'pr_watch': {'repos': [REPO], 'workflows': ['Checks', 'Review']},
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'pr_repos': [REPO],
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
        'worker_stall': {'needs_elon_label': 'needs-elon', 'needs_redesign_label': 'needs-redesign'},
    }

    def setUp(self):
        self.commands = []
        self.code = 0
        fleet_env.guard_gh_writes(self)

    def act(self, command):
        self.commands.append(command)
        return self.code

    def workflow(self, state, *runs):
        return fw.workflow_notices(
            self.CONFIG, state, NOW, fetch=lambda repo: list(runs), act=self.act)

    def verbs(self):
        return [command[1:3] for command in self.commands]

    def rework(self, state, pr, prior):
        starts = []

        def start_worker(command):
            starts.append(command)
            return 0

        if 'issue_scan_backlog_sweep_at' not in state:
            state['issue_scan_backlog_sweep_at'] = NOW
        notices, _log = fw.issue_scan_pass(
            self.CONFIG, state, NOW, [],
            list_issues=lambda repo: [],
            pr_fetch=lambda repo: [pr],
            gate_check=lambda _cfg: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=start_worker,
            act=self.act,
            workflow_watch_prior=prior,
        )
        return notices, starts

    def test_one_rerun_per_head_and_a_new_head_reruns(self):
        state = {}
        self.workflow(
            state,
            run_row(1, head=HEAD),
            run_row(2, head=HEAD),
            run_row(3, head=OTHER),
        )
        self.workflow(
            state,
            run_row(1, head=HEAD),
            run_row(2, head=HEAD),
            run_row(9, head=HEAD),
            run_row(4, head=THIRD),
        )
        reruns = [command[3] for command in self.commands if command[1:3] == ['run', 'rerun']]
        self.assertEqual(reruns, ['1', '3', '4'])
        self.assertNotIn(['issue', 'create'], self.verbs())

    def test_second_attempt_opens_no_failed_twice_issue(self):
        state = {}
        self.workflow(state, run_row())
        notices = self.workflow(state, run_row(attempt=2))
        self.assertEqual(notices, [])
        self.assertEqual(self.verbs(), [['run', 'rerun']])
        self.assertNotIn('needs-elon', [part for command in self.commands for part in command])

    def test_refused_rerun_is_one_try_and_opens_no_issue(self):
        self.code = 1
        state = {}
        notices = self.workflow(state, run_row())
        self.workflow(state, run_row())
        self.assertEqual(notices, [])
        self.assertEqual(self.verbs(), [['run', 'rerun']])

    def test_attempt_already_two_is_not_rerun_and_opens_no_issue(self):
        state = {}
        notices = self.workflow(state, run_row(attempt=2))
        self.assertEqual(notices, [])
        self.assertEqual(self.commands, [])
        self.assertEqual(state['workflow_watch'][REPO]['1'], 'rerun')

    def test_still_red_after_rerun_starts_one_rework_worker(self):
        state = {}
        prior = {}
        self.workflow(state, run_row(77, head=HEAD))
        pr = failing_check_pr(13, HEAD, '77')
        same_pass, starts = self.rework(state, pr, prior)
        self.assertEqual(starts, [])
        self.assertFalse(any(isinstance(notice, fw.Urgent) for notice in same_pass))
        later, starts = self.rework(state, pr, state['workflow_watch'])
        self.assertEqual(len(starts), 1)
        self.assertIn('rework', ' '.join(starts[0]).lower())
        again, starts_again = self.rework(state, pr, state['workflow_watch'])
        self.assertEqual(starts_again, [])
        self.assertEqual(again, [])
        self.assertNotIn(['issue', 'create'], self.verbs())

    def test_second_failed_round_labels_needs_redesign_once(self):
        state = {}
        notices = []
        starts = []
        for head in (HEAD, OTHER, THIRD):
            round_notices, round_starts = self.rework(state, receipt_fail_pr(10, head), {})
            notices.extend(round_notices)
            starts.extend(round_starts)
        self.assertEqual(len(starts), 2)
        redesign = [notice for notice in notices if isinstance(notice, fw.Urgent)]
        self.assertEqual(redesign, [])
        labels = [command for command in self.commands if command[:3] == ['gh', 'pr', 'edit']]
        self.assertEqual(len(labels), 1)
        self.assertIn('needs-redesign', labels[0])
        self.assertNotIn(['issue', 'create'], self.verbs())
        later, later_starts = self.rework(state, receipt_fail_pr(10, 'd' * 40), {})
        self.assertEqual(later_starts, [])
        self.assertEqual(later, [])

    def test_red_main_still_sends_one_notice(self):
        state = {}
        fetch_red = lambda repo: {
            'databaseId': 7,
            'conclusion': 'failure',
            'url': 'https://github.com/owner/repo/actions/runs/7',
        }
        find_calls = []

        def find_existing(repo, title):
            find_calls.append((repo, title))
            return 42

        create_calls = []
        fakes = dict(fetch=fetch_red, find_issue=find_existing,
                     create_issue=lambda *args: create_calls.append(args))
        first = fw.main_red_notices(self.CONFIG, state, NOW, **fakes)
        self.assertEqual(len(first), 1)
        self.assertIsInstance(first[0], fw.Urgent)
        self.assertIn('https://github.com/owner/repo/actions/runs/7', first[0])
        self.assertIn('fixer issue #42', first[0])
        self.assertEqual(len(find_calls), 1)
        self.assertEqual(create_calls, [])
        self.assertEqual(fw.main_red_notices(self.CONFIG, state, NOW, **fakes), [])
        workflow_notices = self.workflow(state, run_row(7, head='e' * 40))
        self.assertNotIn('failed twice', ' '.join(workflow_notices))
        self.assertNotIn(['issue', 'create'], self.verbs())

    def test_recorded_pr_list_opens_no_failed_twice_issue(self):
        recorded = recorded_reply('gh-pr-list')
        self.assertIsNotNone(recorded, 'gh-pr-list recording from #990')
        self.assertEqual(recorded['exit_code'], 0)
        prs = json.loads(recorded['stdout'])
        self.assertIsInstance(prs, list)
        state = {'issue_scan_backlog_sweep_at': NOW}
        notices, _log = fw.issue_scan_pass(
            self.CONFIG, state, NOW, [],
            list_issues=lambda repo: [],
            pr_fetch=lambda repo: prs,
            gate_check=lambda _cfg: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _command: 0,
            act=self.act,
            workflow_watch_prior={},
        )
        self.assertNotIn(['issue', 'create'], self.verbs())
        self.assertFalse(any('failed twice on' in str(notice) for notice in notices))


class CancelledChecksRerun(unittest.TestCase):
    CONFIG = RedCheckLadder.CONFIG
    BRANCH = 'mingster/issue-999'

    def setUp(self):
        self.commands = []
        self.rerun_code = 0
        self.cancel_code = 0
        fleet_env.guard_gh_writes(self)

    def act(self, command):
        self.commands.append(command)
        if command[1:3] == ['run', 'rerun']:
            return self.rerun_code
        if command[1:3] == ['run', 'cancel']:
            return self.cancel_code
        return 0

    @staticmethod
    def check(run_id, conclusion='CANCELLED', status='COMPLETED', workflow='Checks',
              name='script-tests', started=NOW - 120, completed=NOW - 60, head_sha=None):
        row = {
            'name': name,
            'workflowName': workflow,
            'status': status,
            'conclusion': conclusion,
            'detailsUrl': 'https://github.com/%s/actions/runs/%s/job/1' % (REPO, run_id),
        }
        if started is not None:
            row['startedAt'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(started))
        if completed is not None:
            row['completedAt'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(completed))
        if head_sha is not None:
            row['headSha'] = head_sha
        return row

    @classmethod
    def pr(cls, number=42, head=HEAD, branch=None, state='OPEN', is_draft=False, checks=()):
        return {
            'number': number,
            'state': state,
            'isDraft': is_draft,
            'headRefOid': head,
            'headRefName': cls.BRANCH if branch is None else branch,
            'statusCheckRollup': list(checks),
        }

    def run_cancelled(self, state, prs, branch_runs=()):
        return fw.cancelled_checks_pass(
            self.CONFIG, state, NOW,
            fetch=lambda repo: list(prs),
            runs_fetch=lambda repo, branch: list(branch_runs),
            act=self.act,
        )

    def test_cancelled_checks_at_current_head_gets_one_whole_run_rerun(self):
        state = {}
        pr = self.pr(checks=[
            self.check(101, conclusion='SUCCESS', name='shellcheck'),
            self.check(101, conclusion='CANCELLED', name='script-tests'),
            self.check(101, conclusion='SKIPPED', name='summary'),
        ])
        notices, log_bits = self.run_cancelled(state, [pr])
        self.assertEqual(notices, [])
        self.assertEqual(self.commands, [['gh', 'run', 'rerun', '101', '--repo', REPO]])
        self.assertNotIn('--failed', self.commands[0])
        self.assertEqual(state['workflow_head_rerun'][REPO][HEAD], '101')
        self.assertIn('cancelled_rerun=101', log_bits)

    def test_cancels_active_older_commit_checks_on_same_branch_before_rerun(self):
        state = {}
        pr = self.pr(checks=[self.check(202, conclusion='CANCELLED')])
        branch_runs = [
            {'databaseId': 150, 'workflowName': 'Checks', 'status': 'in_progress',
             'headSha': OTHER, 'headBranch': self.BRANCH},
            {'databaseId': 151, 'workflowName': 'Checks', 'status': 'queued',
             'headSha': THIRD, 'headBranch': self.BRANCH},
            {'databaseId': 152, 'workflowName': 'Checks', 'status': 'in_progress',
             'headSha': OTHER, 'headBranch': 'mingster/other-branch'},
            {'databaseId': 153, 'workflowName': 'Review', 'status': 'in_progress',
             'headSha': OTHER, 'headBranch': self.BRANCH},
            {'databaseId': 154, 'workflowName': 'Checks', 'status': 'completed',
             'headSha': OTHER, 'headBranch': self.BRANCH},
        ]
        notices, _log = self.run_cancelled(state, [pr], branch_runs=branch_runs)
        self.assertEqual(notices, [])
        self.assertEqual(self.commands, [
            ['gh', 'run', 'cancel', '150', '--repo', REPO],
            ['gh', 'run', 'cancel', '151', '--repo', REPO],
            ['gh', 'run', 'rerun', '202', '--repo', REPO],
        ])

    def test_no_rerun_when_checks_at_head_is_queued_running_or_successful(self):
        cases = [
            ('queued', [
                self.check(101, conclusion='CANCELLED', completed=NOW - 120),
                self.check(102, status='QUEUED', conclusion='', started=None, completed=None),
            ]),
            ('running', [
                self.check(101, conclusion='CANCELLED', completed=NOW - 120),
                self.check(102, status='IN_PROGRESS', conclusion='', completed=None),
            ]),
            ('successful', [
                self.check(101, conclusion='CANCELLED', completed=NOW - 120),
                self.check(102, conclusion='SUCCESS', completed=NOW - 30),
            ]),
            ('same_run_still_running', [
                self.check(101, conclusion='CANCELLED', name='job-a'),
                self.check(101, status='IN_PROGRESS', conclusion='', name='job-b', completed=None),
            ]),
            ('fail_fast_failure_with_cancelled_sibling', [
                self.check(101, conclusion='FAILURE', name='job-a'),
                self.check(101, conclusion='CANCELLED', name='job-b'),
            ]),
            ('other_workflow_cancelled', [
                self.check(101, conclusion='CANCELLED', workflow='Review'),
            ]),
        ]
        for label, checks in cases:
            with self.subTest(label=label):
                self.commands = []
                state = {}
                notices, _log = self.run_cancelled(state, [self.pr(checks=checks)])
                self.assertEqual(self.commands, [])
                self.assertEqual(notices, [])

    def test_no_second_rerun_after_reload_and_one_notice_when_rerun_cancelled_too(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / 'state.json'
            pr = self.pr(number=88, checks=[self.check(303, conclusion='CANCELLED')])
            state = {}
            notices1, _ = self.run_cancelled(state, [pr])
            self.assertEqual(notices1, [])
            self.assertEqual(self.commands, [['gh', 'run', 'rerun', '303', '--repo', REPO]])
            fw.save_state(state_path, state)

            reloaded = json.loads(state_path.read_text())
            notices2, _ = self.run_cancelled(reloaded, [pr])
            self.assertEqual(len(self.commands), 1)
            self.assertEqual(len(notices2), 1)
            self.assertIn('%s #88' % REPO, notices2[0])
            fw.save_state(state_path, reloaded)

            reloaded2 = json.loads(state_path.read_text())
            notices3, _ = self.run_cancelled(reloaded2, [pr])
            self.assertEqual(len(self.commands), 1)
            self.assertEqual(notices3, [])

    def test_leaves_older_commit_draft_and_closed_prs_alone(self):
        state = {}
        prs = [
            self.pr(number=10, is_draft=True, checks=[self.check(401, conclusion='CANCELLED')]),
            self.pr(number=11, state='CLOSED', checks=[self.check(402, conclusion='CANCELLED')]),
            self.pr(number=12, state='MERGED', checks=[self.check(403, conclusion='CANCELLED')]),
            self.pr(number=13, head=HEAD, checks=[self.check(404, conclusion='CANCELLED', head_sha=OTHER)]),
        ]
        notices, _ = self.run_cancelled(state, prs)
        self.assertEqual(self.commands, [])
        self.assertEqual(notices, [])

    def test_failed_rerun_does_not_mark_head_and_retries_next_pass(self):
        state = {}
        pr = self.pr(checks=[self.check(505, conclusion='CANCELLED')])
        self.rerun_code = 1
        notices1, _ = self.run_cancelled(state, [pr])
        self.assertEqual(notices1, [])
        self.assertNotIn(HEAD, state.get('workflow_head_rerun', {}).get(REPO, {}))
        self.assertEqual(self.commands, [['gh', 'run', 'rerun', '505', '--repo', REPO]])

        self.rerun_code = 0
        notices2, _ = self.run_cancelled(state, [pr])
        self.assertEqual(notices2, [])
        self.assertEqual(state['workflow_head_rerun'][REPO][HEAD], '505')
        self.assertEqual(self.commands, [
            ['gh', 'run', 'rerun', '505', '--repo', REPO],
            ['gh', 'run', 'rerun', '505', '--repo', REPO],
        ])

    def test_shares_workflow_head_rerun_with_workflow_notices(self):
        state = {}
        fw.workflow_notices(self.CONFIG, state, NOW, fetch=lambda _r: [run_row(601, head=HEAD)], act=self.act)
        pr = self.pr(number=91, checks=[self.check(602, conclusion='CANCELLED')])
        notices, _ = self.run_cancelled(state, [pr])
        self.assertEqual(self.commands, [['gh', 'run', 'rerun', '601', '--repo', REPO, '--failed']])
        self.assertEqual(len(notices), 1)
        self.assertIn('%s #91' % REPO, notices[0])

    def test_cancelled_checks_after_other_workflow_rerun_does_not_claim_checks_was_rerun(self):
        state = {}
        fw.workflow_notices(
            self.CONFIG, state, NOW,
            fetch=lambda _r: [run_row(601, name='Review', head=HEAD)],
            act=self.act,
        )
        self.commands = []
        pr = self.pr(number=91, checks=[self.check(602, conclusion='CANCELLED')])
        notices, log_bits = self.run_cancelled(state, [pr])
        self.assertEqual(self.commands, [])
        self.assertEqual(len(notices), 1)
        self.assertIn('%s #91' % REPO, notices[0])
        self.assertNotIn('Checks cancelled again after one rerun', notices[0])
        self.assertIn('601', notices[0])
        self.assertNotIn('cancelled_again=602', log_bits)

    def test_cancelled_checks_after_its_own_rerun_still_sends_rerun_again_notice(self):
        state = {}
        pr = self.pr(number=94, checks=[self.check(303, conclusion='CANCELLED')])
        notices1, _ = self.run_cancelled(state, [pr])
        self.assertEqual(notices1, [])
        self.commands = []
        notices2, log_bits = self.run_cancelled(state, [pr])
        self.assertEqual(self.commands, [])
        self.assertEqual(len(notices2), 1)
        self.assertIn('Checks cancelled again after one rerun; inspect and rerun by hand.', notices2[0])
        self.assertIn('cancelled_again=303', log_bits)

    def test_newest_checks_run_decides_when_multiple_runs_exist_at_head(self):
        state = {}
        pr_newest_failed = self.pr(number=92, checks=[
            self.check(701, conclusion='CANCELLED', completed=NOW - 120),
            self.check(702, conclusion='FAILURE', completed=NOW - 60),
        ])
        notices, _ = self.run_cancelled(state, [pr_newest_failed])
        self.assertEqual(self.commands, [])
        self.assertEqual(notices, [])

        pr_newest_cancelled = self.pr(number=93, head=OTHER, checks=[
            self.check(703, conclusion='FAILURE', completed=NOW - 120),
            self.check(704, conclusion='CANCELLED', completed=NOW - 60),
        ])
        notices, _ = self.run_cancelled(state, [pr_newest_cancelled])
        self.assertEqual(notices, [])
        self.assertEqual(self.commands, [['gh', 'run', 'rerun', '704', '--repo', REPO]])

    def test_skips_when_branch_runs_show_active_checks_at_current_head(self):
        state = {}
        pr = self.pr(checks=[self.check(801, conclusion='CANCELLED')])
        branch_runs = [
            {'databaseId': 802, 'workflowName': 'Checks', 'status': 'in_progress',
             'headSha': HEAD, 'headBranch': self.BRANCH},
            {'databaseId': 800, 'workflowName': 'Checks', 'status': 'in_progress',
             'headSha': OTHER, 'headBranch': self.BRANCH},
        ]
        notices, _ = self.run_cancelled(state, [pr], branch_runs=branch_runs)
        self.assertEqual(self.commands, [])
        self.assertEqual(notices, [])


class StaleMainReworkStarvation(unittest.TestCase):
    """#3410: PR-diff Checks: FAIL skips stale-main reruns; unrelated main failures cap at 2 per (repo, pr, head)."""

    APP_REPO = 'acme/app'

    def setUp(self):
        fleet_env.guard_gh_writes(self)

    @staticmethod
    def _iso(epoch):
        return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))

    @staticmethod
    def _init_remote_and_clones(base_dir):
        base = Path(base_dir)
        remote = str(base / 'origin.git')
        pusher = str(base / 'pusher')
        local = str(base / 'local')
        subprocess.run(['git', 'init', '--bare', '-q', '-b', 'main', remote], check=True)
        subprocess.run(['git', 'clone', '-q', remote, pusher], check=True)
        subprocess.run(['git', '-C', pusher, 'config', 'user.email', 'test@example.com'], check=True)
        subprocess.run(['git', '-C', pusher, 'config', 'user.name', 'Test'], check=True)
        subprocess.run(['git', '-C', pusher, 'commit', '--allow-empty', '-m', 'main-0', '-q'], check=True)
        subprocess.run(['git', '-C', pusher, 'push', '-q', 'origin', 'main'], check=True)
        sha0 = subprocess.run(
            ['git', '-C', pusher, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True,
        ).stdout.strip()
        subprocess.run(['git', 'clone', '-q', remote, local], check=True)
        return pusher, local, sha0

    @staticmethod
    def _push_main(pusher, message):
        subprocess.run(['git', '-C', pusher, 'commit', '--allow-empty', '-m', message, '-q'], check=True)
        subprocess.run(['git', '-C', pusher, 'push', '-q', 'origin', 'main'], check=True)
        return subprocess.run(
            ['git', '-C', pusher, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True,
        ).stdout.strip()

    @classmethod
    def _failing_pr(cls, number, head, main_sha, diff_paths, failure_body):
        return {
            'number': number,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': head,
            'headRefName': 'issue-%d' % number,
            'statusCheckRollup': [],
            'comments': [{
                'body': 'Checks: FAIL head=%s main=%s\n\n%s' % (head, main_sha, failure_body),
                'createdAt': cls._iso(NOW - 600),
            }],
            'labels': [],
            'mergeable': 'MERGEABLE',
            'files': [{'path': p, 'additions': 5, 'deletions': 1} for p in diff_paths],
            'body': '## Verification\n$ pytest\nexit 0\nBuilder: agent=antigravity model=gemini-helium-high',
        }

    @classmethod
    def _config(cls, root):
        return {
            'work_order': None,
            'issue_scan': {
                'enabled': True,
                'repos': [cls.APP_REPO],
                'pr_repos': [cls.APP_REPO],
                'run': 'run_3410',
                'from_terminal': 'term_coord',
                'host': 'local',
                'agent': 'cursor',
                'model': 'm1',
                'rework_agent': 'cursor',
                'rework_model': 'm1',
                'repo_roots': {cls.APP_REPO: root},
            },
            'host_caps': {'local': 4},
            'worker_stall': {'needs_elon_label': 'needs-elon', 'needs_redesign_label': 'needs-redesign'},
        }

    def _scan(self, pr, state, root, now=NOW, checks_lock_live=None, detached_rc=0):
        worker_starts = []
        detached_starts = []
        if 'issue_scan_backlog_sweep_at' not in state:
            state['issue_scan_backlog_sweep_at'] = now + 300
        notices, log_bits = fw.issue_scan_pass(
            self._config(root),
            state,
            now,
            [],
            list_issues=lambda _r: [],
            pr_fetch=lambda _r: [pr],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (worker_starts.append(cmd), 0)[1],
            start_detached=lambda cmd, extra_env=None: (detached_starts.append(cmd), detached_rc)[1],
            checks_lock_live=checks_lock_live or (lambda _r: False),
        )
        return worker_starts, detached_starts, notices, log_bits

    def test_pr_diff_failure_dispatches_rework_instead_of_stale_main_rerun(self):
        with tempfile.TemporaryDirectory() as td:
            pusher, local, old_main = self._init_remote_and_clones(td)
            self._push_main(pusher, 'advance main')
            pr = self._failing_pr(
                19089,
                HEAD,
                old_main,
                diff_paths=['web/src/components/CartDrawer.tsx'],
                failure_body='check-ux-scar failed:\nweb/src/components/CartDrawer.tsx: missing regression test',
            )
            self.assertTrue(fw.pr_red_check_in_diff(pr))

            state = {}
            workers, detached, _notices, bits = self._scan(pr, state, local)
            self.assertEqual(detached, [], bits)
            self.assertEqual(len(workers), 1, bits)
            self.assertIn('rework', ' '.join(workers[0]).lower())
            self.assertNotIn('head_checks_stale_main=' + HEAD[:8], bits)
            self.assertNotIn('head_checks_stale_main_running=' + HEAD[:8], bits)
            self.assertEqual(state.get('head_checks_stale_main_reruns', {}).get(self.APP_REPO, {}), {})

    def test_unrelated_main_failure_reruns_stale_main_up_to_cap_of_two_per_head(self):
        with tempfile.TemporaryDirectory() as td:
            pusher, local, m0 = self._init_remote_and_clones(td)
            pr = self._failing_pr(
                19090,
                HEAD,
                m0,
                diff_paths=['web/src/components/CartDrawer.tsx'],
                failure_body='FAIL api/tests/unrelated_main_suite.test.ts\nAssertionError: expected 1 to be 2',
            )
            self.assertFalse(fw.pr_red_check_in_diff(pr))

            state = {}
            # First main advance: failed start must not burn a cap slot; subsequent success takes slot 1.
            m1 = self._push_main(pusher, 'main-1')
            workers_fail, detached_fail, _, bits_fail = self._scan(pr, state, local, now=NOW, detached_rc=1)
            self.assertEqual(workers_fail, [], bits_fail)
            self.assertEqual(len(detached_fail), 1, bits_fail)
            # Clear park so the retry against m1 can succeed and consume slot 1.
            state.pop('parked', None)

            workers_1, detached_1, _, bits_1 = self._scan(pr, state, local, now=NOW + 60)
            self.assertEqual(workers_1, [], bits_1)
            self.assertEqual(len(detached_1), 1, bits_1)
            self.assertIn('head_checks_stale_main=' + HEAD[:8], bits_1)
            self.assertIn(fw.stale_main_rerun_key(HEAD, m1), state['head_checks_stale_main_reruns'][self.APP_REPO])

            # Second main advance: consumes slot 2.
            m2 = self._push_main(pusher, 'main-2')
            workers_2, detached_2, _, bits_2 = self._scan(pr, state, local, now=NOW + 120)
            self.assertEqual(workers_2, [], bits_2)
            self.assertEqual(len(detached_2), 1, bits_2)
            self.assertIn('head_checks_stale_main=' + HEAD[:8], bits_2)
            self.assertIn(fw.stale_main_rerun_key(HEAD, m2), state['head_checks_stale_main_reruns'][self.APP_REPO])

            # Third main advance: cap of 2 reached for (repo, pr 19090, HEAD), no 3rd rerun.
            m3 = self._push_main(pusher, 'main-3')
            workers_3, detached_3, _, bits_3 = self._scan(pr, state, local, now=NOW + 180)
            self.assertEqual(workers_3, [], bits_3)
            self.assertEqual(detached_3, [], bits_3)
            self.assertNotIn('head_checks_stale_main=' + HEAD[:8], bits_3)
            self.assertIn('head_checks_stale_main_capped=' + HEAD[:8], bits_3)
            self.assertNotIn(fw.stale_main_rerun_key(HEAD, m3), state['head_checks_stale_main_reruns'][self.APP_REPO])

            # Same PR on a new head gets a fresh cap of 2.
            new_head_pr = self._failing_pr(
                19090,
                OTHER,
                m0,
                diff_paths=['web/src/components/CartDrawer.tsx'],
                failure_body='FAIL api/tests/unrelated_main_suite.test.ts',
            )
            _, detached_new_head, _, bits_new_head = self._scan(new_head_pr, state, local, now=NOW + 240)
            self.assertEqual(len(detached_new_head), 1, bits_new_head)
            self.assertIn('head_checks_stale_main=' + OTHER[:8], bits_new_head)

            # Different PR number in the same repo with HEAD has its own per-(repo, pr_num, head) cap.
            other_pr = self._failing_pr(
                19091,
                HEAD,
                m0,
                diff_paths=['web/src/components/CartDrawer.tsx'],
                failure_body='FAIL api/tests/unrelated_main_suite.test.ts',
            )
            _, detached_other_pr, _, bits_other_pr = self._scan(other_pr, state, local, now=NOW + 300)
            self.assertEqual(len(detached_other_pr), 1, bits_other_pr)
            self.assertIn('head_checks_stale_main=' + HEAD[:8], bits_other_pr)


    DOTFILES_PATHS = ['changelog.d/fix-stale-main-rework-starvation.md', 'script/tests/test_fleet_watch_red_checks.py']
    SELECTOR_STEP = 'SELECT_SCRIPT_TESTS_SKIP=/dev/null bash script/select-changed-script-tests.sh ' + ' '.join(DOTFILES_PATHS)
    # The PR's own test file passes; the one failure is a test that is already red on main.
    SELECTOR_OUTPUT = (
        'Selected: script/tests/test_fleet_watch_red_checks.py\n'
        'Selected: script/tests/test_fleet_watch_routing.py\n'
        'Script tests: 2\n'
        'Pool order (4 jobs): script/tests/test_fleet_watch_routing.py script/tests/test_fleet_watch_red_checks.py\n'
        '======================================================================\n'
        'FAIL: test_failed_fable_worker_restarts_once (test_fleet_watch_routing.FleetPause)\n'
        '----------------------------------------------------------------------\n'
        'Traceback (most recent call last):\n'
        '  File "script/tests/test_fleet_watch_routing.py", line 412, in test_failed_fable_worker_restarts_once\n'
        '    self.assertEqual(len(starts), 1)\n'
        'AssertionError: 0 != 1\n'
        '\n'
        'Ran 108 tests in 15.253s\n'
        '\n'
        'FAILED (failures=1)\n'
        'Timed script/tests/test_fleet_watch_routing.py: 16s, exit 1\n'
        '....................................\n'
        '----------------------------------------------------------------------\n'
        'Ran 36 tests in 2.847s\n'
        '\n'
        'OK\n'
        'Timed script/tests/test_fleet_watch_red_checks.py: 3s, exit 0'
    )
    LOCALE_PATHS = ['web/src/app/x/client.tsx', 'web/src/lib/cart.test.ts']
    LOCALE_STEP = 'cd web && bun run check:locales'
    LOCALE_OUTPUT = (
        '$ bun bin/check-locales.ts\n'
        'locale sync: 3 keys missing in zh-TW\n'
        'error: script "check:locales" exited with code 1'
    )

    @staticmethod
    def _head_checks_receipt(diff_paths, failing_command, failing_output, cut=False):
        """The comment under its `Checks: FAIL` line, in the head-checks.sh shape: passing steps whose Command
        lists the diff files, then the failing step, then Total. cut=True is the shape past the comment cap,
        where head-checks.sh lifts the failing Result above every step."""
        steps = (
            'Command: files=( %s); targets=(); for f in ${files[@]+"${files[@]}"}; do case "$f" in *.sh)'
            ' targets+=("$f") ;; esac; done; shellcheck -s bash --severity=error "${targets[@]}"\n'
            'Result: exit 0\n'
            'Duration: 0s\n'
            '\n'
            'Command: bash script/tests/no-project-names.test.sh\n'
            '2760 checked, 0 problems\n'
            'ok: no project names in tracked text files\n'
            'Result: exit 0\n'
            'Duration: 8s\n'
            '\n'
            'Command: %s\n'
            '%s\n'
        ) % (' '.join(diff_paths), failing_command, failing_output)
        failed = 'Result: exit 1; remaining checks stopped\nDuration: 44s\n'
        if cut:
            return (failed + steps + '[... 318 lines omitted]\n\n'
                    'Receipt cut to fit 60000 characters. Full log: /tmp/head-checks.Xq2f1.log\nTotal: 53s')
        return steps + failed + '\nTotal: 53s'

    def _assert_one_recheck_and_no_worker(self, number, diff_paths, receipt):
        with tempfile.TemporaryDirectory() as td:
            pusher, local, old_main = self._init_remote_and_clones(td)
            self._push_main(pusher, 'advance main')
            pr = self._failing_pr(number, HEAD, old_main, diff_paths, receipt)
            workers, detached, _notices, bits = self._scan(pr, {}, local)
            self.assertEqual(workers, [], bits)
            self.assertEqual(len(detached), 1, bits)
            self.assertIn('head_checks_stale_main=' + HEAD[:8], bits)

    def test_selected_diff_test_with_unrelated_failure_reruns_stale_main(self):
        self._assert_one_recheck_and_no_worker(
            19092, self.DOTFILES_PATHS,
            self._head_checks_receipt(self.DOTFILES_PATHS, self.SELECTOR_STEP, self.SELECTOR_OUTPUT))

    def test_cut_receipt_with_unrelated_failure_reruns_stale_main(self):
        self._assert_one_recheck_and_no_worker(
            19093, self.DOTFILES_PATHS,
            self._head_checks_receipt(self.DOTFILES_PATHS, self.SELECTOR_STEP, self.SELECTOR_OUTPUT, cut=True))

    def test_passing_bun_header_for_diff_file_reruns_stale_main(self):
        output = (
            'bun test v1.2.19 (aad3abea)\n'
            '\n'
            'web/src/lib/cart.test.ts:\n'
            '(pass) cart > adds an item [0.42ms]\n'
            '(pass) cart > removes an item [0.11ms]\n'
            '\n'
            'web/src/lib/locale-sync.test.ts:\n'
            '(pass) locale sync > reads every locale file [0.31ms]\n'
            '(fail) locale sync > every key exists in zh-TW [1.20ms]\n'
            '\n'
            ' 3 pass\n'
            ' 1 fail\n'
            'Failing tests:\n'
            'locale sync > every key exists in zh-TW [1.20ms]'
        )
        self._assert_one_recheck_and_no_worker(
            19094, self.LOCALE_PATHS, self._head_checks_receipt(self.LOCALE_PATHS, 'bun test web/src/lib', output))

    def test_failure_naming_no_diff_file_reworks_after_cap(self):
        with tempfile.TemporaryDirectory() as td:
            pusher, local, m0 = self._init_remote_and_clones(td)
            pr = self._failing_pr(
                19095, HEAD, m0, self.LOCALE_PATHS,
                self._head_checks_receipt(self.LOCALE_PATHS, self.LOCALE_STEP, self.LOCALE_OUTPUT))
            state = {}
            for move in (1, 2):
                self._push_main(pusher, 'main-%d' % move)
                workers, detached, _, bits = self._scan(pr, state, local, now=NOW + 60 * move)
                self.assertEqual(workers, [], bits)
                self.assertEqual(len(detached), 1, bits)
                self.assertIn('head_checks_stale_main=' + HEAD[:8], bits)

            self._push_main(pusher, 'main-3')
            workers, detached, _, bits = self._scan(pr, state, local, now=NOW + 180)
            self.assertEqual(detached, [], bits)
            self.assertEqual(len(workers), 1, bits)
            self.assertIn('rework', ' '.join(workers[0]).lower())
            self.assertIn('head_checks_stale_main_capped=' + HEAD[:8], bits)

    def test_capped_failure_waits_for_its_own_running_recheck_before_rework(self):
        with tempfile.TemporaryDirectory() as td:
            pusher, local, m0 = self._init_remote_and_clones(td)
            pr = self._failing_pr(
                19099, HEAD, m0, self.LOCALE_PATHS,
                self._head_checks_receipt(self.LOCALE_PATHS, self.LOCALE_STEP, self.LOCALE_OUTPUT))
            state = {}
            for move in (1, 2):
                self._push_main(pusher, 'main-%d' % move)
                _, detached, _, bits = self._scan(pr, state, local, now=NOW + 60 * move)
                self.assertEqual(len(detached), 1, bits)

            self._push_main(pusher, 'main-3')
            own_lock = []

            def own_recheck_running(_root, pr_num, head):
                own_lock.append((pr_num, head))
                return True

            with mock.patch.object(fw, 'head_checks_head_lock_live', own_recheck_running):
                workers, detached, _, bits = self._scan(pr, state, local, now=NOW + 180)
            self.assertEqual(workers, [], bits)
            self.assertEqual(detached, [], bits)
            self.assertIn('head_checks_stale_main_running=' + HEAD[:8], bits)
            self.assertIn((19099, HEAD), own_lock)

            workers, detached, _, bits = self._scan(pr, state, local, now=NOW + 240)
            self.assertEqual(detached, [], bits)
            self.assertEqual(len(workers), 1, bits)
            self.assertIn('rework', ' '.join(workers[0]).lower())

    def test_app_relative_path_in_failing_step_dispatches_rework(self):
        with tempfile.TemporaryDirectory() as td:
            pusher, local, old_main = self._init_remote_and_clones(td)
            self._push_main(pusher, 'advance main')
            output = "src/app/x/client.tsx:109:7 - error TS2322: Type 'string' is not assignable to type 'number'."
            pr = self._failing_pr(
                19096, HEAD, old_main, self.LOCALE_PATHS,
                self._head_checks_receipt(self.LOCALE_PATHS, 'cd web && bunx tsc --noEmit', output))
            workers, detached, _notices, bits = self._scan(pr, {}, local)
            self.assertEqual(detached, [], bits)
            self.assertEqual(len(workers), 1, bits)
            self.assertIn('rework', ' '.join(workers[0]).lower())

    def test_failure_naming_no_diff_file_reworks_when_main_has_not_moved(self):
        with tempfile.TemporaryDirectory() as td:
            _pusher, local, main = self._init_remote_and_clones(td)
            pr = self._failing_pr(
                19097, HEAD, main, self.LOCALE_PATHS,
                self._head_checks_receipt(self.LOCALE_PATHS, self.LOCALE_STEP, self.LOCALE_OUTPUT))
            workers, detached, _notices, bits = self._scan(pr, {}, local)
            self.assertEqual(detached, [], bits)
            self.assertEqual(len(workers), 1, bits)
            self.assertIn('rework', ' '.join(workers[0]).lower())


    def test_failing_step_matches_a_diff_file_by_whole_path_only(self):
        diff = ['web/src/a.ts']
        cases = (
            ('web/src/a.ts(12,3): error TS2322', True),
            ('src/a.ts:12:3 - error TS2322', True),
            ('./src/a.ts:12:3 - error TS2322', True),
            ('/Users/ci/_checks-run-35330-7mQDlY/web/src/a.ts\n  55:5  error  prefer-const', True),
            ('src/a.tsx:12:3 - error TS2322', False),
            ('other/src/a.ts:12:3 - error TS2322', False),
            ('/Users/ci/_checks-run-35330-7mQDlY/other/src/a.ts\n  55:5  error  prefer-const', False),
            ('src/a.ts.snap does not match', False),
        )
        for output, named in cases:
            with self.subTest(output=output):
                pr = self._failing_pr(
                    19098, HEAD, OTHER, diff, self._head_checks_receipt(diff, 'cd web && bun run typecheck', output))
                self.assertEqual(fw.pr_failing_step_names_diff_file(pr), named)
        no_file_list = self._failing_pr(19098, HEAD, OTHER, [], self._head_checks_receipt(diff, 'true', 'boom'))
        del no_file_list['files']
        self.assertTrue(fw.pr_failing_step_names_diff_file(no_file_list))


class GhWriteGuardTrips(unittest.TestCase):
    """The gh guard fails a test that writes to GitHub and lets a read through."""

    def run_case(self, body):
        class Probe(unittest.TestCase):
            def runTest(self):
                fleet_env.guard_gh_writes(self)
                body(self)

        result = unittest.TestResult()
        Probe().run(result)
        return result

    def test_real_gh_issue_create_fails_the_test(self):
        def write(_test):
            subprocess.run(['gh', 'issue', 'create', '--repo', REPO, '--title', 't', '--body', 'b'],
                           capture_output=True, text=True)

        result = self.run_case(write)
        self.assertEqual(result.errors, [])
        self.assertEqual(len(result.failures), 1)
        self.assertIn('gh issue create', result.failures[0][1])

    def test_gh_read_passes_the_guard(self):
        def read(_test):
            subprocess.run(['gh', 'issue', 'list', '--repo', REPO], capture_output=True, text=True)

        result = self.run_case(read)
        self.assertEqual(result.errors + result.failures, [])


if __name__ == '__main__':
    unittest.main()
