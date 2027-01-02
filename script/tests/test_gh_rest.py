#!/usr/bin/env python3
"""Unit tests for script/lib/gh_rest.py using a local http.server stub (zero network calls)."""
from __future__ import annotations

import concurrent.futures
import http.server
import importlib.util
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
_SPEC = importlib.util.spec_from_file_location("gh_rest", HERE.parent / "lib" / "gh_rest.py")
assert _SPEC and _SPEC.loader
gh_rest = importlib.util.module_from_spec(_SPEC)
sys.modules["gh_rest"] = gh_rest
_SPEC.loader.exec_module(gh_rest)


class _StubState:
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
        raw_body: bytes | None = None,
        etag: str | None = None,
        link: str | None = None,
        headers: dict[str, str] | None = None,
        truncate_at: int | None = None,
    ) -> None:
        with self.lock:
            self.routes[path_and_query] = {
                "status": status,
                "body": body,
                "raw_body": raw_body,
                "etag": etag,
                "link": link,
                "headers": dict(headers or {}),
                "truncate_at": truncate_at,
            }


def _make_handler(state: _StubState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def do_GET(self) -> None:  # noqa: N802
            req_record = {
                "path": self.path,
                "accept": self.headers.get("Accept"),
                "api_version": self.headers.get("X-GitHub-Api-Version"),
                "authorization": self.headers.get("Authorization"),
                "if_none_match": self.headers.get("If-None-Match"),
            }
            with state.lock:
                state.requests.append(req_record)
                route = state.routes.get(self.path)

            if route is None:
                payload = json.dumps({"message": "Not Found"}).encode("utf-8")
                self.send_response(404)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return

            status = route["status"]
            etag = route["etag"]
            inm = self.headers.get("If-None-Match")
            if status == 200 and etag and inm == etag:
                self.send_response(304)
                self.send_header("ETag", etag)
                if route["link"] and not route["headers"].get("X-Omit-304-Link"):
                    self.send_header("Link", route["link"])
                self.end_headers()
                return

            if route["raw_body"] is not None:
                payload = route["raw_body"]
            else:
                payload = json.dumps(route["body"]).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            if etag:
                self.send_header("ETag", etag)
            if route["link"]:
                self.send_header("Link", route["link"])
            for k, v in route["headers"].items():
                if not k.startswith("X-Omit-"):
                    self.send_header(k, v)
            self.end_headers()
            truncate_at = route.get("truncate_at")
            if truncate_at is not None:
                self.wfile.write(payload[:truncate_at])
                self.wfile.flush()
                self.close_connection = True
                return
            self.wfile.write(payload)

    return Handler


class GhRestTest(unittest.TestCase):
    TOKEN = "ghp_super_secret_unit_test_token_123456"

    def setUp(self) -> None:
        self.state = _StubState()
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _make_handler(self.state))
        self.port = self.server.server_address[1]
        self.api_base = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(
            target=self.server.serve_forever,
            kwargs={"poll_interval": 0.01},
            daemon=True,
        )
        self.thread.start()
        self.tmp = tempfile.TemporaryDirectory()
        self.cache_dir = Path(self.tmp.name) / "cache"
        gh_rest.reset_token_cache()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.tmp.cleanup()
        gh_rest.reset_token_cache()

    def _client(self, token: str | None = None) -> gh_rest.GitHubRestClient:
        return gh_rest.GitHubRestClient(
            api_base=self.api_base,
            cache_dir=self.cache_dir,
            token=self.TOKEN if token is None else token,
            timeout=5.0,
        )

    def test_etag_cache_200_then_304_then_changed_etag_200(self) -> None:
        path = "/repos/acme/demo/issues/42"
        self.state.set_route(path, body={"number": 42, "title": "v1"}, etag='W/"etag-v1"')
        client = self._client()

        first = client.get_issue("acme/demo", 42)
        self.assertEqual(first, {"number": 42, "title": "v1"})
        self.assertEqual(len(self.state.requests), 1)
        req1 = self.state.requests[0]
        self.assertEqual(req1["accept"], "application/vnd.github+json")
        self.assertEqual(req1["api_version"], "2022-11-28")
        self.assertEqual(req1["authorization"], f"Bearer {self.TOKEN}")
        self.assertIsNone(req1["if_none_match"])

        cache_files = list(self.cache_dir.glob("*.json"))
        self.assertEqual(len(cache_files), 1)
        self.assertEqual(list(self.cache_dir.glob("*.tmp")), [])
        cached_entry = json.loads(cache_files[0].read_text(encoding="utf-8"))
        self.assertEqual(cached_entry["etag"], 'W/"etag-v1"')
        self.assertEqual(cached_entry["body"], {"number": 42, "title": "v1"})

        # Second call sends If-None-Match and returns cached body on 304.
        second = client.get_issue("acme/demo", 42)
        self.assertEqual(second, {"number": 42, "title": "v1"})
        self.assertEqual(len(self.state.requests), 2)
        self.assertEqual(self.state.requests[1]["if_none_match"], 'W/"etag-v1"')

        # Changed ETag returns HTTP 200 and atomically replaces the cached body.
        self.state.set_route(path, body={"number": 42, "title": "v2"}, etag='W/"etag-v2"')
        third = client.get_issue("acme/demo", 42)
        self.assertEqual(third, {"number": 42, "title": "v2"})
        self.assertEqual(self.state.requests[2]["if_none_match"], 'W/"etag-v1"')

        # Fourth call sends the new ETag and hits 304 with updated body.
        fourth = client.get_issue("acme/demo", 42)
        self.assertEqual(fourth, {"number": 42, "title": "v2"})
        self.assertEqual(self.state.requests[3]["if_none_match"], 'W/"etag-v2"')

    def test_200_without_etag_does_not_keep_stale_cache(self) -> None:
        path = "/repos/acme/demo/issues/7"
        self.state.set_route(path, body={"number": 7, "title": "cached"}, etag='"e1"')
        client = self._client()
        self.assertEqual(client.get_issue("acme/demo", 7)["title"], "cached")
        self.assertEqual(len(list(self.cache_dir.glob("*.json"))), 1)

        # Next response returns 200 with no ETag header: returns new body and clears stale entry.
        self.state.set_route(path, body={"number": 7, "title": "no-etag"}, etag=None)
        self.assertEqual(client.get_issue("acme/demo", 7)["title"], "no-etag")
        self.assertEqual(list(self.cache_dir.glob("*.json")), [])

    def test_list_issues_filters_out_pull_requests(self) -> None:
        path = "/repos/acme/demo/issues?state=open&per_page=100&labels=P1%2Cready"
        self.state.set_route(
            path,
            etag='"issues-1"',
            body=[
                {"number": 1, "title": "Real issue 1"},
                {"number": 2, "title": "PR disguised as issue", "pull_request": {"url": "https://api.github.com/pulls/2"}},
                {"number": 3, "title": "Real issue 2"},
                {"number": 4, "title": "PR with null pull_request key", "pull_request": None},
            ],
        )
        client = self._client()
        issues = client.list_issues("acme/demo", state="open", labels=["P1", "ready"])
        self.assertEqual([i["number"] for i in issues], [1, 3])

    def test_pagination_follows_link_next_up_to_limit_and_survives_304(self) -> None:
        page1 = "/repos/acme/demo/issues?state=all&per_page=100"
        page2 = "/repos/acme/demo/issues?state=all&per_page=100&page=2"
        page3 = "/repos/acme/demo/issues?state=all&per_page=100&page=3"

        self.state.set_route(
            page1,
            etag='"p1"',
            link=f'<{self.api_base}{page2}>; rel="next", <{self.api_base}{page3}>; rel="last"',
            headers={"X-Omit-304-Link": "1"},
            body=[
                {"number": 10},
                {"number": 11, "pull_request": {}},
                {"number": 12},
            ],
        )
        self.state.set_route(
            page2,
            etag='"p2"',
            link=f'<{self.api_base}{page3}>; rel="next"',
            body=[{"number": 13}, {"number": 14}, {"number": 15}],
        )
        self.state.set_route(
            page3,
            etag='"p3"',
            body=[{"number": 16}],
        )

        client = self._client()
        # Limit=4 collects 2 true issues from page 1 + 2 from page 2, never fetching page 3.
        first = client.list_issues("acme/demo", state="all", limit=4)
        self.assertEqual([r["number"] for r in first], [10, 12, 13, 14])
        self.assertEqual([r["path"] for r in self.state.requests], [page1, page2])

        # Second call gets 304 on page 1 (even without Link header on 304) and still follows cached next_url to page 2.
        second = client.list_issues("acme/demo", state="all", limit=4)
        self.assertEqual([r["number"] for r in second], [10, 12, 13, 14])
        self.assertEqual(self.state.requests[2]["if_none_match"], '"p1"')
        self.assertEqual(self.state.requests[3]["if_none_match"], '"p2"')

        # max_pages=1 stops after page 1.
        only_p1 = client.list_issues("acme/demo", state="all", max_pages=1)
        self.assertEqual([r["number"] for r in only_p1], [10, 12])

    def test_pulls_comments_check_runs_and_search_issues(self) -> None:
        client = self._client()

        # list-pulls auto-prefixes owner: onto bare --head branch, preserves explicit owner:branch.
        self.state.set_route(
            "/repos/acme/demo/pulls?state=open&per_page=10&head=acme%3Afeat%2Fbranch",
            etag='"pulls-1"',
            body=[{"number": 99, "head": {"ref": "feat/branch"}}],
        )
        self.assertEqual(client.list_pulls("acme/demo", head="feat/branch", limit=10)[0]["number"], 99)

        self.state.set_route(
            "/repos/acme/demo/pulls?state=closed&per_page=100&head=forkuser%3Afix",
            etag='"pulls-2"',
            body=[{"number": 100}],
        )
        self.assertEqual(client.list_pulls("acme/demo", state="closed", head="forkuser:fix")[0]["number"], 100)

        # get-pull
        self.state.set_route("/repos/acme/demo/pulls/99", etag='"pr-99"', body={"number": 99, "merged": False})
        self.assertEqual(client.get_pull("acme/demo", 99)["number"], 99)

        # list-comments
        self.state.set_route("/repos/acme/demo/issues/99/comments?per_page=100", etag='"c-99"', body=[{"id": 1, "body": "ok"}])
        self.assertEqual(client.list_comments("acme/demo", 99), [{"id": 1, "body": "ok"}])

        # list-check-runs unwraps check_runs across pages and URL-encodes ref with slash
        ref_enc = urllib.parse.quote("feature/abc", safe="")
        cr_p1 = f"/repos/acme/demo/commits/{ref_enc}/check-runs?per_page=100"
        cr_p2 = f"/repos/acme/demo/commits/{ref_enc}/check-runs?per_page=100&page=2"
        self.state.set_route(
            cr_p1,
            etag='"cr-1"',
            link=f'<{self.api_base}{cr_p2}>; rel="next"',
            body={"total_count": 2, "check_runs": [{"name": "lint", "conclusion": "success"}]},
        )
        self.state.set_route(
            cr_p2,
            etag='"cr-2"',
            body={"total_count": 2, "check_runs": [{"name": "unit", "conclusion": "success"}]},
        )
        runs = client.list_check_runs("acme/demo", "feature/abc")
        self.assertEqual([r["name"] for r in runs], ["lint", "unit"])

        # search-issues unwraps items across pages up to limit
        q = "repo:acme/demo is:issue is:open"
        s_p1 = f"/search/issues?{urllib.parse.urlencode([('q', q), ('per_page', '2')])}"
        s_p2 = f"/search/issues?{urllib.parse.urlencode([('q', q), ('per_page', '2'), ('page', '2')])}"
        self.state.set_route(
            s_p1,
            etag='"s-1"',
            link=f'<{self.api_base}{s_p2}>; rel="next"',
            body={"total_count": 3, "incomplete_results": False, "items": [{"number": 1}]},
        )
        self.state.set_route(
            s_p2,
            etag='"s-2"',
            body={"total_count": 3, "incomplete_results": False, "items": [{"number": 2}, {"number": 3}]},
        )
        found = client.search_issues(q, limit=2)
        self.assertEqual([r["number"] for r in found], [1, 2])

    def test_http_errors_never_return_stale_cache_or_leak_token(self) -> None:
        path = "/repos/acme/demo/issues/55"
        self.state.set_route(path, etag='"good"', body={"number": 55, "title": "cached"})
        client = self._client()
        self.assertEqual(client.get_issue("acme/demo", 55)["title"], "cached")

        for code in (401, 403, 404, 500):
            with self.subTest(status=code):
                self.state.set_route(
                    path,
                    status=code,
                    body={"message": f"Denied Bearer {self.TOKEN} raw={self.TOKEN}"},
                )
                with self.assertRaises(gh_rest.GhRestError) as ctx:
                    client.get_issue("acme/demo", 55)
                self.assertEqual(ctx.exception.status, code)
                msg = str(ctx.exception)
                self.assertIn(f"HTTP {code}", msg)
                self.assertNotIn(self.TOKEN, msg)
                self.assertIn("[REDACTED]", msg)

    def test_network_error_never_returns_stale_cache_or_leaks_token(self) -> None:
        # Allocate and immediately close a local port so connection is guaranteed refused.
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        closed_port = sock.getsockname()[1]
        sock.close()

        dead_base = f"http://127.0.0.1:{closed_port}"
        url = f"{dead_base}/repos/acme/demo/issues/1"
        # Prime cache directly for the dead URL to prove stale cache is never returned on network failure.
        gh_rest._write_cache_atomic(
            self.cache_dir,
            gh_rest.cache_key_for_url(url),
            {"etag": '"stale"', "body": {"number": 1, "title": "stale"}},
        )
        client = gh_rest.GitHubRestClient(
            api_base=dead_base,
            cache_dir=self.cache_dir,
            token=self.TOKEN,
            timeout=2.0,
        )
        with self.assertRaises(gh_rest.GhRestError) as ctx:
            client.get_issue("acme/demo", 1)
        self.assertNotIn(self.TOKEN, str(ctx.exception))

    def test_corrupt_cache_recovers_safely(self) -> None:
        path = "/repos/acme/demo/issues/88"
        url = f"{self.api_base}{path}"
        cache_file = self.cache_dir / f"{gh_rest.cache_key_for_url(url)}.json"
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self.state.set_route(path, etag='"fresh"', body={"number": 88, "title": "recovered"})
        client = self._client()

        for bad_content in ("{not valid json", "[]", '{"etag": ""}', '{"body": {}}'):
            with self.subTest(bad_content=bad_content):
                cache_file.write_text(bad_content, encoding="utf-8")
                before = len(self.state.requests)
                got = client.get_issue("acme/demo", 88)
                self.assertEqual(got, {"number": 88, "title": "recovered"})
                self.assertIsNone(self.state.requests[before]["if_none_match"])
                healed = json.loads(cache_file.read_text(encoding="utf-8"))
                self.assertEqual(healed["etag"], '"fresh"')

    def test_cross_origin_next_link_and_redirect_refused(self) -> None:
        page1 = "/repos/acme/demo/pulls?state=open&per_page=100"
        self.state.set_route(
            page1,
            etag='"p1"',
            link='<https://evil.example.invalid/steal>; rel="next"',
            body=[{"number": 1}],
        )
        client = self._client()
        with self.assertRaises(gh_rest.GhRestError) as ctx:
            client.list_pulls("acme/demo")
        self.assertIn("cross-origin", str(ctx.exception))

        redir = "/repos/acme/demo/issues/302"
        self.state.set_route(
            redir,
            status=302,
            body={},
            headers={"Location": "https://evil.example.invalid/leak"},
        )
        with self.assertRaises(gh_rest.GhRestError) as ctx2:
            client.get_issue("acme/demo", 302)
        self.assertIn("cross-origin", str(ctx2.exception))

    def test_invalid_json_200_fails_closed(self) -> None:
        path = "/repos/acme/demo/issues/77"
        self.state.set_route(path, status=200, etag='"bad"', raw_body=b"not-json")
        with self.assertRaises(gh_rest.GhRestError):
            self._client().get_issue("acme/demo", 77)
        self.assertEqual(list(self.cache_dir.glob("*.json")), [])

    def test_token_resolution_precedence_and_gh_auth_fallback_cached_once(self) -> None:
        with mock.patch.dict(os.environ, {"GH_TOKEN": "tok-gh", "GITHUB_TOKEN": "tok-github"}, clear=False):
            self.assertEqual(gh_rest.resolve_token(), "tok-gh")

        env_no_gh = {k: v for k, v in os.environ.items() if k not in ("GH_TOKEN", "GITHUB_TOKEN")}
        env_no_gh["GITHUB_TOKEN"] = "tok-github"
        with mock.patch.dict(os.environ, env_no_gh, clear=True):
            self.assertEqual(gh_rest.resolve_token(), "tok-github")

        env_empty = {k: v for k, v in os.environ.items() if k not in ("GH_TOKEN", "GITHUB_TOKEN")}
        fake_proc = subprocess.CompletedProcess(["gh", "auth", "token"], 0, stdout="gho_cli_token\n", stderr="")
        with mock.patch.dict(os.environ, env_empty, clear=True):
            with mock.patch.object(subprocess, "run", return_value=fake_proc) as run_mock:
                self.assertEqual(gh_rest.resolve_token(), "gho_cli_token")
                self.assertEqual(gh_rest.resolve_token(), "gho_cli_token")
                self.assertEqual(run_mock.call_count, 1)

        gh_rest.reset_token_cache()
        fail_proc = subprocess.CompletedProcess(["gh", "auth", "token"], 1, stdout="", stderr="not logged in")
        with mock.patch.dict(os.environ, env_empty, clear=True):
            with mock.patch.object(subprocess, "run", return_value=fail_proc):
                with self.assertRaises(gh_rest.GhRestError):
                    gh_rest.resolve_token()

    def test_concurrent_reads_and_atomic_writes(self) -> None:
        path = "/repos/acme/demo/issues/123"
        self.state.set_route(path, etag='"c1"', body={"number": 123, "items": list(range(50))})

        def worker(idx: int) -> int:
            if idx % 3 == 0:
                self.state.set_route(path, etag=f'"c-{idx}"', body={"number": 123, "items": list(range(50)), "v": idx})
            res = self._client().get_issue("acme/demo", 123)
            return res["number"]

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(worker, range(24)))
        self.assertEqual(results, [123] * 24)
        self.assertEqual(list(self.cache_dir.glob("*.tmp")), [])
        cache_files = list(self.cache_dir.glob("*.json"))
        self.assertEqual(len(cache_files), 1)
        self.assertEqual(json.loads(cache_files[0].read_text(encoding="utf-8"))["body"]["number"], 123)

    def test_cli_main_validation_and_redacted_errors(self) -> None:
        path = "/repos/acme/demo/issues/9"
        self.state.set_route(path, status=401, body={"message": f"Bad credentials for {self.TOKEN}"})
        env = {
            "GH_REST_API_BASE": self.api_base,
            "GH_REST_CACHE_DIR": str(self.cache_dir),
            "GH_TOKEN": self.TOKEN,
        }
        with mock.patch.dict(os.environ, env, clear=False):
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = gh_rest.main(["get-issue", "--repo", "acme/demo", "--number", "9"])
            self.assertEqual(rc, 1)
            self.assertEqual(out.getvalue(), "")
            self.assertIn("HTTP 401", err.getvalue())
            self.assertNotIn(self.TOKEN, err.getvalue())

            out2, err2 = io.StringIO(), io.StringIO()
            with redirect_stdout(out2), redirect_stderr(err2):
                rc2 = gh_rest.main(["get-issue", "--repo", "../bad", "--number", "9"])
            self.assertEqual(rc2, 2)
            self.assertIn("invalid repo slug", err2.getvalue())

    def test_cut_reply_raises_gh_rest_error_never_caches_or_returns_stale_or_leaks_token(self) -> None:
        # Cold cache: a cut 200 reply raises GhRestError and writes nothing to the cache.
        cold_path = "/repos/acme/demo/issues/61"
        self.state.set_route(
            cold_path,
            status=200,
            etag='"cut-1"',
            body={"number": 61, "title": "complete reply body", "secret": self.TOKEN},
            truncate_at=12,
        )
        client = self._client()
        with self.assertRaises(gh_rest.GhRestError) as ctx:
            client.get_issue("acme/demo", 61)
        self.assertNotIn(self.TOKEN, str(ctx.exception))
        self.assertEqual(list(self.cache_dir.glob("*.json")), [])
        self.assertEqual(list(self.cache_dir.glob("*.tmp")), [])

        # Warm cache: a cut 200 reply raises GhRestError, never returns the older cached answer,
        # and leaves the cached entry unchanged without saving partial data.
        warm_path = "/repos/acme/demo/issues/62"
        self.state.set_route(warm_path, status=200, etag='"old-1"', body={"number": 62, "title": "old cached"})
        self.assertEqual(client.get_issue("acme/demo", 62)["title"], "old cached")
        cache_file = self.cache_dir / f"{gh_rest.cache_key_for_url(f'{self.api_base}{warm_path}')}.json"
        before_cache = cache_file.read_text(encoding="utf-8")

        self.state.set_route(
            warm_path,
            status=200,
            etag='"new-cut"',
            body={"number": 62, "title": "new body cut short"},
            truncate_at=10,
        )
        with self.assertRaises(gh_rest.GhRestError) as ctx2:
            client.get_issue("acme/demo", 62)
        self.assertNotIn(self.TOKEN, str(ctx2.exception))
        self.assertEqual(cache_file.read_text(encoding="utf-8"), before_cache)
        self.assertEqual(list(self.cache_dir.glob("*.tmp")), [])

        # Cut HTTP error body still raises GhRestError with status code instead of IncompleteRead.
        err_path = "/repos/acme/demo/issues/63"
        self.state.set_route(
            err_path,
            status=502,
            body={"message": f"upstream failure for {self.TOKEN}"},
            truncate_at=8,
        )
        with self.assertRaises(gh_rest.GhRestError) as ctx3:
            client.get_issue("acme/demo", 63)
        self.assertEqual(ctx3.exception.status, 502)
        self.assertNotIn(self.TOKEN, str(ctx3.exception))

        # CLI form prints one gh-rest: line, exits 1, and scrubs the token even if present in URL.
        query = f"repo:acme/demo {self.TOKEN}"
        search_path = f"/search/issues?{urllib.parse.urlencode([('q', query), ('per_page', '100')])}"
        self.state.set_route(
            search_path,
            status=200,
            etag='"cut-search"',
            body={"total_count": 1, "items": [{"number": 1, "title": "cut search payload"}]},
            truncate_at=10,
        )
        env = {
            "GH_REST_API_BASE": self.api_base,
            "GH_REST_CACHE_DIR": str(self.cache_dir),
            "GH_TOKEN": self.TOKEN,
        }
        with mock.patch.dict(os.environ, env, clear=False):
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = gh_rest.main(["search-issues", "--query", query])
        self.assertEqual(rc, 1)
        self.assertEqual(out.getvalue(), "")
        err_lines = err.getvalue().splitlines()
        self.assertEqual(len(err_lines), 1)
        self.assertTrue(err_lines[0].startswith("gh-rest: "), f"unexpected stderr: {err_lines[0]!r}")
        self.assertNotIn(self.TOKEN, err.getvalue())
        self.assertIn("[REDACTED]", err.getvalue())

    def test_unwritable_cache_dir_returns_200_data_with_short_redacted_warning(self) -> None:
        path = "/repos/acme/demo/issues/64"
        expected = {"number": 64, "title": "live answer"}
        self.state.set_route(path, status=200, etag='"ok-64"', body=expected)

        # File blocking cache_dir path fails mkdir with FileExistsError (even when running as root).
        blocker = Path(self.tmp.name) / f"blocker-{self.TOKEN}"
        blocker.write_text("not a dir", encoding="utf-8")
        client_blocker = gh_rest.GitHubRestClient(
            api_base=self.api_base,
            cache_dir=blocker,
            token=self.TOKEN,
            timeout=5.0,
        )
        err_blocker = io.StringIO()
        with redirect_stderr(err_blocker):
            got = client_blocker.get_issue("acme/demo", 64)
        self.assertEqual(got, expected)
        blocker_lines = err_blocker.getvalue().splitlines()
        self.assertEqual(len(blocker_lines), 1)
        self.assertTrue(blocker_lines[0].startswith("gh-rest: "), f"unexpected warning: {blocker_lines[0]!r}")
        self.assertNotIn(self.TOKEN, err_blocker.getvalue())
        self.assertIn("[REDACTED]", err_blocker.getvalue())

        # Read-only cache directory fails _write_cache_atomic with PermissionError on non-root hosts.
        if hasattr(os, "geteuid") and os.geteuid() != 0:
            ro_dir = Path(self.tmp.name) / f"ro-{self.TOKEN}"
            ro_dir.mkdir()
            ro_dir.chmod(0o555)
            try:
                client_ro = gh_rest.GitHubRestClient(
                    api_base=self.api_base,
                    cache_dir=ro_dir,
                    token=self.TOKEN,
                    timeout=5.0,
                )
                err_ro = io.StringIO()
                with redirect_stderr(err_ro):
                    got_ro = client_ro.get_issue("acme/demo", 64)
                self.assertEqual(got_ro, expected)
                ro_lines = err_ro.getvalue().splitlines()
                self.assertEqual(len(ro_lines), 1)
                self.assertTrue(ro_lines[0].startswith("gh-rest: "), f"unexpected warning: {ro_lines[0]!r}")
                self.assertNotIn(self.TOKEN, err_ro.getvalue())
                self.assertIn("[REDACTED]", err_ro.getvalue())

                # CLI form also returns 0 with valid JSON on stdout and one short redacted warning on stderr.
                env = {
                    "GH_REST_API_BASE": self.api_base,
                    "GH_REST_CACHE_DIR": str(ro_dir),
                    "GH_TOKEN": self.TOKEN,
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    out_cli, err_cli = io.StringIO(), io.StringIO()
                    with redirect_stdout(out_cli), redirect_stderr(err_cli):
                        rc = gh_rest.main(["get-issue", "--repo", "acme/demo", "--number", "64"])
                self.assertEqual(rc, 0)
                self.assertEqual(json.loads(out_cli.getvalue()), expected)
                cli_lines = err_cli.getvalue().splitlines()
                self.assertEqual(len(cli_lines), 1)
                self.assertTrue(cli_lines[0].startswith("gh-rest: "), f"unexpected warning: {cli_lines[0]!r}")
                self.assertNotIn(self.TOKEN, err_cli.getvalue())
                self.assertIn("[REDACTED]", err_cli.getvalue())
            finally:
                ro_dir.chmod(0o755)


if __name__ == "__main__":
    unittest.main()
