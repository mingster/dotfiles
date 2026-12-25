"""Offline unit tests for script/check-ci-perf.py (#2760)."""
from __future__ import annotations

import datetime as dt
import importlib.util
import io
import json
import pathlib
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "check-ci-perf.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("check_ci_perf", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _ts(hours_ago: float, now: dt.datetime) -> str:
    return (now - dt.timedelta(hours=hours_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


def _make_run(
    run_id: int,
    *,
    now: dt.datetime,
    hours_ago: float = 1.0,
    event: str = "pull_request",
    status: str = "completed",
    conclusion: str = "success",
    shellcheck_s: float = 10.0,
    script_tests_s: float = 90.0,
    fallback: bool | None = False,
    timed_lines: list[str] | None = None,
    timed_tests: list[dict] | None = None,
    head_checks_s: float | None = None,
    repo: str = "mingster/dotfiles",
    sharded: bool = False,
    log: str = "",
) -> dict:
    completed = _ts(hours_ago, now)
    started = _ts(hours_ago + max(shellcheck_s, script_tests_s) / 3600.0, now)
    jobs: list[dict] = [
        {
            "name": "shellcheck",
            "status": "completed",
            "conclusion": "success",
            "duration_s": shellcheck_s,
        }
    ]
    if sharded:
        jobs.append({
            "name": "script-tests-shard (1)",
            "status": "completed",
            "conclusion": "success",
            "started_at": _ts(hours_ago + script_tests_s / 3600.0, now),
            "completed_at": completed,
        })
        jobs.append({
            "name": "script-tests-shard (2)",
            "status": "completed",
            "conclusion": "success",
            "started_at": _ts(hours_ago + script_tests_s / 3600.0, now),
            "completed_at": _ts(hours_ago + (script_tests_s * 0.4) / 3600.0, now),
        })
        jobs.append({
            "name": "script-tests",
            "status": "completed",
            "conclusion": "success",
            "duration_s": 3.0,
        })
    else:
        st_job: dict = {
            "name": "script-tests",
            "status": "completed",
            "conclusion": "success",
            "duration_s": script_tests_s,
        }
        if fallback is not None:
            st_job["fallback"] = fallback
        if timed_lines is not None:
            st_job["timed_lines"] = timed_lines
        if log:
            st_job["log"] = log
        jobs.append(st_job)

    if head_checks_s is not None:
        jobs.append({
            "name": "head-checks",
            "status": "completed",
            "conclusion": "success",
            "duration_s": head_checks_s,
        })

    run: dict = {
        "repo": repo,
        "id": run_id,
        "name": "Checks",
        "event": event,
        "status": status,
        "conclusion": conclusion,
        "created_at": started,
        "run_started_at": started,
        "updated_at": completed,
        "jobs": jobs,
    }
    if fallback is not None:
        run["fallback"] = fallback
    if timed_tests is not None:
        run["timed_tests"] = timed_tests
    return run


class TestCheckCiPerf(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = _load_module()
        cls.now = dt.datetime(2026, 12, 20, 12, 0, 0, tzinfo=dt.timezone.utc)

    def _write_snapshot(self, tmpdir: str, payload: object) -> str:
        path = pathlib.Path(tmpdir) / "snapshot.json"
        path.write_text(json.dumps(payload), encoding="utf-8")
        return str(path)

    def _healthy_runs(self) -> list[dict]:
        runs: list[dict] = []
        # 8 scoped PR runs + 4 full-suite runs (3 on push, 1 on PR -> 1/9 = 11.1% PR fallback).
        for idx in range(8):
            runs.append(_make_run(
                100 + idx,
                now=self.now,
                hours_ago=float(idx + 1),
                event="pull_request",
                shellcheck_s=10.0 + (idx % 3),
                script_tests_s=80.0 + idx * 5,
                fallback=False,
                head_checks_s=40.0,
                timed_lines=[
                    f"Timed script/tests/fast.test.sh: {12 + idx}s, exit 0",
                    "Timed script/tests/medium.test.sh: 45s, exit 0",
                ],
            ))
        runs.append(_make_run(
            200,
            now=self.now,
            hours_ago=20.0,
            event="pull_request",
            shellcheck_s=11.0,
            script_tests_s=240.0,
            fallback=True,
        ))
        for idx in range(3):
            runs.append(_make_run(
                300 + idx,
                now=self.now,
                hours_ago=30.0 + idx,
                event="push",
                shellcheck_s=12.0,
                script_tests_s=250.0 + idx * 10,
                fallback=True,
            ))
        return runs

    def _run_cli(self, args: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = self.mod.main(args)
        return rc, out.getvalue(), err.getvalue()

    def _slo_by_id(self, report: dict, slo_id: str) -> dict:
        for slo in report["slos"]:
            if slo["id"] == slo_id:
                return slo
        raise AssertionError(f"SLO {slo_id} not found")

    def test_clean_pass_json_and_text(self):
        snapshot = {"generated_at": _ts(0, self.now), "repos": ["mingster/dotfiles"], "runs": self._healthy_runs()}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, err = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 0, err)
            data = json.loads(out)
            self.assertTrue(data["ok"])
            self.assertEqual(data["status"], "PASS")
            self.assertEqual(data["findings"], [])
            self.assertEqual(data["warnings"], [])
            self.assertEqual(len(data["slos"]), 5)
            for slo in data["slos"]:
                self.assertEqual(slo["status"], "PASS", slo)
                self.assertFalse(slo["two_window_confirmed"])
            self.assertEqual(data["summary"]["runs_in_7d"], 12)
            self.assertEqual(data["summary"]["head_checks_duration_7d_median_s"], 40.0)
            self.assertIsNotNone(data["summary"]["checks_duration_7d_p95_s"])

            rc_txt, out_txt, _ = self._run_cli(["--check", "--snapshot", path])
            self.assertEqual(rc_txt, 0)
            self.assertIn("CI perf (2026-12-20T12:00:00Z): PASS", out_txt)
            self.assertNotIn("FINDING ci-perf:", out_txt)

    def test_shellcheck_p95_breach(self):
        runs = self._healthy_runs()
        for run in runs[:6]:
            run["jobs"][0]["duration_s"] = 24.0
        for run in runs[6:]:
            run["jobs"][0]["duration_s"] = 22.0
        snapshot = {"generated_at": _ts(0, self.now), "runs": runs}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, _ = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 1)
            data = json.loads(out)
            self.assertFalse(data["ok"])
            self.assertEqual(data["status"], "BREACH")
            slo = self._slo_by_id(data, "shellcheck_p95")
            self.assertEqual(slo["status"], "BREACH")
            self.assertTrue(slo["two_window_confirmed"])
            self.assertTrue(any(f["slo"] == "shellcheck_p95" and f["line"].startswith("FINDING ci-perf:") for f in data["findings"]))

    def test_scoped_script_tests_breach(self):
        runs = self._healthy_runs()
        for run in runs[:8]:
            run["jobs"][1]["duration_s"] = 210.0
        snapshot = {"generated_at": _ts(0, self.now), "runs": runs}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, _ = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 1)
            data = json.loads(out)
            slo = self._slo_by_id(data, "script_tests_scoped_p95")
            self.assertEqual(slo["status"], "BREACH")
            self.assertTrue(slo["two_window_confirmed"])

    def test_full_suite_script_tests_breach(self):
        runs = self._healthy_runs()
        for run in runs[8:]:
            run["jobs"][1]["duration_s"] = 360.0
        snapshot = {"generated_at": _ts(0, self.now), "runs": runs}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, _ = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 1)
            data = json.loads(out)
            slo = self._slo_by_id(data, "script_tests_full_suite_p95")
            self.assertEqual(slo["status"], "BREACH")
            self.assertTrue(slo["two_window_confirmed"])

    def test_pr_fallback_rate_breach(self):
        runs = [
            _make_run(i, now=self.now, hours_ago=float(i + 1), event="pull_request", fallback=(i % 2 == 0), script_tests_s=100.0)
            for i in range(10)
        ]
        snapshot = {"generated_at": _ts(0, self.now), "runs": runs}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, _ = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 1)
            data = json.loads(out)
            slo = self._slo_by_id(data, "pr_full_suite_fallback_rate")
            self.assertEqual(slo["status"], "BREACH")
            self.assertEqual(slo["metrics"]["fallback_7d"], 5)
            self.assertEqual(slo["metrics"]["sample_7d"], 10)
            self.assertEqual(slo["metrics"]["rate_7d"], 0.5)

    def test_single_test_file_outlier_breach_from_timed_lines(self):
        runs = [
            _make_run(
                i,
                now=self.now,
                hours_ago=float(i + 1),
                timed_lines=[
                    "Timed script/tests/ok.test.sh: 10.5s, exit 0",
                    f"Timed script/tests/slow.test.sh: {105 + i}s, exit 0",
                ],
            )
            for i in range(5)
        ]
        snapshot = {"generated_at": _ts(0, self.now), "runs": runs}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, _ = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 1)
            data = json.loads(out)
            slo = self._slo_by_id(data, "single_test_file_outlier")
            self.assertEqual(slo["status"], "BREACH")
            self.assertEqual(slo["metrics"]["confirmed_outliers"], 1)
            self.assertEqual(slo["breaches"][0]["test"], "script/tests/slow.test.sh")

    def test_two_window_suppresses_single_spike_flake(self):
        # Single shellcheck spike (45s) in recent 5, healthy 7d median (11s) -> WARN, exit 0.
        runs = [
            _make_run(
                i,
                now=self.now,
                hours_ago=float(i + 1),
                shellcheck_s=45.0 if i == 0 else 11.0,
                script_tests_s=400.0 if i == 0 else 90.0,
                fallback=False,
                timed_lines=[f"Timed script/tests/flaky.test.sh: {130 if i == 0 else 20}s, exit 0"],
            )
            for i in range(7)
        ]
        # Recent 2 PR fallbacks out of 10 total (7d rate 20% <= 25%, recent 5 rate 40% > 25%) -> WARN.
        for i in range(3):
            runs.append(_make_run(50 + i, now=self.now, hours_ago=float(10 + i), shellcheck_s=10.0, script_tests_s=80.0, fallback=False))
        # Keep runs[0] scoped so script_tests_scoped_p95 exercises the 400s single-spike suppression.
        runs[1]["fallback"] = True
        runs[2]["fallback"] = True
        snapshot = {"generated_at": _ts(0, self.now), "runs": runs}
        with tempfile.TemporaryDirectory() as tmp:
            path = self._write_snapshot(tmp, snapshot)
            rc, out, _ = self._run_cli(["--check", "--json", "--snapshot", path])
            self.assertEqual(rc, 0)
            data = json.loads(out)
            self.assertTrue(data["ok"])
            self.assertEqual(data["status"], "WARN")
            self.assertEqual(data["findings"], [])
            self.assertEqual(self._slo_by_id(data, "shellcheck_p95")["status"], "WARN")
            self.assertEqual(self._slo_by_id(data, "script_tests_scoped_p95")["status"], "WARN")
            self.assertEqual(self._slo_by_id(data, "pr_full_suite_fallback_rate")["status"], "WARN")
            self.assertEqual(self._slo_by_id(data, "single_test_file_outlier")["status"], "WARN")

    def test_two_window_suppresses_recovered_old_week(self):
        # Old 6 runs were slow (25s), latest 5 runs recovered (10s) -> 7d median > 15, recent p95 <= 15 -> WARN.
        runs = [
            _make_run(i, now=self.now, hours_ago=float(i + 1), shellcheck_s=10.0 if i < 5 else 25.0)
            for i in range(11)
        ]
        report = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": runs})
        self.assertTrue(report["ok"])
        slo = self._slo_by_id(report, "shellcheck_p95")
        self.assertEqual(slo["status"], "WARN")
        self.assertIn("recovered", slo["reason"])

    def test_single_occurrence_outlier_is_warn_not_breach(self):
        runs = [
            _make_run(1, now=self.now, hours_ago=1.0, timed_tests=[{"test": "script/tests/once.test.sh", "duration_s": 120.0}]),
            _make_run(2, now=self.now, hours_ago=2.0),
            _make_run(3, now=self.now, hours_ago=3.0),
        ]
        report = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": runs})
        self.assertTrue(report["ok"])
        slo = self._slo_by_id(report, "single_test_file_outlier")
        self.assertEqual(slo["status"], "WARN")
        self.assertEqual(slo["metrics"]["confirmed_outliers"], 0)
        self.assertEqual(slo["metrics"]["suppressed_spikes"], 1)

    def test_insufficient_samples(self):
        # Empty runs -> all 5 INSUFFICIENT_SAMPLE, exit 0.
        report = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": []})
        self.assertTrue(report["ok"])
        for slo in report["slos"]:
            self.assertEqual(slo["status"], "INSUFFICIENT_SAMPLE")

        # Only 4 PR runs, all fallback -> fallback rate INSUFFICIENT_SAMPLE (< 5).
        runs = [
            _make_run(i, now=self.now, hours_ago=float(i + 1), event="pull_request", fallback=True, script_tests_s=100.0)
            for i in range(4)
        ]
        report2 = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": runs})
        self.assertTrue(report2["ok"])
        self.assertEqual(self._slo_by_id(report2, "pr_full_suite_fallback_rate")["status"], "INSUFFICIENT_SAMPLE")
        self.assertEqual(self._slo_by_id(report2, "single_test_file_outlier")["status"], "INSUFFICIENT_SAMPLE")

    def test_sharded_layout_and_ignored_runs(self):
        runs = [
            _make_run(i, now=self.now, hours_ago=float(i + 1), sharded=True, script_tests_s=220.0, fallback=False)
            for i in range(4)
        ]
        # Cancelled run with fake 1s duration must be ignored.
        runs.append(_make_run(99, now=self.now, hours_ago=0.5, conclusion="cancelled", shellcheck_s=1.0, script_tests_s=1.0))
        # Run older than 7 days must be excluded from 7d window.
        runs.append(_make_run(100, now=self.now, hours_ago=24 * 10, shellcheck_s=99.0, script_tests_s=999.0))
        report = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": runs})
        self.assertEqual(report["summary"]["runs_completed"], 5)
        self.assertEqual(report["summary"]["runs_in_7d"], 4)
        slo = self._slo_by_id(report, "script_tests_scoped_p95")
        self.assertEqual(slo["status"], "BREACH")
        self.assertEqual(slo["metrics"]["sample_7d"], 4)
        self.assertAlmostEqual(slo["metrics"]["median_7d"], 220.0, places=1)

    def test_fallback_detection_from_log_text_and_timed_dedup(self):
        run = _make_run(
            1,
            now=self.now,
            hours_ago=1.0,
            fallback=None,
            log="Fallback: script/foo.py -> full suite\nTimed script/tests/a.test.sh: 12.5s, exit 0\n",
            timed_tests=[{"test": "script/tests/a.test.sh", "duration_s": 12.5, "exit_code": 0}],
        )
        run2 = _make_run(
            2,
            now=self.now,
            hours_ago=2.0,
            fallback=None,
            log="Selected: script/tests/b.test.sh\nScript tests: 1\n",
        )
        run3 = _make_run(
            3,
            now=self.now,
            hours_ago=3.0,
            fallback=None,
            log=(
                "2026-12-20T11:04:19.8896936Z \x1b[33mFallback: .agents/head-checks.conf -> full suite\x1b[0m\n"
                "2026-12-20T11:07:14.9372701Z Timed script/tests/worker-startup-route-2.test.sh: 158s, exit 0\n"
            ),
        )
        report = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": [run, run2, run3]})
        self.assertEqual(self._slo_by_id(report, "pr_full_suite_fallback_rate")["metrics"]["sample_7d"], 3)
        self.assertEqual(self._slo_by_id(report, "pr_full_suite_fallback_rate")["metrics"]["fallback_7d"], 2)
        # Dedup ensures run 1's single test is counted once, plus run 3's timestamped ANSI line.
        self.assertEqual(self._slo_by_id(report, "single_test_file_outlier")["metrics"]["observations_7d"], 2)

    def test_discover_repos_from_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Create a real local git checkout with a GitHub origin remote.
            repo_dir = pathlib.Path(tmp) / "my-checkout"
            repo_dir.mkdir()
            subprocess.run(["git", "-C", str(repo_dir), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(repo_dir), "remote", "add", "origin", "git@github.com:org/from-origin.git"],
                check=True,
            )

            # Top-level dict + git URL + local checkout path.
            cfg = pathlib.Path(tmp) / "cfg.json"
            cfg.write_text(json.dumps({
                "repo_roots": [
                    str(repo_dir),
                    "git@github.com:org/tool.git",
                    {"mingster/dotfiles": "/tmp/dotfiles"},
                ]
            }), encoding="utf-8")
            self.assertEqual(
                self.mod.discover_repos_from_config(str(cfg)),
                ["org/from-origin", "org/tool", "mingster/dotfiles"],
            )

            # Nested fleet-watch config (matching script/fleet-watch.config.example.json).
            nested = pathlib.Path(tmp) / "nested.json"
            nested.write_text(json.dumps({
                "issue_scan": {
                    "repo_roots": {"owner/app": str(repo_dir)},
                    "repos": ["owner/extra"],
                },
                "babysit": {
                    "repo_roots": [str(repo_dir)],
                },
                "pr_watch": {
                    "repos": ["owner/pr-only"],
                },
            }), encoding="utf-8")
            self.assertEqual(
                self.mod.discover_repos_from_config(str(nested)),
                ["owner/app", "org/from-origin", "owner/extra", "owner/pr-only"],
            )

            # Empty --config must exit 2 instead of silently falling back to mingster/dotfiles.
            empty_cfg = pathlib.Path(tmp) / "empty.json"
            empty_cfg.write_text(json.dumps({"repo_roots": []}), encoding="utf-8")
            rc, _, err = self._run_cli(["--check", "--config", str(empty_cfg)])
            self.assertEqual(rc, 2)
            self.assertIn("no repositories discovered from config", err)

    def test_job_log_expired_returns_none_and_errors_exit_2(self):
        def make_fake_gh(log_responses):
            idx = {"n": 0}

            def fake_run(args, **_kwargs):
                ep = args[2]
                if ep == "repos/org/repo/actions/workflows/checks.yml/runs?per_page=50":
                    return subprocess.CompletedProcess(args, 0, stdout=json.dumps({
                        "workflow_runs": [{
                            "id": 91,
                            "name": "Checks",
                            "event": "pull_request",
                            "status": "completed",
                            "conclusion": "success",
                            "created_at": _ts(1, self.now),
                            "run_started_at": _ts(1, self.now),
                            "updated_at": _ts(0.9, self.now),
                        }]
                    }), stderr="")
                if ep == "repos/org/repo/actions/runs/91/jobs?per_page=100":
                    return subprocess.CompletedProcess(args, 0, stdout=json.dumps({
                        "jobs": [{
                            "id": 601,
                            "name": "script-tests",
                            "status": "completed",
                            "conclusion": "success",
                            "started_at": _ts(1, self.now),
                            "completed_at": _ts(0.9, self.now),
                        }]
                    }), stderr="")
                if ep == "repos/org/repo/actions/jobs/601/logs":
                    resp = log_responses[idx["n"]]
                    idx["n"] += 1
                    return resp
                raise AssertionError(f"unexpected endpoint: {ep}")

            return fake_run

        # Genuine expired log errors (404 / 410) are skipped without failing.
        for err_msg in ("gh: Not Found (HTTP 404)", "gh: Gone (HTTP 410)"):
            with self.subTest(expired=err_msg):
                fake = make_fake_gh([subprocess.CompletedProcess(["gh"], 1, stdout="", stderr=err_msg)])
                with mock.patch.object(self.mod.subprocess, "run", side_effect=fake):
                    rc, _, err = self._run_cli(["--check", "--repo", "org/repo"])
                self.assertEqual(rc, 0, err)

        # Non-expired API / auth / server / network failures must exit 2 with clear stderr.
        for err_msg in (
            "gh: Bad credentials (HTTP 401)",
            "gh: API rate limit exceeded (HTTP 403)",
            "gh: Internal Server Error (HTTP 500)",
            "gh: Bad Gateway (HTTP 502)",
            "gh: Service Unavailable (HTTP 503)",
            "dial tcp: lookup api.github.com: no such host",
        ):
            with self.subTest(fatal=err_msg):
                fake = make_fake_gh([subprocess.CompletedProcess(["gh"], 1, stdout="", stderr=err_msg)])
                with mock.patch.object(self.mod.subprocess, "run", side_effect=fake):
                    rc, _, err = self._run_cli(["--check", "--repo", "org/repo"])
                self.assertEqual(rc, 2)
                self.assertIn("check-ci-perf:", err)
                self.assertIn(err_msg, err)

        # Non-expired failure on retry without --allow-escape-sequences must also exit 2.
        fake_retry = make_fake_gh([
            subprocess.CompletedProcess(["gh"], 1, stdout="", stderr="unknown flag: --allow-escape-sequences"),
            subprocess.CompletedProcess(["gh"], 1, stdout="", stderr="gh: Forbidden (HTTP 403)"),
        ])
        with mock.patch.object(self.mod.subprocess, "run", side_effect=fake_retry):
            rc, _, err = self._run_cli(["--check", "--repo", "org/repo"])
        self.assertEqual(rc, 2)
        self.assertIn("HTTP 403", err)

    def test_hardened_edge_cases(self):
        # Malformed non-list jobs field -> exit 2 with clear stderr.
        with tempfile.TemporaryDirectory() as tmp:
            bad = self._write_snapshot(tmp, {"generated_at": _ts(0, self.now), "runs": [{"id": 1, "status": "completed", "conclusion": "success", "updated_at": _ts(1, self.now), "jobs": 123}]})
            rc, _, err = self._run_cli(["--snapshot", bad])
            self.assertEqual(rc, 2)
            self.assertIn("non-list 'jobs' field", err)

            # NaN threshold -> exit 2.
            good = self._write_snapshot(tmp, {"runs": []})
            rc, _, err = self._run_cli(["--snapshot", good, "--shellcheck-p95", "nan"])
            self.assertEqual(rc, 2)
            self.assertIn("finite number", err)

        # Recovered-week test outlier -> WARN (matching duration and fallback SLOs).
        runs = [
            _make_run(i, now=self.now, hours_ago=float(i + 1), timed_lines=[f"Timed script/tests/rec.test.sh: {30 if i < 5 else 120}s, exit 0"])
            for i in range(11)
        ]
        report = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": runs})
        self.assertTrue(report["ok"])
        self.assertEqual(self._slo_by_id(report, "single_test_file_outlier")["status"], "WARN")

        # Skipped script-tests job inside a completed run must not pollute samples.
        skipped_run = _make_run(1, now=self.now, hours_ago=1.0, script_tests_s=5.0, fallback=False)
        skipped_run["jobs"][1]["conclusion"] = "skipped"
        skipped_run["jobs"][1]["timed_lines"] = ["Timed script/tests/skip.test.sh: 200s, exit 0"]
        report2 = self.mod.evaluate_snapshot({"generated_at": _ts(0, self.now), "runs": [skipped_run]})
        self.assertEqual(self._slo_by_id(report2, "script_tests_scoped_p95")["metrics"]["sample_7d"], 0)
        self.assertEqual(self._slo_by_id(report2, "single_test_file_outlier")["metrics"]["observations_7d"], 0)

    def test_collect_snapshot_with_mock_gh_and_fallback_endpoint(self):
        calls: list[list[str]] = []

        def fake_run(args, **_kwargs):
            calls.append(args)
            ep = args[2]
            if ep == "repos/org/repo/actions/workflows/checks.yml/runs?per_page=5":
                return subprocess.CompletedProcess(args, 1, stdout="", stderr="gh: Not Found (HTTP 404)")
            if ep == "repos/org/repo/actions/runs?per_page=5":
                return subprocess.CompletedProcess(args, 0, stdout=json.dumps({
                    "workflow_runs": [
                        {
                            "id": 77,
                            "name": "Checks",
                            "event": "pull_request",
                            "status": "completed",
                            "conclusion": "success",
                            "created_at": _ts(2, self.now),
                            "run_started_at": _ts(2, self.now),
                            "updated_at": _ts(1.9, self.now),
                        },
                        {
                            "id": 78,
                            "name": "Checks",
                            "event": "pull_request",
                            "status": "completed",
                            "conclusion": "cancelled",
                        },
                    ]
                }), stderr="")
            if ep == "repos/org/repo/actions/runs/77/jobs?per_page=100":
                return subprocess.CompletedProcess(args, 0, stdout=json.dumps({
                    "jobs": [
                        {
                            "id": 501,
                            "name": "shellcheck",
                            "status": "completed",
                            "conclusion": "success",
                            "started_at": "2026-12-20T10:00:00Z",
                            "completed_at": "2026-12-20T10:00:11Z",
                        },
                        {
                            "id": 502,
                            "name": "script-tests",
                            "status": "completed",
                            "conclusion": "success",
                            "started_at": "2026-12-20T10:00:00Z",
                            "completed_at": "2026-12-20T10:01:20Z",
                        },
                    ]
                }), stderr="")
            if ep == "repos/org/repo/actions/jobs/502/logs":
                return subprocess.CompletedProcess(
                    args,
                    0,
                    stdout="Fallback: script/x.py -> full suite\nTimed script/tests/x.test.sh: 33s, exit 0\n",
                    stderr="",
                )
            raise AssertionError(f"unexpected endpoint: {ep}")

        snap = self.mod.collect_snapshot(["org/repo"], limit=5, now=self.now, run=fake_run)
        self.assertEqual(snap["repos"], ["org/repo"])
        self.assertEqual(len(snap["runs"]), 2)
        run77 = snap["runs"][0]
        self.assertTrue(run77["fallback"])
        self.assertEqual(run77["timed_tests"][0]["test"], "script/tests/x.test.sh")
        self.assertEqual(run77["jobs"][0]["duration_s"], 11.0)
        self.assertEqual(run77["jobs"][1]["duration_s"], 80.0)
        # Cancelled run 78 should not fetch jobs.
        self.assertFalse(any("runs/78/jobs" in c[2] for c in calls))

    def _full_suite_slo_for_partial_rerun(self, rerun_shard_s: int, run_attempt: int = 2) -> dict:
        """Collect 4 full runs where shard 2 started 60s after the 240s shard 1 ended, and return the full-suite SLO."""
        def fake_run(args, **_kwargs):
            endpoint = args[2]
            if "/workflows/" in endpoint:
                body = json.dumps({"workflow_runs": [
                    {"id": i, "event": "push", "status": "completed", "conclusion": "success",
                     "run_attempt": run_attempt, "updated_at": _ts(i, self.now)}
                    for i in range(1, 5)
                ]})
            elif endpoint.endswith("/logs"):
                body = "Fallback: script/x changed -> full suite\n"
            else:
                run_id = int(endpoint.split("/runs/")[1].split("/")[0])
                began = self.now - dt.timedelta(hours=run_id + 1)

                def shard(number: int, start_s: int, end_s: int) -> dict:
                    return {
                        "id": run_id * 10 + number,
                        "name": f"script-tests-shard ({number})",
                        "status": "completed",
                        "conclusion": "success",
                        "started_at": (began + dt.timedelta(seconds=start_s)).isoformat(),
                        "completed_at": (began + dt.timedelta(seconds=end_s)).isoformat(),
                    }

                body = json.dumps({"jobs": [shard(1, 0, 240), shard(2, 300, 300 + rerun_shard_s)]})
            return subprocess.CompletedProcess(args, 0, stdout=body, stderr="")

        snapshot = self.mod.collect_snapshot(["mingster/dotfiles"], now=self.now, run=fake_run)
        return self._slo_by_id(self.mod.evaluate_snapshot(snapshot, now=self.now), "script_tests_full_suite_p95")

    def test_partial_rerun_does_not_count_idle_time_between_attempts(self):
        slo = self._full_suite_slo_for_partial_rerun(rerun_shard_s=235)
        self.assertEqual(slo["status"], "PASS", slo["reason"])
        self.assertEqual(slo["metrics"]["median_7d"], 240.0)

    def test_partial_rerun_with_a_slow_shard_still_breaches(self):
        slo = self._full_suite_slo_for_partial_rerun(rerun_shard_s=400)
        self.assertEqual(slo["status"], "BREACH", slo["reason"])
        self.assertEqual(slo["metrics"]["median_7d"], 400.0)

    def test_first_attempt_still_counts_the_wait_between_shards(self):
        slo = self._full_suite_slo_for_partial_rerun(rerun_shard_s=235, run_attempt=1)
        self.assertEqual(slo["status"], "BREACH", slo["reason"])
        self.assertEqual(slo["metrics"]["median_7d"], 535.0)

    def _recorded_gh(self, fail: str = ""):
        """Fake gh for two repos of 12 runs. Later calls answer sooner, so completion order differs from call order."""
        lock = threading.Lock()
        seen = {"calls": [], "live": 0, "peak": 0}

        def answer(args, ep):
            if fail and fail in ep:
                return subprocess.CompletedProcess(args, 1, stdout="", stderr="gh: server error (HTTP 502)")
            repo = "/".join(ep.split("/")[1:3])
            base = 100 if repo == "org/a" else 200
            if "/workflows/" in ep:
                runs = [{"id": base + i, "event": "pull_request", "status": "completed", "conclusion": "success",
                         "created_at": _ts(1 + i, self.now), "run_started_at": _ts(1 + i, self.now),
                         "updated_at": _ts(0.9 + i, self.now)} for i in range(12)]
                return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"workflow_runs": runs}), stderr="")
            if ep.endswith("/logs"):
                job_id = int(ep.split("/")[-2])
                line = f"Timed script/tests/t{job_id}.test.sh: {job_id % 90 + 80}s, exit 0\n"
                return subprocess.CompletedProcess(args, 0, stdout=line, stderr="")
            run_id = int(ep.split("/")[-2])
            names = ["shellcheck"] if run_id % 3 == 0 else ["shellcheck", "script-tests"]
            jobs = [{"id": run_id * 10 + i, "name": name, "status": "completed", "conclusion": "success",
                     "started_at": _ts(1, self.now), "completed_at": _ts(0.99, self.now)} for i, name in enumerate(names)]
            return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"jobs": jobs}), stderr="")

        def fake_run(args, **_kwargs):
            ep = next(a for a in args if a.startswith("repos/"))
            with lock:
                seen["calls"].append(ep)
                order = len(seen["calls"])
                seen["live"] += 1
                seen["peak"] = max(seen["peak"], seen["live"])
            time.sleep(0.002 * (9 - order % 9))
            with lock:
                seen["live"] -= 1
            return answer(args, ep)

        return fake_run, seen

    def _collect(self, workers: int):
        fake_run, seen = self._recorded_gh()
        with mock.patch.object(self.mod, "FETCH_WORKERS", workers):
            snap = self.mod.collect_snapshot(["org/a", "org/b"], log_limit=3, now=self.now, run=fake_run)
        return snap, seen

    def test_parallel_fetch_matches_serial_and_stays_within_eight_calls(self):
        self.assertEqual(self.mod.FETCH_WORKERS, 8)
        serial, serial_seen = self._collect(1)
        parallel, seen = self._collect(8)
        self.assertEqual(serial_seen["peak"], 1)
        self.assertEqual(json.dumps(parallel), json.dumps(serial))
        self.assertEqual(self.mod.evaluate_snapshot(parallel), self.mod.evaluate_snapshot(serial))
        self.assertEqual(sorted(seen["calls"]), sorted(serial_seen["calls"]))
        self.assertGreater(seen["peak"], 1)
        self.assertLessEqual(seen["peak"], 8)
        self.assertEqual([r["id"] for r in parallel["runs"]], [*range(100, 112), *range(200, 212)])
        # log_limit counts runs that have a test job, newest first, for each repo on its own.
        with_logs = [r["id"] for r in parallel["runs"] if r.get("timed_tests")]
        self.assertEqual(with_logs, [100, 101, 103, 200, 202, 203])

    def test_failed_parallel_fetch_exits_2_and_names_the_endpoint(self):
        fake_run, _ = self._recorded_gh(fail="runs/205/jobs")
        with mock.patch.object(self.mod.subprocess, "run", fake_run):
            code, out, err = self._run_cli(["--check", "--json", "--repo", "org/a", "--repo", "org/b"])
        self.assertEqual((code, out), (2, ""))
        self.assertIn("runs/205/jobs", err)
        self.assertIn("HTTP 502", err)

    def test_error_exit_2_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Missing file.
            rc, _, err = self._run_cli(["--snapshot", f"{tmp}/missing.json"])
            self.assertEqual(rc, 2)
            self.assertIn("check-ci-perf:", err)

            # Invalid JSON.
            bad = pathlib.Path(tmp) / "bad.json"
            bad.write_text("{not json", encoding="utf-8")
            rc, _, err = self._run_cli(["--snapshot", str(bad)])
            self.assertEqual(rc, 2)
            self.assertIn("invalid JSON", err)

            # Non-object JSON.
            arr = pathlib.Path(tmp) / "arr.json"
            arr.write_text("[]", encoding="utf-8")
            rc, _, err = self._run_cli(["--snapshot", str(arr)])
            self.assertEqual(rc, 2)
            self.assertIn("expected JSON object", err)

            # Missing runs list.
            noruns = pathlib.Path(tmp) / "noruns.json"
            noruns.write_text("{}", encoding="utf-8")
            rc, _, err = self._run_cli(["--snapshot", str(noruns)])
            self.assertEqual(rc, 2)
            self.assertIn("missing 'runs' list", err)

            # Invalid --now.
            good = self._write_snapshot(tmp, {"runs": []})
            rc, _, err = self._run_cli(["--snapshot", good, "--now", "not-a-date"])
            self.assertEqual(rc, 2)
            self.assertIn("invalid --now", err)

            # Invalid numeric flags.
            rc, _, err = self._run_cli(["--snapshot", good, "--limit", "0"])
            self.assertEqual(rc, 2)
            self.assertIn("--limit", err)
            rc, _, err = self._run_cli(["--snapshot", good, "--fallback-rate-max", "1.5"])
            self.assertEqual(rc, 2)
            self.assertIn("--fallback-rate-max", err)

        # gh failure / timeout / invalid JSON / missing binary -> exit 2.
        for side_effect, label in [
            (FileNotFoundError("gh"), "not found"),
            (subprocess.TimeoutExpired(["gh"], 30), "timed out"),
            (subprocess.CompletedProcess(["gh"], 1, stdout="", stderr="boom"), "failed"),
            (subprocess.CompletedProcess(["gh"], 0, stdout="not-json", stderr=""), "invalid JSON"),
            (subprocess.CompletedProcess(["gh"], 0, stdout='{"other": 1}', stderr=""), "workflow_runs"),
        ]:
            with self.subTest(label=label):
                with mock.patch.object(self.mod.subprocess, "run", side_effect=side_effect if isinstance(side_effect, Exception) else None, return_value=None if isinstance(side_effect, Exception) else side_effect):
                    rc, _, err = self._run_cli(["--check", "--repo", "mingster/dotfiles"])
                    self.assertEqual(rc, 2)
                    self.assertIn("check-ci-perf:", err)
                    self.assertIn(label, err)


if __name__ == "__main__":
    unittest.main()
