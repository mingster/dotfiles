"""Unit tests for script/check-backlog-floor.py using fixture JSON only (no live GitHub calls)."""
import contextlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
from types import SimpleNamespace

SCRIPT_PATH = os.path.join(os.path.dirname(__file__), "..", "check-backlog-floor.py")
SPEC = importlib.util.spec_from_file_location("check_backlog_floor", SCRIPT_PATH)
cbf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cbf)


def issue(number, title=None, labels=(), body="", pull_request=False):
    row = {
        "number": number,
        "title": title or f"Issue {number}",
        "labels": [{"name": name} for name in labels],
        "body": body,
    }
    if pull_request:
        row["pull_request"] = {"url": f"https://example.test/pr/{number}"}
    return row


def pr(number, title="", body="", branch=""):
    return {
        "number": number,
        "title": title,
        "body": body,
        "head": {"ref": branch},
    }


def completed_proc(stdout="", stderr="", returncode=0):
    return SimpleNamespace(stdout=stdout, stderr=stderr, returncode=returncode)


class CheckBacklogFloorTests(unittest.TestCase):
    def test_stale_in_progress_detected_and_pr_or_worker_excluded(self):
        issues = [
            issue(2, "Oauth branch false match test", ["status:進行中"]),
            issue(20, "Node branch false match test", ["status:進行中"]),
            issue(101, "Abandoned claim", ["status:進行中", "P2"]),
            issue(102, "Has open PR body", ["status:進行中"]),
            issue(103, "Has open PR branch", ["status:進行中"]),
            issue(104, "Has live worker joined title", ["status:進行中"]),
            issue(105, "Has live worker branch", ["status:進行中"]),
            issue(106, "Has live worker legacy shape", ["status:進行中"]),
            issue(107, "Has finished worker", ["status:進行中"]),
            issue(108, "Unrelated PR cross repo", ["status:進行中"]),
            issue(109, "Unrelated PR longer number", ["status:進行中"]),
            issue(110, "Has b-prefix PR branch", ["status:進行中"]),
        ]
        prs = [
            pr(50, title="Work", body="Closes #102", branch="feat/something"),
            pr(51, title="Branch PR", body="", branch="mingster/issue-103"),
            pr(52, title="Cross repo", body="Fixes other/repo#108", branch="feat/x"),
            pr(53, title="Longer", body="", branch="mingster/issue-1090"),
            pr(54, title="Oauth", body="", branch="fix/oauth2-login"),
            pr(55, title="Deps", body="", branch="deps/node-20"),
            pr(56, title="B prefix", body="", branch="mingster/b110"),
        ]
        workers = [
            {
                "dispatchId": "ctx_1",
                "dispatchStatus": "running",
                "terminalState": "active",
                "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                "_task_title": "#104|fullstack-dev",
            },
            {
                "dispatchId": "ctx_2",
                "dispatchStatus": "running",
                "terminalState": "active",
                "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                "workspace": "acme::/Users/dev/orca/workspaces/alpha/b105",
                "repo": "acme/alpha",
            },
            {
                "dispatchId": "ctx_3",
                "outcome": "in_progress",
                "liveness": "live",
                "_task_spec": "Refs #106\nFix thing",
            },
            {
                "dispatchId": "ctx_4",
                "dispatchStatus": "completed",
                "terminalState": "active",
                "projection": {"outcome": "succeeded", "liveness": {"verdict": "settled"}},
                "_task_title": "#107|fullstack-dev",
            },
        ]
        result = cbf.analyze_repo("acme/alpha", issues, prs, workers, lambda r, n: "OPEN")
        stale = [row["number"] for row in result["stale_in_progress"]]
        self.assertEqual(stale, [2, 20, 101, 107, 108, 109])
        self.assertEqual(result["unlabeled_ready_candidates"], [])
        self.assertEqual(result["newly_unblockable"], [])

    def test_live_worker_from_other_repo_does_not_claim_same_number(self):
        issues = [issue(42, "Alpha claimed", ["status:進行中"])]
        workers = [
            {
                "dispatchId": "ctx_other",
                "dispatchStatus": "running",
                "terminalState": "active",
                "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                "_task_title": "#42|fullstack-dev",
                "repo": "acme/beta",
            }
        ]
        result = cbf.analyze_repo("acme/alpha", issues, [], workers, lambda r, n: "OPEN")
        self.assertEqual([r["number"] for r in result["stale_in_progress"]], [42])

    def test_fetch_live_workers_paginates_runs_and_joins_tasks_and_remote_workers(self):
        calls = []

        def fake_run(cmd, **kwargs):
            calls.append(cmd)
            if cmd[:3] == ["orca", "orchestration", "run-list"]:
                if "--cursor" not in cmd:
                    return completed_proc(json.dumps({
                        "result": {
                            "runs": [{"id": "run_1"}],
                            "nextCursor": "r_page_2",
                        }
                    }))
                return completed_proc(json.dumps({
                    "result": {
                        "runs": [{"id": "run_2"}],
                    }
                }))
            if cmd[:4] == ["orca", "orchestration", "task-list", "--run"]:
                run_id = cmd[4]
                if run_id == "run_1":
                    return completed_proc(json.dumps({
                        "result": {
                            "tasks": [
                                {"id": "task_1", "title": "#301|fullstack-dev", "spec": "Do 301"},
                                {"id": "task_2", "title": "Follow-up", "spec": "Refs #302\nRemote work"},
                            ]
                        }
                    }))
                return completed_proc(json.dumps({
                    "result": {
                        "tasks": [
                            {"id": "task_3", "display_name": "#303|ops"},
                        ]
                    }
                }))
            if cmd[:4] == ["orca", "orchestration", "worker-list", "--run"]:
                self.assertIn("--include-remote", cmd)
                self.assertIn("--full", cmd)
                run_id = cmd[4]
                if run_id == "run_1" and "--cursor" not in cmd:
                    return completed_proc(json.dumps({
                        "result": {
                            "workers": [{
                                "dispatchId": "ctx_1",
                                "taskId": "task_1",
                                "dispatchStatus": "running",
                                "terminalState": "active",
                                "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                            }],
                            "nextCursor": "w_page_2",
                        }
                    }))
                if run_id == "run_1":
                    return completed_proc(json.dumps({
                        "result": {
                            "workers": [
                                {
                                    "dispatchId": "ctx_1",
                                    "host": "local",
                                    "dispatchStatus": "running",
                                    "terminalState": "active",
                                    "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                                },
                                {
                                    "dispatchId": "ctx_2",
                                    "host": "remote-host",
                                    "workerState": "running",
                                    "dispatchStatus": "running",
                                    "projection": {
                                        "taskId": "task_2",
                                        "outcome": "in_progress",
                                        "liveness": {"verdict": "live"},
                                    },
                                },
                            ]
                        }
                    }))
                return completed_proc(json.dumps({
                    "result": {
                        "workers": [{
                            "dispatchId": "ctx_3",
                            "taskId": "task_3",
                            "dispatchStatus": "running",
                            "terminalState": "active",
                            "projection": "not-a-dict",
                        }],
                        "page": {"hasMore": False, "nextCursor": None},
                    }
                }))
            raise AssertionError(f"unexpected command: {cmd}")

        workers = cbf.fetch_live_workers(config={}, run=fake_run)
        self.assertEqual(len(workers), 3)
        by_id = {w["dispatchId"]: w for w in workers}
        self.assertEqual(by_id["ctx_1"]["_task_title"], "#301|fullstack-dev")
        self.assertEqual(by_id["ctx_2"]["_task_spec"], "Refs #302\nRemote work")
        self.assertEqual(by_id["ctx_3"]["_task_title"], "#303|ops")

        issues = [
            issue(301, "Claimed via joined title", ["status:進行中"]),
            issue(302, "Claimed via remote spec", ["status:進行中"]),
            issue(303, "Claimed via run 2 display_name", ["status:進行中"]),
            issue(304, "Truly stale", ["status:進行中"]),
        ]
        result = cbf.analyze_repo("acme/alpha", issues, [], workers, lambda r, n: "OPEN")
        self.assertEqual([r["number"] for r in result["stale_in_progress"]], [304])

    def test_fetch_live_workers_uses_configured_runs_and_rejects_bad_cursor(self):
        seen_cmds = []

        def fake_run(cmd, **kwargs):
            seen_cmds.append(cmd)
            if cmd[:4] == ["orca", "orchestration", "task-list", "--run"]:
                return completed_proc(json.dumps({"result": {"tasks": []}}))
            if cmd[:4] == ["orca", "orchestration", "worker-list", "--run"]:
                return completed_proc(json.dumps({
                    "result": {
                        "workers": [],
                        "nextCursor": "same",
                    }
                }))
            raise AssertionError(f"unexpected command: {cmd}")

        with self.assertRaises(cbf.CheckerError):
            cbf.fetch_live_workers(config={"runs": [{"id": "cfg_run"}]}, run=fake_run)
        self.assertFalse(any(cmd[:3] == ["orca", "orchestration", "run-list"] for cmd in seen_cmds))

    def test_fetch_issue_state_ignores_closed_unmerged_pr_and_accepts_merged_pr(self):
        def fake_run(cmd, **kwargs):
            if cmd == ["gh", "api", "repos/acme/alpha/issues/10"]:
                return completed_proc(json.dumps({
                    "state": "closed",
                    "pull_request": {"merged_at": None},
                }))
            if cmd == ["gh", "api", "repos/acme/alpha/issues/11"]:
                return completed_proc(json.dumps({
                    "state": "closed",
                    "pull_request": {"merged_at": "2026-12-01T00:00:00Z"},
                }))
            if cmd == ["gh", "api", "repos/acme/alpha/issues/12"]:
                return completed_proc(json.dumps({
                    "state": "closed",
                    "pull_request": {"url": "https://example.test/pr/12"},
                }))
            if cmd == ["gh", "api", "repos/acme/alpha/pulls/12", "--jq", '.merged_at // ""']:
                return completed_proc("\n")
            if cmd == ["gh", "api", "repos/acme/alpha/issues/13"]:
                return completed_proc(json.dumps({"state": "closed"}))
            raise AssertionError(f"unexpected command: {cmd}")

        self.assertEqual(cbf.fetch_issue_state("acme/alpha", 10, run=fake_run), "CLOSED_UNMERGED")
        self.assertEqual(cbf.fetch_issue_state("acme/alpha", 11, run=fake_run), "CLOSED")
        self.assertEqual(cbf.fetch_issue_state("acme/alpha", 12, run=fake_run), "CLOSED_UNMERGED")
        self.assertEqual(cbf.fetch_issue_state("acme/alpha", 13, run=fake_run), "CLOSED")

    def test_unlabeled_ready_candidates_and_negative_exclusions(self):
        issues = [
            issue(1, "Truly unlabeled", []),
            issue(2, "Priority only", ["P1", "role:ops", "size:S"]),
            issue(3, "Already ready", ["ready-for-agent"]),
            issue(4, "Tracking epic", ["tracking"]),
            issue(5, "Owner decision", ["owner"]),
            issue(6, "Human work", ["ready-for-human"]),
            issue(7, "Waiting decision", ["status:等你決定"]),
            issue(8, "Deferred", ["deferred"]),
            issue(9, "Blocked no body", ["blocked"]),
            issue(10, "Has open PR", ["P2"]),
            issue(11, "Has live worker", ["P2"]),
            issue(12, "In progress tracking", ["status:進行中", "tracking"]),
            issue(13, "In progress owner", ["status:進行中", "owner"]),
            issue(14, "In progress ready-for-human", ["status:進行中", "ready-for-human"]),
            issue(15, "In progress waiting decision", ["status:進行中", "status:等你決定"]),
            issue(16, "In progress deferred", ["status:進行中", "deferred"]),
            issue(17, "Pull request row", [], pull_request=True),
            issue(18, "Needs triage missing ready", ["needs-triage"]),
        ]
        prs = [pr(90, body="Refs acme/alpha#10")]
        workers = [
            {
                "dispatchId": "ctx_11",
                "dispatchStatus": "running",
                "terminalState": "active",
                "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                "_task_title": "#11|fullstack-dev",
            }
        ]
        result = cbf.analyze_repo("acme/alpha", issues, prs, workers, lambda r, n: "CLOSED")
        self.assertEqual([r["number"] for r in result["unlabeled_ready_candidates"]], [1, 2, 18])
        self.assertEqual(result["stale_in_progress"], [])
        self.assertEqual(result["newly_unblockable"], [])
        self.assertEqual(result["open_issue_count"], 17)

    def test_newly_unblockable_cases(self):
        issues = [
            issue(201, "All closed inline", ["blocked"], body="Blocked by: #10, #11"),
            issue(202, "Heading section all closed", ["blocked"], body="## Blocked by\n- #12\n- other/repo#20"),
            issue(203, "One open in fetched list", ["blocked"], body="Blocked by: #10, #204"),
            issue(204, "Still open issue", ["ready-for-agent"]),
            issue(205, "One unknown state", ["blocked"], body="Blocked by: #99"),
            issue(206, "Human gate on blocker line", ["blocked"], body="Blocked by: #10 and owner approval"),
            issue(207, "No issue ref", ["blocked"], body="Blocked by vendor outage"),
            issue(208, "Excluded deferred", ["blocked", "deferred"], body="Blocked by: #10"),
            issue(209, "Red gate ignored", ["blocked"], body="Blocked by red gate #10"),
            issue(210, "Self ref ignored", ["blocked"], body="Blocked by: #210"),
            issue(211, "Blocked with open PR", ["blocked"], body="Blocked by: #10"),
            issue(212, "Closed unmerged PR", ["blocked"], body="Blocked by: #88"),
        ]
        prs = [pr(77, body="Closes #211")]
        states = {
            ("acme/alpha", 10): "CLOSED",
            ("acme/alpha", 11): "CLOSED",
            ("acme/alpha", 12): "CLOSED",
            ("other/repo", 20): "CLOSED",
            ("acme/alpha", 88): "CLOSED_UNMERGED",
            ("acme/alpha", 99): None,
        }
        calls = []

        def fake_state(repo, num):
            calls.append((repo, num))
            return states.get((repo, num))

        result = cbf.analyze_repo("acme/alpha", issues, prs, [], fake_state)
        unblock = [(r["number"], r["blockers"]) for r in result["newly_unblockable"]]
        self.assertEqual(
            unblock,
            [
                (201, ["#10", "#11"]),
                (202, ["#12", "other/repo#20"]),
            ],
        )
        self.assertNotIn(("acme/alpha", 204), calls)

    def test_decode_json_pages_handles_concatenated_arrays_over_40(self):
        page1 = [issue(n, labels=["ready-for-agent"]) for n in range(1, 46)]
        page2 = [issue(n, labels=["ready-for-agent"]) for n in range(46, 91)]
        page3 = [issue(91, "Gap past 40", [])]
        raw = json.dumps(page1) + "\n" + json.dumps(page2) + "\n" + json.dumps(page3)
        decoded = cbf.decode_json_pages(raw, "issues")
        self.assertEqual(len(decoded), 91)
        self.assertEqual(decoded[-1]["number"], 91)

    def test_main_exits_zero_when_clean_and_one_when_gaps_exist(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = os.path.join(tmp, "config.json")
            with open(cfg, "w", encoding="utf-8") as fh:
                json.dump({"issue_scan": {"repos": ["acme/alpha"]}, "runs": [{"id": "run_1"}]}, fh)

            page1 = [issue(n, labels=["ready-for-agent"]) for n in range(1, 51)]
            page2_clean = [issue(n, labels=["ready-for-agent"]) for n in range(51, 61)]
            page2_gap = [issue(55, "Abandoned past 40", ["status:進行中"])]

            def make_runner(page2):
                def fake_run(cmd, **kwargs):
                    if cmd[:3] == ["gh", "api", "--paginate"]:
                        endpoint = cmd[3]
                        if "/issues?" in endpoint:
                            return completed_proc(json.dumps(page1) + json.dumps(page2))
                        if "/pulls?" in endpoint:
                            return completed_proc("[]")
                    if cmd[:4] == ["orca", "orchestration", "task-list", "--run"]:
                        return completed_proc(json.dumps({"result": {"tasks": []}}))
                    if cmd[:4] == ["orca", "orchestration", "worker-list", "--run"]:
                        return completed_proc(json.dumps({"result": {"workers": []}}))
                    raise AssertionError(f"unexpected command: {cmd}")

                return fake_run

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = cbf.main(["--config", cfg], run=make_runner(page2_clean))
            self.assertEqual(rc, 0, out.getvalue())
            self.assertIn("60 open issue(s)", out.getvalue())
            self.assertIn("STATUS: OK", out.getvalue())

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = cbf.main(["--config", cfg, "--json"], run=make_runner(page2_gap))
            self.assertEqual(rc, 1, out.getvalue())
            payload = json.loads(out.getvalue())
            self.assertEqual(payload["total_gaps"], 1)
            self.assertEqual(
                [r["number"] for r in payload["repos"][0]["stale_in_progress"]],
                [55],
            )

    def test_main_usage_worker_failure_and_gh_error_exit_two(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cbf.main(["--bogus"])
        self.assertEqual(rc, 2)
        self.assertIn("Usage: check-backlog-floor.py", err.getvalue())

        def failing_orca(cmd, **kwargs):
            return completed_proc("", stderr="orca down", returncode=1)

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cbf.main(["--repo", "acme/alpha"], run=failing_orca)
        self.assertEqual(rc, 2)
        self.assertIn("orca failed", err.getvalue())

        def failing_gh(cmd, **kwargs):
            if cmd[:3] == ["orca", "orchestration", "run-list"]:
                return completed_proc(json.dumps({"result": {"runs": []}}))
            return completed_proc("", stderr="boom", returncode=1)

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cbf.main(["--repo", "acme/alpha"], run=failing_gh)
        self.assertEqual(rc, 2)
        self.assertIn("gh failed", err.getvalue())


if __name__ == "__main__":
    unittest.main()
