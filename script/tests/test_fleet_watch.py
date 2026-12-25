import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

# Load by file path so both `python3 -m unittest <file>` and `discover` work from the repo root.
# Keeps log lines off ~/.orca/logs (#1864). Must run before fleet-watch.py loads.
_env_spec = importlib.util.spec_from_file_location('fleet_watch_test_env', Path(__file__).parent / 'fleet_watch_test_env.py')
fleet_watch_test_env = importlib.util.module_from_spec(_env_spec)
_env_spec.loader.exec_module(fleet_watch_test_env)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)


class StallRestartViaWorkerStartupTests(unittest.TestCase):
    def test_stall_restart_start_args_uses_worker_startup_instead_of_direct_worker_start(self):
        cfg = {'runs': [{'id': 'run_1', 'terminal': 'term_sender', 'waiter_pattern': 'w'}]}
        w = {
            'dispatchId': 'disp_old',
            'taskId': 'task_1',
            'runId': 'run_1',
            'agent': 'claude',
            'resource': {'worktreeId': 'repo::/wt'},
            'projection': {
                'host': {'id': 'local'},
                'provider': {'id': 'claude', 'model': 'claude-sonnet-5-5-medium'},
                'outcome': 'in_progress',
                'liveness': {'verdict': 'idle'},
            },
        }
        args = fw.worker_stall_restart_start_args(w, 'disp_old', 'run_1', cfg)
        self.assertIsNotNone(args)
        self.assertEqual(args[0], 'bash')
        self.assertTrue(str(args[1]).endswith('worker-startup.sh'))
        self.assertNotIn('worker-start', args)
        self.assertNotIn('orchestration', args)
        self.assertEqual(args[args.index('--run') + 1], 'run_1')
        self.assertEqual(args[args.index('--task') + 1], 'task_1')
        self.assertEqual(args[args.index('--retry-of') + 1], 'disp_old')
        self.assertEqual(args[args.index('--worktree') + 1], 'repo::/wt')
        self.assertEqual(args[args.index('--agent') + 1], 'claude')
        self.assertEqual(args[args.index('--from') + 1], 'term_sender')
        self.assertEqual(args[args.index('--model') + 1], 'claude-sonnet-5-5-medium')

    def test_rpc_executes_worker_startup_command_without_prepending_orca(self):
        seen = []

        def fake_run(cmd, **kwargs):
            seen.append(cmd)
            return subprocess.CompletedProcess(
                cmd, 0, stdout='{"ok": true, "result": {"dispatchId": "disp_new"}}', stderr='',
            )

        with patch.object(fw.subprocess, 'run', side_effect=fake_run):
            res = fw.rpc('bash', '/path/to/worker-startup.sh', '--run', 'r1', '--task', 't1')
        self.assertEqual(res, {'dispatchId': 'disp_new'})
        self.assertEqual(seen, [['bash', '/path/to/worker-startup.sh', '--run', 'r1', '--task', 't1']])


SHOWN = {'dispatchId': 'd_show', 'server': 'blueDevil', 'stage': 'server_record', 'state': 'succeeded',
         'status': 'completed'}


def settled_local(status='completed', state='succeeded', **extra):
    row = {'dispatchId': 'd_loc', 'dispatchStatus': status, 'workerState': state,
           'projection': {'host': {'id': 'local'}}}
    row.update(extra)
    return row


def dirty_repo(tmp):
    subprocess.run(['git', 'init', '-q', tmp], check=True)
    Path(tmp, 'x').write_text('dirty')


class SettledRowCapTests(unittest.TestCase):
    cfg = {'local_host': 'hostA', 'host_caps': {'local': 3}}

    def setUp(self):
        env = patch.dict('os.environ', {'FLEET_WATCH_TEST_LOAD_PER_CORE': '0.10', 'FLEET_WATCH_TEST_FREE_GB': '16.0'})
        env.start()
        self.addCleanup(env.stop)

    def test_worker_show_server_record_is_a_remote_row_and_freed(self):
        row = fw._shown_remote_worker('d_show', lambda *a: dict(SHOWN))
        self.assertTrue(fw._remote_server_row(row))
        self.assertEqual(fw.projection_host_id(row), 'blueDevil')
        self.assertEqual(fw.remote_environment(row), 'blueDevil')
        occupies, info, _ = fw.classify_worker(row, None, self.cfg, {})
        self.assertFalse(occupies)
        self.assertEqual(info['category'], 'freed')

    def test_reconcile_records_show_row_and_adds_only_remote_rows(self):
        workers, state = [], {}
        msgs = [{'id': 'm1', 'type': 'worker_done',
                 'body': 'Orca rejected this worker_done: worker_done references unknown dispatch',
                 'payload': {'dispatchId': 'd_show'}}]
        fw.reconcile_remote_completions(self.cfg, state, workers, msgs, lambda *a: dict(SHOWN))
        self.assertIn('d_show', state['remote_reconciled'])
        self.assertEqual(len(workers), 1)
        self.assertFalse(fw.classify_worker(workers[0], None, self.cfg, {})[0])

    def test_settled_local_row_without_checkout_or_liveness_is_freed(self):
        for state in ('succeeded', 'failed', 'stopped'):
            occupies, info, _ = fw.classify_worker(settled_local(state=state), None, self.cfg, {})
            self.assertFalse(occupies, state)
            self.assertEqual(info['category'], 'freed')

    def test_settled_local_row_with_gone_worktree_is_freed(self):
        row = settled_local(resource={'worktreeId': 'r::/nonexistent/wt-1394'})
        self.assertFalse(fw.classify_worker(row, None, self.cfg, {})[0])

    def test_settled_local_row_with_dirty_worktree_stays_retained(self):
        with tempfile.TemporaryDirectory() as d:
            dirty_repo(d)
            row = settled_local(resource={'worktreeId': 'r::' + d})
            occupies, info, _ = fw.classify_worker(row, None, self.cfg, {})
            self.assertTrue(occupies)
            self.assertEqual(info['category'], 'retained')

    def test_cap_reason_reports_live_and_retained(self):
        with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as e:
            dirty_repo(d)
            dirty_repo(e)
            rows = [settled_local(dispatchId="r%d" % i, resource={"worktreeId": "r::" + p}) for i, p in enumerate((d, e))]
            rows.append({'dispatchId': 'live1', 'dispatchStatus': 'running', 'projection': {'host': {'id': 'local'}}})
            cfg = {'local_host': 'hostA', 'host_caps': {'local': 1}}
            res = fw.admit('local', cfg, workers=rows, env_names={})
            self.assertFalse(res['admitted'])
            self.assertEqual((res['live_count'], res['retained_count']), (1, 2))
            self.assertIn('3/1 (live=1 retained=2)', res['reason'])


class BodyGateFallbackTests(unittest.TestCase):
    pr = {'number': 7, 'headRefName': 'mingster/b7', 'body': 'Builder: agent=claude model=sonnet\nno check'}

    def run_gate(self, workers, dry=False):
        sent, lines, bits, state = [], [], [], {}
        blocked = fw.body_gate_blocks_verifier(
            self.pr, workers, state, 'o/r', dry, lambda t, m: sent.append((t, m)), lines, 'abc', bits)
        return blocked, sent, lines, bits

    def test_no_builder_lets_the_verifier_start(self):
        blocked, sent, lines, bits = self.run_gate([])
        self.assertFalse(blocked)
        self.assertEqual((sent, lines, bits), ([], [], []))

    def test_settled_builder_lets_the_verifier_start(self):
        w = {'dispatchId': 'b', 'dispatchStatus': 'completed', 'workerState': 'succeeded', 'branch': 'mingster/b7'}
        self.assertFalse(self.run_gate([w])[0])

    def test_live_builder_matched_by_branch_is_mailed_and_blocks(self):
        w = {'dispatchId': 'b', 'dispatchStatus': 'running', 'branch': 'mingster/b7',
             'agentTerminalHandle': 'term_b'}
        blocked, sent, lines, bits = self.run_gate([w])
        self.assertTrue(blocked)
        self.assertEqual(len(sent), 1)
        self.assertEqual(bits, ['body_gate=7'])
        self.assertTrue(any('body-gate' in line for line in lines))


class BabysitReposFallbackTests(unittest.TestCase):
    def test_repos_and_roots_come_from_repo_roots_before_bind(self):
        with patch.object(fw, 'repos_from_roots', return_value=(['o/r'], {'o/r': '/p'})):
            cfg = {'repo_roots': ['/p']}
            self.assertEqual(fw.babysit_repos(cfg), ['o/r'])
            self.assertEqual(fw.babysit_settings(cfg)[3], {'o/r': '/p'})


if __name__ == '__main__':
    unittest.main()


class IssueHasLiveDispatchTests(unittest.TestCase):
    """#1960: the same-issue guard matches a live worker by task title, task spec Refs or branch, not only the title."""

    @staticmethod
    def live(**extra):
        # A real worker-list --full row (workspace is '<id>::<path>'); the pane title never reaches this row.
        row = {'dispatchId': 'ctx_hand', 'taskId': 'task_hand', 'state': 'ready', 'outcome': 'in_progress',
               'liveness': 'live', 'agent': 'claude', 'terminal': 'term_h', 'terminalState': 'active',
               'workspace': 'ws_9::/workspaces/example/hand-start', 'host': 'local',
               'projection': {}, 'dispatchStatus': 'running'}
        row.update(extra)
        return row

    def test_task_title_still_matches(self):
        self.assertTrue(fw.issue_has_live_dispatch([self.live(_task_title='#42|fullstack-dev')], 42))

    def test_untitled_worker_whose_branch_names_the_issue_blocks(self):
        for workspace in ('ws_9::/workspaces/example/b42', 'ws_9::/workspaces/example/w42'):
            with self.subTest(workspace):
                self.assertTrue(fw.issue_has_live_dispatch([self.live(workspace=workspace)], 42))
        self.assertTrue(fw.issue_has_live_dispatch([self.live(branch='someone/b42')], 42))
        self.assertFalse(fw.issue_has_live_dispatch([self.live(workspace='ws_9::/workspaces/example/b421')], 42))

    def test_untitled_worker_whose_task_spec_refs_the_issue_blocks(self):
        row = self.live(_task_spec='Refs owner/repo#42\n\n## Task\nbuild it')
        self.assertTrue(fw.issue_has_live_dispatch([row], 42))
        self.assertFalse(fw.issue_has_live_dispatch([row], 4))

    def test_ended_worker_does_not_block(self):
        row = self.live(workspace='ws_9::/workspaces/example/b42', dispatchStatus='completed')
        self.assertFalse(fw.issue_has_live_dispatch([row], 42))

    def test_fetch_workers_carries_the_task_spec(self):
        def fake_rpc(*args):
            if args[1] == 'task-list':
                self.assertIn('--full', args)
                return {'tasks': [{'id': 'task_hand', 'title': 'hand start', 'spec': 'Refs #42\n'}]}
            raise AssertionError(args)

        def fake_pages(*args):
            yield {'workers': [self.live()]}
        with patch.object(fw, 'rpc', fake_rpc), patch.object(fw, 'list_pages', fake_pages):
            rows = fw.fetch_workers({'runs': [{'id': 'run_1'}]})
        self.assertEqual(rows[0]['_task_spec'], 'Refs #42\n')
        self.assertTrue(fw.issue_has_live_dispatch(rows, 42))


class ModelNoneIsNotColdReviewTests(unittest.TestCase):
    """Review: PASS model=none is not a cold review: tier 0 waits for a Verdict, and the verifier gate still opens (#1730 follow-up)."""
    HEAD = 'a' * 40
    TIER0_FILES = [{'path': 'script/tests/test_docs_gate.py', 'additions': 10, 'deletions': 2}]

    def pr(self, *comments, files=None, head=HEAD):
        row = {
            'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head,
            'files': self.TIER0_FILES if files is None else files,
            'statusCheckRollup': [{'name': 'script-tests', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
            'mergeable': 'MERGEABLE', 'mergeStateStatus': 'CLEAN', 'comments': list(comments),
        }
        return row

    def comment(self, body, **flags):
        return dict({'body': body, 'createdAt': '2026-11-28T10:00:00Z'}, **flags)

    def verdict(self, status='PASS', head=HEAD):
        return self.comment('Verdict: %s head=%s verifier=ctx_v author=ctx_a agent=claude model=opus' % (status, head))

    def test_model_none_review_is_not_cold_and_waits(self):
        row = self.pr(self.comment('Review: PASS head=%s model=none' % self.HEAD))
        config = {'issue_scan': {'enabled': True, 'pr_repos': ['owner/repo']}}
        self.assertTrue(fw.review_passed_at_head(row))
        self.assertFalse(fw.cold_review_passed_at_head(row))
        self.assertFalse(fw.tier0_ship_pending(config, {}, 'owner/repo', row))
        self.assertEqual(fw.classify_open_pr(row, repo_root=None), 'waiting')

    def test_valid_verdict_is_ready(self):
        row = self.pr(self.comment('Review: PASS head=%s model=none' % self.HEAD), self.verdict())
        self.assertEqual(fw.classify_open_pr(row, repo_root=None), 'ready')

    def test_real_model_review_is_ready_without_verdict(self):
        row = self.pr(self.comment('Review: PASS head=%s model=opus' % self.HEAD))
        self.assertTrue(fw.cold_review_passed_at_head(row))
        self.assertEqual(fw.classify_open_pr(row, repo_root=None), 'ready')

    def test_real_model_review_keeps_tier0_ship_pending(self):
        row = self.pr(self.comment('Review: PASS head=%s model=opus' % self.HEAD))
        config = {'issue_scan': {'enabled': True, 'pr_repos': ['owner/repo']}}
        self.assertTrue(fw.tier0_ship_pending(config, {}, 'owner/repo', row))

    def test_verifier_gate_still_opens_for_model_none(self):
        row = self.pr(self.comment('Review: PASS head=%s model=none' % self.HEAD))
        self.assertTrue(fw.review_passed_at_head(row))

    def test_edited_fail_after_real_pass_is_not_cold(self):
        row = self.pr(
            self.comment('Review: PASS head=%s model=opus' % self.HEAD),
            self.comment('Review: FAIL head=%s model=opus' % self.HEAD, includesCreatedEdit=True),
        )
        self.assertFalse(fw.cold_review_passed_at_head(row))
        self.assertTrue(fw.review_failed_at_head(row))

    def test_edited_pass_does_not_hide_unedited_verdict_fail(self):
        row = self.pr(
            self.comment('Review: PASS head=%s model=none' % self.HEAD),
            self.verdict(status='FAIL'),
            self.comment(self.verdict(status='PASS')['body'], isMinimized=True),
        )
        self.assertFalse(fw.pr_verdict_valid_for_head(row, repo_root=None))
        self.assertFalse(fw.classify_open_pr(row, repo_root=None) == 'ready')

    def test_bare_pass_verdict_is_not_valid(self):
        """ship.sh's verdict_re needs verifier= and author=, so a bare PASS is no Verdict to merge on (#2330)."""
        self.assertTrue(fw.pr_verdict_valid_for_head(self.pr(self.verdict()), repo_root=None))
        for status in ('PASS', 'PASS+NOTES'):
            row = self.pr(self.comment('Verdict: %s head=%s' % (status, self.HEAD)))
            self.assertFalse(fw.pr_verdict_valid_for_head(row, repo_root=None), status)


class TemplateSyncMechanicalShipTests(unittest.TestCase):
    """A template-sync-pr.sh PR with Checks and Review PASS ships with ship.sh --mechanical, others never do (#2804)."""
    REPO = 'owner/app'
    HEAD = 'c' * 40
    NOW = 1_700_000_000.0
    SYNC_BODY = 'Generated by template-sync-pr.sh.\n\nBuilder: agent=script model=template-sync-pr.sh\n'
    CONFIG = {
        'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'r', 'from_terminal': 't', 'host': 'local',
                       'agent': 'cursor', 'model': 'm', 'repo_roots': {REPO: '/tmp/app'}},
        'host_caps': {'local': 4},
        'work_order': None,
    }

    def pr(self, body=SYNC_BODY, checks='PASS', review='PASS', files=None):
        comments = []
        if checks:
            comments.append({'body': 'Checks: %s head=%s' % (checks, self.HEAD), 'createdAt': '2023-11-14T21:00:00Z'})
        if review:
            comments.append({'body': 'Review: %s head=%s model=opus' % (review, self.HEAD),
                             'createdAt': '2023-11-14T21:00:00Z'})
        return {
            'number': 15, 'state': 'OPEN', 'isDraft': False, 'headRefOid': self.HEAD, 'headRefName': 'template-sync',
            'mergeable': 'MERGEABLE', 'labels': [], 'body': body,
            'files': files or [{'path': '.claude/agent-team-pin', 'additions': 1, 'deletions': 1},
                               {'path': 'script/ship.sh', 'additions': 2, 'deletions': 2}],
            'statusCheckRollup': [{'name': 'build', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
            'comments': comments,
        }

    def scan(self, rows, state, code=0, reason=''):
        starts = []

        def start(command):
            starts.append(command)
            return fw.BabysitStartResult(code, reason)

        notices, _log = fw.issue_scan_pass(
            self.CONFIG, state, self.NOW, [], list_issues=lambda _r: [], pr_fetch=lambda _r: rows,
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'reason': 'ok'},
            start_worker=start, start_detached=lambda _c: fw.BabysitStartResult(0))
        return [c for c in starts if any(str(p).endswith('ship.sh') for p in c)], notices

    def test_template_sync_pr_with_checks_and_review_pass_ships_mechanical(self):
        row = self.pr()
        self.assertEqual(fw.classify_open_pr(row, repo='owner/app'), 'ready')
        with patch.object(fw, 'small_lane_no_verifier', return_value=''):
            starts, _n = self.scan([row], {})
        self.assertEqual(len(starts), 1)
        self.assertIn('--mechanical', starts[0])
        self.assertEqual(starts[0][starts[0].index('--pr') + 1], '15')

    def test_normal_pr_never_gets_mechanical(self):
        row = self.pr(body='Builder: agent=claude model=opus\n')
        self.assertFalse(fw.template_sync_mechanical_ready(row))
        self.assertNotIn('--mechanical', fw.build_ship_command(self.REPO, row, '/tmp/app'))

    def test_template_sync_pr_without_checks_pass_or_with_review_fail_is_not_mechanical(self):
        for row in (self.pr(checks=None), self.pr(checks='FAIL'), self.pr(review=None), self.pr(review='FAIL')):
            self.assertFalse(fw.template_sync_mechanical_ready(row))
            self.assertNotIn('--mechanical', fw.build_ship_command(self.REPO, row))
        with patch.object(fw, 'small_lane_no_verifier', return_value=''):
            self.assertEqual(fw.classify_open_pr(self.pr(review='FAIL'), repo='owner/app'), 'needs_fix')
            starts, _n = self.scan([self.pr(review=None)], {})
        self.assertEqual(starts, [])

    def test_model_none_review_is_not_mechanical(self):
        """pr-review.sh posts Review: PASS model=none for a docs only diff with no reader, so it never ships --mechanical."""
        row = self.pr(review=None, files=[{'path': 'docs/agents/team.md', 'additions': 1, 'deletions': 1}])
        row['comments'].append({'body': 'Review: PASS head=%s model=none' % self.HEAD, 'createdAt': '2023-11-14T21:00:00Z'})
        self.assertFalse(fw.template_sync_mechanical_ready(row))
        self.assertNotIn('--mechanical', fw.build_ship_command(self.REPO, row))
        with patch.object(fw, 'small_lane_no_verifier', return_value=''):
            starts, _n = self.scan([row], {})
        self.assertEqual(starts, [])

    def test_red_required_check_is_not_mechanical(self):
        row = self.pr()
        row['statusCheckRollup'][0]['conclusion'] = 'FAILURE'
        self.assertFalse(fw.template_sync_mechanical_ready(row))

    def test_mechanical_refusal_escalates_once_and_does_not_loop(self):
        state = {}
        reason = 'ship: refused: --mechanical needs a pure substitution or deletion diff: a.md: 0 removed, 3 added'
        with patch.object(fw, 'small_lane_no_verifier', return_value=''):
            starts, notices = self.scan([self.pr()], state, code=1, reason=reason)
            self.assertEqual(len(starts), 1)
            urgent = [n for n in notices if isinstance(n, fw.Urgent) and '--mechanical needs' in n]
            self.assertEqual(len(urgent), 1)
            starts, notices = self.scan([self.pr()], state, code=1, reason=reason)
        self.assertEqual(starts, [])
        self.assertFalse(any('ship refused' in str(n) for n in notices))


class UiSweepVerifierTests(unittest.TestCase):
    """A UI `Sweep:` PR gets a cross-family verifier on every lane that skips one, as ship.sh needs its Verdict (#2978)."""
    APP = 'owner/app'
    DOT = 'owner/dotfiles'
    HEAD = 'd' * 40
    SWEEP = '## Task\nSweep: replace the raw spinner with the shared one\n'
    UI = 'web/src/components/Card.tsx'

    def pr(self, path=UI, body='Closes #7'):
        return {
            'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': self.HEAD, 'headRefName': 'sweep',
            'mergeable': 'MERGEABLE', 'mergeStateStatus': 'CLEAN', 'labels': [],
            'body': body + '\nBuilder: agent=claude model=opus\n',
            'files': [{'path': path, 'additions': 30, 'deletions': 30}],
            'statusCheckRollup': [{'name': 'head-checks', 'context': 'head-checks', 'status': 'COMPLETED',
                                   'state': 'SUCCESS', 'conclusion': 'SUCCESS', 'isRequired': True}],
            'comments': [{'body': 'Checks: PASS head=' + self.HEAD, 'createdAt': '2023-11-14T21:00:00Z'},
                         {'body': 'Review: PASS head=%s model=opus' % self.HEAD, 'createdAt': '2023-11-14T21:00:00Z'}],
        }

    def outcome(self, repo, row, size, issue_body):
        """(classify_open_pr result, verifier start commands, babysit lines) with no ship tried yet at this head."""
        starts, avoided = [], []

        def pick(_role, avoid_family=None, *_args, **_kwargs):
            avoided.append(avoid_family)
            return {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}}

        found = None if issue_body is None else ([size], issue_body)
        with tempfile.TemporaryDirectory() as root, \
                patch.object(fw, 'issue_label_names_or_none', lambda _r, _n: [size]), \
                patch.object(fw, 'issue_labels_and_body_or_none', lambda _r, _n: found), \
                patch.object(fw, 'fetch_lint_issue', lambda _r, _n: {'body': issue_body or '', 'comments': []}):
            config = {
                'runs': [{'id': 'r', 'terminal': 't'}],
                'issue_scan': {'enabled': True, 'repos': [repo], 'run': 'r', 'from_terminal': 't', 'host': 'local',
                               'agent': 'cursor', 'model': 'm', 'repo_roots': {repo: root}},
                'babysit': {'enabled': True, 'repos': [repo], 'per_pass_cap': 2},
                'host_caps': {'local': 4}, 'work_order': None,
            }
            ready = fw.classify_open_pr(row, repo=repo)
            _n, lines, _log = fw.babysit_pass(
                config, {}, [], pr_fetch=lambda _r: [row],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
                pick=pick, owner_check=lambda _pr, **_kw: None)
        if starts:
            self.assertEqual(set(avoided), {'claude'}, 'the verifier avoids the builder family')
        return ready, starts, lines

    def assert_verifier(self, *args):
        ready, starts, lines = self.outcome(*args)
        self.assertEqual(ready, 'waiting', 'no ship without a Verdict')
        self.assertEqual(len(starts), 1, lines)
        self.assertTrue(any(' action=verifier' in line for line in lines), lines)

    def assert_no_verifier(self, *args):
        ready, starts, lines = self.outcome(*args)
        self.assertEqual((ready, starts), ('ready', []), lines)

    def test_ui_sweep_gets_a_verifier_on_each_lane_that_skips_one(self):
        self.assert_verifier(self.APP, self.pr(), 'size:S', self.SWEEP)
        self.assert_verifier(self.DOT, self.pr(), 'size:M', self.SWEEP)
        self.assert_verifier(self.APP, self.pr('web/src/components/Card.test.tsx'), 'size:M', self.SWEEP)  # tier 0

    def test_sweep_line_forms_and_other_repo_reference(self):
        for line in ('- Sweep: one pattern', '**Sweep:** one pattern', 'x\r\nSweep: one pattern\r\n'):
            self.assert_verifier(self.APP, self.pr(), 'size:S', line)
        row = self.pr(body='Closes #7\nCloses owner/other#8')
        with patch.object(fw, 'issue_labels_and_body_or_none',
                          lambda repo, _n: ([], self.SWEEP if repo == 'owner/other' else 'x')):
            self.assertTrue(fw.ui_sweep(self.APP, row))

    def test_unreadable_issue_keeps_the_verifier(self):
        self.assert_verifier(self.APP, self.pr(), 'size:S', None)

    def test_ui_pr_that_is_not_a_sweep_still_skips_the_verifier(self):
        for body in ('## Task\nFix it.\n', 'The `Sweep:` line is new.\n', '```\nSweep: an example\n```\n'):
            self.assert_no_verifier(self.APP, self.pr(), 'size:S', body)

    def test_sweep_with_no_ui_path_still_skips_the_verifier(self):
        self.assert_no_verifier(self.APP, self.pr('src/lib/parse.ts'), 'size:S', self.SWEEP)
        self.assert_no_verifier(self.DOT, self.pr('script/foo.sh'), 'size:M', self.SWEEP)

    def test_file_renamed_away_from_a_ui_path_counts_as_ui(self):
        row = self.pr('src/lib/card.ts')
        row['files'][0]['previous_filename'] = self.UI
        self.assert_verifier(self.APP, row, 'size:S', self.SWEEP)

    def test_cut_off_file_list_counts_as_ui(self):
        row = self.pr()
        row['files'] = [{'path': 'src/lib/f%d.ts' % i, 'additions': 1, 'deletions': 0} for i in range(100)]
        self.assert_verifier(self.APP, row, 'size:S', self.SWEEP)
