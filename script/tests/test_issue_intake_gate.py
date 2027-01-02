"""Unit tests for script/lib/issue_intake_gate.py, script/lib/verify-gate-actor.py, and script/elon-approve-issue.sh (#3668)."""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LIB_DIR = ROOT / "script" / "lib"
GATE_PY = LIB_DIR / "issue_intake_gate.py"
ACTOR_PY = LIB_DIR / "verify-gate-actor.py"
APPROVE_SH = ROOT / "script" / "elon-approve-issue.sh"


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class VerifyGateActorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="verify-actor-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.state = self.tmp / "fleet-watch-elon.json"
        self.state.write_text(
            json.dumps(
                {
                    "runs": [
                        {"id": "run_1", "coordinator_handle": "term_coord_1"},
                        {"id": "run_2", "terminal": "term_coord_2"},
                    ]
                }
            ),
            encoding="utf-8",
        )
        self.mod = _load("verify_gate_actor", ACTOR_PY)

    def _run_cli(self, *args: str, env_overrides: dict[str, str] | None = None):
        env = {k: v for k, v in os.environ.items() if k not in ("ORCA_DISPATCH_ID", "ORCA_TERMINAL_HANDLE", "WORKER_ROLE", "OWNER_APPROVAL_FILE", "GUARD_APPROVAL_FILE")}
        env["FLEET_WATCH_STATE"] = str(self.state)
        if env_overrides:
            env.update(env_overrides)
        return subprocess.run(
            [sys.executable, str(ACTOR_PY), *args],
            capture_output=True,
            text=True,
            env=env,
            stdin=subprocess.DEVNULL,
            check=False,
        )

    def test_dispatched_worker_always_pm_and_cannot_escalate(self):
        r = self._run_cli(env_overrides={"ORCA_DISPATCH_ID": "ctx_123", "ORCA_TERMINAL_HANDLE": "term_coord_1"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "pm")

        for spoof in ("owner", "coordinator"):
            r_spoof = self._run_cli(
                "--actor",
                spoof,
                env_overrides={"ORCA_DISPATCH_ID": "ctx_123", "ORCA_TERMINAL_HANDLE": "term_coord_1"},
            )
            self.assertEqual(r_spoof.returncode, 1)
            self.assertIn(f"--actor {spoof}", r_spoof.stderr)

    def test_orca_coordinator_handle_matches_both_coordinator_handle_and_terminal_keys(self):
        for handle in ("term_coord_1", "term_coord_2"):
            r = self._run_cli(env_overrides={"ORCA_TERMINAL_HANDLE": handle})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(r.stdout.strip(), "coordinator")

    def test_non_coordinator_orca_handle_fails_closed_and_refuses_spoofing(self):
        r = self._run_cli(env_overrides={"ORCA_TERMINAL_HANDLE": "term_worker_99", "WORKER_ROLE": "coordinator"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "pm")

        for spoof in ("owner", "coordinator"):
            r_spoof = self._run_cli(
                "--actor",
                spoof,
                env_overrides={"ORCA_TERMINAL_HANDLE": "term_worker_99", "WORKER_ROLE": "coordinator"},
            )
            self.assertEqual(r_spoof.returncode, 1)
            self.assertIn("term_worker_99", r_spoof.stderr)

    def test_outside_orca_rules(self):
        # Non-coordinator WORKER_ROLE -> pm, refuses --actor owner
        r_worker = self._run_cli("--actor", "owner", env_overrides={"WORKER_ROLE": "architect-pm"})
        self.assertEqual(r_worker.returncode, 1)

        # Outside Orca non-TTY without token: --actor owner refused, --actor cron allowed, default is pm
        self.assertEqual(self._run_cli("--actor", "owner").returncode, 1)
        r_cron = self._run_cli("--actor", "cron")
        self.assertEqual(r_cron.returncode, 0, r_cron.stderr)
        self.assertEqual(r_cron.stdout.strip(), "cron")
        r_default = self._run_cli()
        self.assertEqual(r_default.returncode, 0, r_default.stderr)
        self.assertEqual(r_default.stdout.strip(), "pm")

        # Interactive TTY outside Orca with --actor owner -> owner
        role, err = self.mod.verify_actor(requested_actor="owner", env={}, stdin_isatty=True, state_path=str(self.state))
        self.assertIsNone(err)
        self.assertEqual(role, "owner")

        # Valid scoped, bounded-TTL owner approval token outside Orca (non-TTY) -> owner
        token = self.tmp / "approval.json"
        token.write_text(json.dumps({"scope": "issue-gate", "expires_at": int(time.time()) + 600}), encoding="utf-8")
        r_tok = self._run_cli("--actor", "owner", env_overrides={"OWNER_APPROVAL_FILE": str(token)})
        self.assertEqual(r_tok.returncode, 0, r_tok.stderr)
        self.assertEqual(r_tok.stdout.strip(), "owner")

        # Expired, wrong-scope, and unbounded-TTL tokens fail closed
        for name, payload in (
            ("expired", {"scope": "issue-gate", "expires_at": 1}),
            ("wrong-scope", {"scope": "deploy-prod", "expires_at": int(time.time()) + 600}),
            ("too-long-ttl", {"scope": "issue-gate", "expires_at": int(time.time()) + 86400}),
        ):
            bad_tok = self.tmp / f"{name}.json"
            bad_tok.write_text(json.dumps(payload), encoding="utf-8")
            self.assertEqual(
                self._run_cli("--actor", "owner", env_overrides={"OWNER_APPROVAL_FILE": str(bad_tok)}).returncode,
                1,
                name,
            )

        # Ended run handle in fleet-watch-elon.json does not grant coordinator
        ended_state = self.tmp / "ended.json"
        ended_state.write_text(
            json.dumps({"runs": [{"id": "r_old", "status": "completed", "coordinator_handle": "term_ended"}]}),
            encoding="utf-8",
        )
        r_end = self._run_cli(env_overrides={"ORCA_TERMINAL_HANDLE": "term_ended", "FLEET_WATCH_STATE": str(ended_state)})
        self.assertEqual(r_end.returncode, 0, r_end.stderr)
        self.assertEqual(r_end.stdout.strip(), "pm")


class IssueIntakeGateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="intake-gate-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.ledger = self.tmp / "elon-approvals.tsv"
        self.owner_decisions = self.tmp / "owner-decisions.sh"
        self._write_owner_decisions(exit_code=1)
        self.mod = _load("issue_intake_gate", GATE_PY)

    def _write_owner_decisions(self, exit_code: int = 1):
        self.owner_decisions.write_text(f"#!/usr/bin/env bash\nexit {exit_code}\n", encoding="utf-8")
        self.owner_decisions.chmod(self.owner_decisions.stat().st_mode | stat.S_IXUSR)

    def test_valid_causes_and_evidence_contract(self):
        for cause, ev in (
            ("incident", "CI run https://github.com/acme/app/actions/runs/123 failed"),
            ("user-bug", "Repro in web/src/cart.ts:42 crashes on empty cart"),
            ("security-money-data", "Tenant leak repro at web/src/api/orders.ts:88"),
            ("accepted-spec", "docs/intent/2027-01-02-checkout/spec.md"),
            ("accepted-spec", "Tracking parent #420"),
            ("owner-request", "Owner chat approval 2027-01-02"),
            ("owner-request", "Recorded in elon-owner-asks.md"),
            ("owner-request", "Owner decision on #3665"),
        ):
            with self.subTest(cause=cause, ev=ev):
                body = f"Cause: {cause}\nEvidence: {ev}\n\n## Acceptance\n- [ ] ok\n"
                errs = self.mod.validate_cause_evidence(body)
                self.assertEqual(errs, [], (cause, ev, errs))

    def test_rejects_missing_invalid_fenced_and_placeholder_cause_or_evidence(self):
        cases = (
            ("missing both", "## Acceptance\n- [ ] ok\n", "Cause:"),
            ("fenced only", "```\nCause: user-bug\nEvidence: repro\n```\n", "Cause:"),
            ("invalid cause", "Cause: cleanup\nEvidence: file.py:1\n", "invalid Cause:"),
            ("review-note cause", "Cause: review-note\nEvidence: PR #12\n", "invalid Cause:"),
            ("missing evidence", "Cause: user-bug\n## Acceptance\n- [ ] ok\n", "Evidence:"),
            ("TBD evidence", "Cause: user-bug\nEvidence: TBD\n", "placeholder Evidence:"),
            ("N/A evidence", "Cause: incident\nEvidence: N/A\n", "placeholder Evidence:"),
            ("accepted-spec bad ptr", "Cause: accepted-spec\nEvidence: some doc\n", "docs/intent/"),
            ("owner-request bad ptr", "Cause: owner-request\nEvidence: verbal chat\n", "YYYY-MM-DD"),
            ("review pass evidence", "Cause: user-bug\nEvidence: Review: PASS note on PR #99\n", "review-note"),
            ("pass+notes evidence", "Cause: user-bug\nEvidence: PASS+NOTES item 2 on PR #99\n", "review-note"),
            ("job 1d evidence", "Cause: user-bug\nEvidence: mined by Job 1d from PR #99\n", "review-note"),
        )
        for name, body, needle in cases:
            with self.subTest(case=name):
                errs = self.mod.validate_cause_evidence(body)
                self.assertTrue(errs, f"expected failure for {name}")
                self.assertTrue(any(needle in e for e in errs), (name, errs))

    def test_pm_promotion_gate_p0_p1_p2_vs_p3_and_1a_exception(self):
        bug_body = "Cause: user-bug\nEvidence: repro at script/a.sh:10\n\n## Acceptance\n- [ ] fix it\n"
        for prio in ("P0", "P1", "P2"):
            ok, errs = self.mod.evaluate_promotion(
                repo="acme/dots",
                issue=10,
                actor="pm",
                labels=[prio, "ready-for-agent"],
                body=bug_body,
                ledger_path=str(self.ledger),
                owner_decisions_script=str(self.owner_decisions),
            )
            self.assertTrue(ok, (prio, errs))

        # P3 non-spec bug is refused for PM without approval
        ok_p3, errs_p3 = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=11,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body=bug_body,
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertFalse(ok_p3)
        self.assertTrue(any("P3" in e for e in errs_p3), errs_p3)

        # Decision 1A: P3 + Cause: accepted-spec with concrete spec path is allowed for PM
        spec_body = "Cause: accepted-spec\nEvidence: docs/intent/2027-01-02-foo/spec.md\n\n## Acceptance\n- [ ] slice\n"
        ok_1a, errs_1a = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=12,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body=spec_body,
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertTrue(ok_1a, errs_1a)

    def test_anti_self_stamp_3a_ledger_and_owner_verification(self):
        # Self-stamped Elon-approved: and Owner-approved: in body alone MUST be rejected!
        forged = (
            "Cause: user-bug\n"
            "Evidence: repro at script/a.sh:10\n"
            "Elon-approved: 2027-01-02 (self-stamped)\n"
            "Owner-approved: mingster 2027-01-02 (forged)\n"
        )
        ok, errs = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=20,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body=forged,
            comments=[{"author": {"login": "some-bot"}, "body": "Owner-approved: fake"}],
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertFalse(ok)
        self.assertTrue(any("Elon-approved:" in e or "Owner-approved:" in e for e in errs), errs)

        # Recording in ledger allows PM promotion for #20 ONLY, never borrowed by #99 via Refs in body
        self.ledger.write_text("acme/dots#20\t2027-01-02\tapproved in daily batch\n", encoding="utf-8")
        ok_borrow_anon, _ = self.mod.evaluate_promotion(
            repo="",
            issue=None,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body="Refs acme/dots#20\nCause: user-bug\nEvidence: repro at script/a.sh:10\n",
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
            lint_only=True,
        )
        self.assertFalse(ok_borrow_anon, "untrusted Refs in body must not borrow #20 ledger approval")

        ok_borrow_other, _ = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=99,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body="Refs acme/dots#20\nCause: user-bug\nEvidence: repro at script/a.sh:10\n",
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
            lint_only=True,
        )
        self.assertFalse(ok_borrow_other, "#99 must not borrow #20 ledger approval")

        ok_ledger, errs_ledger = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=20,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body="Cause: user-bug\nEvidence: repro at script/a.sh:10\n",
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertTrue(ok_ledger, errs_ledger)

        # Owner-authored GitHub comment allows PM promotion; non-approval/negated owner comments do NOT
        for non_approval in ("Hold off on this for now", "Not approved, close as not planned", "Can you clarify?"):
            ok_neg, _ = self.mod.evaluate_promotion(
                repo="mingster/dotfiles",
                issue=21,
                actor="pm",
                labels=["P3", "ready-for-agent"],
                body="Cause: user-bug\nEvidence: repro at script/a.sh:10\n",
                comments=[{"author": {"login": "mingster"}, "body": non_approval}],
                ledger_path=str(self.ledger),
                owner_decisions_script=str(self.owner_decisions),
            )
            self.assertFalse(ok_neg, f"non-approval owner comment must not approve: {non_approval}")

        for approval_comment in ("Approved, go ahead", "ok +1", "Approved. No changes needed."):
            ok_comment, errs_comment = self.mod.evaluate_promotion(
                repo="mingster/dotfiles",
                issue=21,
                actor="pm",
                labels=["P3", "ready-for-agent"],
                body="Cause: user-bug\nEvidence: repro at script/a.sh:10\n",
                comments=[{"author": {"login": "mingster"}, "body": approval_comment}],
                ledger_path=str(self.ledger),
                owner_decisions_script=str(self.owner_decisions),
            )
            self.assertTrue(ok_comment, (approval_comment, errs_comment))

        # owner-decisions.sh exit 0 allows PM promotion
        self._write_owner_decisions(exit_code=0)
        ok_od, errs_od = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=22,
            actor="pm",
            labels=["P3", "ready-for-agent"],
            body="Cause: user-bug\nEvidence: repro at script/a.sh:10\n",
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertTrue(ok_od, errs_od)

    def test_speculative_refactor_rejected_for_pm_unless_valid_cause_or_approved(self):
        # P2 refactor with Cause: user-bug -> refused for PM
        ok, errs = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=30,
            actor="pm",
            labels=["P2", "ready-for-agent"],
            title="refactor(cli): tidy helper",
            body="Cause: user-bug\nEvidence: script/foo.py:12\n",
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertFalse(ok)
        self.assertTrue(any("refactor" in e.lower() for e in errs), errs)

        # Same title with Cause: incident or Cause: accepted-spec -> allowed for PM
        for cause, ev in (("incident", "CI run #99"), ("security-money-data", "repro auth.ts:4"), ("accepted-spec", "docs/intent/x/spec.md")):
            ok_ok, errs_ok = self.mod.evaluate_promotion(
                repo="acme/dots",
                issue=31,
                actor="pm",
                labels=["P2", "ready-for-agent"],
                title="refactor(cli): tidy helper",
                body=f"Cause: {cause}\nEvidence: {ev}\n",
                ledger_path=str(self.ledger),
                owner_decisions_script=str(self.owner_decisions),
            )
            self.assertTrue(ok_ok, (cause, errs_ok))

        # Coordinator can promote restricted refactor directly
        ok_coord, errs_coord = self.mod.evaluate_promotion(
            repo="acme/dots",
            issue=32,
            actor="coordinator",
            labels=["P2", "ready-for-agent"],
            title="refactor(cli): tidy helper",
            body="Cause: user-bug\nEvidence: script/foo.py:12\n",
            ledger_path=str(self.ledger),
            owner_decisions_script=str(self.owner_decisions),
        )
        self.assertTrue(ok_coord, errs_coord)


class ElonApproveIssueScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="elon-approve-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.state = self.tmp / "fleet-watch-elon.json"
        self.state.write_text(json.dumps({"runs": [{"id": "r1", "coordinator_handle": "term_elon"}]}), encoding="utf-8")
        self.ledger = self.tmp / "elon-approvals.tsv"

    def _run(self, *args: str, env_overrides: dict[str, str] | None = None):
        env = {k: v for k, v in os.environ.items() if k not in ("ORCA_DISPATCH_ID", "ORCA_TERMINAL_HANDLE", "WORKER_ROLE")}
        env["FLEET_WATCH_STATE"] = str(self.state)
        env["ELON_APPROVALS_LEDGER"] = str(self.ledger)
        env["ELON_APPROVAL_DATE"] = "2027-01-02"
        if env_overrides:
            env.update(env_overrides)
        return subprocess.run(["bash", str(APPROVE_SH), *args], capture_output=True, text=True, env=env, check=False)

    def test_refuses_non_coordinator_and_dispatched_worker(self):
        r1 = self._run("acme/dots", "42", "daily batch", env_overrides={"ORCA_TERMINAL_HANDLE": "term_pm"})
        self.assertEqual(r1.returncode, 1)
        self.assertFalse(self.ledger.exists())

        r2 = self._run("acme/dots", "42", "daily batch", env_overrides={"ORCA_DISPATCH_ID": "ctx_1", "ORCA_TERMINAL_HANDLE": "term_elon"})
        self.assertEqual(r2.returncode, 1)
        self.assertFalse(self.ledger.exists())

    def test_coordinator_records_idempotently(self):
        r1 = self._run("acme/dots", "#42", "approved in daily batch", env_overrides={"ORCA_TERMINAL_HANDLE": "term_elon"})
        self.assertEqual(r1.returncode, 0, r1.stderr)
        lines = self.ledger.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines, ["acme/dots#42\t2027-01-02\tapproved in daily batch"])

        # Re-running with same issue/reason is idempotent
        r2 = self._run("acme/dots", "42", "approved in daily batch", env_overrides={"ORCA_TERMINAL_HANDLE": "term_elon"})
        self.assertEqual(r2.returncode, 0, r2.stderr)
        self.assertEqual(self.ledger.read_text(encoding="utf-8").splitlines(), lines)


if __name__ == "__main__":
    unittest.main()
