"""Unit tests for script/check-pipeline-sla.py (#2751)."""
from __future__ import annotations

import datetime as dt
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "check-pipeline-sla.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("check_pipeline_sla", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _ts(minutes_ago: float, now: dt.datetime) -> str:
    return (now - dt.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


def _pr(
    number: int,
    *,
    head: str = "a" * 40,
    labels: list[str] | None = None,
    body: str = "Closes #1\nBuilder: agent=claude model=claude-opus-5-5-high\n",
    created_at: str = "2026-12-20T09:00:00Z",
    updated_at: str = "2026-12-20T09:50:00Z",
    merged_at: str | None = None,
    state: str = "OPEN",
    is_draft: bool = False,
    comments: list[dict] | None = None,
    repo: str = "owner/app",
) -> dict:
    return {
        "repo": repo,
        "number": number,
        "title": f"PR #{number}",
        "state": state,
        "isDraft": is_draft,
        "headRefOid": head,
        "labels": [{"name": name} for name in (labels or [])],
        "body": body,
        "createdAt": created_at,
        "updatedAt": updated_at,
        "mergedAt": merged_at,
        "comments": comments or [],
    }


def _comment(body: str, created_at: str, *, edited: bool = False, minimized: bool = False) -> dict:
    return {
        "body": body,
        "createdAt": created_at,
        "includesCreatedEdit": edited,
        "isMinimized": minimized,
    }


class TestPipelineSla(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = _load_module()
        cls.now = dt.datetime(2026, 12, 20, 10, 0, 0, tzinfo=dt.timezone.utc)

    def _healthy_snapshot(self) -> dict:
        head = "1" * 40
        pr = _pr(
            10,
            head=head,
            labels=["size:S"],
            created_at=_ts(20, self.now),
            updated_at=_ts(5, self.now),
            comments=[
                _comment(f"Checks: PASS head={head}", _ts(10, self.now)),
                _comment(f"Review: PASS head={head} model=grok-4.7", _ts(5, self.now)),
            ],
        )
        return {
            "repos": ["owner/app"],
            "open_prs": [pr],
            "merged_prs": [
                _pr(
                    9,
                    head="2" * 40,
                    labels=["size:M"],
                    state="MERGED",
                    created_at=_ts(120, self.now),
                    updated_at=_ts(90, self.now),
                    merged_at=_ts(90, self.now),
                    comments=[
                        _comment("Checks: PASS head=" + "2" * 40, _ts(100, self.now)),
                        _comment("Review: PASS head=" + "2" * 40 + " model=grok-4.7", _ts(94, self.now)),
                    ],
                )
            ],
            "parked_rework": [],
            "backlog": {
                "supply": 14,
                "floor": 12,
                "merged_tickets": ["owner/app: docs/intent/foo/tickets.md"],
            },
        }

    def test_repo_roots_discovery_dict_list_and_string(self):
        with tempfile.TemporaryDirectory() as td:
            repo_a = pathlib.Path(td) / "a"
            repo_a.mkdir()
            subprocess.run(["git", "-C", str(repo_a), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(repo_a), "remote", "add", "origin", "git@github.com:owner/from-origin.git"],
                check=True,
            )
            cfg = {
                "repo_roots": [str(repo_a)],
                "issue_scan": {"repo_roots": {"owner/scan": "/tmp/scan"}},
                "babysit": {"repo_roots": str(repo_a)},
            }
            repos, mapping = self.mod.discover_repos(cfg)
            self.assertIn("owner/from-origin", repos)
            self.assertIn("owner/scan", repos)
            self.assertEqual(mapping["owner/scan"], "/tmp/scan")

    def test_all_slos_pass_when_healthy(self):
        report = self.mod.evaluate_slos(self._healthy_snapshot(), now=self.now)
        self.assertTrue(report["ok"])
        self.assertEqual(len(report["slos"]), 7)
        for slo in report["slos"]:
            self.assertEqual(slo["status"], "PASS", slo)

    def test_cycle_time_breaches_size_s_and_size_m(self):
        snap = self._healthy_snapshot()
        snap["open_prs"] = [
            _pr(
                11,
                labels=["size:S"],
                created_at=_ts(40, self.now),
                updated_at=_ts(26, self.now),
            ),
            _pr(
                12,
                labels=["size:M"],
                created_at=_ts(60, self.now),
                updated_at=_ts(46, self.now),
            ),
            # Draft should be ignored even when old.
            _pr(
                13,
                labels=["size:S"],
                is_draft=True,
                created_at=_ts(99, self.now),
                updated_at=_ts(99, self.now),
            ),
        ]
        report = self.mod.evaluate_slos(snap, now=self.now)
        self.assertFalse(report["ok"])
        cycle = {s["id"]: s for s in report["slos"]}["pr_cycle_time"]
        self.assertEqual(cycle["status"], "BREACH")
        numbers = {item["pr"] for item in cycle["breaches"]}
        self.assertEqual(numbers, {11, 12})

    def test_cycle_time_uses_latest_receipt_as_progress(self):
        snap = self._healthy_snapshot()
        head = "3" * 40
        snap["open_prs"] = [
            _pr(
                14,
                head=head,
                labels=["size:S"],
                created_at=_ts(40, self.now),
                updated_at=_ts(40, self.now),
                comments=[_comment(f"Checks: PASS head={head}", _ts(10, self.now))],
            )
        ]
        report = self.mod.evaluate_slos(snap, now=self.now)
        cycle = {s["id"]: s for s in report["slos"]}["pr_cycle_time"]
        self.assertEqual(cycle["status"], "PASS")

    def _cycle_numbers(self, prs: list[dict]) -> set[int]:
        report = self.mod.evaluate_slos({**self._healthy_snapshot(), "open_prs": prs}, now=self.now)
        cycle = {s["id"]: s for s in report["slos"]}["pr_cycle_time"]
        self.assertEqual(cycle["status"], "BREACH" if cycle["breaches"] else "PASS")
        return {item["pr"] for item in cycle["breaches"]}

    def _idle_pr(self, number: int, receipts: list[str], *, labels: tuple[str, ...] = (), edited: bool = False) -> dict:
        """A size:S PR idle for 100 minutes, with one comment per receipt line, oldest first."""
        comments = [
            _comment(line, _ts(130 - i, self.now), edited=edited) for i, line in enumerate(receipts)
        ]
        return _pr(
            number, head="a" * 40, labels=["size:S", *labels], comments=comments,
            created_at=_ts(140, self.now), updated_at=_ts(100, self.now),
        )

    def test_cycle_time_skips_prs_waiting_only_on_owner_merge(self):
        head = "a" * 40
        checks = f"Checks: PASS head={head} main={'b' * 40}"
        review = f"Review: PASS head={head} model=grok-4.7 patch=abc"
        self.assertEqual(self._cycle_numbers([
            self._idle_pr(50, [checks, review, f"Verdict: PASS head={head} verifier=ctx_1"]),
            self._idle_pr(51, [checks, review, f"Verdict: PASS+NOTES head={head} verifier=ctx_1"]),
            self._idle_pr(52, [], labels=("owner",)),
        ]), set())

    def test_cycle_time_still_flags_prs_not_fully_verified(self):
        head, old = "a" * 40, "c" * 40
        checks = f"Checks: PASS head={head}"
        review = f"Review: PASS head={head} model=grok-4.7"
        verdict = f"Verdict: PASS head={head} verifier=ctx_1"
        stuck = {
            60: [],
            61: [review, verdict],
            62: [checks, verdict],
            63: [checks, review],
            64: [line.replace(head, old) for line in (checks, review, verdict)],
            65: [checks, review, verdict, f"Verdict: FAIL head={head} verifier=ctx_2"],
            66: [checks, review, verdict, f"Checks: FAIL head={head}"],
            67: [checks, f"Review: PASS head={head} model=none", verdict],
            68: [checks, review, f"{verdict} role=secops-finops"],
        }
        prs = [self._idle_pr(number, receipts) for number, receipts in stuck.items()]
        prs.append(self._idle_pr(69, [checks, review, verdict], edited=True))
        prs.append(self._idle_pr(70, [f"Review: FAIL head={head} model=grok-4.7"], labels=("owner",)))
        self.assertEqual(self._cycle_numbers(prs), {*stuck, 69, 70})

    def test_cold_review_duration_breach_waiting_and_completed(self):
        snap = self._healthy_snapshot()
        head_a = "4" * 40
        head_b = "5" * 40
        snap["open_prs"] = [
            _pr(
                20,
                head=head_a,
                labels=["size:S"],
                updated_at=_ts(5, self.now),
                comments=[_comment(f"Checks: PASS head={head_a}", _ts(15, self.now))],
            ),
            _pr(
                21,
                head=head_b,
                labels=["size:S"],
                updated_at=_ts(5, self.now),
                comments=[
                    _comment(f"Checks: PASS head={head_b}", _ts(25, self.now)),
                    _comment(f"Review: PASS head={head_b} model=grok-4.7", _ts(10, self.now)),
                ],
            ),
        ]
        report = self.mod.evaluate_slos(snap, now=self.now, review_sla_minutes=10)
        cold = {s["id"]: s for s in report["slos"]}["cold_review"]
        self.assertEqual(cold["status"], "BREACH")
        self.assertEqual(len(cold["breaches"]), 2)

    def test_duplicate_same_family_review_and_self_family_detection(self):
        snap = self._healthy_snapshot()
        head_a = "6" * 40
        head_b = "7" * 40
        snap["open_prs"] = [
            # Duplicate same-family reviews on the same head.
            _pr(
                22,
                head=head_a,
                labels=["size:S"],
                updated_at=_ts(2, self.now),
                body="Closes #22\nBuilder: agent=claude model=claude-sonnet-5-5\n",
                comments=[
                    _comment(f"Checks: PASS head={head_a}", _ts(8, self.now)),
                    _comment(f"Review: FAIL head={head_a} model=grok-4.7", _ts(6, self.now)),
                    _comment(f"Review: PASS head={head_a} model=grok-4.7", _ts(3, self.now)),
                ],
            ),
            # Same-family as builder without fallback tag.
            _pr(
                23,
                head=head_b,
                labels=["size:S"],
                updated_at=_ts(2, self.now),
                body="Closes #23\nBuilder: agent=claude model=claude-sonnet-5-5\n",
                comments=[
                    _comment(f"Checks: PASS head={head_b}", _ts(6, self.now)),
                    _comment(f"Review: PASS head={head_b} model=claude-opus-5-5-high", _ts(2, self.now)),
                ],
            ),
        ]
        report = self.mod.evaluate_slos(snap, now=self.now)
        cold = {s["id"]: s for s in report["slos"]}["cold_review"]
        self.assertEqual(cold["status"], "BREACH")
        kinds = {b["kind"] for b in cold["breaches"]}
        self.assertIn("duplicate_same_family", kinds)
        self.assertIn("same_family_as_builder", kinds)

    def test_body_gate_bounce_and_parked_rework_breach(self):
        snap = self._healthy_snapshot()
        head = "1" * 40
        snap["open_prs"][0]["comments"].append(
            _comment(f"PR body gate: FAIL head={head}\nmissing Self-check", _ts(2, self.now))
        )
        snap["parked_rework"] = [
            {"key": "rework:owner/app#10", "reason": "stalled rework", "parked_at": _ts(5, self.now)}
        ]
        report = self.mod.evaluate_slos(snap, now=self.now)
        gate = {s["id"]: s for s in report["slos"]}["body_gate_and_parked"]
        self.assertEqual(gate["status"], "BREACH")
        self.assertGreater(gate["metrics"]["body_gate_bounce_rate"], 0.0)
        self.assertEqual(gate["metrics"]["parked_rework_count"], 1)

    def test_body_gate_bounce_cleared_by_newer_counted_review_at_head(self):
        head_a, head_b = "a" * 40, "b" * 40
        pr_pass = _pr(
            80,
            head=head_a,
            comments=[
                _comment(f"PR body gate: FAIL head={head_a}\nReaders failed", _ts(12, self.now)),
                _comment(f"Review: PASS head={head_a} model=opus", _ts(5, self.now)),
            ],
        )
        pr_fail = _pr(
            81,
            head=head_b,
            comments=[
                _comment(f"PR body gate: FAIL head={head_b}\nReaders failed", _ts(12, self.now)),
                _comment(f"Review: FAIL head={head_b} model=opus", _ts(5, self.now)),
            ],
        )
        gate = self._slos(open_prs=[pr_pass, pr_fail])["body_gate_and_parked"]
        self.assertEqual(gate["status"], "PASS", gate)
        self.assertEqual(gate["metrics"]["open_prs_checked"], 2)
        self.assertEqual(gate["metrics"]["body_gate_bounces"], 0)
        self.assertEqual(gate["metrics"]["body_gate_bounce_rate"], 0.0)

        # Weekly historical bounce rate still counts merged PRs that ever bounced.
        merged = {**pr_pass, "state": "MERGED", "mergedAt": _ts(1, self.now)}
        weekly = self.mod.build_weekly_report(
            {**self._healthy_snapshot(), "merged_prs": [merged]},
            now=self.now,
        )
        self.assertEqual(weekly["body_gate_bounce_rate"], 1.0)

    def test_body_gate_bounce_stays_active_when_not_cleared_at_current_head(self):
        head, old = "a" * 40, "b" * 40
        cases = {
            90: _pr(90, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}\nmissing Self-check", _ts(10, self.now)),
            ]),
            91: _pr(91, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now)),
                _comment(f"Review: PASS head={head} model=opus", _ts(8, self.now)),
                _comment(f"PR body gate: FAIL head={head}", _ts(3, self.now)),
            ]),
            92: _pr(92, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(5, self.now)),
                _comment(f"Review: PASS head={head} model=opus", _ts(5, self.now)),
            ]),
            93: _pr(93, head=head, comments=[
                _comment(f"PR body gate: FAIL head={old}", _ts(12, self.now)),
                _comment(f"Review: PASS head={old} model=opus", _ts(5, self.now)),
            ]),
            94: _pr(94, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now)),
                _comment(f"Review: PASS head={head} model=none", _ts(5, self.now)),
            ]),
            95: _pr(95, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now)),
                _comment(f"Review: PASS head={head} model=opus", _ts(5, self.now), edited=True),
            ]),
            96: _pr(96, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now)),
                _comment(f"Checks: PASS head={head}", _ts(8, self.now)),
                _comment(f"Verdict: PASS head={head} verifier=ctx_1", _ts(5, self.now)),
            ]),
            97: _pr(97, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", ""),
                _comment(f"Review: PASS head={head} model=opus", _ts(5, self.now)),
            ]),
            98: _pr(98, head="", comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now)),
                _comment(f"Review: PASS head={head} model=opus", _ts(5, self.now)),
            ]),
            99: _pr(99, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now), edited=True),
            ]),
            100: _pr(100, head=head, comments=[
                _comment(f"PR body gate: FAIL head={head}", _ts(12, self.now)),
                _comment(f"Review: PASS head={head} model=opus", _ts(5, self.now), minimized=True),
            ]),
        }
        gate = self._slos(open_prs=list(cases.values()))["body_gate_and_parked"]
        self.assertEqual(gate["status"], "BREACH")
        self.assertEqual(gate["metrics"]["body_gate_bounces"], len(cases))
        bounced = {item["pr"] for item in gate["breaches"][0]["prs"]}
        self.assertEqual(bounced, set(cases))

    def test_backlog_floor_only_breaches_when_merged_tickets_exist(self):
        snap = self._healthy_snapshot()
        snap["backlog"] = {"supply": 5, "floor": 12, "merged_tickets": []}
        report_no_tickets = self.mod.evaluate_slos(snap, now=self.now)
        floor_no_tickets = {s["id"]: s for s in report_no_tickets["slos"]}["backlog_floor"]
        self.assertEqual(floor_no_tickets["status"], "PASS")

        snap["backlog"]["merged_tickets"] = ["owner/app: docs/intent/x/tickets.md"]
        report_with_tickets = self.mod.evaluate_slos(snap, now=self.now)
        floor_with_tickets = {s["id"]: s for s in report_with_tickets["slos"]}["backlog_floor"]
        self.assertEqual(floor_with_tickets["status"], "BREACH")

    def test_cli_default_ready_floor_is_twelve(self):
        cases = ((12, 0, "PASS"), (11, 1, "BREACH"))
        for supply, want_rc, want_status in cases:
            with self.subTest(supply=supply), tempfile.TemporaryDirectory() as td:
                snap = self._healthy_snapshot()
                # No floor in the snapshot, so the script default applies.
                snap["backlog"] = {"supply": supply, "merged_tickets": ["owner/app: docs/intent/x/tickets.md"]}
                snap_path = pathlib.Path(td) / "snapshot.json"
                snap_path.write_text(json.dumps(snap), encoding="utf-8")
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = self.mod.main([
                        "--check", "--json", "--snapshot", str(snap_path), "--now", "2026-12-20T10:00:00Z",
                    ])
                slo = {s["id"]: s for s in json.loads(buf.getvalue())["slos"]}["backlog_floor"]
                self.assertEqual(rc, want_rc)
                self.assertEqual(slo["status"], want_status)
                self.assertEqual(slo["metrics"]["floor"], 12)

    def test_cli_floor_comes_from_ready_floor_and_warns_on_legacy_backlog_floor(self):
        from unittest.mock import patch

        cases = (
            ({"min_active": 3}, [], 12, False),
            ({"min_active": 20}, [], 12, False),
            ({"min_active": 3, "ready_floor": 9}, [], 9, False),
            ({"ready_floor": 0}, [], 0, False),
            ({"ready_floor": True}, [], 12, False),
            ({"ready_floor": -1}, [], 12, False),
            ({"ready_floor": 9}, ["--floor", "6"], 6, False),
            ({"backlog_floor": 15}, [], 12, True),
        )
        for work_order, extra, want, expect_warn in cases:
            with self.subTest(work_order=work_order, extra=extra), tempfile.TemporaryDirectory() as td:
                cfg = pathlib.Path(td) / "config.json"
                cfg.write_text(json.dumps({"work_order": work_order, "pr_watch": {"repos": ["owner/app"]}}), encoding="utf-8")

                def fake_collect(repos, roots, *, floor, **kwargs):
                    snap = self._healthy_snapshot()
                    snap["backlog"] = {"supply": 5, "floor": floor, "merged_tickets": ["owner/app: docs/intent/x/tickets.md"]}
                    return snap

                buf = io.StringIO()
                err = io.StringIO()
                with patch.object(self.mod, "collect_snapshot", side_effect=fake_collect), redirect_stdout(buf), redirect_stderr(err):
                    rc = self.mod.main([
                        "--check", "--json", "--config", str(cfg), "--now", "2026-12-20T10:00:00Z", *extra,
                    ])
                slo = {s["id"]: s for s in json.loads(buf.getvalue())["slos"]}["backlog_floor"]
                self.assertEqual(slo["metrics"]["floor"], want)
                self.assertEqual(slo["status"], "BREACH" if 5 < want else "PASS")
                self.assertEqual(rc, 1 if 5 < want else 0)
                if expect_warn:
                    self.assertIn("ready_floor", err.getvalue())
                else:
                    self.assertNotIn("backlog_floor is removed", err.getvalue())

    def test_weekly_rolling_median_excludes_old_prs(self):
        snap = self._healthy_snapshot()
        old_head = "9" * 40
        h1, h2, h3 = "a" * 40, "b" * 40, "c" * 40
        snap["merged_prs"] = [
            _pr(
                1,
                head=h1,
                labels=["size:S"],
                state="MERGED",
                created_at=_ts(60, self.now),
                merged_at=_ts(40, self.now),  # 20m
                comments=[
                    _comment(f"Checks: PASS head={h1}", _ts(46, self.now)),
                    _comment(f"Review: PASS head={h1} model=grok-4.7", _ts(42, self.now)),  # 4m
                ],
            ),
            _pr(
                2,
                head=h2,
                labels=["size:S"],
                state="MERGED",
                created_at=_ts(120, self.now),
                merged_at=_ts(90, self.now),  # 30m
                comments=[
                    _comment(f"Checks: PASS head={h2}", _ts(100, self.now)),
                    _comment(f"Review: PASS head={h2} model=grok-4.7", _ts(92, self.now)),  # 8m
                ],
            ),
            _pr(
                3,
                head=h3,
                labels=["size:S"],
                state="MERGED",
                created_at=_ts(200, self.now),
                merged_at=_ts(190, self.now),  # 10m
                comments=[
                    _comment(f"Checks: PASS head={h3}", _ts(196, self.now)),
                    _comment(f"Review: PASS head={h3} model=grok-4.7", _ts(194, self.now)),  # 2m
                ],
            ),
            # 10 days old, must be excluded from 7-day window.
            _pr(
                4,
                head=old_head,
                labels=["size:S"],
                state="MERGED",
                created_at=_ts(15000, self.now),
                merged_at=_ts(14400, self.now),  # 600m
                comments=[],
            ),
        ]
        weekly = self.mod.build_weekly_report(snap, now=self.now)
        self.assertEqual(weekly["sample_size"], 3)
        self.assertAlmostEqual(weekly["medians"]["cycle_minutes_size_s"], 20.0)
        self.assertAlmostEqual(weekly["medians"]["cold_review_minutes"], 4.0)

    def test_file_regressions_streak_and_idempotent_dedupe(self):
        with tempfile.TemporaryDirectory() as td:
            state_path = pathlib.Path(td) / "sla-state.json"
            created: list[list[str]] = []
            open_issues: list[dict] = []

            def fake_run(cmd, **kwargs):
                if cmd[:3] == ["gh", "issue", "list"]:
                    return subprocess.CompletedProcess(cmd, 0, json.dumps(open_issues), "")
                if cmd[:3] == ["gh", "issue", "create"]:
                    created.append(list(cmd))
                    title = cmd[cmd.index("--title") + 1]
                    num = 900 + len(created)
                    open_issues.append({"number": num, "title": title})
                    return subprocess.CompletedProcess(cmd, 0, f"https://github.com/mingster/dotfiles/issues/{num}\n", "")
                raise AssertionError(f"unexpected cmd: {cmd}")

            snap = self._healthy_snapshot()
            snap["backlog"] = {
                "supply": 3,
                "floor": 12,
                "merged_tickets": ["owner/app: docs/intent/x/tickets.md"],
            }
            breach_report = self.mod.evaluate_slos(snap, now=self.now)

            # Pass 1: streak hits 1 (< threshold 2), nothing filed.
            actions1 = self.mod.file_regressions(
                breach_report,
                issue_repo="mingster/dotfiles",
                state_path=str(state_path),
                repeat_threshold=2,
                run=fake_run,
            )
            self.assertEqual(len(created), 0)
            self.assertEqual(actions1[0]["action"], "streak_incremented")

            # Healthy pass resets streak back to 0.
            healthy_report = self.mod.evaluate_slos(self._healthy_snapshot(), now=self.now)
            self.mod.file_regressions(
                healthy_report,
                issue_repo="mingster/dotfiles",
                state_path=str(state_path),
                repeat_threshold=2,
                run=fake_run,
            )

            # Breach again: streak 1, still nothing filed.
            self.mod.file_regressions(
                breach_report,
                issue_repo="mingster/dotfiles",
                state_path=str(state_path),
                repeat_threshold=2,
                run=fake_run,
            )
            self.assertEqual(len(created), 0)

            # Consecutive breach 2: files exactly one P1 issue.
            actions_file = self.mod.file_regressions(
                breach_report,
                issue_repo="mingster/dotfiles",
                state_path=str(state_path),
                repeat_threshold=2,
                run=fake_run,
            )
            self.assertEqual(len(created), 1)
            self.assertEqual(actions_file[0]["action"], "filed")
            self.assertIn("P1", created[0])

            # Consecutive breach 3: deduplicates against open issue, no spam.
            actions_dedupe = self.mod.file_regressions(
                breach_report,
                issue_repo="mingster/dotfiles",
                state_path=str(state_path),
                repeat_threshold=2,
                run=fake_run,
            )
            self.assertEqual(len(created), 1)
            self.assertEqual(actions_dedupe[0]["action"], "deduplicated")
            self.assertEqual(actions_dedupe[0]["issue"], 901)

    def test_file_regressions_dry_run_never_calls_create(self):
        with tempfile.TemporaryDirectory() as td:
            state_path = pathlib.Path(td) / "sla-state.json"
            state_path.write_text(json.dumps({"streaks": {"backlog_floor": 1}}), encoding="utf-8")
            calls = []

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, "[]", "")

            snap = self._healthy_snapshot()
            snap["backlog"] = {
                "supply": 1,
                "floor": 12,
                "merged_tickets": ["owner/app: docs/intent/x/tickets.md"],
            }
            report = self.mod.evaluate_slos(snap, now=self.now)
            actions = self.mod.file_regressions(
                report,
                issue_repo="mingster/dotfiles",
                state_path=str(state_path),
                repeat_threshold=2,
                dry_run=True,
                run=fake_run,
            )
            self.assertEqual(actions[0]["action"], "would_file")
            self.assertFalse(any(c[:3] == ["gh", "issue", "create"] for c in calls))

    def test_cli_check_outputs_human_and_json_and_exits_nonzero(self):
        with tempfile.TemporaryDirectory() as td:
            snap_path = pathlib.Path(td) / "snapshot.json"
            snap = self._healthy_snapshot()
            snap["backlog"]["supply"] = 2
            snap_path.write_text(json.dumps(snap), encoding="utf-8")

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = self.mod.main([
                    "--check",
                    "--snapshot", str(snap_path),
                    "--now", "2026-12-20T10:00:00Z",
                ])
            out = buf.getvalue()
            self.assertEqual(rc, 1)
            self.assertIn("Pipeline SLA", out)
            self.assertIn('"ok": false', out)

            buf_ok = io.StringIO()
            snap_path.write_text(json.dumps(self._healthy_snapshot()), encoding="utf-8")
            with redirect_stdout(buf_ok):
                rc_ok = self.mod.main([
                    "--check",
                    "--json",
                    "--snapshot", str(snap_path),
                    "--now", "2026-12-20T10:00:00Z",
                ])
            self.assertEqual(rc_ok, 0)
            parsed = json.loads(buf_ok.getvalue())
            self.assertTrue(parsed["ok"])

    def test_extract_parked_rework_ignores_non_rework_and_expired(self):
        state = {
            "parked": {
                "rework:owner/app#5": {"reason": "rework failed", "parked_at": "2026-12-20T09:55:00Z"},
                "startup:owner/app#6": {"reason": "usage ceiling", "parked_at": "2026-12-20T09:55:00Z"},
                "rework:owner/app#7": {
                    "reason": "old rework",
                    "parked_at": "2026-12-19T00:00:00Z",
                    "until": "2026-12-19T01:00:00Z",
                },
            }
        }
        items = self.mod.extract_parked_rework(state, now=self.now)
        self.assertEqual([i["key"] for i in items], ["rework:owner/app#5"])

    def _parked_keys(self, open_rows: list[dict], parked: dict) -> list[str]:
        """Parked rework keys left after collect_snapshot reads owner/app with these open PRs."""
        def fake_run(cmd, **kwargs):
            rows = open_rows if cmd[:3] == ["gh", "pr", "list"] and "open" in cmd else []
            return subprocess.CompletedProcess(cmd, 0, json.dumps(rows), "")

        with tempfile.TemporaryDirectory() as td:
            state = pathlib.Path(td) / "state.json"
            state.write_text(json.dumps({"parked": parked}), encoding="utf-8")
            snap = self.mod.collect_snapshot(["owner/app"], {}, state_file=str(state), now=self.now, run=fake_run)
        gate = {s["id"]: s for s in self.mod.evaluate_slos(snap, now=self.now)["slos"]}["body_gate_and_parked"]
        self.assertEqual(gate["status"], "BREACH" if snap["parked_rework"] else "PASS")
        self.assertEqual(gate["metrics"]["parked_rework_count"], len(snap["parked_rework"]))
        return [item["key"] for item in snap["parked_rework"]]

    def test_parked_rework_drops_closed_prs_and_keeps_open_ones(self):
        def entry(**meta):
            return {"reason": "start failed", "config_mtime": 1, **meta}

        closed = {"rework|owner/app|13618|abc|1": entry(repo="owner/app", pr=13618, head="abc")}
        still_parked = {
            "rework|owner/app|40|abc|1": entry(repo="owner/app", pr=40, head="abc"),
            # Not provably closed: a repo this run did not read, and an entry that names no PR.
            "rework|owner/other|13618|abc|1": entry(repo="owner/other", pr=13618, head="abc"),
            "issue|owner/app|7|x": {**entry(repo="owner/app", issue=7), "reason": "rework start failed"},
        }
        rows = [_pr(40, body="")]
        self.assertEqual(self._parked_keys(rows, closed), [])
        self.assertEqual(self._parked_keys(rows, {**closed, **still_parked}), list(still_parked))

    def test_parked_rework_kept_when_open_pr_list_is_truncated(self):
        parked = {"rework|owner/app|5|abc|1": {"reason": "start failed", "repo": "owner/app", "pr": 5}}
        rows = [_pr(1000 + n, body="") for n in range(self.mod.GH_LIMIT)]
        self.assertEqual(self._parked_keys(rows, parked), list(parked))

    def test_pr_size_reads_closing_issue_labels_and_defaults_to_m(self):
        snap = self._healthy_snapshot()
        snap["open_prs"] = [
            # No size label on PR, closing issue is size:S -> breaches at 26m.
            {
                **_pr(30, labels=[], created_at=_ts(40, self.now), updated_at=_ts(26, self.now)),
                "closing_issue_labels": {"30": ["size:S"]},
            },
            # Unlabeled PR with no closing issues defaults to M -> breaches at 46m.
            _pr(31, labels=[], created_at=_ts(60, self.now), updated_at=_ts(46, self.now)),
            # Multiple closing issues: largest wins (L overrides S) -> not in S/M breach list.
            {
                **_pr(32, labels=[], created_at=_ts(120, self.now), updated_at=_ts(120, self.now)),
                "closing_issue_labels": {"32": ["size:S"], "33": ["size:L"]},
            },
        ]
        report = self.mod.evaluate_slos(snap, now=self.now)
        cycle = {s["id"]: s for s in report["slos"]}["pr_cycle_time"]
        self.assertEqual(cycle["status"], "BREACH")
        self.assertEqual({b["pr"]: b["size"] for b in cycle["breaches"]}, {30: "S", 31: "M"})

    def test_collect_snapshot_fetches_closing_issue_labels(self):
        def fake_run(cmd, **kwargs):
            if cmd[:3] == ["gh", "pr", "list"] and "open" in cmd:
                rows = [
                    {
                        **_pr(40, labels=[], body="Closes #101, #102\n"),
                        "headRefName": "user/issue-101",
                        "repo": "owner/app",
                    }
                ]
                return subprocess.CompletedProcess(cmd, 0, json.dumps(rows), "")
            if cmd[:3] == ["gh", "pr", "list"] and "merged" in cmd:
                return subprocess.CompletedProcess(cmd, 0, "[]", "")
            if cmd[:3] == ["gh", "issue", "list"]:
                rows = [{"number": 101, "title": "Issue 101", "labels": [{"name": "ready-for-agent"}, {"name": "size:S"}], "assignees": []}]
                return subprocess.CompletedProcess(cmd, 0, json.dumps(rows), "")
            if cmd[:3] == ["gh", "issue", "view"] and cmd[3] == "102":
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"labels": [{"name": "size:M"}]}), "")
            if cmd[:3] in (["gh", "run", "list"], ["gh", "api", "graphql"]):
                return subprocess.CompletedProcess(cmd, 1, "", "not found")
            raise AssertionError(f"unexpected cmd: {cmd}")

        snap = self.mod.collect_snapshot(["owner/app"], {}, now=self.now, run=fake_run)
        self.assertEqual(snap["open_prs"][0]["closing_issue_labels"], {"101": ["ready-for-agent", "size:S"], "102": ["size:M"]})
        self.assertEqual(snap["backlog"]["supply"], 0)

    def _recorded_gh(self, fail: str = ""):
        """Fake gh for two repos. Later calls answer sooner, so completion order differs from call order."""
        lock = threading.Lock()
        seen = {"calls": [], "live": 0, "peak": 0}

        def answer(cmd):
            joined = " ".join(cmd)
            if fail and fail in joined:
                return subprocess.CompletedProcess(cmd, 1, "", "HTTP 502")
            if cmd[1:3] == ["issue", "view"]:
                num = int(cmd[3])
                if num % 7 == 0:  # an unreadable issue is left out, as before
                    return subprocess.CompletedProcess(cmd, 1, "", "not found")
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"labels": [{"name": f"size:{'SM'[num % 2]}"}]}), "")
            if cmd[1:3] == ["issue", "list"]:
                rows = [{"number": n, "title": "t", "labels": [{"name": "ready-for-agent"}], "assignees": []} for n in (3, 90)]
                return subprocess.CompletedProcess(cmd, 0, json.dumps(rows), "")
            first, state = (100, "OPEN") if "open" in cmd else (200, "MERGED")
            rows = [_pr(first + i, state=state, labels=[], body=f"Closes #{i + 1}, #{i + 2}\n",
                        merged_at="2026-12-20T09:55:00Z" if state == "MERGED" else None) for i in range(12)]
            for row in rows:
                row.pop("repo", None)  # gh does not return it
            return subprocess.CompletedProcess(cmd, 0, json.dumps(rows), "")

        def fake_run(cmd, **_kwargs):
            with lock:
                seen["calls"].append(" ".join(cmd))
                order = len(seen["calls"])
                seen["live"] += 1
                seen["peak"] = max(seen["peak"], seen["live"])
            time.sleep(0.002 * (9 - order % 9))
            with lock:
                seen["live"] -= 1
            return answer(cmd)

        return fake_run, seen

    def _collect(self, workers: int):
        from unittest.mock import patch

        fake_run, seen = self._recorded_gh()
        with patch.object(self.mod, "FETCH_WORKERS", workers):
            return self.mod.collect_snapshot(["org/a", "org/b"], {}, now=self.now, run=fake_run), seen

    def test_parallel_fetch_matches_serial_and_stays_within_eight_calls(self):
        self.assertEqual(self.mod.FETCH_WORKERS, 8)
        serial, serial_seen = self._collect(1)
        parallel, seen = self._collect(8)
        self.assertEqual(serial_seen["peak"], 1)
        self.assertEqual(json.dumps(parallel), json.dumps(serial))
        self.assertEqual(self.mod.evaluate_slos(parallel, now=self.now), self.mod.evaluate_slos(serial, now=self.now))
        self.assertEqual(sorted(seen["calls"]), sorted(serial_seen["calls"]))
        self.assertEqual(len(seen["calls"]), len(set(seen["calls"])), "each issue is read once")
        self.assertGreater(seen["peak"], 1)
        self.assertLessEqual(seen["peak"], 8)
        self.assertEqual([(p["repo"], p["number"]) for p in parallel["open_prs"]],
                         [(repo, n) for repo in ("org/a", "org/b") for n in range(100, 112)])
        self.assertEqual(parallel["open_prs"][5]["closing_issue_labels"], {"6": ["size:S"]})

    def test_failed_parallel_list_raises_instead_of_a_partial_snapshot(self):
        fake_run, _ = self._recorded_gh(fail="pr list --repo org/b --state merged")
        with self.assertRaisesRegex(RuntimeError, "HTTP 502"):
            self.mod.collect_snapshot(["org/a", "org/b"], {}, now=self.now, run=fake_run)

    def test_regression_issue_body_passes_brief_lint(self):
        brief_lint = ROOT / "script" / "brief-lint.sh"
        with tempfile.TemporaryDirectory() as td:
            for slo_id, severity in self.mod.SLO_SEVERITY.items():
                slo = {"id": slo_id, "metrics": {"breach_count": 2}, "breaches": [{"kind": "test"}]}
                if slo_id == "size_s_review":
                    prs = [self._size_s_pr(51, 35), self._size_s_pr(52, 40)] + [
                        self._size_s_pr(60 + i, 20) for i in range(3)
                    ]
                    slo = self._slos(merged_prs=prs)[slo_id]
                body = self.mod._regression_issue_body(slo, streak=2, checked_at="2026-12-20T10:00:00Z")
                body_path = pathlib.Path(td) / f"{slo_id}.md"
                body_path.write_text(body, encoding="utf-8")
                labels = f"{severity},ready-for-agent,role:ops,size:S"
                proc = subprocess.run(
                    ["bash", str(brief_lint), "--issue-body", "--labels", labels, str(body_path), str(ROOT)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(
                    proc.returncode,
                    0,
                    f"brief-lint failed for {slo_id}: stdout={proc.stdout} stderr={proc.stderr}",
                )

    def test_default_fleet_state_path_prefers_env_and_agent_team_path(self):
        with tempfile.TemporaryDirectory() as td:
            fake_home = pathlib.Path(td) / "home"
            agent_team_state = fake_home / ".local" / "state" / "agent-team" / "fleet-watch.state.json"
            agent_team_state.parent.mkdir(parents=True)
            agent_team_state.write_text("{}", encoding="utf-8")
            env_state = pathlib.Path(td) / "custom.state.json"

            old_home = os.environ.get("HOME")
            old_state = os.environ.get("FLEET_WATCH_STATE")
            try:
                os.environ["HOME"] = str(fake_home)
                os.environ.pop("FLEET_WATCH_STATE", None)
                self.assertEqual(self.mod.default_fleet_state_path(), str(agent_team_state))

                os.environ["FLEET_WATCH_STATE"] = str(env_state)
                self.assertEqual(self.mod.default_fleet_state_path(), str(env_state))
            finally:
                if old_home is None:
                    os.environ.pop("HOME", None)
                else:
                    os.environ["HOME"] = old_home
                if old_state is None:
                    os.environ.pop("FLEET_WATCH_STATE", None)
                else:
                    os.environ["FLEET_WATCH_STATE"] = old_state

    def test_cold_review_checks_rerun_after_review_no_false_breach(self):
        snap = self._healthy_snapshot()
        head_a = "d" * 40
        head_b = "e" * 40
        snap["open_prs"] = [
            # Checks PASS at T=16m ago, Review PASS at T=14m ago (2m), rerun Checks PASS at T=11m ago.
            _pr(
                50,
                head=head_a,
                labels=["size:S"],
                updated_at=_ts(5, self.now),
                comments=[
                    _comment(f"Checks: PASS head={head_a}", _ts(16, self.now)),
                    _comment(f"Review: PASS head={head_a} model=grok-4.7", _ts(14, self.now)),
                    _comment(f"Checks: PASS head={head_a}", _ts(11, self.now)),
                ],
            ),
            # Review PASS before Checks PASS must not trigger waiting_for_review.
            _pr(
                51,
                head=head_b,
                labels=["size:S"],
                updated_at=_ts(5, self.now),
                comments=[
                    _comment(f"Review: PASS head={head_b} model=grok-4.7", _ts(20, self.now)),
                    _comment(f"Checks: PASS head={head_b}", _ts(15, self.now)),
                ],
            ),
        ]
        report = self.mod.evaluate_slos(snap, now=self.now, review_sla_minutes=10)
        cold = {s["id"]: s for s in report["slos"]}["cold_review"]
        self.assertEqual(cold["status"], "PASS", cold)
        self.assertEqual(cold["metrics"]["max_duration_minutes"], 2.0)

        snap["merged_prs"] = [
            {**snap["open_prs"][0], "state": "MERGED", "mergedAt": _ts(1, self.now)},
        ]
        weekly = self.mod.build_weekly_report(snap, now=self.now)
        self.assertEqual(weekly["medians"]["cold_review_minutes"], 2.0)

    def test_file_regressions_persists_streaks_on_later_gh_error(self):
        with tempfile.TemporaryDirectory() as td:
            state_path = pathlib.Path(td) / "sla-state.json"

            def failing_run(cmd, **kwargs):
                raise subprocess.TimeoutExpired(cmd, 30)

            snap = self._healthy_snapshot()
            snap["open_prs"][0]["comments"].append(
                _comment("PR body gate: FAIL head=" + "1" * 40, _ts(5, self.now))
            )
            snap["backlog"] = {
                "supply": 1,
                "floor": 12,
                "merged_tickets": ["owner/app: docs/intent/x/tickets.md"],
            }
            report = self.mod.evaluate_slos(snap, now=self.now)
            with self.assertRaises(subprocess.TimeoutExpired):
                self.mod.file_regressions(
                    report,
                    issue_repo="mingster/dotfiles",
                    state_path=str(state_path),
                    repeat_threshold=1,
                    run=failing_run,
                )
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(saved["streaks"]["body_gate_and_parked"], 1)

    def test_cli_handles_subprocess_timeout_with_exit_2(self):
        from unittest.mock import patch

        with patch.object(
            self.mod,
            "collect_snapshot",
            side_effect=subprocess.TimeoutExpired(["gh", "pr", "list"], 60),
        ):
            rc = self.mod.main(["--check", "--repo", "owner/app"])
        self.assertEqual(rc, 2)

    def test_allowed_files_never_names_check_pipeline_sla(self):
        from unittest.mock import patch

        self.assertNotIn("check-pipeline-sla.py", self.mod.DEFAULT_SLO_ALLOWED_FILE)
        for slo_id, allowed in self.mod.SLO_ALLOWED_FILES.items():
            self.assertNotIn("check-pipeline-sla.py", allowed, slo_id)

        body = self.mod._regression_issue_body(
            {"id": "unknown_slo", "breaches": [], "metrics": {}},
            streak=2,
            checked_at="2026-12-20T00:00:00Z",
        )
        self.assertIn(f"- {self.mod.DEFAULT_SLO_ALLOWED_FILE}\n", body)
        self.assertNotIn("- script/check-pipeline-sla.py", body)

        with patch.dict(
            self.mod.SLO_ALLOWED_FILES,
            {"unknown_slo": "script/check-pipeline-sla.py"},
        ):
            with self.assertRaises(ValueError):
                self.mod._regression_issue_body(
                    {"id": "unknown_slo", "breaches": [], "metrics": {}},
                    streak=2,
                    checked_at="2026-12-20T00:00:00Z",
                )


    # Performance and churn checks (#3012)

    def _size_s_pr(self, number: int, minutes: float, *, merged: bool = True, **kwargs) -> dict:
        """A size:S PR that took this many minutes and ended 10 minutes ago (still open: ends now)."""
        ended = 10 if merged else 0
        return _pr(
            number,
            labels=["size:S"],
            state="MERGED" if merged else "OPEN",
            created_at=_ts(minutes + ended, self.now),
            updated_at=_ts(ended, self.now),
            merged_at=_ts(10, self.now) if merged else None,
            **kwargs,
        )

    def _run(self, head: str, start: float, end: float, conclusion: str = "success") -> dict:
        return {
            "headSha": head, "headBranch": "b", "status": "completed", "conclusion": conclusion,
            "createdAt": _ts(start, self.now), "updatedAt": _ts(end, self.now),
        }

    def _slos(self, *, open_prs=(), merged_prs=(), checks_runs=()) -> dict[str, dict]:
        snap = {**self._healthy_snapshot(), "open_prs": list(open_prs), "merged_prs": list(merged_prs),
                "checks_runs": list(checks_runs)}
        return {s["id"]: s for s in self.mod.evaluate_slos(snap, now=self.now)["slos"]}

    def test_size_s_merged_in_20_minutes_has_no_breaches(self):
        head = "a" * 40
        pr = self._size_s_pr(50, 20, head=head, comments=[
            _comment(f"Checks: PASS head={head}", _ts(26, self.now)),
            _comment(f"Review: PASS head={head} model=grok-4.7", _ts(20, self.now)),
        ])
        for slo in self._slos(merged_prs=[pr]).values():
            self.assertEqual(slo["breaches"], [], slo["id"])

    def test_size_s_over_30_minutes_asks_for_structured_review(self):
        pr = {**self._size_s_pr(51, 35, comments=[
            _comment("Checks: FAIL head=" + "a" * 40, _ts(40, self.now)),
            _comment("Checks: PASS head=" + "b" * 40, _ts(30, self.now)),
            _comment("Review: PASS head=" + "b" * 40 + " model=grok-4.7", _ts(20, self.now)),
        ]), "commit_count": 2}
        on_time = [self._size_s_pr(150 + i, 20) for i in range(3)]
        slo = self._slos(merged_prs=[pr, *on_time], open_prs=[self._size_s_pr(52, 31, merged=False)])["size_s_review"]
        self.assertEqual(slo["status"], "BREACH")
        self.assertEqual([(b["pr"], b["state"]) for b in slo["breaches"]], [(51, "merged"), (52, "open")])
        self.assertEqual(slo["late_prs"], slo["breaches"])
        breach = slo["breaches"][0]
        self.assertEqual((breach["minutes"], breach["commits"], breach["checks_comments"], breach["review_comments"]), (35.0, 2, 2, 1))
        self.assertEqual(list(breach["review_checklist"]), ["performance", "guide_tune_up", "error_check"])

    def test_size_s_review_share_limit_and_sample_floor(self):
        def run_case(late_count: int, total: int):
            prs = [self._size_s_pr(200 + i, 35 + i) for i in range(late_count)]
            prs += [self._size_s_pr(400 + i, 20) for i in range(total - late_count)]
            snap = {**self._healthy_snapshot(), "open_prs": [], "merged_prs": prs}
            report = self.mod.evaluate_slos(snap, now=self.now)
            slo = {s["id"]: s for s in report["slos"]}["size_s_review"]
            return report, slo

        # Fewer than 5 samples never alerts, even when all PRs are late.
        _rep, few = run_case(4, 4)
        self.assertEqual((few["status"], few["breaches"], len(few["late_prs"])), ("PASS", [], 4))

        # Exactly 1 in 5 is PASS (both 1/5 and 2/10).
        for late_count, total in ((1, 5), (2, 10)):
            _rep, exact = run_case(late_count, total)
            self.assertEqual((exact["status"], exact["breaches"], len(exact["late_prs"])), ("PASS", [], late_count))

        # Audit evidence (10 late of 82) is PASS, listed in JSON and text (first five), and files nothing.
        report, audit = run_case(10, 82)
        self.assertEqual(audit["status"], "PASS")
        self.assertEqual(audit["breaches"], [])
        self.assertEqual(len(audit["late_prs"]), 10)
        self.assertEqual(audit["metrics"]["over_limit_count"], 10)
        self.assertEqual(audit["metrics"]["over_limit_share_limit"], 0.2)
        text = self.mod.format_human_check(report)
        self.assertEqual(text.count('"kind": "size_s_over_limit"'), 5)
        with tempfile.TemporaryDirectory() as td:
            actions = self.mod.file_regressions(
                report, state_path=str(pathlib.Path(td) / "sla.json"), issue_repo="owner/app",
                run=lambda *a, **kw: (_ for _ in ()).throw(AssertionError("unexpected gh call")),
            )
            self.assertEqual(actions, [])

        # Negative path: 3 late of 10 breaches, and text output does not duplicate items.
        breach_report, breached = run_case(3, 10)
        self.assertEqual(breached["status"], "BREACH")
        self.assertEqual(len(breached["breaches"]), 3)
        self.assertEqual(breached["late_prs"], breached["breaches"])
        self.assertEqual(self.mod.format_human_check(breach_report).count('"kind": "size_s_over_limit"'), 3)

    def test_size_s_review_skips_other_sizes_drafts_old_merges_and_exactly_30_minutes(self):
        medium = {**self._size_s_pr(53, 90), "labels": [{"name": "size:M"}]}
        draft = {**self._size_s_pr(54, 90, merged=False), "isDraft": True}
        old = {**self._size_s_pr(55, 90), "createdAt": _ts(3000, self.now), "mergedAt": _ts(2000, self.now)}
        slo = self._slos(merged_prs=[medium, old, self._size_s_pr(56, 30)], open_prs=[draft])["size_s_review"]
        self.assertEqual((slo["breaches"], slo["late_prs"], slo["metrics"]["size_s_prs_checked"]), ([], [], 1))

    def _latency(self, minutes: list[float]) -> dict:
        prs = []
        for n, took in enumerate(minutes):
            head = f"{n:040x}"
            pr = {**self._size_s_pr(60 + n, 28, head=head), "checks_runs": [self._run(head, 38, 38 - took)]}
            prs.append(pr)
        return self._slos(merged_prs=prs)["checks_latency"]

    def test_checks_latency_alerts_on_median_and_p95(self):
        fine = self._latency([2, 3, 6, 6, 12])
        self.assertEqual((fine["status"], fine["metrics"]["median_minutes"], fine["metrics"]["p95_minutes"]), ("PASS", 6.0, 12.0))
        self.assertEqual([b["kind"] for b in self._latency([1, 1, 7, 7, 8])["breaches"]], ["median_over_limit"])
        self.assertEqual([b["kind"] for b in self._latency([1, 1, 1, 1, 13])["breaches"]], ["p95_over_limit"])

    def test_checks_latency_does_not_round_before_the_limit(self):
        self.assertEqual([b["kind"] for b in self._latency([1, 1, 6.04, 7, 12.04])["breaches"]], ["median_over_limit", "p95_over_limit"])

    def test_checks_latency_skips_heads_without_a_known_first_pass_or_push(self):
        head = "c" * 40
        rerun = {**self._size_s_pr(71, 20, head=head), "checks_runs": [{**self._run(head, 30, 11), "attempt": 2}]}
        moved = {**self._size_s_pr(72, 20, head=head, comments=[_comment(f"Checks: PASS head={head}", _ts(12, self.now))]),
                 "commits": [{"oid": "d" * 40, "committedDate": _ts(31, self.now)}, {"oid": head, "committedDate": _ts(25, self.now)}]}
        self.assertEqual(self._slos(merged_prs=[rerun, moved])["checks_latency"]["metrics"]["samples"], 0)

    def test_checks_latency_reports_but_does_not_alert_on_few_samples(self):
        slo = self._latency([20, 20, 20, 20])
        self.assertEqual((slo["status"], slo["metrics"]["samples"], slo["metrics"]["median_minutes"]), ("PASS", 4, 20.0))

    def test_checks_latency_reads_receipts_when_there_are_no_runs(self):
        head = "c" * 40
        pr = self._size_s_pr(70, 20, head=head, comments=[_comment(f"Checks: PASS head={head}", _ts(23, self.now))])
        self.assertEqual(self._slos(merged_prs=[pr])["checks_latency"]["metrics"]["median_minutes"], 7.0)
        # A second head without commit data has no known push time, so nothing is measured.
        pr["comments"].insert(0, _comment("Checks: FAIL head=" + "d" * 40, _ts(28, self.now)))
        self.assertEqual(self._slos(merged_prs=[pr])["checks_latency"]["metrics"]["samples"], 0)

    def _repushed_pr(self, number: int, *receipts: tuple[str, float], source: str = "checks_runs") -> dict:
        """Head a passes its checks 25 minutes ago, then head b is pushed 15 minutes ago."""
        a, b = "a" * 40, "b" * 40
        pr = self._size_s_pr(number, 25, head=b, comments=[
            _comment(text.replace("HEAD", f"head={a}"), _ts(ago, self.now)) for text, ago in receipts
        ])
        if source == "checks_runs":
            pr["checks_runs"] = [self._run(a, 30, 25), self._run(b, 15, 12)]
        else:
            pr["commits"] = [{"oid": a, "committedDate": _ts(40, self.now)}, {"oid": b, "committedDate": _ts(15, self.now)}]
        return pr

    def _repushed(self, *receipts: tuple[str, float], source: str = "checks_runs", extra_merged: int = 4) -> dict:
        pr = self._repushed_pr(80, *receipts, source=source)
        others = [self._size_s_pr(500 + i, 20) for i in range(extra_merged)]
        return self._slos(merged_prs=[pr, *others])["ci_churn"]

    def test_push_after_checks_and_review_pass_is_churn(self):
        review = ("Review: PASS HEAD model=grok-4.7", 20)
        expected = [{"kind": "push_after_full_pass", "repo": "owner/app", "pr": 80, "passed_head": "a" * 12, "pushed_head": "b" * 12}]
        for slo in (
            self._repushed(review),
            self._repushed(("Checks: PASS HEAD", 25), review, source="commits"),
            self._repushed(("Checks: FAIL HEAD", 27), review),
            self._repushed(review, ("Review: FAIL HEAD model=grok-4.7", 13)),
        ):
            self.assertEqual(slo["status"], "BREACH")
            self.assertEqual(slo["breaches"], expected)
            self.assertEqual(slo["pushes_after_full_pass"], expected)

    def test_push_after_pass_share_limit_and_sample_floor(self):
        review = ("Review: PASS HEAD model=grok-4.7", 20)

        def run_case(push_count: int, merged_total: int):
            pushed = [self._repushed_pr(600 + i, review) for i in range(push_count)]
            clean = [self._size_s_pr(800 + i, 20) for i in range(merged_total - push_count)]
            snap = {**self._healthy_snapshot(), "open_prs": [], "merged_prs": pushed + clean}
            report = self.mod.evaluate_slos(snap, now=self.now)
            slo = {s["id"]: s for s in report["slos"]}["ci_churn"]
            return report, slo

        # Fewer than 5 merged PRs never alerts, even when every PR has a push after pass.
        _rep, few = run_case(4, 4)
        self.assertEqual((few["status"], few["breaches"], len(few["pushes_after_full_pass"])), ("PASS", [], 4))

        # Exactly 2% is PASS (both 1/50 and 2/100).
        for push_count, merged_total in ((1, 50), (2, 100)):
            _rep, exact = run_case(push_count, merged_total)
            self.assertEqual((exact["status"], exact["breaches"], len(exact["pushes_after_full_pass"])), ("PASS", [], push_count))

        # Audit evidence (1 push with 161 merged PRs) is PASS, listed in JSON and text, and files nothing.
        report, audit = run_case(1, 161)
        self.assertEqual(audit["status"], "PASS")
        self.assertEqual(audit["breaches"], [])
        self.assertEqual(len(audit["pushes_after_full_pass"]), 1)
        self.assertEqual(audit["metrics"]["pushes_after_full_pass"], 1)
        self.assertEqual(audit["metrics"]["pushes_after_full_pass_share_limit"], 0.02)
        text = self.mod.format_human_check(report)
        self.assertEqual(text.count('"kind": "push_after_full_pass"'), 1)
        with tempfile.TemporaryDirectory() as td:
            actions = self.mod.file_regressions(
                report, state_path=str(pathlib.Path(td) / "sla.json"), issue_repo="owner/app",
                run=lambda *a, **kw: (_ for _ in ()).throw(AssertionError("unexpected gh call")),
            )
            self.assertEqual(actions, [])

        # PASS with more than 5 pushes (6 of 350 = 1.71%) lists all 6 in JSON and first 5 in text.
        many_report, many = run_case(6, 350)
        self.assertEqual((many["status"], many["breaches"], len(many["pushes_after_full_pass"])), ("PASS", [], 6))
        self.assertEqual(self.mod.format_human_check(many_report).count('"kind": "push_after_full_pass"'), 5)

        # Negative path: 4 pushes with 100 merged PRs breaches, and text output does not duplicate items.
        breach_report, breached = run_case(4, 100)
        self.assertEqual(breached["status"], "BREACH")
        self.assertEqual(len(breached["breaches"]), 4)
        self.assertEqual(breached["pushes_after_full_pass"], breached["breaches"])
        self.assertEqual(self.mod.format_human_check(breach_report).count('"kind": "push_after_full_pass"'), 4)

        # Open-PR push with zero merged PRs stays PASS under the sample floor while still reporting the push.
        open_pushed = self._repushed_pr(750, review)
        open_pushed.update(state="OPEN", mergedAt=None)
        open_slo = self._slos(open_prs=[open_pushed])["ci_churn"]
        self.assertEqual((open_slo["status"], open_slo["breaches"], len(open_slo["pushes_after_full_pass"])), ("PASS", [], 1))

        # Another ci_churn breach (cancelled share) does not promote a below-limit push into breaches, yet keeps it in the report.
        cancelled_runs = [self._run("e", 30, 29, "cancelled")] * 3 + [self._run("e", 30, 29)] * 5
        mixed_snap = {
            **self._healthy_snapshot(),
            "open_prs": [],
            "merged_prs": [self._repushed_pr(760, review)] + [self._size_s_pr(900 + i, 20) for i in range(160)],
            "checks_runs": cancelled_runs,
        }
        mixed_report = self.mod.evaluate_slos(mixed_snap, now=self.now)
        mixed = {s["id"]: s for s in mixed_report["slos"]}["ci_churn"]
        self.assertEqual(mixed["status"], "BREACH")
        self.assertEqual([b["kind"] for b in mixed["breaches"]], ["cancelled_runs"])
        self.assertEqual(len(mixed["pushes_after_full_pass"]), 1)
        mixed_text = self.mod.format_human_check(mixed_report)
        self.assertEqual(mixed_text.count('"kind": "cancelled_runs"'), 1)
        self.assertEqual(mixed_text.count('"kind": "push_after_full_pass"'), 1)

    def test_push_after_review_fail_or_before_full_pass_is_not_churn(self):
        passed = ("Review: PASS HEAD model=grok-4.7", 20)
        for slo in (
            self._repushed(("Review: FAIL HEAD model=grok-4.7", 20)),
            self._repushed(passed, ("Review: FAIL HEAD model=claude-opus-5-6", 18)),
            self._repushed(("Review: PASS HEAD model=grok-4.7", 13)),
            self._repushed(),
        ):
            self.assertEqual((slo["status"], slo["breaches"], slo["pushes_after_full_pass"]), ("PASS", [], []))

    def test_average_checks_runs_over_two_is_churn(self):
        def prs(counts):
            return [{**self._size_s_pr(90 + n, 28), "checks_runs": [self._run(f"{n}{i}", 30 - i, 29 - i) for i in range(count)]}
                    for n, count in enumerate(counts)]

        self.assertEqual(self._slos(merged_prs=prs([2, 2, 2, 2, 2]))["ci_churn"]["breaches"], [])
        self.assertEqual(self._slos(merged_prs=prs([9, 9, 9, 9]))["ci_churn"]["breaches"], [])
        breaches = self._slos(merged_prs=prs([2, 2, 2, 2, 3]))["ci_churn"]["breaches"]
        self.assertEqual([(b["kind"], b["average"]) for b in breaches], [("checks_runs_per_pr", 2.2)])

    def test_cancelled_share_over_a_quarter_is_churn(self):
        def runs(cancelled, passed):
            return [self._run("e", 30, 29, "cancelled")] * cancelled + [self._run("e", 30, 29)] * passed

        self.assertEqual(self._slos(checks_runs=runs(2, 6))["ci_churn"]["breaches"], [])
        breaches = self._slos(checks_runs=runs(3, 5) + [{**self._run("e", 30, 29, ""), "status": "in_progress"}])["ci_churn"]["breaches"]
        self.assertEqual([(b["kind"], b["cancelled"], b["runs"]) for b in breaches], [("cancelled_runs", 3, 8)])

    def test_missing_or_partial_data_does_not_crash(self):
        partial = self._size_s_pr(95, 35)
        partial["comments"] = [None, "text", {}, {"body": None, "createdAt": None}, {"body": "Checks: PASS"},
                               {"body": "Review: PASS head=" + "a" * 40, "createdAt": "not a date"}]
        bare = {"number": 96, "mergedAt": _ts(10, self.now), "comments": None, "checks_runs": None, "commits": [{}]}
        slos = self._slos(merged_prs=[partial, bare, {}], open_prs=[{"number": 97}])
        self.assertEqual((slos["size_s_review"]["status"], slos["size_s_review"]["breaches"]), ("PASS", []))
        late = slos["size_s_review"]["late_prs"][0]
        self.assertEqual((late["pr"], late["commits"], late["checks_comments"], late["review_comments"]), (95, None, 1, 1))
        self.assertEqual(slos["checks_latency"]["metrics"]["samples"], 0)
        self.assertEqual((slos["ci_churn"]["breaches"], slos["ci_churn"]["pushes_after_full_pass"]), ([], []))

    def test_collect_snapshot_attaches_runs_and_commits_and_survives_bad_answers(self):
        head = "f" * 40
        own = {**self._run(head, 30, 25), "headBranch": "user/x"}
        earlier = {**self._run("0" * 40, 500, 490), "headBranch": "user/x"}
        commits = {"totalCount": 3, "nodes": [{"commit": {"oid": head, "committedDate": _ts(31, self.now)}}]}
        answers = {
            "run": json.dumps([own, earlier, {**own, "headBranch": "user/y"}]),
            "api": json.dumps({"data": {"repository": {"pullRequests": {"nodes": [{"number": 7, "commits": commits}]}}}}),
        }

        def collect():
            def fake_run(cmd, **_kwargs):
                if cmd[1] in answers:
                    return subprocess.CompletedProcess(cmd, 0 if answers[cmd[1]] else 1, answers[cmd[1]], "boom")
                rows = [{**self._size_s_pr(7, 35, body=""), "headRefName": "user/x"}] if "merged" in cmd else []
                return subprocess.CompletedProcess(cmd, 0, json.dumps(rows), "")

            snap = self.mod.collect_snapshot(["owner/app"], {}, now=self.now, run=fake_run)
            return snap, snap["merged_prs"][0]

        snap, pr = collect()
        self.assertEqual([r["headSha"] for r in pr["checks_runs"]], [head])
        self.assertEqual((pr["commit_count"], len(snap["checks_runs"])), (3, 3))
        commits["nodes"].append({"commit": None})
        answers["api"] = json.dumps({"data": {"repository": {"pullRequests": {"nodes": [{"number": 7, "commits": commits}]}}}})
        self.assertEqual(len(collect()[1]["commits"]), 1)
        for bad in ("", "[]", "{}", '{"data": null}', "not json"):
            answers.update(run=bad, api=bad)
            snap, pr = collect()
            self.assertEqual((pr["checks_runs"], pr.get("commit_count"), snap["checks_runs"]), ([], None, []), bad)

    def test_truncated_run_list_leaves_older_prs_without_runs(self):
        run = {**self._run("a" * 40, 30, 25), "headBranch": "user/x"}
        pr = {**self._size_s_pr(7, 35), "headRefName": "user/x"}
        self.assertEqual(len(self.mod._runs_of_pr(pr, [run])), 1)
        self.assertEqual(self.mod._runs_of_pr(pr, [run] * self.mod.GH_LIMIT), [])

    def test_size_s_review_files_once_then_updates_the_open_issue(self):
        calls, open_issues = [], []

        def fake_run(cmd, **_kwargs):
            calls.append(cmd)
            if cmd[1:3] == ["issue", "list"]:
                return subprocess.CompletedProcess(cmd, 0, json.dumps(open_issues), "")
            if cmd[1:3] == ["issue", "create"]:
                open_issues.append({"number": 77, "title": self.mod.SLO_TITLES["size_s_review"]})
                return subprocess.CompletedProcess(cmd, 0, "https://github.com/owner/app/issues/77\n", "")
            if cmd[1:3] == ["issue", "comment"]:
                return subprocess.CompletedProcess(cmd, 0, "", "")
            raise AssertionError(f"unexpected cmd: {cmd}")

        first = self._size_s_pr(51, 35)
        second = self._size_s_pr(50, 34)
        private = self._size_s_pr(52, 45, repo="owner/private")
        on_time = [self._size_s_pr(100 + i, 20) for i in range(3)]
        with tempfile.TemporaryDirectory() as td:
            def file(prs, dry_run=False):
                calls.clear()
                snap = {**self._healthy_snapshot(), "repos": ["owner/app", "owner/private"], "open_prs": [], "merged_prs": prs}
                actions = self.mod.file_regressions(
                    self.mod.evaluate_slos(snap, now=self.now), state_path=str(pathlib.Path(td) / "sla.json"),
                    issue_repo="owner/app", dry_run=dry_run, run=fake_run,
                )
                return [a["action"] for a in actions], [c for c in calls if c[2] in ("create", "comment")]

            # 1 late of 5 (20%) is PASS and files nothing.
            self.assertEqual(file([first, *on_time, self._size_s_pr(103, 20)]), ([], []))
            base = [first, second, *on_time]
            self.assertEqual(file(base, dry_run=True), (["would_file"], []))
            actions, writes = file(base)
            self.assertEqual((actions, len(writes)), (["filed"], 1))
            body = " ".join(writes[0])
            for text in ("- owner/app#51 (merged): 35.0 minutes", "- [ ] performance", "- [ ] guide_tune_up", "- [ ] error_check"):
                self.assertIn(text, body)
            self.assertEqual(file(base), (["deduplicated"], []))
            self.assertEqual(file([*base, private], dry_run=True), (["would_update"], []))
            actions, writes = file([*base, private])
            self.assertEqual((actions, writes[0][2:4]), (["updated"], ["comment", "77"]))
            self.assertIn("(another repository)#52 (merged): 45.0 minutes", writes[0][-1])
            self.assertNotIn("owner/private", writes[0][-1])
            self.assertNotIn("#51", writes[0][-1])
            self.assertEqual(file([*base, private]), (["deduplicated"], []))
            state_file = pathlib.Path(td) / "sla.json"
            state = state_file.read_text(encoding="utf-8")
            state_file.write_text('{"reviewed_prs": 5}', encoding="utf-8")
            self.assertEqual(file(base, dry_run=True), (["would_update"], []))
            state_file.write_text(state, encoding="utf-8")
            # A closed issue is not filed again for PRs that were already reported.
            open_issues.clear()
            self.assertEqual(file([*base, private]), (["deduplicated"], []))
            # Dropping to PASS while the same PRs are still late must not forget them on a later BREACH.
            many_on_time = [self._size_s_pr(200 + i, 20) for i in range(12)]
            self.assertEqual(file([*base, private, *many_on_time]), ([], []))
            self.assertEqual(file([*base, private]), (["deduplicated"], []))
            actions, writes = file([*base, self._size_s_pr(53, 40)])
            self.assertEqual((actions, len(writes)), (["filed"], 1))
            self.assertIn("#53", " ".join(writes[0]))
            self.assertNotIn("#51", " ".join(writes[0]))
            self.assertNotIn("#50", " ".join(writes[0]))

    def test_issue_text_hides_the_names_of_other_repos(self):
        text = 'owner/app#1 "owner/app-web" rework|owner/app-web|5 owner/app-web: docs/x owner/app-web-2'
        report = {"repos": ["owner/app", "owner/app-web"]}
        hidden = self.mod.OTHER_REPO
        self.assertEqual(self.mod._hide_other_repos(text, report, "owner/app"),
                         f'owner/app#1 "{hidden}" rework|{hidden}|5 {hidden}: docs/x owner/app-web-2')

    def _claimed_overlap_gh(self, orca_handler, *, open_prs: list[dict] | None = None):
        """Fake subprocess.run with ready #1 (overlaps claimed #50), ready #2 (disjoint), and custom Orca responses."""
        ready_rows = [
            {
                "number": 1,
                "title": "Overlaps claimed #50",
                "body": "## Allowed files\n- `src/shared.py`\n",
                "labels": [{"name": "ready-for-agent"}],
                "assignees": [],
            },
            {
                "number": 2,
                "title": "Disjoint ready issue",
                "body": "## Allowed files\n- `src/other.py`\n",
                "labels": [{"name": "ready-for-agent"}],
                "assignees": [],
            },
        ]
        claimed_rows = [
            {
                "number": 50,
                "title": "Claimed issue",
                "body": "## Allowed files\n- `src/shared.py`\n",
                "labels": [{"name": self.mod.CLAIM_LABEL}],
            },
        ]
        prs = list(open_prs or [])

        def fake_run(cmd, **kwargs):
            if cmd and cmd[0] == "gh":
                if cmd[:3] == ["gh", "pr", "list"] and "open" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, json.dumps(prs), "")
                if cmd[:3] == ["gh", "pr", "list"] and "merged" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, "[]", "")
                if cmd[:3] == ["gh", "issue", "list"] and "ready-for-agent" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, json.dumps(ready_rows), "")
                if cmd[:3] == ["gh", "issue", "list"] and self.mod.CLAIM_LABEL in cmd:
                    return subprocess.CompletedProcess(cmd, 0, json.dumps(claimed_rows), "")
                return subprocess.CompletedProcess(cmd, 1, "", "ignored")
            return orca_handler(cmd)

        return fake_run

    @staticmethod
    def _orca_ok(result: dict) -> str:
        return json.dumps({"ok": True, "result": result})

    def test_stale_claimed_issue_without_live_worker_or_pr_does_not_lower_supply(self):
        cases = (
            ("empty_workers", [], []),
            (
                "completed_worker",
                [{"id": "t_50", "title": "#50|fullstack-dev", "spec": "Refs owner/app#50\n"}],
                [{
                    "dispatchId": "ctx_50",
                    "taskId": "t_50",
                    "dispatchStatus": "completed",
                    "terminalState": "released",
                    "projection": {"outcome": "completed", "liveness": {"verdict": "exited"}},
                }],
            ),
            (
                "live_worker_in_other_repo",
                [{"id": "t_50", "title": "#50|fullstack-dev", "spec": "Refs owner/other#50\n"}],
                [{
                    "dispatchId": "ctx_other_50",
                    "taskId": "t_50",
                    "dispatchStatus": "running",
                    "terminalState": "active",
                    "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
                }],
            ),
        )
        for label, task_rows, worker_rows in cases:
            with self.subTest(label=label):
                def orca_handler(cmd):
                    if cmd[1:3] == ["orchestration", "run-list"]:
                        return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"runs": [{"id": "run_1"}]}), "")
                    if cmd[1:3] == ["orchestration", "task-list"]:
                        return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"tasks": task_rows}), "")
                    if cmd[1:3] == ["orchestration", "worker-list"]:
                        return subprocess.CompletedProcess(
                            cmd, 0, self._orca_ok({"workers": worker_rows, "page": {"hasMore": False, "nextCursor": None}}), "",
                        )
                    raise AssertionError(f"unexpected orca cmd: {cmd}")

                snap = self.mod.collect_snapshot(
                    ["owner/app"], {}, now=self.now, run=self._claimed_overlap_gh(orca_handler),
                )
                self.assertEqual(snap["backlog"]["supply"], 2)

    def test_claimed_issue_with_live_worker_or_open_pr_lowers_supply(self):
        live_worker = {
            "dispatchId": "ctx_live_50",
            "taskId": "t_50",
            "dispatchStatus": "running",
            "terminalState": "active",
            "projection": {"outcome": "in_progress", "liveness": {"verdict": "live"}},
        }
        task_50 = {"id": "t_50", "title": "#50|fullstack-dev", "spec": "Refs owner/app#50\n"}

        # Live worker found across paginated worker-list using configured runs (no run-list call needed).
        orca_calls: list[list[str]] = []

        def paged_orca(cmd):
            orca_calls.append(list(cmd))
            if cmd[1:3] == ["orchestration", "task-list"]:
                return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"tasks": [task_50]}), "")
            if cmd[1:3] == ["orchestration", "worker-list"]:
                if "--cursor" not in cmd:
                    return subprocess.CompletedProcess(
                        cmd, 0, self._orca_ok({"workers": [], "nextCursor": "p2"}), "",
                    )
                self.assertEqual(cmd[cmd.index("--cursor") + 1], "p2")
                return subprocess.CompletedProcess(
                    cmd, 0, self._orca_ok({"workers": [live_worker], "nextCursor": None}), "",
                )
            raise AssertionError(f"unexpected orca cmd: {cmd}")

        snap_live = self.mod.collect_snapshot(
            ["owner/app"],
            {},
            now=self.now,
            run=self._claimed_overlap_gh(paged_orca),
            config={"runs": [{"id": "run_cfg"}]},
        )
        self.assertEqual(snap_live["backlog"]["supply"], 1)
        self.assertFalse(any(c[1:3] == ["orchestration", "run-list"] for c in orca_calls))
        self.assertEqual(
            len([c for c in orca_calls if c[1:3] == ["orchestration", "worker-list"]]),
            2,
        )

        # No live worker, but an open PR closes #50 -> #50 still lowers supply.
        open_pr_50 = {
            **_pr(99, body="Closes #50\n"),
            "headRefName": "dev/issue-50",
            "files": [],
        }

        def empty_orca(cmd):
            if cmd[1:3] == ["orchestration", "run-list"]:
                return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"runs": []}), "")
            raise AssertionError(f"unexpected orca cmd: {cmd}")

        snap_pr = self.mod.collect_snapshot(
            ["owner/app"],
            {},
            now=self.now,
            run=self._claimed_overlap_gh(empty_orca, open_prs=[open_pr_50]),
        )
        self.assertEqual(snap_pr["backlog"]["supply"], 1)

    def test_unreadable_worker_list_fails_closed_and_finishes(self):
        def orca_exit_fail(cmd):
            return subprocess.CompletedProcess(cmd, 1, "", "orca daemon down")

        def orca_missing(cmd):
            raise FileNotFoundError("orca not found")

        def orca_timeout(cmd):
            raise subprocess.TimeoutExpired(cmd, 15)

        def orca_ok_false(cmd):
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"ok": False, "error": {"code": "unavailable"}}), "")

        def orca_bad_json(cmd):
            return subprocess.CompletedProcess(cmd, 0, "not-json", "")

        def orca_task_list_fail(cmd):
            if cmd[1:3] == ["orchestration", "run-list"]:
                return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"runs": [{"id": "run_1"}]}), "")
            if cmd[1:3] == ["orchestration", "task-list"]:
                return subprocess.CompletedProcess(cmd, 1, "", "task-list failed")
            return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"workers": []}), "")

        def orca_repeated_cursor(cmd):
            if cmd[1:3] == ["orchestration", "run-list"]:
                return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"runs": [{"id": "run_1"}]}), "")
            if cmd[1:3] == ["orchestration", "task-list"]:
                return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"tasks": []}), "")
            return subprocess.CompletedProcess(cmd, 0, self._orca_ok({"workers": [], "nextCursor": "same"}), "")

        cases = (
            ("exit_1", orca_exit_fail),
            ("missing_binary", orca_missing),
            ("timeout", orca_timeout),
            ("ok_false", orca_ok_false),
            ("bad_json", orca_bad_json),
            ("task_list_failed", orca_task_list_fail),
            ("repeated_cursor", orca_repeated_cursor),
        )
        for label, handler in cases:
            with self.subTest(label=label):
                seen_orca: list[list[str]] = []

                def tracked(cmd, _handler=handler, _seen=seen_orca):
                    _seen.append(list(cmd))
                    return _handler(cmd)

                snap = self.mod.collect_snapshot(
                    ["owner/app"], {}, now=self.now, run=self._claimed_overlap_gh(tracked),
                )
                self.assertEqual(snap["backlog"]["supply"], 1)
                self.assertTrue(seen_orca, "expected collect_snapshot to query Orca")

    def test_snapshot_run_asks_orca_for_nothing(self):
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as td:
            snap_path = pathlib.Path(td) / "snapshot.json"
            snap_path.write_text(json.dumps(self._healthy_snapshot()), encoding="utf-8")
            buf = io.StringIO()
            with patch.object(
                subprocess, "run", side_effect=AssertionError("snapshot mode must not invoke subprocess or orca"),
            ), redirect_stdout(buf):
                rc = self.mod.main([
                    "--check", "--json", "--snapshot", str(snap_path), "--now", "2026-12-20T10:00:00Z",
                ])
            self.assertEqual(rc, 0)
            self.assertTrue(json.loads(buf.getvalue())["ok"])


if __name__ == "__main__":
    unittest.main()
