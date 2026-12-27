"""Unit tests for babysit auto-rerun of stalled cold Review workflow runs (#3126)."""
import importlib.util
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_review_retry', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

REPO = 'mingster/demo'
HEAD = 'a' * 40
NEW_HEAD = 'b' * 40
NOW = 1_800_000_000.0


def iso(ts):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(ts))


def make_pr(number=42, head=HEAD, branch='mingster/b42', checks_done_ago=600,
            review=None, size_label='size:M', builder='Builder: agent=claude model=opus'):
    comments = []
    if review == 'PASS':
        comments.append({'body': 'Review: PASS head=%s model=gemini-4-neon-high' % head, 'createdAt': iso(NOW - 60)})
    elif review == 'FAIL':
        comments.append({'body': 'Review: FAIL head=%s model=gemini-4-neon-high' % head, 'createdAt': iso(NOW - 60)})
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': head,
        'headRefName': branch,
        'mergeable': 'MERGEABLE',
        'labels': [{'name': size_label}] if size_label else [],
        'body': 'Closes #%d\n%s' % (number, builder),
        'comments': comments,
        'statusCheckRollup': [
            {
                'name': 'head-checks',
                'status': 'COMPLETED',
                'conclusion': 'SUCCESS',
                'completedAt': iso(NOW - checks_done_ago),
            }
        ],
    }


def make_config(root, **babysit_extra):
    babysit = {'repos': [REPO], 'startup': '/bin/true'}
    babysit.update(babysit_extra)
    return {
        'issue_scan': {'run': 'run_live', 'from_terminal': 'term_live', 'repo_roots': {REPO: root}},
        'babysit': babysit,
    }


ONLINE_REVIEW_RUNNERS = {'runners': [{'status': 'online', 'labels': [{'name': 'review'}]}]}
ELIGIBLE_PICK = {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}}
NO_PICK = {'selected': None, 'candidates': [{'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'blocked', 'eligible': False}]}


class FleetWatchReviewRetryTests(unittest.TestCase):
    def setUp(self):
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def run_pass(self, config, state, prs, runs=None, meta_fn=None, pick=None, dry_run=False, now=NOW):
        reruns = []
        persists = []

        def run_rerun(cmd):
            reruns.append(cmd)
            return 0

        notices, lines, log = fw.babysit_pass(
            config, state, [],
            dry_run=dry_run,
            persist_state=lambda: persists.append(True),
            pr_fetch=lambda _r: prs,
            runner_fetch=lambda _r: ONLINE_REVIEW_RUNNERS,
            start_worker=lambda _cmd: 0,
            pick=pick or (lambda _role, avoid_family=None: ELIGIBLE_PICK),
            owner_check=lambda _pr: None,
            review_runs_fetch=lambda _r: runs,
            review_run_meta_fetch=meta_fn or (lambda _r, _rid: None),
            run_rerun=run_rerun,
            now=now,
        )
        return notices, lines, log, reruns, persists

    def test_parse_review_run_meta_extracts_timing_and_env(self):
        log = (
            'cold-review\tReview\t2026-12-27T12:20:39Z   PR: 3124\n'
            'cold-review\tReview\t2026-12-27T12:20:39Z   HEAD_SHA: %s\n'
            'cold-review\tReview\t2026-12-27T12:22:21Z review_timing pr=3124 head=%s files=3 result=no_reviewer\n'
            % (HEAD, HEAD[:8])
        )
        meta = fw.parse_review_run_meta(log)
        self.assertEqual(meta['pr'], 3124)
        self.assertEqual(meta['head'], HEAD[:8])
        self.assertEqual(meta['result'], 'no_reviewer')

        fallback_log = '  PR: 99\n  HEAD_SHA: %s\ncross-family reviewer unavailable; no cold review\n' % NEW_HEAD
        meta2 = fw.parse_review_run_meta(fallback_log)
        self.assertEqual(meta2, {'pr': 99, 'head': NEW_HEAD, 'result': 'no_reviewer'})

    def test_positive_workflow_run_no_reviewer_triggers_rerun_and_records_cooldown(self):
        state = {}
        meta_calls = []
        run_row = {
            'databaseId': 52107624739,
            'workflowName': 'Review',
            'status': 'completed',
            'conclusion': 'failure',
            'headBranch': 'main',
            'headSha': 'c' * 40,
            'createdAt': iso(NOW - 300),
            'attempt': 1,
        }

        def meta_fn(_repo, rid):
            meta_calls.append(rid)
            return {'pr': 42, 'head': HEAD[:8], 'result': 'no_reviewer'}

        # Checks green only 2 min ago (within 6 min M budget), but no_reviewer triggers immediately.
        pr = make_pr(checks_done_ago=120)
        with tempfile.TemporaryDirectory() as root:
            _n, lines, log, reruns, persists = self.run_pass(
                make_config(root), state, [pr], runs=[run_row], meta_fn=meta_fn,
            )
        self.assertEqual(reruns, [['gh', 'run', 'rerun', '52107624739', '--repo', REPO]])
        self.assertTrue(any('action=review-retry' in line and 'reason=no_reviewer' in line for line in lines), lines)
        self.assertIn('review_retry=42', log)
        self.assertEqual(meta_calls, ['52107624739'])
        self.assertEqual(state['review_retry'][REPO]['42']['head'], HEAD)
        self.assertEqual(state['review_retry'][REPO]['42']['run_id'], '52107624739')
        self.assertEqual(state['review_retry'][REPO]['42']['at'], NOW)
        self.assertTrue(persists)

        # Within cooldown (10 min < 20 min): skips cleanly without rerunning or re-fetching meta.
        with tempfile.TemporaryDirectory() as root:
            _n, lines2, log2, reruns2, _p = self.run_pass(
                make_config(root), state, [pr], runs=[run_row], meta_fn=meta_fn, now=NOW + 600,
            )
        self.assertEqual(reruns2, [])
        self.assertEqual(meta_calls, ['52107624739'])
        self.assertTrue(any('action=skip review-retry-cooldown' in line for line in lines2), lines2)
        self.assertIn('review_retry_cooldown=42', log2)

        # After cooldown (21 min >= 20 min): triggers rerun again and reuses cached run metadata.
        with tempfile.TemporaryDirectory() as root:
            _n, lines3, _log3, reruns3, _p = self.run_pass(
                make_config(root), state, [pr], runs=[run_row], meta_fn=meta_fn, now=NOW + 1260,
            )
        self.assertEqual(reruns3, [['gh', 'run', 'rerun', '52107624739', '--repo', REPO]])
        self.assertEqual(meta_calls, ['52107624739'])
        self.assertTrue(any('action=review-retry' in line for line in lines3), lines3)

    def test_positive_over_budget_skipped_run_triggers_rerun(self):
        state = {}
        pr = make_pr(checks_done_ago=600)  # 10 min > 6 min M Review budget
        run_row = {
            'databaseId': 9001,
            'workflowName': 'Review',
            'status': 'completed',
            'conclusion': 'skipped',
            'headBranch': 'mingster/b42',
            'headSha': HEAD,
            'createdAt': iso(NOW - 500),
            'attempt': 1,
        }
        with tempfile.TemporaryDirectory() as root:
            _n, lines, log, reruns, _p = self.run_pass(make_config(root), state, [pr], runs=[run_row])
        self.assertEqual(reruns, [['gh', 'run', 'rerun', '9001', '--repo', REPO]])
        self.assertTrue(any('action=review-retry' in line and 'reason=review_over_budget' in line for line in lines), lines)
        self.assertIn('review_retry=42', log)

    def test_negative_no_eligible_reviewer_skips_without_rerun_or_cooldown(self):
        state = {}
        pr = make_pr(checks_done_ago=600)
        run_row = {
            'databaseId': 9002,
            'workflowName': 'Review',
            'status': 'completed',
            'conclusion': 'failure',
            'headBranch': 'mingster/b42',
            'headSha': HEAD,
            'result': 'no_reviewer',
            'createdAt': iso(NOW - 500),
            'attempt': 1,
        }
        with tempfile.TemporaryDirectory() as root:
            _n, lines, log, reruns, _p = self.run_pass(
                make_config(root), state, [pr], runs=[run_row],
                pick=lambda _role, avoid_family=None: NO_PICK,
            )
        self.assertEqual(reruns, [])
        self.assertTrue(any('action=skip review-no-reviewer' in line for line in lines), lines)
        self.assertIn('review_retry_no_reviewer=42', log)
        self.assertNotIn('review_retry', state)

    def test_negative_active_review_run_skips_without_rerun(self):
        for status in ('in_progress', 'queued'):
            with self.subTest(status=status):
                state = {}
                pr = make_pr(checks_done_ago=600)
                runs = [
                    {
                        'databaseId': 9010,
                        'workflowName': 'Review',
                        'status': status,
                        'conclusion': '',
                        'headBranch': 'main',
                        'headSha': 'd' * 40,
                        'createdAt': iso(NOW - 60),
                        'attempt': 1,
                    },
                    {
                        'databaseId': 9009,
                        'workflowName': 'Review',
                        'status': 'completed',
                        'conclusion': 'failure',
                        'headBranch': 'mingster/b42',
                        'headSha': HEAD,
                        'result': 'no_reviewer',
                        'createdAt': iso(NOW - 500),
                        'attempt': 1,
                    },
                ]
                with tempfile.TemporaryDirectory() as root:
                    _n, lines, log, reruns, _p = self.run_pass(make_config(root), state, [pr], runs=runs)
                self.assertEqual(reruns, [])
                self.assertTrue(any('action=skip review-run-active' in line for line in lines), lines)
                self.assertIn('review_run_active=42', log)

    def test_active_run_for_other_pr_does_not_block_retry(self):
        state = {}
        pr = make_pr(number=42, branch='mingster/b42', checks_done_ago=600)
        runs = [
            {
                'databaseId': 9020,
                'workflowName': 'Review',
                'status': 'in_progress',
                'conclusion': '',
                'headBranch': 'mingster/other-99',
                'headSha': 'e' * 40,
                'createdAt': iso(NOW - 60),
                'attempt': 1,
            },
            {
                'databaseId': 9019,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'mingster/b42',
                'headSha': HEAD,
                'result': 'no_reviewer',
                'createdAt': iso(NOW - 500),
                'attempt': 1,
            },
        ]
        with tempfile.TemporaryDirectory() as root:
            _n, lines, _log, reruns, _p = self.run_pass(make_config(root), state, [pr], runs=runs)
        self.assertEqual(reruns, [['gh', 'run', 'rerun', '9019', '--repo', REPO]])
        self.assertTrue(any('action=review-retry' in line for line in lines), lines)

    def test_per_pass_cap_bounds_reruns(self):
        state = {}
        prs = [
            make_pr(number=1, head='1' * 40, branch='mingster/b1', checks_done_ago=600),
            make_pr(number=2, head='2' * 40, branch='mingster/b2', checks_done_ago=600),
            make_pr(number=3, head='3' * 40, branch='mingster/b3', checks_done_ago=600),
        ]
        runs = [
            {
                'databaseId': 100 + i,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'mingster/b%d' % i,
                'headSha': str(i) * 40,
                'result': 'no_reviewer',
                'createdAt': iso(NOW - 300),
                'attempt': 1,
            }
            for i in (1, 2, 3)
        ]
        with tempfile.TemporaryDirectory() as root:
            _n, lines, log, reruns, _p = self.run_pass(
                make_config(root, review_retry_per_pass_cap=2), state, prs, runs=runs,
            )
        self.assertEqual(len(reruns), 2)
        self.assertTrue(any('action=skip review-retry-cap' in line for line in lines), lines)
        self.assertIn('review_retry_cap=3', log)

    def test_dry_run_does_not_rerun_or_record_cooldown(self):
        state = {}
        pr = make_pr(checks_done_ago=600)
        run_row = {
            'databaseId': 9030,
            'workflowName': 'Review',
            'event': 'workflow_run',
            'status': 'completed',
            'conclusion': 'failure',
            'headBranch': 'main',
            'headSha': 'c' * 40,
            'createdAt': iso(NOW - 300),
            'attempt': 1,
        }
        with tempfile.TemporaryDirectory() as root:
            _n, lines, _log, reruns, _p = self.run_pass(
                make_config(root), state, [pr], runs=[run_row],
                meta_fn=lambda _r, _rid: {'pr': 42, 'head': HEAD[:8], 'result': 'no_reviewer'},
                dry_run=True,
            )
        self.assertEqual(reruns, [])
        self.assertTrue(any('action=review-retry' in line for line in lines), lines)
        self.assertNotIn('review_retry', state)
        self.assertNotIn('review_run_meta', state)

    def test_pass_deadline_skips_rerun(self):
        state = {}
        pr = make_pr(checks_done_ago=600)
        run_row = {
            'databaseId': 9040,
            'workflowName': 'Review',
            'status': 'completed',
            'conclusion': 'failure',
            'headBranch': 'mingster/b42',
            'headSha': HEAD,
            'result': 'no_reviewer',
            'createdAt': iso(NOW - 300),
            'attempt': 1,
        }
        clock = {'t': NOW}

        def slow_runs(_repo):
            # Cross PASS_HARD_END after the loop top check so maybe_retry_review's own deadline guard fires.
            clock['t'] = NOW + fw.PASS_HARD_END + 10
            return [run_row]

        reruns = []
        with tempfile.TemporaryDirectory() as root, \
                patch.object(fw.time, 'time', side_effect=lambda: clock['t']):
            fw.begin_pass_clock(now=NOW)
            _n, lines, log = fw.babysit_pass(
                make_config(root), state, [],
                pr_fetch=lambda _r: [pr],
                runner_fetch=lambda _r: ONLINE_REVIEW_RUNNERS,
                start_worker=lambda _cmd: 0,
                pick=lambda _role, avoid_family=None: ELIGIBLE_PICK,
                owner_check=lambda _pr: None,
                review_runs_fetch=slow_runs,
                run_rerun=lambda cmd: reruns.append(cmd) or 0,
                now=NOW,
            )
        self.assertEqual(reruns, [])
        self.assertTrue(any('action=skip review-retry-deadline' in line for line in lines), lines)
        self.assertIn('review_retry_deadline=42', log)

    def test_stale_head_run_on_same_branch_is_not_rerun(self):
        # Case 1: direct branch/sha run for HEAD on the same branch while PR is at NEW_HEAD.
        state = {}
        pr = make_pr(head=NEW_HEAD, branch='mingster/b42', checks_done_ago=600)
        stale_branch_run = {
            'databaseId': 9045,
            'workflowName': 'Review',
            'status': 'completed',
            'conclusion': 'failure',
            'headBranch': 'mingster/b42',
            'headSha': HEAD,
            'result': 'no_reviewer',
            'createdAt': iso(NOW - 300),
            'attempt': 1,
        }
        # Case 2: workflow_run on main whose explicit pr matches 42 but log meta head is stale HEAD.
        stale_meta_run = {
            'databaseId': 9046,
            'workflowName': 'Review',
            'event': 'workflow_run',
            'pr': 42,
            'status': 'completed',
            'conclusion': 'failure',
            'headBranch': 'main',
            'headSha': 'c' * 40,
            'createdAt': iso(NOW - 200),
            'attempt': 1,
        }
        with tempfile.TemporaryDirectory() as root:
            _n, lines, log, reruns, _p = self.run_pass(
                make_config(root), state, [pr], runs=[stale_branch_run, stale_meta_run],
                meta_fn=lambda _r, _rid: {'pr': 42, 'head': HEAD[:8], 'result': 'no_reviewer'},
            )
        self.assertEqual(reruns, [])
        self.assertTrue(any('action=skip review-no-rerun-target' in line for line in lines), lines)
        self.assertIn('review_retry_no_run=42', log)
        self.assertNotIn('review_retry', state)

    def test_meta_cache_invalidated_on_new_attempt(self):
        state = {}
        meta_calls = []
        pr = make_pr(checks_done_ago=120)

        def run_row(attempt):
            return {
                'databaseId': 9047,
                'workflowName': 'Review',
                'event': 'workflow_run',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'main',
                'headSha': 'c' * 40,
                'createdAt': iso(NOW - 120),
                'attempt': attempt,
            }

        def meta_fn(_repo, rid):
            meta_calls.append(rid)
            return {'pr': 42, 'head': HEAD[:8], 'result': 'no_reviewer' if len(meta_calls) == 1 else 'timeout'}

        with tempfile.TemporaryDirectory() as root:
            _n, _lines, _log, reruns1, _p = self.run_pass(
                make_config(root), state, [pr], runs=[run_row(1)], meta_fn=meta_fn,
            )
        self.assertEqual(len(reruns1), 1)
        self.assertEqual(meta_calls, ['9047'])

        # Attempt 2 with same databaseId must re-fetch metadata instead of reusing attempt 1's no_reviewer.
        pr2 = make_pr(checks_done_ago=-1140)  # 2 min before NOW + 1260, so within 6 min M budget
        with tempfile.TemporaryDirectory() as root:
            _n, lines2, _log2, reruns2, _p = self.run_pass(
                make_config(root), state, [pr2], runs=[run_row(2)], meta_fn=meta_fn, now=NOW + 1260,
            )
        self.assertEqual(meta_calls, ['9047', '9047'])
        self.assertEqual(reruns2, [])
        self.assertTrue(any('action=skip pending' in line for line in lines2), lines2)

    def test_stops_scanning_meta_after_newest_match(self):
        state = {}
        meta_calls = []
        pr = make_pr(checks_done_ago=600)
        runs = [
            {
                'databaseId': 9049,
                'workflowName': 'Review',
                'event': 'workflow_run',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'main',
                'headSha': 'c' * 40,
                'createdAt': iso(NOW - 100),
                'attempt': 1,
            },
            {
                'databaseId': 9048,
                'workflowName': 'Review',
                'event': 'workflow_run',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'main',
                'headSha': 'd' * 40,
                'createdAt': iso(NOW - 200),
                'attempt': 1,
            },
        ]

        def meta_fn(_repo, rid):
            meta_calls.append(rid)
            return {'pr': 42, 'head': HEAD[:8], 'result': 'no_reviewer'}

        with tempfile.TemporaryDirectory() as root:
            _n, _lines, _log, reruns, _p = self.run_pass(
                make_config(root), state, [pr], runs=runs, meta_fn=meta_fn,
            )
        self.assertEqual(reruns, [['gh', 'run', 'rerun', '9049', '--repo', REPO]])
        self.assertEqual(meta_calls, ['9049'])

    def test_new_head_resets_cooldown(self):
        state = {'review_retry': {REPO: {'42': {'head': HEAD, 'at': NOW - 60, 'run_id': '8000', 'reason': 'no_reviewer'}}}}
        pr = make_pr(head=NEW_HEAD, checks_done_ago=600)
        runs = [
            {
                'databaseId': 9050,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'mingster/b42',
                'headSha': NEW_HEAD,
                'result': 'no_reviewer',
                'createdAt': iso(NOW - 300),
                'attempt': 1,
            },
            {
                'databaseId': 9049,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'mingster/b42',
                'headSha': HEAD,
                'result': 'no_reviewer',
                'createdAt': iso(NOW - 100),
                'attempt': 1,
            },
        ]
        with tempfile.TemporaryDirectory() as root:
            _n, lines, _log, reruns, _p = self.run_pass(make_config(root), state, [pr], runs=runs)
        self.assertEqual(reruns, [['gh', 'run', 'rerun', '9050', '--repo', REPO]])
        self.assertTrue(any('action=review-retry' in line for line in lines), lines)

    def test_newer_success_run_prevents_rerun(self):
        state = {}
        pr = make_pr(checks_done_ago=600)
        runs = [
            {
                'databaseId': 9061,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'success',
                'headBranch': 'mingster/b42',
                'headSha': HEAD,
                'createdAt': iso(NOW - 60),
                'attempt': 1,
            },
            {
                'databaseId': 9060,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'failure',
                'headBranch': 'mingster/b42',
                'headSha': HEAD,
                'result': 'no_reviewer',
                'createdAt': iso(NOW - 300),
                'attempt': 1,
            },
        ]
        with tempfile.TemporaryDirectory() as root:
            _n, lines, _log, reruns, _p = self.run_pass(make_config(root), state, [pr], runs=runs)
        self.assertEqual(reruns, [])
        self.assertTrue(any('action=skip pending' in line for line in lines), lines)

    def test_unidentified_skipped_workflow_run_is_not_rerun(self):
        state = {}
        pr = make_pr(checks_done_ago=600)
        runs = [
            {
                'databaseId': 9070,
                'workflowName': 'Review',
                'status': 'completed',
                'conclusion': 'skipped',
                'headBranch': 'main',
                'headSha': 'f' * 40,
                'createdAt': iso(NOW - 300),
                'attempt': 1,
            },
        ]
        with tempfile.TemporaryDirectory() as root:
            _n, lines, log, reruns, _p = self.run_pass(make_config(root), state, [pr], runs=runs)
        self.assertEqual(reruns, [])
        self.assertTrue(any('action=skip review-no-rerun-target' in line for line in lines), lines)
        self.assertIn('review_retry_no_run=42', log)


if __name__ == '__main__':
    unittest.main()
