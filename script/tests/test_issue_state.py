#!/usr/bin/env python3
"""Table tests and failure-path tests for script/issue_state.py (dotfiles#3334)."""
from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
sys.path.insert(0, str(SCRIPT_DIR))

import issue_state  # noqa: E402


REPO = "acme/dots"


def _apply_edit_to_labels(labels: list[str], cmd: list[str]) -> list[str]:
    """Apply a `gh issue edit ... --add-label ... --remove-label ...` command to a label list."""
    out = list(labels)
    i = 0
    while i < len(cmd):
        if cmd[i] == "--remove-label" and i + 1 < len(cmd):
            for lbl in cmd[i + 1].split(","):
                if lbl in out:
                    out.remove(lbl)
            i += 2
        elif cmd[i] == "--add-label" and i + 1 < len(cmd):
            for lbl in cmd[i + 1].split(","):
                if lbl and lbl not in out:
                    out.append(lbl)
            i += 2
        else:
            i += 1
    return out


# Independent expected transition table copied from docs/design/dispatch-decision-tree-redesign.md section 2.3
# plus slice C1 claim_issue (needs-triage -> status:進行中 for worker) and gate hold moves (ready-for-agent -> blocked|owner for pm).
# Not read from issue_state.TRANSITIONS, so any wrong or missing row in issue_state.py fails the test.
EXPECTED_NON_OWNER_MOVES: dict[tuple[str | None, str], frozenset[str]] = {
    (None, "needs-triage"): frozenset({"cron"}),
    (None, "closed"): frozenset({"pm"}),
    ("needs-triage", "ready-for-agent"): frozenset({"pm"}),
    ("needs-triage", "status:進行中"): frozenset({"worker"}),
    ("needs-triage", "blocked"): frozenset({"pm"}),
    ("needs-triage", "owner"): frozenset({"pm"}),
    ("needs-triage", "tracking"): frozenset({"pm"}),
    ("needs-triage", "closed"): frozenset({"pm"}),
    ("ready-for-agent", "status:進行中"): frozenset({"worker"}),
    ("ready-for-agent", "needs-triage"): frozenset({"cron", "pm"}),
    ("ready-for-agent", "blocked"): frozenset({"pm"}),
    ("ready-for-agent", "owner"): frozenset({"pm"}),
    ("ready-for-agent", "closed"): frozenset({"pm"}),
    ("status:進行中", "ready-for-agent"): frozenset({"cron", "pm"}),
    ("status:進行中", "needs-triage"): frozenset({"cron"}),
    ("status:進行中", "blocked"): frozenset({"pm"}),
    ("status:進行中", "owner"): frozenset({"pm"}),
    ("status:進行中", "closed"): frozenset({"ship", "pm"}),
    ("blocked", "ready-for-agent"): frozenset({"cron", "pm"}),
    ("blocked", "needs-triage"): frozenset({"cron", "pm"}),
    ("blocked", "owner"): frozenset({"pm"}),
    ("blocked", "closed"): frozenset({"pm"}),
    ("owner", "needs-triage"): frozenset({"cron", "pm"}),
    ("owner", "closed"): frozenset({"pm"}),
    ("tracking", "needs-triage"): frozenset({"pm"}),
    ("tracking", "closed"): frozenset({"pm"}),
}


class TransitionTableExhaustiveTests(unittest.TestCase):
    """Covers every (from_state, to_state, actor) triple against the independent expected table."""

    def test_every_allowed_and_refused_move_in_full_matrix(self):
        all_from = (None, "needs-triage", "ready-for-agent", "status:進行中", "blocked", "owner", "tracking")
        all_to = ("needs-triage", "ready-for-agent", "status:進行中", "blocked", "owner", "tracking", "closed")
        all_actors = ("cron", "pm", "worker", "ship", "owner")
        for src in all_from:
            for dst in all_to:
                for actor in all_actors:
                    current = ["P2"] if src is None else [src, "P2"]
                    if src == dst:
                        allowed, _ = issue_state.check_transition(current, dst, actor)
                        self.assertTrue(allowed, f"same-state {src}->{dst} by {actor} should be allowed")
                        continue

                    expected = (actor == "owner") or (actor in EXPECTED_NON_OWNER_MOVES.get((src, dst), frozenset()))
                    calls: list[list[str]] = []

                    def fake_run(cmd, **_kw):
                        calls.append(list(cmd))
                        if cmd[:3] == ["gh", "issue", "view"]:
                            payload = {"number": 42, "state": "OPEN", "labels": [{"name": l} for l in current]}
                            return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")
                        if cmd[:3] == ["gh", "issue", "edit"]:
                            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                        raise AssertionError(f"unexpected command: {cmd}")

                    res = issue_state.move_issue(
                        REPO,
                        42,
                        dst,
                        actor,
                        "table test",
                        apply=True,
                        run=fake_run,
                    )
                    if expected:
                        self.assertEqual(
                            res.exit_code,
                            0,
                            f"expected ALLOW for {src}->{dst} by {actor}, got {res}",
                        )
                        edit_cmds = [c for c in calls if c[:3] == ["gh", "issue", "edit"]]
                        if src is None and dst == issue_state.CLOSED_STATE:
                            self.assertEqual(edit_cmds, [], f"none->closed with no state label should not edit: {edit_cmds}")
                            final_labels = list(current)
                        else:
                            self.assertEqual(
                                len(edit_cmds),
                                1,
                                f"expected exactly 1 gh issue edit for {src}->{dst} by {actor}, got {edit_cmds}",
                            )
                            final_labels = _apply_edit_to_labels(current, edit_cmds[0])
                        final_states = issue_state.current_states(final_labels)
                        if dst == issue_state.CLOSED_STATE:
                            self.assertEqual(final_states, [], f"closed issue kept state: {final_labels}")
                        else:
                            self.assertEqual(
                                final_states,
                                [dst],
                                f"after {src}->{dst} by {actor}, expected [{dst}], got {final_labels}",
                            )
                        self.assertIn("P2", final_labels)
                    else:
                        self.assertEqual(
                            res.exit_code,
                            1,
                            f"expected REFUSE for {src}->{dst} by {actor}, got {res}",
                        )
                        self.assertTrue(res.refused)
                        self.assertTrue(res.message)
                        edit_cmds = [c for c in calls if c[:3] == ["gh", "issue", "edit"]]
                        self.assertEqual(
                            edit_cmds,
                            [],
                            f"refused move {src}->{dst} by {actor} must not call gh issue edit",
                        )

    def test_ready_for_agent_to_blocked_removes_ready_for_agent_and_retired_board_labels(self):
        current = ["ready-for-agent", "status:接下來", "status:等你決定", "P1"]
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            if cmd[:3] == ["gh", "issue", "view"]:
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    stdout=json.dumps({"number": 7, "state": "OPEN", "labels": [{"name": l} for l in current]}),
                    stderr="",
                )
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        res = issue_state.move_issue(
            REPO,
            7,
            "blocked",
            "pm",
            "Blocked by: #99",
            apply=True,
            run=fake_run,
        )
        self.assertEqual(res.exit_code, 0)
        edit_cmds = [c for c in calls if c[:3] == ["gh", "issue", "edit"]]
        self.assertEqual(len(edit_cmds), 1)
        final_labels = _apply_edit_to_labels(current, edit_cmds[0])
        self.assertEqual(issue_state.current_states(final_labels), ["blocked"])
        self.assertNotIn("ready-for-agent", final_labels)
        self.assertNotIn("status:接下來", final_labels)
        self.assertNotIn("status:等你決定", final_labels)
        self.assertIn("P1", final_labels)

    def test_already_at_target_state_with_no_retired_labels_makes_no_edit(self):
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(
                cmd,
                0,
                stdout=json.dumps({"number": 12, "state": "OPEN", "labels": [{"name": "blocked"}, {"name": "P2"}]}),
                stderr="",
            )

        res = issue_state.move_issue(REPO, 12, "blocked", "pm", "noop", apply=True, run=fake_run)
        self.assertEqual(res.exit_code, 0)
        self.assertFalse(res.changed)
        self.assertEqual([c for c in calls if c[:3] == ["gh", "issue", "edit"]], [])

    def test_already_at_target_state_still_strips_retired_board_labels(self):
        current = ["ready-for-agent", "status:接下來", "P2"]
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            if cmd[:3] == ["gh", "issue", "view"]:
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    stdout=json.dumps({"number": 13, "state": "OPEN", "labels": [{"name": l} for l in current]}),
                    stderr="",
                )
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        res = issue_state.move_issue(REPO, 13, "ready-for-agent", "cron", "strip retired", apply=True, run=fake_run)
        self.assertEqual(res.exit_code, 0)
        edit_cmds = [c for c in calls if c[:3] == ["gh", "issue", "edit"]]
        self.assertEqual(len(edit_cmds), 1)
        final_labels = _apply_edit_to_labels(current, edit_cmds[0])
        self.assertEqual(final_labels, ["ready-for-agent", "P2"])


class OldHoldAndHealTests(unittest.TestCase):
    def test_old_holds_block_non_pm_non_owner_actors(self):
        for hold in issue_state.OLD_HOLD_LABELS:
            current = ["needs-triage", hold, "P2"]
            for actor in ("cron", "worker", "ship"):
                allowed, msg = issue_state.check_transition(current, "needs-triage", actor)
                self.assertFalse(allowed, f"{actor} should be blocked by old hold {hold}")
                self.assertIn(hold, msg)
                self.assertIn("pm or owner", msg)

            for actor in ("pm", "owner"):
                allowed, _ = issue_state.check_transition(current, "owner", actor)
                self.assertTrue(allowed, f"{actor} should be allowed to move old hold {hold}")

    def test_pm_can_migrate_old_hold_without_canonical_state_but_not_directly_to_ready(self):
        for hold in issue_state.OLD_HOLD_LABELS:
            current = [hold, "P2"]
            for target in ("needs-triage", "blocked", "owner", "tracking", "closed"):
                allowed, _ = issue_state.check_transition(current, target, "pm")
                self.assertTrue(allowed, f"pm should move [{hold}] -> {target}")
            for target in ("ready-for-agent", "status:進行中"):
                allowed, _ = issue_state.check_transition(current, target, "pm")
                self.assertFalse(allowed, f"pm must not move [{hold}] directly to {target}")
                allowed_owner, _ = issue_state.check_transition(current, target, "owner")
                self.assertTrue(allowed_owner, f"owner should move [{hold}] -> {target}")

    def test_cron_heal_follows_precedence_and_never_starts_work_by_mistake(self):
        # status:進行中 > owner > tracking > blocked > needs-triage > ready-for-agent
        allowed, _ = issue_state.check_transition(["needs-triage", "ready-for-agent"], "needs-triage", "cron")
        self.assertTrue(allowed)
        refused, _ = issue_state.check_transition(["needs-triage", "ready-for-agent"], "ready-for-agent", "cron")
        self.assertFalse(refused)

        allowed, _ = issue_state.check_transition(["owner", "ready-for-agent"], "owner", "cron")
        self.assertTrue(allowed)
        refused, _ = issue_state.check_transition(["owner", "ready-for-agent"], "ready-for-agent", "cron")
        self.assertFalse(refused)

        allowed, _ = issue_state.check_transition(["status:進行中", "needs-triage"], "status:進行中", "cron")
        self.assertTrue(allowed)
        refused, _ = issue_state.check_transition(["status:進行中", "needs-triage"], "status:進行中", "worker")
        self.assertFalse(refused)

    def test_cron_can_move_dual_in_progress_and_needs_triage_to_needs_triage(self):
        # Regression for #3334 review blocker 2: close_after_fails on an issue carrying both
        # status:進行中 and needs-triage must succeed and leave only needs-triage.
        for current in (
            ["status:進行中", "needs-triage", "P2"],
            ["status:進行中", "ready-for-agent", "needs-triage", "status:接下來", "P2"],
        ):
            calls: list[list[str]] = []

            def fake_run(cmd, **_kw):
                calls.append(list(cmd))
                if cmd[:3] == ["gh", "issue", "view"]:
                    return subprocess.CompletedProcess(
                        cmd,
                        0,
                        stdout=json.dumps({"number": 55, "state": "OPEN", "labels": [{"name": l} for l in current]}),
                        stderr="",
                    )
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            res = issue_state.move_issue(
                REPO,
                55,
                "needs-triage",
                "cron",
                "PR closed after two FAILs",
                apply=True,
                run=fake_run,
            )
            self.assertEqual(res.exit_code, 0, f"expected allow for {current} -> needs-triage, got {res}")
            edit_cmds = [c for c in calls if c[:3] == ["gh", "issue", "edit"]]
            self.assertEqual(len(edit_cmds), 1)
            final_labels = _apply_edit_to_labels(current, edit_cmds[0])
            self.assertEqual(issue_state.current_states(final_labels), ["needs-triage"])
            self.assertEqual(final_labels, ["needs-triage", "P2"])


class FailurePathAndDryRunTests(unittest.TestCase):
    def test_dry_run_is_default_and_never_calls_gh_issue_edit(self):
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(
                cmd,
                0,
                stdout=json.dumps({"number": 5, "state": "OPEN", "labels": [{"name": "needs-triage"}]}),
                stderr="",
            )

        rc = issue_state.main(
            ["move", "--repo", REPO, "--issue", "5", "--to", "ready-for-agent", "--actor", "pm", "--reason", "lint ok"],
            run=fake_run,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][:3], ["gh", "issue", "view"])

    def test_unreadable_issue_exits_2_and_makes_no_other_call(self):
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="network error")

        rc = issue_state.main(
            [
                "move",
                "--repo",
                REPO,
                "--issue",
                "5",
                "--to",
                "ready-for-agent",
                "--actor",
                "pm",
                "--reason",
                "lint ok",
                "--apply",
            ],
            run=fake_run,
        )
        self.assertEqual(rc, 2)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][:3], ["gh", "issue", "view"])

    def test_malformed_issue_json_exits_2_and_makes_no_edit(self):
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 0, stdout="{not-json", stderr="")

        rc = issue_state.main(
            [
                "move",
                "--repo",
                REPO,
                "--issue",
                "5",
                "--to",
                "ready-for-agent",
                "--actor",
                "pm",
                "--reason",
                "lint ok",
                "--apply",
            ],
            run=fake_run,
        )
        self.assertEqual(rc, 2)
        self.assertEqual(len(calls), 1)

    def test_gh_issue_edit_failure_exits_1_and_makes_no_other_call(self):
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            if cmd[:3] == ["gh", "issue", "view"]:
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    stdout=json.dumps({"number": 5, "state": "OPEN", "labels": [{"name": "needs-triage"}]}),
                    stderr="",
                )
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="HTTP 422")

        rc = issue_state.main(
            [
                "move",
                "--repo",
                REPO,
                "--issue",
                "5",
                "--to",
                "ready-for-agent",
                "--actor",
                "pm",
                "--reason",
                "lint ok",
                "--apply",
            ],
            run=fake_run,
        )
        self.assertEqual(rc, 1)
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0][:3], ["gh", "issue", "view"])
        self.assertEqual(calls[1][:3], ["gh", "issue", "edit"])

    def test_usage_errors_exit_2_with_no_gh_call(self):
        calls: list[list[str]] = []

        def fake_run(cmd, **_kw):
            calls.append(list(cmd))
            raise AssertionError("usage errors must not call gh")

        bad_invocations = [
            ["move", "--repo", "bad-slug", "--issue", "1", "--to", "blocked", "--actor", "pm", "--reason", "x"],
            ["move", "--repo", REPO, "--issue", "0", "--to", "blocked", "--actor", "pm", "--reason", "x"],
            ["move", "--repo", REPO, "--issue", "abc", "--to", "blocked", "--actor", "pm", "--reason", "x"],
            ["move", "--repo", REPO, "--issue", "1", "--to", "bogus", "--actor", "pm", "--reason", "x"],
            ["move", "--repo", REPO, "--issue", "1", "--to", "blocked", "--actor", "nobody", "--reason", "x"],
            ["move", "--repo", REPO, "--issue", "1", "--to", "blocked", "--actor", "pm", "--reason", "   "],
            [
                "move",
                "--repo",
                REPO,
                "--issue",
                "1",
                "--to",
                "blocked",
                "--actor",
                "pm",
                "--reason",
                "x",
                "--add-label",
                "ready-for-agent",
            ],
            ["check", "--repo", "invalid"],
        ]
        for argv in bad_invocations:
            rc = issue_state.main(argv, run=fake_run)
            self.assertEqual(rc, 2, f"expected exit 2 for {argv}, got {rc}")
        self.assertEqual(calls, [])


class CheckSubcommandTests(unittest.TestCase):
    def test_check_reports_zero_and_multiple_states_and_exits_1(self):
        issues = [
            {"number": 1, "state": "OPEN", "labels": [{"name": "ready-for-agent"}, {"name": "P2"}]},
            {"number": 2, "state": "OPEN", "labels": [{"name": "P2"}]},
            {"number": 3, "state": "OPEN", "labels": [{"name": "ready-for-agent"}, {"name": "blocked"}]},
            {"number": 4, "state": "CLOSED", "labels": []},
        ]

        def fake_run(cmd, **_kw):
            return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(issues), stderr="")

        res = issue_state.check_issues(REPO, run=fake_run)
        self.assertEqual(res.exit_code, 1)
        self.assertEqual(
            res.problems,
            ("#2 no state label", "#3 multiple state labels: ready-for-agent, blocked"),
        )

    def test_check_clean_repo_exits_0(self):
        issues = [
            {"number": 1, "state": "OPEN", "labels": [{"name": "ready-for-agent"}]},
            {"number": 2, "state": "OPEN", "labels": [{"name": "status:進行中"}]},
        ]

        def fake_run(cmd, **_kw):
            return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(issues), stderr="")

        res = issue_state.check_issues(REPO, run=fake_run)
        self.assertEqual(res.exit_code, 0)
        self.assertEqual(res.problems, ())

    def test_check_single_issue_cli_and_unreadable_exit_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text(
                "#!/usr/bin/env bash\n"
                'if [ "${FAIL_GH:-0}" = 1 ]; then echo boom >&2; exit 1; fi\n'
                'printf \'%s\\n\' "$ISSUE_JSON"\n',
                encoding="utf-8",
            )
            gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ.get('PATH', '')}")
            env.pop("GH_REST_CLI", None)
            env.pop("GH_REST_API_BASE", None)
            env["ISSUE_STATE_READER"] = "gh"

            env["ISSUE_JSON"] = json.dumps({"number": 10, "state": "OPEN", "labels": [{"name": "blocked"}, {"name": "ready-for-agent"}]})
            proc = subprocess.run(
                [sys.executable, str(SCRIPT_DIR / "issue_state.py"), "check", "--repo", REPO, "--issue", "10"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertIn("#10 multiple state labels: ready-for-agent, blocked", proc.stdout)

            env["FAIL_GH"] = "1"
            proc_err = subprocess.run(
                [sys.executable, str(SCRIPT_DIR / "issue_state.py"), "check", "--repo", REPO, "--issue", "10"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc_err.returncode, 2)


if __name__ == "__main__":
    unittest.main()
