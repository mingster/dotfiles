#!/usr/bin/env python3
"""Unit tests for fleet-watch.py GitHub REST + ETag conditional-GET reads (#3295)."""
from __future__ import annotations

import http.client
import http.server
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / 'fleet-watch.py'

if not (os.environ.get('FLEET_WATCH_LOG_PATH') or '').strip():
    _LOG_DIR = tempfile.mkdtemp(prefix='fleet-watch-gh-rest-log-')
    os.environ['FLEET_WATCH_LOG_PATH'] = str(Path(_LOG_DIR) / 'fleet-watch.log')

_SPEC = importlib.util.spec_from_file_location('fleet_watch_gh_rest', SCRIPT)
assert _SPEC and _SPEC.loader
fw = importlib.util.module_from_spec(_SPEC)
sys.modules['fleet_watch_gh_rest'] = fw
_SPEC.loader.exec_module(fw)

REPO = 'acme/demo'
HEAD_A = 'a' * 40
HEAD_B = 'b' * 40
BASE_SHA = 'c' * 40
MERGE_SHA = 'd' * 40
NOW = 1_767_100_000.0


class _RestStubState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.routes: dict[str, dict] = {}
        self.requests: list[dict] = []

    def set_route(
        self,
        path_and_query: str,
        *,
        status: int = 200,
        body: object = None,
        etag: str | None = None,
        link: str | None = None,
    ) -> None:
        with self.lock:
            self.routes[path_and_query] = {
                'status': status,
                'body': body,
                'etag': etag,
                'link': link,
            }

    def clear_requests(self) -> None:
        with self.lock:
            self.requests.clear()

    def snapshot_requests(self) -> list[dict]:
        with self.lock:
            return list(self.requests)


def _make_handler(state: _RestStubState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def do_GET(self) -> None:  # noqa: N802
            inm = self.headers.get('If-None-Match')
            with state.lock:
                route = state.routes.get(self.path)
            if route is None:
                payload = json.dumps({'message': 'Not Found'}).encode('utf-8')
                with state.lock:
                    state.requests.append({'path': self.path, 'if_none_match': inm, 'response_status': 404})
                self.send_response(404)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return

            status = route['status']
            etag = route['etag']
            if status == 200 and etag and inm == etag:
                with state.lock:
                    state.requests.append({'path': self.path, 'if_none_match': inm, 'response_status': 304})
                self.send_response(304)
                self.send_header('ETag', etag)
                if route['link']:
                    self.send_header('Link', route['link'])
                self.end_headers()
                return

            payload = json.dumps(route['body']).encode('utf-8')
            with state.lock:
                state.requests.append({'path': self.path, 'if_none_match': inm, 'response_status': status})
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(payload)))
            if etag:
                self.send_header('ETag', etag)
            if route['link']:
                self.send_header('Link', route['link'])
            self.end_headers()
            self.wfile.write(payload)

    return Handler


class FleetWatchGhRestTest(unittest.TestCase):
    TOKEN = 'ghp_fleet_watch_rest_test_token_12345'

    def setUp(self) -> None:
        self.stub = _RestStubState()
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), _make_handler(self.stub))
        self.port = self.server.server_address[1]
        self.api_base = f'http://127.0.0.1:{self.port}'
        self.thread = threading.Thread(
            target=self.server.serve_forever,
            kwargs={'poll_interval': 0.01},
            daemon=True,
        )
        self.thread.start()
        self.tmp = tempfile.TemporaryDirectory()
        self.cache_dir = Path(self.tmp.name) / 'gh-rest-cache'
        fw.gh_rest.reset_token_cache()
        self._env = patch.dict(os.environ, {
            'GH_REST_API_BASE': self.api_base,
            'GH_REST_CACHE_DIR': str(self.cache_dir),
            'GH_TOKEN': self.TOKEN,
            'GH_REST_TIMEOUT': '5',
        })
        self._env.start()

    def tearDown(self) -> None:
        self._env.stop()
        fw.gh_rest.reset_token_cache()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.tmp.cleanup()

    def _search_path(self, query: str, per_page: int = 20) -> str:
        return '/search/issues?' + urllib.parse.urlencode([('q', query), ('per_page', str(per_page))])

    def test_fetch_open_prs_normalizes_full_schema_and_uses_etag_304(self) -> None:
        self.stub.set_route(
            f'/repos/{REPO}/pulls?state=open&per_page=50',
            etag='W/"pulls-open-1"',
            body=[{
                'number': 12,
                'state': 'open',
                'draft': False,
                'title': 'feat: rest cache',
                'body': 'Closes #10\n\nBuilder: agent=antigravity model=gemini-4-neon-high',
                'head': {'sha': HEAD_A, 'ref': 'mingster/issue-10'},
                'base': {'sha': BASE_SHA, 'ref': 'main'},
                'labels': [{'name': 'ready'}, {'name': 'size:M'}],
                'merge_commit_sha': MERGE_SHA,
                'created_at': '2026-12-30T08:00:00Z',
                'updated_at': '2026-12-30T09:00:00Z',
                'merged_at': None,
                'closed_at': None,
            }],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/12',
            etag='W/"pr-12-detail"',
            body={
                'number': 12,
                'mergeable': True,
                'mergeable_state': 'clean',
                'comments': 2,
            },
        )
        self.stub.set_route(
            f'/repos/{REPO}/issues/12/comments?per_page=100',
            etag='W/"pr-12-comments"',
            body=[
                {
                    'id': 501,
                    'node_id': 'IC_kwDO501',
                    'body': f'Review: PASS head={HEAD_A} model=opus',
                    'created_at': '2026-12-30T08:10:00Z',
                    'updated_at': '2026-12-30T08:10:00Z',
                    'html_url': 'https://github.com/acme/demo/pull/12#issuecomment-501',
                    'user': {'login': 'reviewer'},
                },
                {
                    'id': 502,
                    'node_id': 'IC_kwDO502',
                    'body': f'Verdict: PASS head={HEAD_A} verifier=ctx_v author=ctx_a',
                    'created_at': '2026-12-30T08:20:00Z',
                    'updated_at': '2026-12-30T08:25:00Z',
                    'html_url': 'https://github.com/acme/demo/pull/12#issuecomment-502',
                    'user': {'login': 'qa-bot'},
                },
            ],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/12/files?per_page=100',
            etag='W/"pr-12-files"',
            body=[{
                'filename': 'script/tests/test_sample.py',
                'previous_filename': 'script/tests/test_old.py',
                'additions': 12,
                'deletions': 3,
            }],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/12/reviews?per_page=100',
            etag='W/"pr-12-reviews"',
            body=[
                {'id': 1, 'state': 'CHANGES_REQUESTED', 'user': {'login': 'alice'}},
                {'id': 2, 'state': 'APPROVED', 'user': {'login': 'alice'}},
                {'id': 3, 'state': 'COMMENTED', 'user': {'login': 'alice'}},
            ],
        )
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_A}/check-runs?per_page=100',
            etag='W/"pr-12-checks"',
            body={'check_runs': [{
                'name': 'script-tests',
                'status': 'completed',
                'conclusion': 'success',
                'started_at': '2026-12-30T08:01:00Z',
                'completed_at': '2026-12-30T08:05:00Z',
                'details_url': 'https://github.com/acme/demo/actions/runs/9001/job/1',
                'head_sha': HEAD_A,
                'output': {'title': 'All passed', 'summary': '12 tests ok', 'text': None},
            }]},
        )
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_A}/status',
            etag='W/"pr-12-status"',
            body={
                'sha': HEAD_A,
                'state': 'success',
                'statuses': [{
                    'context': 'head-checks',
                    'state': 'success',
                    'description': 'green',
                    'target_url': 'https://ci.example/1',
                    'created_at': '2026-12-30T08:02:00Z',
                    'updated_at': '2026-12-30T08:03:00Z',
                }],
            },
        )

        first = fw.fetch_open_prs(REPO)
        self.assertIsNotNone(first)
        self.assertEqual(len(first), 1)
        pr = first[0]
        self.assertEqual(pr['number'], 12)
        self.assertEqual(pr['state'], 'OPEN')
        self.assertFalse(pr['isDraft'])
        self.assertEqual(pr['headRefOid'], HEAD_A)
        self.assertEqual(pr['headRefName'], 'mingster/issue-10')
        self.assertEqual(pr['baseRefOid'], BASE_SHA)
        self.assertEqual(pr['mergeable'], 'MERGEABLE')
        self.assertEqual(pr['mergeStateStatus'], 'CLEAN')
        self.assertEqual(pr['reviewDecision'], 'APPROVED')
        self.assertEqual(pr['labels'], [{'name': 'ready'}, {'name': 'size:M'}])
        self.assertEqual(pr['files'], [{
            'path': 'script/tests/test_sample.py',
            'additions': 12,
            'deletions': 3,
            'previousFilename': 'script/tests/test_old.py',
            'previous_filename': 'script/tests/test_old.py',
        }])
        self.assertEqual(pr['comments'][0]['id'], 'IC_kwDO501')
        self.assertFalse(pr['comments'][0]['includesCreatedEdit'])
        self.assertTrue(pr['comments'][1]['includesCreatedEdit'])
        self.assertEqual(len(pr['statusCheckRollup']), 2)
        self.assertEqual(pr['statusCheckRollup'][0]['conclusion'], 'SUCCESS')
        self.assertEqual(pr['statusCheckRollup'][1]['context'], 'head-checks')
        self.assertEqual(pr['statusCheckRollup'][1]['state'], 'SUCCESS')
        self.assertNotIn('conclusion', pr['statusCheckRollup'][1])
        self.assertIsNone(pr['mergeCommit'])

        # Downstream fleet-watch classifiers accept the normalized REST payload directly.
        self.assertTrue(fw.pr_checks_all_success(pr))
        self.assertTrue(fw.cold_review_passed_at_head(pr))
        self.assertFalse(fw.pr_has_conflict(pr))
        self.assertFalse(fw.pr_has_unresolved_threads(pr))
        self.assertEqual(fw.pr_tier(pr), 0)
        self.assertEqual(fw.classify_open_pr(pr), 'ready')

        # Second call sends If-None-Match on every route and hits 304 across the board.
        self.stub.clear_requests()
        second = fw.fetch_open_prs(REPO)
        self.assertEqual(second, first)
        reqs = self.stub.snapshot_requests()
        self.assertTrue(reqs)
        self.assertTrue(all(r['response_status'] == 304 for r in reqs), reqs)
        self.assertTrue(all(r['if_none_match'] for r in reqs), reqs)

    def test_fetch_open_prs_maps_conflict_changes_requested_and_cancelled_workflow_name(self) -> None:
        self.stub.set_route(
            f'/repos/{REPO}/pulls?state=open&per_page=50',
            body=[{
                'number': 15,
                'state': 'open',
                'draft': False,
                'head': {'sha': HEAD_B, 'ref': 'fix-15'},
                'base': {'sha': BASE_SHA, 'ref': 'main'},
                'labels': [],
                'created_at': '2026-12-30T08:00:00Z',
                'updated_at': '2026-12-30T09:00:00Z',
            }],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/15',
            body={'number': 15, 'mergeable': False, 'mergeable_state': 'dirty', 'comments': 0},
        )
        self.stub.set_route(f'/repos/{REPO}/pulls/15/files?per_page=100', body=[])
        self.stub.set_route(
            f'/repos/{REPO}/pulls/15/reviews?per_page=100',
            body=[{'id': 9, 'state': 'CHANGES_REQUESTED', 'user': {'login': 'bob'}}],
        )
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_B}/check-runs?per_page=100',
            body={'check_runs': [{
                'name': 'script-tests',
                'status': 'completed',
                'conclusion': 'cancelled',
                'started_at': '2026-12-30T08:01:00Z',
                'completed_at': '2026-12-30T08:02:00Z',
                'details_url': 'https://github.com/acme/demo/actions/runs/7777/job/1',
                'head_sha': HEAD_B,
            }]},
        )
        self.stub.set_route(f'/repos/{REPO}/commits/{HEAD_B}/status', body={'sha': HEAD_B, 'statuses': []})
        self.stub.set_route(
            f'/repos/{REPO}/actions/runs?head_sha={HEAD_B}&per_page=100',
            body={'workflow_runs': [{'id': 7777, 'name': 'Checks'}]},
        )

        prs = fw.fetch_open_prs(REPO)
        self.assertIsNotNone(prs)
        pr = prs[0]
        self.assertEqual(pr['mergeable'], 'CONFLICTING')
        self.assertEqual(pr['mergeStateStatus'], 'DIRTY')
        self.assertEqual(pr['reviewDecision'], 'CHANGES_REQUESTED')
        self.assertEqual(pr['comments'], [])
        self.assertTrue(fw.pr_has_conflict(pr))
        self.assertTrue(fw.pr_has_unresolved_threads(pr))
        self.assertEqual(pr['statusCheckRollup'][0]['workflowName'], 'Checks')
        self.assertEqual(fw._cancelled_checks_target(pr), '7777')
        # Zero comments on detail skipped the /issues/15/comments HTTP call.
        paths = [r['path'] for r in self.stub.snapshot_requests()]
        self.assertNotIn(f'/repos/{REPO}/issues/15/comments?per_page=100', paths)

    def test_minimized_pass_comment_is_not_counted_and_review_status_fail_not_stuck(self) -> None:
        self.stub.set_route(
            f'/repos/{REPO}/pulls?state=open&per_page=50',
            body=[{
                'number': 18,
                'state': 'open',
                'draft': False,
                'head': {'sha': HEAD_A, 'ref': 'feat-18'},
                'base': {'sha': BASE_SHA, 'ref': 'main'},
                'labels': [],
                'merge_commit_sha': MERGE_SHA,
                'created_at': '2026-12-30T08:00:00Z',
                'updated_at': '2026-12-30T09:00:00Z',
            }],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/18',
            body={'number': 18, 'mergeable': True, 'mergeable_state': 'clean', 'comments': 3},
        )
        self.stub.set_route(
            f'/repos/{REPO}/issues/18/comments?per_page=100',
            body=[
                {
                    'id': 601,
                    'node_id': 'IC_601',
                    'body': f'Checks: PASS head={HEAD_A}',
                    'created_at': '2026-12-30T08:05:00Z',
                    'updated_at': '2026-12-30T08:05:00Z',
                    'minimized': None,
                },
                {
                    'id': 602,
                    'node_id': 'IC_602',
                    'body': f'Review: PASS head={HEAD_A} model=opus',
                    'created_at': '2026-12-30T08:10:00Z',
                    'updated_at': '2026-12-30T08:10:00Z',
                    'minimized': {'reason': 'OUTDATED'},
                },
                {
                    'id': 603,
                    'node_id': 'IC_603',
                    'body': f'Verdict: PASS head={HEAD_A} verifier=ctx_v author=ctx_a',
                    'created_at': '2026-12-30T08:15:00Z',
                    'updated_at': '2026-12-30T08:15:00Z',
                    'minimized': {'reason': 'OUTDATED'},
                },
            ],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/18/files?per_page=100',
            body=[{'filename': 'docs/note.md', 'additions': 2, 'deletions': 0}],
        )
        self.stub.set_route(f'/repos/{REPO}/pulls/18/reviews?per_page=100', body=[])
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_A}/check-runs?per_page=100',
            body={'check_runs': [{
                'name': 'script-tests',
                'status': 'completed',
                'conclusion': 'success',
                'started_at': '2026-12-30T08:01:00Z',
                'completed_at': '2026-12-30T08:04:00Z',
                'head_sha': HEAD_A,
            }]},
        )
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_A}/status',
            body={
                'sha': HEAD_A,
                'state': 'failure',
                'statuses': [{
                    'context': 'review',
                    'state': 'failure',
                    'description': 'Review FAIL',
                    'target_url': 'https://github.com/acme/demo/pull/18',
                    'created_at': '2026-12-30T08:20:00Z',
                    'updated_at': '2026-12-30T08:20:00Z',
                }],
            },
        )

        prs = fw.fetch_open_prs(REPO)
        self.assertIsNotNone(prs)
        pr = prs[0]
        self.assertIsNone(pr['mergeCommit'])
        self.assertFalse(pr['comments'][0]['isMinimized'])
        self.assertTrue(pr['comments'][1]['isMinimized'])
        self.assertTrue(pr['comments'][2]['isMinimized'])
        self.assertFalse(fw.review_passed_at_head(pr))
        self.assertFalse(fw.cold_review_passed_at_head(pr))
        self.assertFalse(fw.pr_verdict_valid_for_head(pr))
        self.assertNotEqual(fw.classify_open_pr(pr), 'ready')
        # Review commit status failure must not trigger false checks-stuck alerts when Checks passed.
        self.assertFalse(fw.failing(pr))
        self.assertFalse(fw.pr_checks_all_success(pr))

    def test_incomplete_read_fails_closed(self) -> None:
        with patch.object(
            fw.gh_rest.GitHubRestClient,
            'get_issue',
            side_effect=http.client.IncompleteRead(b'partial'),
        ):
            self.assertIsNone(fw.fetch_issue_state(REPO, 50))

    def test_fetch_prs_all_normalizes_merged_and_closed_without_open_only_calls(self) -> None:
        self.stub.set_route(
            f'/repos/{REPO}/pulls?state=all&per_page=50',
            etag='W/"pulls-all-1"',
            body=[
                {
                    'number': 20,
                    'state': 'closed',
                    'draft': False,
                    'head': {'sha': HEAD_A, 'ref': 'feat-20'},
                    'base': {'sha': BASE_SHA, 'ref': 'main'},
                    'labels': [{'name': 'done'}],
                    'merge_commit_sha': MERGE_SHA,
                    'created_at': '2026-12-29T10:00:00Z',
                    'updated_at': '2026-12-30T07:00:00Z',
                    'merged_at': '2026-12-30T07:00:00Z',
                    'closed_at': '2026-12-30T07:00:00Z',
                },
                {
                    'number': 21,
                    'state': 'closed',
                    'draft': False,
                    'head': {'sha': HEAD_B, 'ref': 'abandoned-21'},
                    'base': {'sha': BASE_SHA, 'ref': 'main'},
                    'labels': [],
                    'merge_commit_sha': None,
                    'created_at': '2026-12-28T10:00:00Z',
                    'updated_at': '2026-12-29T07:00:00Z',
                    'merged_at': None,
                    'closed_at': '2026-12-29T07:00:00Z',
                },
            ],
        )
        self.stub.set_route(f'/repos/{REPO}/issues/20/comments?per_page=100', etag='W/"c20"', body=[])
        self.stub.set_route(f'/repos/{REPO}/issues/21/comments?per_page=100', etag='W/"c21"', body=[])
        self.stub.set_route(f'/repos/{REPO}/commits/{HEAD_A}/check-runs?per_page=100', etag='W/"cr20"', body={'check_runs': []})
        self.stub.set_route(f'/repos/{REPO}/commits/{HEAD_B}/check-runs?per_page=100', etag='W/"cr21"', body={'check_runs': []})

        prs = fw.fetch_prs(REPO)
        self.assertIsNotNone(prs)
        self.assertEqual([p['state'] for p in prs], ['MERGED', 'CLOSED'])
        self.assertEqual(prs[0]['mergeCommit'], {'oid': MERGE_SHA})
        self.assertIsNone(prs[1]['mergeCommit'])
        paths = [r['path'] for r in self.stub.snapshot_requests()]
        self.assertNotIn(f'/repos/{REPO}/pulls/20', paths)
        self.assertNotIn(f'/repos/{REPO}/pulls/20/files?per_page=100', paths)

        self.stub.clear_requests()
        prs2 = fw.fetch_prs(REPO)
        self.assertEqual(prs2, prs)
        self.assertTrue(all(r['response_status'] == 304 for r in self.stub.snapshot_requests()))

    def test_issue_list_helpers_and_etag_304(self) -> None:
        ready_path = '/repos/acme/demo/issues?' + urllib.parse.urlencode([
            ('state', 'open'), ('per_page', '100'), ('labels', 'ready-for-agent'),
        ])
        self.stub.set_route(
            ready_path,
            etag='W/"ready-1"',
            body=[
                {
                    'number': 101,
                    'title': 'ready ticket',
                    'body': '## Acceptance\n- [ ] works\n',
                    'labels': [{'name': 'ready-for-agent'}, {'name': 'size:S'}],
                    'comments': 1,
                    'created_at': '2026-12-30T01:00:00Z',
                    'updated_at': '2026-12-30T02:00:00Z',
                    'issue_dependencies_summary': {'blocked_by': 1, 'total_blocked_by': 1},
                },
                {
                    'number': 102,
                    'title': 'a PR row that REST /issues includes',
                    'body': '',
                    'labels': [{'name': 'ready-for-agent'}],
                    'pull_request': {'url': 'https://api.github.com/repos/acme/demo/pulls/102'},
                },
                {
                    'number': 103,
                    'title': 'unblocked ready ticket',
                    'body': '## Acceptance\n- [ ] ships\n',
                    'labels': [{'name': 'ready-for-agent'}],
                    'comments': 0,
                    'created_at': '2026-12-30T01:00:00Z',
                    'updated_at': '2026-12-30T02:00:00Z',
                    'issue_dependencies_summary': {'blocked_by': 0, 'total_blocked_by': 0},
                },
            ],
        )
        self.stub.set_route(
            f'/repos/{REPO}/issues/101/comments?per_page=100',
            etag='W/"c101"',
            body=[{'id': 1, 'node_id': 'IC_1', 'body': 'note', 'created_at': '2026-12-30T01:30:00Z', 'updated_at': '2026-12-30T01:30:00Z'}],
        )
        self.stub.set_route(
            f'/repos/{REPO}/issues/101/dependencies/blocked_by?per_page=100',
            etag='W/"b101"',
            body=[{
                'number': 99,
                'state': 'open',
                'repository_url': 'https://api.github.com/repos/acme/demo',
            }],
        )

        rows = fw.fetch_ready_issues(REPO)
        self.assertIsNotNone(rows)
        self.assertEqual([r['number'] for r in rows], [101, 103])
        self.assertTrue(fw.issue_scan_blocked(rows[0]))
        self.assertEqual(fw.native_blocker_labels(rows[0], REPO), ['#99'])
        self.assertFalse(fw.issue_scan_blocked(rows[1]))
        self.assertTrue(fw.issue_scan_eligible(rows[1]))
        self.assertEqual(rows[0]['comments'][0]['body'], 'note')
        self.assertEqual(rows[1]['comments'], [])
        # Issue 103 had 0 comments and 0 blockers, so neither sub-endpoint was requested.
        paths = [r['path'] for r in self.stub.snapshot_requests()]
        self.assertNotIn(f'/repos/{REPO}/issues/103/comments?per_page=100', paths)
        self.assertNotIn(f'/repos/{REPO}/issues/103/dependencies/blocked_by?per_page=100', paths)

        self.stub.clear_requests()
        self.assertEqual(fw.fetch_ready_issues(REPO), rows)
        self.assertTrue(all(r['response_status'] == 304 for r in self.stub.snapshot_requests()))

        # Open/closed/claimed/refill/triage list helpers.
        self.stub.set_route(
            f'/repos/{REPO}/issues?state=open&per_page=100',
            etag='W/"open-all"',
            body=[
                {'number': 1, 'body': 'b1', 'labels': [{'name': 'ready-for-agent'}], 'updated_at': '2026-12-30T01:00:00Z'},
                {'number': 2, 'body': 'b2', 'labels': [{'name': 'needs-triage'}], 'updated_at': '2026-12-30T02:00:00Z'},
            ],
        )
        self.stub.set_route(
            f'/repos/{REPO}/issues?state=closed&per_page=100',
            etag='W/"closed-all"',
            body=[{'number': 3, 'state': 'closed'}],
        )
        claimed_path = f'/repos/{REPO}/issues?' + urllib.parse.urlencode([
            ('state', 'open'), ('per_page', '100'), ('labels', fw.ISSUE_CLAIM_LABEL),
        ])
        self.stub.set_route(
            claimed_path,
            etag='W/"claimed"',
            body=[{'number': 4, 'title': 'wip', 'body': 'x', 'labels': [{'name': fw.ISSUE_CLAIM_LABEL}], 'updated_at': '2026-12-30T03:00:00Z'}],
        )
        for lbl, num in (('needs-triage', 2), ('ready-for-human', 5)):
            triage_path = f'/repos/{REPO}/issues?' + urllib.parse.urlencode([
                ('state', 'open'), ('per_page', '100'), ('labels', lbl),
            ])
            self.stub.set_route(triage_path, etag=f'W/"t-{num}"', body=[{'number': num, 'updated_at': '2026-12-30T04:00:00Z'}])

        self.assertEqual(len(fw.fetch_open_issue_rows(REPO)), 2)
        self.assertEqual(fw.fetch_closed_issue_rows(REPO), [{'number': 3, 'state': 'CLOSED'}])
        self.assertEqual(fw.fetch_claimed_issues(REPO)[0]['number'], 4)
        self.assertEqual(fw.fetch_refill_backlog(REPO), {'2': {'updated_at': '2026-12-30T02:00:00Z', 'labels': ['needs-triage']}})
        self.assertEqual(fw.fetch_triage_backlog(REPO), {2: '2026-12-30T04:00:00Z', 5: '2026-12-30T04:00:00Z'})

    def test_single_issue_pr_and_search_reads(self) -> None:
        self.stub.set_route(
            f'/repos/{REPO}/issues/50',
            etag='W/"i50"',
            body={
                'number': 50,
                'state': 'open',
                'body': 'issue body',
                'labels': [{'name': 'size:M'}, {'name': 'P1'}],
                'comments': 0,
            },
        )
        self.stub.set_route(
            f'/repos/{REPO}/issues/51',
            etag='W/"pr51"',
            body={
                'number': 51,
                'state': 'closed',
                'body': 'pr body',
                'labels': [{'name': 'size:S'}],
                'pull_request': {'url': 'https://api.github.com/repos/acme/demo/pulls/51'},
            },
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/51',
            etag='W/"pull51"',
            body={'number': 51, 'body': 'PR body text', 'head': {'ref': 'feat-51'}, 'merge_commit_sha': MERGE_SHA, 'merged_at': '2026-12-30T05:00:00Z', 'created_at': '2026-12-30T04:00:00Z', 'comments': 0},
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls/51/files?per_page=100',
            etag='W/"pull51-files"',
            body=[{'filename': 'docs/x.md', 'additions': 5, 'deletions': 1}],
        )
        self.stub.set_route(
            f'/repos/{REPO}/pulls?' + urllib.parse.urlencode([('state', 'all'), ('per_page', '1'), ('head', 'acme:feat-51')]),
            etag='W/"head-51"',
            body=[{'number': 51}],
        )
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_A}/pulls',
            etag='W/"c-pulls"',
            body=[{'number': 51, 'merged_at': '2026-12-30T05:00:00Z'}],
        )
        self.stub.set_route(
            f'/repos/{REPO}/commits/{HEAD_B}/pulls',
            status=422,
            body={'message': 'No commit found for SHA: ' + HEAD_B, 'status': '422'},
        )

        self.assertEqual(fw.fetch_issue_state(REPO, 50), 'OPEN')
        self.assertIsNone(fw.fetch_issue_state(REPO, 51))  # PR refused like `gh issue view`
        self.assertEqual(fw.fetch_ref_state(REPO, 51), 'CLOSED')  # REST ref state accepts PRs
        self.assertEqual(fw.issue_label_names_or_none(REPO, 50), ['size:M', 'P1'])
        self.assertEqual(fw.issue_labels_and_body_or_none(REPO, 50), (['size:M', 'P1'], 'issue body'))
        self.assertEqual(fw.fetch_lint_issue(REPO, 50), {'state': 'OPEN', 'body': 'issue body', 'comments': []})
        self.assertEqual(fw.fetch_pr_body(REPO, 51), 'PR body text')
        self.assertEqual(fw.resolve_pr_number_for_worker({}, REPO, None, branch_hint='feat-51'), (51, 'ok'))
        self.assertEqual(fw.fetch_commit_prs(REPO, HEAD_A), [{'number': 51, 'merged_at': '2026-12-30T05:00:00Z'}])
        self.assertEqual(fw.fetch_commit_prs(REPO, HEAD_B), [])

        # Repeat single reads hit 304 cache.
        self.stub.clear_requests()
        self.assertEqual(fw.fetch_issue_state(REPO, 50), 'OPEN')
        self.assertEqual(fw.fetch_pr_body(REPO, 51), 'PR body text')
        self.assertTrue(all(r['response_status'] == 304 for r in self.stub.snapshot_requests()))

        # Search-backed helpers.
        title = 'main red: 999'
        self.stub.set_route(
            self._search_path(f'repo:{REPO} is:issue is:open "{title}" in:title', 20),
            body={'items': [{'number': 88, 'title': title}]},
        )
        self.stub.set_route(
            self._search_path(f'repo:{REPO} is:issue "{title}" in:title', 20),
            body={'items': [{'number': 88, 'title': title}]},
        )
        self.stub.set_route(
            self._search_path(f'repo:{REPO} is:issue is:open "red gate:" in:title', 50),
            body={'items': [{'number': 77, 'title': 'red gate: test-database'}]},
        )
        self.assertTrue(fw.open_fixed_title_issue_exists(REPO, title))
        self.assertEqual(fw.main_red_find_issue(REPO, title), 88)
        self.assertEqual(fw.tier0_audit_find_issue(REPO, title), 88)
        self.assertEqual(fw.fetch_red_gate_numbers(REPO), {77})

        since_day = time.strftime('%Y-%m-%d', time.gmtime(NOW - 7 * 86400))
        self.stub.set_route(
            self._search_path(f'repo:{REPO} is:pr is:merged merged:>={since_day}', 100),
            body={'items': [{'number': 51}]},
        )
        merged = fw.fetch_merged_prs(REPO, NOW, days=7)
        self.assertIsNotNone(merged)
        self.assertEqual(len(merged), 1)
        self.assertEqual(merged[0]['mergeCommit'], {'oid': MERGE_SHA})
        self.assertEqual(merged[0]['files'][0]['path'], 'docs/x.md')

        since_iso = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(NOW - 3600))
        self.stub.set_route(
            self._search_path(f'repo:{REPO} is:pr is:merged merged:>={since_iso}', 100),
            body={'items': [{'number': 51}]},
        )
        metrics_rows = fw.fetch_merged_for_metrics(REPO, NOW - 3600)
        self.assertEqual(len(metrics_rows), 1)
        self.assertEqual(metrics_rows[0]['number'], 51)
        self.assertEqual(metrics_rows[0]['mergedAt'], '2026-12-30T05:00:00Z')

    def test_rest_errors_fail_closed_across_statuses_and_never_mutate(self) -> None:
        for status, msg in (
            (401, 'Bad credentials'),
            (403, 'API rate limit exceeded'),
            (404, 'Not Found'),
            (500, 'Internal Server Error'),
        ):
            with self.subTest(status=status):
                self.stub.set_route(f'/repos/{REPO}/pulls?state=open&per_page=50', status=status, body={'message': msg})
                self.stub.set_route(f'/repos/{REPO}/pulls?state=all&per_page=50', status=status, body={'message': msg})
                self.stub.set_route(f'/repos/{REPO}/pulls/99', status=status, body={'message': msg})
                self.stub.set_route(f'/repos/{REPO}/issues/99', status=status, body={'message': msg})
                ready_path = f'/repos/{REPO}/issues?' + urllib.parse.urlencode([
                    ('state', 'open'), ('per_page', '100'), ('labels', 'ready-for-agent'),
                ])
                self.stub.set_route(ready_path, status=status, body={'message': msg})
                self.stub.set_route(f'/repos/{REPO}/issues?state=open&per_page=100', status=status, body={'message': msg})
                self.stub.set_route(f'/repos/{REPO}/issues?state=closed&per_page=100', status=status, body={'message': msg})
                head_path = f'/repos/{REPO}/pulls?' + urllib.parse.urlencode([('state', 'all'), ('per_page', '1'), ('head', 'acme:b-err')])
                self.stub.set_route(head_path, status=status, body={'message': msg})

                self.assertIsNone(fw.fetch_open_prs(REPO))
                self.assertIsNone(fw.fetch_prs(REPO))
                self.assertIsNone(fw.fetch_pr_body(REPO, 99))
                self.assertIsNone(fw.fetch_issue_state(REPO, 99))
                self.assertIsNone(fw.fetch_ref_state(REPO, 99))
                self.assertIsNone(fw.issue_label_names_or_none(REPO, 99))
                self.assertIsNone(fw.issue_labels_and_body_or_none(REPO, 99))
                self.assertIsNone(fw.fetch_lint_issue(REPO, 99))
                self.assertIsNone(fw.fetch_ready_issues(REPO))
                self.assertIsNone(fw.fetch_open_issue_rows(REPO))
                self.assertIsNone(fw.fetch_closed_issue_rows(REPO))
                self.assertEqual(fw.resolve_pr_number_for_worker({}, REPO, None, branch_hint='b-err'), (None, 'lookup_failed'))

        # Cached 200 entry must not be served as stale data when a subsequent request returns 403/500.
        self.stub.set_route(f'/repos/{REPO}/issues/60', etag='W/"i60"', body={'number': 60, 'state': 'open', 'labels': []})
        self.assertEqual(fw.fetch_issue_state(REPO, 60), 'OPEN')
        self.stub.set_route(f'/repos/{REPO}/issues/60', status=403, body={'message': 'API rate limit exceeded'})
        self.assertIsNone(fw.fetch_issue_state(REPO, 60))

        # Integration: babysit_pass emits fetch_fail and issue_scan_pass emits issue_scan_list_failed with zero gh writes.
        self.stub.set_route(f'/repos/{REPO}/pulls?state=open&per_page=50', status=500, body={'message': 'boom'})
        self.stub.set_route(f'/repos/{REPO}/pulls?state=all&per_page=50', status=500, body={'message': 'boom'})
        ready_path = f'/repos/{REPO}/issues?' + urllib.parse.urlencode([
            ('state', 'open'), ('per_page', '100'), ('labels', 'ready-for-agent'),
        ])
        self.stub.set_route(ready_path, status=403, body={'message': 'rate limit'})
        cfg = {
            'issue_scan': {
                'enabled': True, 'repos': [REPO], 'pr_repos': [REPO],
                'run': 'run_x', 'from_terminal': 'term_x', 'repo_roots': {REPO: '/tmp/demo'},
            },
            'pr_watch': {'repos': [REPO]},
            'host_caps': {'local': 4},
        }
        writes = []
        with patch.object(fw, 'run_gh', side_effect=lambda cmd: writes.append(cmd) or 0):
            _, _, babysit_log = fw.babysit_pass(cfg, {}, [], now=NOW, pr_fetch=fw.fetch_open_prs)
            self.assertIn('fetch_fail', babysit_log)
            _, scan_log = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=fw.fetch_ready_issues,
                pr_fetch=fw.fetch_prs,
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                inventory_ok=True,
                act=lambda cmd: writes.append(cmd) or 0,
            )
            self.assertIn('issue_scan_list_failed', scan_log)
        self.assertEqual(writes, [])

    def test_explicit_run_injection_still_bypasses_gh_rest(self) -> None:
        calls = []

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout='[{"number": 5}]')

        rows = fw.fetch_ready_issues(REPO, run=fake_run)
        self.assertEqual(rows, [{'number': 5}])
        self.assertEqual(len(calls), 1)
        self.assertEqual(self.stub.snapshot_requests(), [])


if __name__ == '__main__':
    unittest.main()
