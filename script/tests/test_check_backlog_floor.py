"""Unit tests for script/check-backlog-floor.py using isolated fixtures (#3127)."""
from __future__ import annotations

import importlib.util
import io
import json
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent.parent / "check-backlog-floor.py"
SPEC = importlib.util.spec_from_file_location("check_backlog_floor", SCRIPT_PATH)
assert SPEC and SPEC.loader
cbf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cbf)


def _proc(stdout: str = "", stderr: str = "", returncode: int = 0):
    return subprocess.CompletedProcess(
        args=[], returncode=returncode, stdout=stdout, stderr=stderr
    )


def _issue(
    number: int,
    labels: list[str],
    title: str = "",
    body: str = "",
) -> dict:
    return {
        "number": number,
        "title": title or f"Issue {number}",
        "body": body,
        "labels": [{"name": name} for name in labels],
    }


def _pr(number: int, title: str = "", body: str = "", head_ref: str = "") -> dict:
    return {
        "number": number,
        "title": title,
        "body": body,
        "head": {"ref": head_ref},
    }


class TestOrcaLiveWorkerSchema(unittest.TestCase):
    def test_remote_server_row_without_host_or_projection_is_live(self):
        # Exact shape from orca orchestration worker-list --include-remote --full (fleet-watch-babysit.test.sh).
        row = {
            "dispatchId": "ctx_rem_live",
            "taskId": "task_rem_1",
            "runId": "run_1",
            "workerState": "ready",
            "dispatchStatus": "dispatched",
            "agentTerminalHandle": None,
            "terminalState": None,
            "resource": None,
            "server": {
                "environmentId": "env-bd",
                "name": "remote-a",
                "asOf": "2026-12-27T12:00:00Z",
            },
        }
        self.assertTrue(cbf._remote_server_row(row))
        self.assertEqual(cbf.projection_host_id(row), "remote-a")
        self.assertTrue(cbf.worker_row_is_live(row))

    def test_remote_projection_host_id_row_without_top_level_host_is_live(self):
        # Full row with host nested under projection.host.id and no top-level host.
        row_active = {
            "dispatchId": "ctx_proj_1",
            "taskId": "task_p1",
            "dispatchStatus": "dispatched",
            "terminalState": "active",
            "projection": {
                "host": {"id": "env-remote-2"},
                "outcome": "in_progress",
                "liveness": {"verdict": "live"},
                "workspace": {"id": "ws1::/home/user/orca/workspaces/alpha/b302"},
            },
        }
        row_ready_no_term = {
            "dispatchId": "ctx_proj_2",
            "taskId": "task_p2",
            "dispatchStatus": "dispatched",
            "workerState": "ready",
            "terminalState": None,
            "projection": {
                "host": {"id": "env-remote-3"},
                "outcome": "in_progress",
            },
        }
        self.assertEqual(cbf.projection_host_id(row_active), "env-remote-2")
        self.assertTrue(cbf.worker_row_is_live(row_active))
        self.assertEqual(
            cbf.worker_checkout_path({
                "projection": {"workspace": {"id": "ws-uuid", "path": "/home/u/orca/workspaces/alpha/b302"}}
            }),
            "/home/u/orca/workspaces/alpha/b302",
        )
        self.assertEqual(cbf.projection_host_id(row_ready_no_term), "env-remote-3")
        self.assertTrue(cbf.worker_row_is_live(row_ready_no_term))

    def test_finished_and_flat_released_rows_are_not_live(self):
        cases = [
            {
                "dispatchId": "ctx_done",
                "dispatchStatus": "completed",
                "terminalState": "active",
                "projection": {"host": {"id": "local"}},
            },
            {
                "dispatchId": "ctx_stopped_rem",
                "workerState": "stopped",
                "dispatchStatus": "failed",
                "terminalState": None,
                "server": {"environmentId": "env-bd", "name": "remote-a"},
            },
            {
                "dispatchId": "ctx_exited",
                "dispatchStatus": "dispatched",
                "terminalState": "active",
                "projection": {
                    "host": {"id": "env-remote"},
                    "outcome": "in_progress",
                    "liveness": {"verdict": "exited"},
                },
            },
            {
                "dispatchId": "ctx_flat_done",
                "state": "completed",
                "terminalState": "released",
            },
            {
                "dispatchId": "ctx_flat_worker_stopped",
                "workerState": "stopped",
                "server": {"environmentId": "env-bd"},
            },
            {
                "dispatchId": "ctx_released_proj",
                "dispatchStatus": "dispatched",
                "workerState": "ready",
                "terminalState": "released",
                "projection": {"host": {"id": "env-remote"}},
            },
        ]
        for row in cases:
            with self.subTest(dispatchId=row["dispatchId"]):
                self.assertFalse(cbf.worker_row_is_live(row))

    def test_fetch_live_workers_paginates_runs_workers_and_joins_tasks(self):
        calls = []

        def fake_run(cmd, **_kwargs):
            calls.append(cmd)
            if "run-list" in cmd:
                if "--cursor" in cmd:
                    return _proc(json.dumps({"ok": True, "result": {"runs": [{"id": "run_2"}]}}))
                return _proc(json.dumps({
                    "ok": True,
                    "result": {"runs": [{"id": "run_1"}], "nextCursor": "r2"},
                }))
            if "task-list" in cmd:
                run_id = cmd[cmd.index("--run") + 1]
                tasks = {
                    "run_1": [
                        {
                            "id": "task_1",
                            "title": None,
                            "task_title": "#301|fullstack-dev",
                            "spec": "Refs acme/alpha#301\n",
                        },
                        {
                            "id": "task_2",
                            "display_name": "#302|fullstack-dev",
                            "spec": "Refs #302\n",
                        },
                    ],
                    "run_2": [
                        {
                            "id": "task_3",
                            "title": "#303|fullstack-dev",
                            "spec": "Refs acme/beta#303\n",
                        }
                    ],
                }[run_id]
                return _proc(json.dumps({"ok": True, "result": {"tasks": tasks}}))
            if "worker-list" in cmd:
                self.assertIn("--include-remote", cmd)
                self.assertIn("--full", cmd)
                run_id = cmd[cmd.index("--run") + 1]
                if run_id == "run_1" and "--cursor" not in cmd:
                    return _proc(json.dumps({
                        "ok": True,
                        "result": {
                            "workers": [{
                                "dispatchId": "ctx_1",
                                "taskId": "task_1",
                                "dispatchStatus": "dispatched",
                                "terminalState": "active",
                                "projection": {"host": {"id": "local"}},
                            }],
                            "nextCursor": "w2",
                        },
                    }))
                if run_id == "run_1" and "--cursor" in cmd:
                    return _proc(json.dumps({
                        "ok": True,
                        "result": {
                            "workers": [{
                                "dispatchId": "ctx_2",
                                "taskId": "task_2",
                                "workerState": "ready",
                                "dispatchStatus": "dispatched",
                                "agentTerminalHandle": None,
                                "terminalState": None,
                                "resource": None,
                                "server": {"environmentId": "env-bd", "name": "remote-a"},
                            }],
                        },
                    }))
                if run_id == "run_2":
                    return _proc(json.dumps({
                        "ok": True,
                        "result": {
                            "workers": [{
                                "dispatchId": "ctx_3",
                                "taskId": "task_3",
                                "dispatchStatus": "dispatched",
                                "terminalState": "retained",
                                "projection": {"host": {"id": "env-remote-2"}},
                            }],
                            "page": {"hasMore": False, "nextCursor": None},
                        },
                    }))
            raise AssertionError(f"unexpected cmd: {cmd}")

        workers = cbf.fetch_live_workers({}, run=fake_run, env={})
        self.assertEqual([w["dispatchId"] for w in workers], ["ctx_1", "ctx_2", "ctx_3"])
        by_id = {w["dispatchId"]: w for w in workers}
        self.assertEqual(by_id["ctx_1"]["_task_title"], "#301|fullstack-dev")
        self.assertEqual(by_id["ctx_2"]["_task_title"], "#302|fullstack-dev")
        self.assertEqual(by_id["ctx_2"]["_task_spec"], "Refs #302\n")
        self.assertEqual(by_id["ctx_3"]["_task_title"], "#303|fullstack-dev")

    def test_orca_ok_false_and_repeated_cursor_raise_checker_error(self):
        def ok_false_run(_cmd, **_kwargs):
            return _proc(json.dumps({
                "ok": False,
                "code": "runtime_unavailable",
                "result": {"workers": []},
            }), returncode=0)

        with self.assertRaises(cbf.CheckerError) as ctx:
            cbf.fetch_live_workers({"runs": [{"id": "run_1"}]}, run=ok_false_run, env={})
        self.assertIn("runtime_unavailable", str(ctx.exception))

        def loop_cursor_run(cmd, **_kwargs):
            if "task-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"tasks": []}}))
            return _proc(json.dumps({
                "ok": True,
                "result": {"workers": [], "nextCursor": "same"},
            }))

        with self.assertRaises(cbf.CheckerError) as ctx2:
            cbf.fetch_live_workers({"runs": [{"id": "run_1"}]}, run=loop_cursor_run, env={})
        self.assertIn("cursor", str(ctx2.exception))


class TestBacklogAnalysisAndPagination(unittest.TestCase):
    def test_gh_pagination_reads_over_40_issues_without_truncation(self):
        page1 = [_issue(i, ["ready-for-agent"]) for i in range(1, 31)]
        page2 = [_issue(i, []) for i in range(31, 56)]
        concatenated = json.dumps(page1) + "\n" + json.dumps(page2)

        def fake_run(cmd, **_kwargs):
            self.assertEqual(cmd[:3], ["gh", "api", "--paginate"])
            return _proc(concatenated)

        issues = cbf.fetch_open_issues("acme/alpha", run=fake_run)
        self.assertEqual(len(issues), 55)
        self.assertEqual(issues[-1]["number"], 55)

    def test_closed_unmerged_pr_does_not_unblock_issue(self):
        def fake_run(cmd, **_kwargs):
            endpoint = cmd[-1]
            if endpoint == "repos/acme/alpha/issues/10":
                return _proc(json.dumps({
                    "state": "closed",
                    "pull_request": {"url": "https://api.github.com/...", "merged_at": None},
                }))
            if endpoint == "repos/acme/alpha/issues/11":
                return _proc(json.dumps({
                    "state": "closed",
                    "pull_request": {"url": "https://api.github.com/...", "merged_at": "2026-12-27T00:00:00Z"},
                }))
            if endpoint == "repos/acme/alpha/issues/12":
                return _proc(json.dumps({"state": "closed"}))
            raise AssertionError(f"unexpected endpoint: {endpoint}")

        self.assertEqual(cbf.fetch_blocker_state("acme/alpha", 10, run=fake_run), "CLOSED_UNMERGED")
        self.assertEqual(cbf.fetch_blocker_state("acme/alpha", 11, run=fake_run), "MERGED")
        self.assertEqual(cbf.fetch_blocker_state("acme/alpha", 12, run=fake_run), "CLOSED")

    def test_fetch_blocker_state_distinguishes_not_found_unknown_and_errors(self):
        def fake_run(cmd, **_kwargs):
            endpoint = cmd[-1]
            if endpoint == "repos/acme/alpha/issues/998":
                return _proc(
                    stdout=json.dumps({"message": "Not Found", "status": "404"}),
                    stderr="",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/999":
                return _proc(
                    stdout=json.dumps({"message": "Not Found", "status": "404"}),
                    stderr="gh: Not Found (HTTP 404)\n",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/410":
                return _proc(
                    stdout=json.dumps({"message": "This issue was deleted", "status": "410"}),
                    stderr="gh: This issue was deleted (HTTP 410)\n",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/411":
                return _proc(
                    stdout=json.dumps({"message": "This issue was deleted", "status": "410"}),
                    stderr="",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/412":
                return _proc(
                    stdout="",
                    stderr="gh: 410 Gone\n",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/701":
                return _proc(json.dumps({"state": "draft"}))
            if endpoint == "repos/acme/alpha/issues/702":
                return _proc(json.dumps({
                    "state": "locked",
                    "pull_request": {"url": "https://api.github.com/..."},
                }))
            if endpoint == "repos/acme/alpha/issues/500":
                return _proc(
                    stderr="gh: Internal Server Error for #410 (HTTP 500)\n",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/401":
                return _proc(
                    stderr="gh: Bad credentials (HTTP 401)\n",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/403":
                return _proc(
                    stderr="gh: API rate limit exceeded for issue 410 (HTTP 403)\n",
                    returncode=1,
                )
            if endpoint == "repos/acme/alpha/issues/429":
                return _proc(
                    stderr="gh: Too Many Requests for #410 (HTTP 429)\n",
                    returncode=1,
                )
            raise AssertionError(f"unexpected endpoint: {endpoint}")

        for num in (998, 999, 410, 411, 412):
            with self.subTest(not_found=num):
                self.assertEqual(cbf.fetch_blocker_state("acme/alpha", num, run=fake_run), "NOT_FOUND")
        for num in (701, 702):
            with self.subTest(unknown_state=num):
                self.assertEqual(cbf.fetch_blocker_state("acme/alpha", num, run=fake_run), "UNKNOWN")
        for num in (500, 401, 403, 429):
            with self.subTest(error=num):
                with self.assertRaises(cbf.CheckerError):
                    cbf.fetch_blocker_state("acme/alpha", num, run=fake_run)

    def test_categories_exclusions_branch_regex_and_remote_live_workers(self):
        issues = {
            "acme/alpha": [
                _issue(101, ["status:進行中"], "Abandoned claim"),
                _issue(102, ["status:進行中"], "Active remote server worker"),
                _issue(103, ["status:進行中"], "Active remote projection.host.id worker"),
                _issue(104, ["status:進行中"], "Has open PR"),
                _issue(105, ["P2"], "Unlabeled ready gap"),
                _issue(106, ["tracking"], "Epic"),
                _issue(107, ["owner"], "Owner task"),
                _issue(108, ["deferred"], "Deferred task"),
                _issue(109, ["ready-for-human"], "Human task"),
                _issue(110, ["status:等你決定"], "Decision task"),
                _issue(111, ["needs-triage"], "Triage hold"),
                _issue(112, ["needs-elon"], "Elon hold"),
                _issue(113, ["needs-redesign"], "Redesign hold"),
                _issue(114, ["ready-for-agent"], "Already ready"),
                _issue(115, ["blocked"], "Unblockable", "Blocked by: #10, acme/beta#20\n"),
                _issue(116, ["blocked"], "Blocked by unmerged PR", "Blocked by: #11\n"),
                _issue(117, ["blocked"], "Human gate", "Blocked by: #10 owner approval\n"),
                _issue(118, ["blocked"], "No ref text", "Blocked by: vendor api\n"),
                _issue(119, ["blocked"], "Red gate", "Blocked by red gate #10\n"),
                _issue(2, ["P2"], "Not matched by fix/oauth2-login"),
                _issue(20, ["P2"], "Not matched by deps/node-20"),
            ],
            "acme/beta": [
                _issue(101, ["status:進行中"], "Different repo same issue number"),
                _issue(102, ["status:進行中"], "Also same number in beta"),
            ],
        }
        prs = {
            "acme/alpha": [
                _pr(500, title="fix: auth", head_ref="fix/oauth2-login"),
                _pr(501, title="chore: bump", head_ref="deps/node-20"),
                _pr(502, title="wip", body="Refs #104", head_ref="mingster/b104r2"),
            ],
            "acme/beta": [],
        }
        live_workers = [
            {
                "dispatchId": "ctx_rem_srv",
                "workerState": "ready",
                "dispatchStatus": "dispatched",
                "agentTerminalHandle": None,
                "terminalState": None,
                "resource": None,
                "server": {"environmentId": "env-bd", "name": "remote-a"},
                "_task_title": "#102|fullstack-dev",
                "_task_spec": "Refs acme/alpha#102\n",
            },
            {
                "dispatchId": "ctx_rem_proj",
                "dispatchStatus": "dispatched",
                "terminalState": "active",
                "projection": {
                    "host": {"id": "env-remote-2"},
                    "outcome": "in_progress",
                    "workspace": {"id": "ws::/home/u/orca/workspaces/alpha/b103"},
                },
                "_task_title": "#103|fullstack-dev",
                "_task_spec": "Refs #103\n",
            },
        ]
        states = {
            ("acme/alpha", 10): "CLOSED",
            ("acme/beta", 20): "MERGED",
            ("acme/alpha", 11): "CLOSED_UNMERGED",
        }
        report = cbf.analyze_backlog(
            repos=["acme/alpha", "acme/beta"],
            issues_by_repo=issues,
            prs_by_repo=prs,
            live_workers=live_workers,
            blocker_state=lambda r, n: states[(r, n)],
            repo_roots={"acme/alpha": "/home/u/orca/workspaces/alpha"},
        )
        self.assertEqual(
            [(i["repo"], i["number"]) for i in report["stale_in_progress"]],
            [("acme/alpha", 101), ("acme/beta", 101), ("acme/beta", 102)],
        )
        self.assertEqual(
            [i["number"] for i in report["unlabeled_ready_candidates"]],
            [105, 2, 20],
        )
        self.assertEqual(
            [i["number"] for i in report["newly_unblockable"]],
            [115],
        )
        self.assertEqual(report["newly_unblockable"][0]["closed_blockers"], ["#10", "acme/beta#20"])

    def test_pr_branch_matches_b_and_r_suffix_and_issue_prefix(self):
        prs = [
            _pr(1, head_ref="mingster/b3127"),
            _pr(2, head_ref="mingster/b3128r2"),
            _pr(3, head_ref="alice/issue-42-fix"),
            _pr(4, head_ref="fix/oauth2-login"),
            _pr(5, head_ref="deps/node-20"),
        ]
        self.assertEqual(cbf.open_pr_issue_numbers(prs, "acme/alpha"), {3127, 3128, 42})


class TestMainIsolationAndExitCodes(unittest.TestCase):
    def _empty_env(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        return {"HOME": tmp.name}

    def test_exit_0_when_clean_with_isolated_env(self):
        env = self._empty_env()

        def fake_run(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
            if cmd[:3] == ["gh", "api", "--paginate"]:
                if "/issues?" in cmd[-1]:
                    return _proc(json.dumps([_issue(1, ["ready-for-agent"])]))
                return _proc("[]")
            raise AssertionError(f"unexpected cmd: {cmd}")

        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = cbf.main(["--repo", "acme/alpha", "--json"], run=fake_run, env=env)
        self.assertEqual(rc, 0, err.getvalue())
        self.assertEqual(json.loads(out.getvalue())["total_gaps"], 0)

    def test_exit_1_when_gaps_exist_with_isolated_env(self):
        env = self._empty_env()

        def fake_run(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
            if cmd[:3] == ["gh", "api", "--paginate"]:
                if "/issues?" in cmd[-1]:
                    return _proc(json.dumps([_issue(9, ["status:進行中"], "Stale")]))
                return _proc("[]")
            raise AssertionError(f"unexpected cmd: {cmd}")

        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = cbf.main(["--repo", "acme/alpha", "--json"], run=fake_run, env=env)
        self.assertEqual(rc, 1, err.getvalue())
        data = json.loads(out.getvalue())
        self.assertEqual([i["number"] for i in data["stale_in_progress"]], [9])

    def test_exit_2_on_orca_ok_false_and_gh_error_with_isolated_env(self):
        env = self._empty_env()

        def orca_ok_false(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": False, "code": "denied", "result": {"runs": []}}))
            raise AssertionError(f"should stop after orca failure: {cmd}")

        err1 = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err1):
            rc1 = cbf.main(["--repo", "acme/alpha"], run=orca_ok_false, env=env)
        self.assertEqual(rc1, 2)
        self.assertIn("denied", err1.getvalue())

        def failing_gh(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
            if cmd[:2] == ["gh", "api"]:
                return _proc("", stderr="HTTP 502 Bad Gateway", returncode=1)
            raise AssertionError(f"unexpected cmd: {cmd}")

        err2 = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err2):
            rc2 = cbf.main(["--repo", "acme/alpha"], run=failing_gh, env=env)
        self.assertEqual(rc2, 2)
        self.assertIn("HTTP 502", err2.getvalue())

    def test_missing_blocker_404_prints_report_keeps_blocked_and_names_issue_and_blocker(self):
        env = self._empty_env()

        def fake_run(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
            if cmd[:3] == ["gh", "api", "--paginate"]:
                endpoint = cmd[-1]
                if endpoint.startswith("repos/acme/alpha/issues?"):
                    return _proc(json.dumps([
                        _issue(
                            120,
                            ["blocked"],
                            "Wait on missing blocker",
                            "Blocked by: #10, #999, acme/beta#888\n",
                        ),
                        _issue(
                            121,
                            ["blocked"],
                            "Also blocked by cached missing blocker",
                            "Blocked by: #999\n",
                        ),
                    ]))
                if endpoint.startswith("repos/acme/beta/issues?"):
                    return _proc(json.dumps([
                        _issue(201, ["status:進行中"], "Stale in second repo"),
                    ]))
                return _proc("[]")
            if cmd[:2] == ["gh", "api"]:
                endpoint = cmd[-1]
                if endpoint == "repos/acme/alpha/issues/10":
                    return _proc(json.dumps({"state": "closed"}))
                if endpoint in (
                    "repos/acme/alpha/issues/999",
                    "repos/acme/beta/issues/888",
                ):
                    return _proc(
                        stdout=json.dumps({"message": "Not Found", "status": "404"}),
                        stderr="gh: Not Found (HTTP 404)\n",
                        returncode=1,
                    )
            raise AssertionError(f"unexpected cmd: {cmd}")

        # Text output across two repos: 404 in alpha does not abort beta's gap.
        out_txt, err_txt = io.StringIO(), io.StringIO()
        with redirect_stdout(out_txt), redirect_stderr(err_txt):
            rc_txt = cbf.main(
                ["--repo", "acme/alpha", "--repo", "acme/beta"],
                run=fake_run,
                env=env,
            )
        self.assertEqual(rc_txt, 1, err_txt.getvalue())
        text = out_txt.getvalue()
        self.assertIn("acme/beta#201", text)
        self.assertIn("acme/alpha#120", text)
        self.assertIn("acme/alpha#121", text)
        self.assertIn("#999", text)
        self.assertIn("acme/beta#888", text)
        self.assertNotIn("newly_unblockable (1):", text)

        # JSON output for alpha alone: 0 gaps -> exit 0, still counted as blocked.
        out_json, err_json = io.StringIO(), io.StringIO()
        with redirect_stdout(out_json), redirect_stderr(err_json):
            rc_json = cbf.main(
                ["--repo", "acme/alpha", "--json"],
                run=fake_run,
                env=env,
            )
        self.assertEqual(rc_json, 0, err_json.getvalue())
        data = json.loads(out_json.getvalue())
        self.assertEqual(data["total_gaps"], 0)
        self.assertEqual(data["newly_unblockable"], [])
        self.assertEqual(data["excluded_counts"]["still_blocked"], 2)
        self.assertEqual(
            [
                (item["repo"], item["number"], item["blockers"])
                for item in data["missing_blockers"]
            ],
            [
                ("acme/alpha", 120, ["#999", "acme/beta#888"]),
                ("acme/alpha", 121, ["#999"]),
            ],
        )

    def test_deleted_blocker_410_prints_report_keeps_blocked_and_names_blocker(self):
        env = self._empty_env()

        def fake_run(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
            if cmd[:3] == ["gh", "api", "--paginate"]:
                endpoint = cmd[-1]
                if endpoint.startswith("repos/acme/alpha/issues?"):
                    return _proc(json.dumps([
                        _issue(
                            130,
                            ["blocked"],
                            "Wait on deleted blocker",
                            "Blocked by: #10, #410\n",
                        ),
                    ]))
                if endpoint.startswith("repos/acme/beta/issues?"):
                    return _proc(json.dumps([
                        _issue(202, ["status:進行中"], "Stale in second repo"),
                    ]))
                return _proc("[]")
            if cmd[:2] == ["gh", "api"]:
                endpoint = cmd[-1]
                if endpoint == "repos/acme/alpha/issues/10":
                    return _proc(json.dumps({"state": "closed"}))
                if endpoint == "repos/acme/alpha/issues/410":
                    return _proc(
                        stdout="",
                        stderr="gh: This issue was deleted (HTTP 410)\n",
                        returncode=1,
                    )
            raise AssertionError(f"unexpected cmd: {cmd}")

        out_txt, err_txt = io.StringIO(), io.StringIO()
        with redirect_stdout(out_txt), redirect_stderr(err_txt):
            rc_txt = cbf.main(
                ["--repo", "acme/alpha", "--repo", "acme/beta"],
                run=fake_run,
                env=env,
            )
        self.assertEqual(rc_txt, 1, err_txt.getvalue())
        text = out_txt.getvalue()
        self.assertIn("acme/beta#202", text)
        self.assertIn("acme/alpha#130", text)
        self.assertIn("#410", text)
        self.assertNotIn("newly_unblockable (1):", text)

        out_json, err_json = io.StringIO(), io.StringIO()
        with redirect_stdout(out_json), redirect_stderr(err_json):
            rc_json = cbf.main(["--repo", "acme/alpha", "--json"], run=fake_run, env=env)
        self.assertEqual(rc_json, 0, err_json.getvalue())
        data = json.loads(out_json.getvalue())
        self.assertEqual(data["total_gaps"], 0)
        self.assertEqual(data["newly_unblockable"], [])
        self.assertEqual(data["excluded_counts"]["still_blocked"], 1)
        self.assertEqual(
            [
                (item["repo"], item["number"], item["blockers"])
                for item in data["missing_blockers"]
            ],
            [("acme/alpha", 130, ["#410"])],
        )

    def test_unknown_blocker_state_keeps_issue_blocked_and_not_listed_missing(self):
        env = self._empty_env()

        def fake_run(cmd, **_kwargs):
            if "run-list" in cmd:
                return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
            if cmd[:3] == ["gh", "api", "--paginate"]:
                if "/issues?" in cmd[-1]:
                    return _proc(json.dumps([
                        _issue(
                            140,
                            ["blocked"],
                            "Blocked by unknown issue state",
                            "Blocked by: #701\n",
                        ),
                        _issue(
                            141,
                            ["blocked"],
                            "Blocked by unknown PR state",
                            "Blocked by: #702\n",
                        ),
                        _issue(
                            142,
                            ["blocked"],
                            "Blocked by unknown state and missing issue",
                            "Blocked by: #701, #999\n",
                        ),
                    ]))
                return _proc("[]")
            if cmd[:2] == ["gh", "api"]:
                endpoint = cmd[-1]
                if endpoint == "repos/acme/alpha/issues/701":
                    return _proc(json.dumps({"state": "draft"}))
                if endpoint == "repos/acme/alpha/issues/702":
                    return _proc(json.dumps({
                        "state": "locked",
                        "pull_request": {"url": "https://api.github.com/..."},
                    }))
                if endpoint == "repos/acme/alpha/issues/999":
                    return _proc(
                        stderr="gh: Not Found (HTTP 404)\n",
                        returncode=1,
                    )
            raise AssertionError(f"unexpected cmd: {cmd}")

        out_txt, err_txt = io.StringIO(), io.StringIO()
        with redirect_stdout(out_txt), redirect_stderr(err_txt):
            rc_txt = cbf.main(["--repo", "acme/alpha"], run=fake_run, env=env)
        self.assertEqual(rc_txt, 0, err_txt.getvalue())
        text = out_txt.getvalue()
        self.assertNotIn("acme/alpha#140", text)
        self.assertNotIn("acme/alpha#141", text)
        self.assertNotIn("#701", text)
        self.assertNotIn("#702", text)
        self.assertIn("acme/alpha#142 [not found: #999]", text)

        out_json, err_json = io.StringIO(), io.StringIO()
        with redirect_stdout(out_json), redirect_stderr(err_json):
            rc_json = cbf.main(["--repo", "acme/alpha", "--json"], run=fake_run, env=env)
        self.assertEqual(rc_json, 0, err_json.getvalue())
        data = json.loads(out_json.getvalue())
        self.assertEqual(data["total_gaps"], 0)
        self.assertEqual(data["newly_unblockable"], [])
        self.assertEqual(data["excluded_counts"]["still_blocked"], 3)
        self.assertEqual(
            [
                (item["repo"], item["number"], item["blockers"])
                for item in data["missing_blockers"]
            ],
            [("acme/alpha", 142, ["#999"])],
        )

    def test_non_missing_blocker_errors_still_exit_2_with_no_report(self):
        env = self._empty_env()
        cases = [
            ("server_502", 404, "", "gh: Bad Gateway (HTTP 502)\n"),
            ("server_500_with_404_text", 404, "", "gh: Server Error for #404 (HTTP 500)\n"),
            ("server_500_with_410_text", 410, "", "gh: Internal Server Error for #410 (HTTP 500)\n"),
            (
                "server_500_json_with_410_text",
                410,
                json.dumps({"message": "Internal error on issue 410", "status": "500"}),
                "",
            ),
            ("login_401", 404, "", "gh: Bad credentials (HTTP 401)\n"),
            ("login_no_auth", 404, "", "To get started with GitHub CLI, please run: gh auth login\n"),
            ("rate_limit_403", 404, "", "gh: API rate limit exceeded (HTTP 403)\n"),
            ("rate_limit_403_with_410_text", 410, "", "gh: API rate limit exceeded for issue 410 (HTTP 403)\n"),
            ("rate_limit_429", 404, "", "gh: Too Many Requests (HTTP 429)\n"),
            ("rate_limit_429_with_410_text", 410, "", "gh: Too Many Requests for #410 (HTTP 429)\n"),
            ("plain_error_with_410_text", 410, "", "gh: failed reading issue 410\n"),
        ]
        for label, blocker_num, err_stdout, err_stderr in cases:
            with self.subTest(case=label):
                def fake_run(cmd, _num=blocker_num, _out=err_stdout, _err=err_stderr, **_kwargs):
                    if "run-list" in cmd:
                        return _proc(json.dumps({"ok": True, "result": {"runs": []}}))
                    if cmd[:3] == ["gh", "api", "--paginate"]:
                        if "/issues?" in cmd[-1]:
                            return _proc(json.dumps([
                                _issue(120, ["blocked"], "Blocked issue", f"Blocked by: #{_num}\n"),
                            ]))
                        return _proc("[]")
                    if cmd[:2] == ["gh", "api"] and cmd[-1] == f"repos/acme/alpha/issues/{_num}":
                        return _proc(stdout=_out, stderr=_err, returncode=1)
                    raise AssertionError(f"unexpected cmd: {cmd}")

                out, err = io.StringIO(), io.StringIO()
                with redirect_stdout(out), redirect_stderr(err):
                    rc = cbf.main(["--repo", "acme/alpha"], run=fake_run, env=env)
                self.assertEqual(rc, 2)
                self.assertEqual(out.getvalue(), "")
                self.assertIn("check-backlog-floor:", err.getvalue())

    def test_config_env_var_isolation_ignores_host_defaults(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "fleet.json"
            cfg.write_text(
                json.dumps({
                    "runs": [{"id": "run_cfg"}],
                    "issue_scan": {"repos": ["acme/gamma"]},
                }),
                encoding="utf-8",
            )
            seen = []

            def fake_run(cmd, **_kwargs):
                seen.append(cmd)
                if "task-list" in cmd:
                    return _proc(json.dumps({"ok": True, "result": {"tasks": []}}))
                if "worker-list" in cmd:
                    return _proc(json.dumps({"ok": True, "result": {"workers": []}}))
                if cmd[:3] == ["gh", "api", "--paginate"]:
                    return _proc("[]")
                raise AssertionError(f"unexpected cmd: {cmd}")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                rc = cbf.main([], run=fake_run, env={"FLEET_WATCH_CONFIG": str(cfg)})
            self.assertEqual(rc, 0, err.getvalue())
            self.assertTrue(any("--run" in c and "run_cfg" in c for c in seen))
            self.assertTrue(any("repos/acme/gamma/issues" in c[-1] for c in seen))


if __name__ == "__main__":
    unittest.main()
