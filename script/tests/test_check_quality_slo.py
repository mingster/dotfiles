"""Unit tests for script/check-quality-slo.py (#2774)."""
from __future__ import annotations

import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "script" / "check-quality-slo.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("check_quality_slo", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _healthy_snapshot() -> dict:
    return {
        "checked_at": "2026-12-20T12:00:00Z",
        "repo": "mingster/dotfiles",
        "metrics": {
            "first_pass_checks_fail_rate": 0.20,
            "first_pass_checks_fail_rate_n": 10,
            "reopened_or_hotfix_rate": 0.10,
            "reopened_or_hotfix_rate_n": 10,
            "worker_starts_per_pr": 2.0,
            "worker_starts_per_pr_n": 10,
        },
        "tier0_audit": {"passed": 19, "failed": 1, "pending": 0},
        "model_family_verdicts": {
            "current": {
                "claude": {"passed": 8, "total": 10},
                "gemini": {"passed": 5, "total": 6},
            },
            "baseline_28d": {
                "claude": {"passed": 17, "total": 20},
                "gemini": {"passed": 18, "total": 20},
            },
        },
    }


def _run_cli(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )


class TestCheckQualitySlo(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = _load_module()

    def _eval(self, snapshot: dict) -> dict:
        return self.mod.evaluate_snapshot(snapshot)

    def _slo_by_id(self, report: dict, slo_id: str) -> dict:
        for slo in report["slos"]:
            if slo["id"] == slo_id:
                return slo
        self.fail(f"missing SLO {slo_id}")

    def test_all_slos_passing_exits_zero(self):
        report = self._eval(_healthy_snapshot())
        self.assertTrue(report["ok"])
        self.assertEqual(report["exit_code"], 0)
        self.assertEqual(report["auto_file"], [])
        self.assertEqual(report["digest_only"], [])
        for slo in report["slos"]:
            self.assertEqual(slo["status"], "PASS", slo)

    def test_empty_and_unknown_snapshot_is_insufficient_and_exits_zero(self):
        report = self._eval({
            "metrics": {
                "first_pass_checks_fail_rate": "unknown",
                "first_pass_checks_fail_rate_n": "0",
                "reopened_or_hotfix_rate": "unknown",
                "reopened_or_hotfix_rate_n": "0",
                "first_pass_verdict_rate": "unknown",
            },
            "tier0_audit": {"passed": 0, "failed": 0, "pending": 5},
        })
        self.assertTrue(report["ok"])
        self.assertEqual(report["exit_code"], 0)
        self.assertEqual(report["auto_file"], [])
        self.assertEqual(report["digest_only"], [])
        for slo in report["slos"]:
            self.assertEqual(slo["status"], "INSUFFICIENT_SAMPLES", slo)

    def test_insufficient_samples_do_not_breach_even_with_extreme_values(self):
        snap = {
            "metrics": {
                "first_pass_checks_fail_rate": 1.0,
                "first_pass_checks_fail_rate_n": 4,
                "reopened_or_hotfix_rate": 1.0,
                "reopened_or_hotfix_rate_n": 4,
                "worker_starts_per_pr": 9.0,
                "worker_starts_per_pr_n": 4,
            },
            "tier0_audit": {"passed": 0, "failed": 4},
            "model_family_verdicts": {
                "current": {
                    "claude": {"passed": 0, "total": 5},
                    "gemini": {"passed": 0, "total": 6},
                },
                "baseline_28d": {
                    "claude": {"passed": 10, "total": 10},
                    "gemini": {"passed": 5, "total": 5},
                },
            },
        }
        report = self._eval(snap)
        self.assertEqual(report["exit_code"], 0)
        self.assertEqual(report["auto_file"], [])
        self.assertEqual(report["digest_only"], [])
        for slo in report["slos"]:
            self.assertEqual(slo["status"], "INSUFFICIENT_SAMPLES", slo)

    def test_exact_thresholds_pass_for_upper_bound_slos(self):
        snap = {
            "metrics": {
                "first_pass_checks_fail_rate": 0.30,
                "first_pass_checks_fail_rate_n": 5,
                "reopened_or_hotfix_rate": 0.15,
                "reopened_or_hotfix_rate_n": 20,
                "worker_starts_per_pr": 3.0,
                "worker_starts_per_pr_n": 5,
            },
            "tier0_audit": {"passed": 19, "failed": 1},  # exact 5.0%
        }
        report = self._eval(snap)
        self.assertEqual(report["exit_code"], 0)
        self.assertEqual(report["auto_file"], [])
        for slo_id in (
            "first_pass_checks_fail_rate",
            "reopened_or_hotfix_rate",
            "worker_starts_per_pr",
            "tier0_audit_fail_rate",
        ):
            self.assertEqual(self._slo_by_id(report, slo_id)["status"], "PASS", slo_id)

    def test_each_auto_file_slo_breaches_independently(self):
        cases = [
            ("first_pass_checks_fail_rate", {"metrics": {"first_pass_checks_fail_rate": 0.31, "first_pass_checks_fail_rate_n": 5}}),
            ("reopened_or_hotfix_rate", {"metrics": {"reopened_or_hotfix_rate": 0.16, "reopened_or_hotfix_rate_n": 5}}),
            ("worker_starts_per_pr", {"metrics": {"worker_starts_per_pr": 3.01, "worker_starts_per_pr_n": 5}}),
            ("tier0_audit_fail_rate", {"tier0_audit": {"passed": 4, "failed": 1}}),
            ("tier0_audit_fail_rate", {"tier0_audit": {"passed": 18, "failed": 1}}),  # 5.26% > 5%
            ("tier0_audit_fail_rate", {"tier0_audit": {"fail_rate": 0.06, "n": 5}}),
            ("tier0_audit_fail_rate", {"metrics": {"tier0_audit_fail_rate": 0.20, "tier0_audit_fail_rate_n": 5}}),
        ]
        for expected_id, override in cases:
            with self.subTest(expected_id=expected_id, override=override):
                snap = _healthy_snapshot()
                if "metrics" in override:
                    snap["metrics"].update(override["metrics"])
                    if "tier0_audit_fail_rate" in override["metrics"]:
                        snap.pop("tier0_audit", None)
                if "tier0_audit" in override:
                    snap["tier0_audit"] = override["tier0_audit"]
                report = self._eval(snap)
                self.assertFalse(report["ok"])
                self.assertEqual(report["exit_code"], 1)
                self.assertEqual([item["slo"] for item in report["auto_file"]], [expected_id])
                self.assertEqual(report["auto_file"][0]["routing"], "auto_file")
                self.assertEqual(report["digest_only"], [])

    def test_model_family_verdict_drop_exact_20pp_is_digest_only_and_exits_zero(self):
        snap = _healthy_snapshot()
        snap["model_family_verdicts"] = {
            "current": {
                "claude": {"rate": 0.70, "n": 6},  # 0.90 - 0.70 = 0.20 (float edge case)
                "gemini": {"rate": 0.71, "n": 10},  # 0.90 - 0.71 = 0.19 -> PASS
                "grok": {"rate": 0.20, "n": 6},  # missing baseline -> INSUFFICIENT
            },
            "baseline_28d": {
                "claude": {"rate": 0.90, "n": 6},
                "gemini": {"rate": 0.90, "n": 20},
            },
        }
        report = self._eval(snap)
        self.assertTrue(report["ok"])
        self.assertEqual(report["exit_code"], 0)
        self.assertEqual(report["auto_file"], [])
        self.assertEqual(len(report["digest_only"]), 1)
        finding = report["digest_only"][0]
        self.assertEqual(finding["slo"], "model_family_verdict_drop")
        self.assertEqual(finding["routing"], "digest_only")
        self.assertEqual(finding["family"], "claude")
        self.assertAlmostEqual(finding["drop"], 0.20, places=6)

        slo = self._slo_by_id(report, "model_family_verdict_drop")
        self.assertEqual(slo["routing"], "digest_only")
        self.assertEqual(slo["status"], "BREACH")
        by_fam = {r["family"]: r for r in slo["families"]}
        self.assertEqual(by_fam["claude"]["status"], "BREACH")
        self.assertEqual(by_fam["gemini"]["status"], "PASS")
        self.assertEqual(by_fam["grok"]["status"], "INSUFFICIENT_SAMPLES")
        self.assertEqual(by_fam["grok"]["reason"], "insufficient_baseline_samples")

    def test_team_audit_metrics_format_and_routing_separation(self):
        snap = {
            "checked_at": "2026-12-20T12:00:00Z",
            "repo": "mingster/dotfiles",
            "metrics": {
                "first_pass_checks_fail_rate": "0.40",
                "first_pass_checks_fail_rate_n": "10",
                "reopened_or_hotfix_rate": "0.10",
                "reopened_or_hotfix_rate_n": "10",
                "worker_starts_per_pr_s_median": "2",
                "worker_starts_per_pr_s_n": "2",
                "worker_starts_per_pr_m_median": "4",
                "worker_starts_per_pr_m_n": "4",
                "first_pass_verdict_rate": (
                    "agent=claude model=opus:0.9/5,"
                    "agent=claude model=sonnet:0.8/5,"
                    "agent=antigravity model=gemini-4-neon-high:0.5/6"
                ),
            },
            "tier0_audit": {"passed": 9, "failed": 0},
            "baseline_metrics_28d": {
                "first_pass_verdict_rate": (
                    "agent=claude model=opus:0.9/10,"
                    "agent=antigravity model=gemini-4-neon-high:0.85/10"
                ),
            },
        }
        report = self._eval(snap)
        self.assertFalse(report["ok"])
        self.assertEqual(report["exit_code"], 1)
        # worker_starts weighted median: (2*2 + 4*4) / 6 = 3.333... > 3.0
        self.assertEqual(
            [item["slo"] for item in report["auto_file"]],
            ["first_pass_checks_fail_rate", "worker_starts_per_pr"],
        )
        self.assertEqual(len(report["digest_only"]), 1)
        self.assertEqual(report["digest_only"][0]["family"], "gemini")

        human = self.mod.format_human(report)
        self.assertIn("AUTO-FILE findings (2):", human)
        self.assertIn("DIGEST-ONLY findings (1):", human)
        _, after_auto = human.split("AUTO-FILE findings (2):")
        auto_section, digest_section = after_auto.split("DIGEST-ONLY findings (1):")
        self.assertIn("first_pass_checks_fail_rate", auto_section)
        self.assertIn("worker_starts_per_pr", auto_section)
        self.assertNotIn("gemini", auto_section)
        self.assertIn("model_family_verdict_drop (gemini)", digest_section)

    def test_cli_json_and_human_outputs_and_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            ok_path = pathlib.Path(tmp) / "ok.json"
            ok_path.write_text(json.dumps(_healthy_snapshot()), encoding="utf-8")
            res = _run_cli("--snapshot", str(ok_path), "--json")
            self.assertEqual(res.returncode, 0, res.stderr)
            payload = json.loads(res.stdout)
            self.assertTrue(payload["ok"])
            self.assertEqual(payload["auto_file"], [])
            self.assertEqual(payload["digest_only"], [])

            digest_snap = _healthy_snapshot()
            digest_snap["model_family_verdicts"]["current"]["gemini"] = {"passed": 3, "total": 6}
            digest_path = pathlib.Path(tmp) / "digest.json"
            digest_path.write_text(json.dumps(digest_snap), encoding="utf-8")
            res_digest = _run_cli("--snapshot", str(digest_path))
            self.assertEqual(res_digest.returncode, 0, res_digest.stderr)
            self.assertIn("Quality SLO (2026-12-20T12:00:00Z, mingster/dotfiles): PASS", res_digest.stdout)
            self.assertIn("AUTO-FILE findings (0):", res_digest.stdout)
            self.assertIn("DIGEST-ONLY findings (1):", res_digest.stdout)

            breach_snap = _healthy_snapshot()
            breach_snap["metrics"]["reopened_or_hotfix_rate"] = 0.25
            breach_path = pathlib.Path(tmp) / "breach.json"
            breach_path.write_text(json.dumps(breach_snap), encoding="utf-8")
            res_breach = _run_cli("--snapshot", str(breach_path), "--json")
            self.assertEqual(res_breach.returncode, 1, res_breach.stderr)
            breach_payload = json.loads(res_breach.stdout)
            self.assertFalse(breach_payload["ok"])
            self.assertEqual([item["slo"] for item in breach_payload["auto_file"]], ["reopened_or_hotfix_rate"])

    def test_cli_validation_errors_exit_two(self):
        missing = _run_cli("--snapshot", "/nonexistent/quality-slo.json")
        self.assertEqual(missing.returncode, 2)

        with tempfile.TemporaryDirectory() as tmp:
            bad_cases = [
                ("not json", "{bad"),
                ("array", "[]"),
                ("rate_gt_1", json.dumps({"metrics": {"first_pass_checks_fail_rate": 25, "first_pass_checks_fail_rate_n": 5}})),
                ("bool_rate", json.dumps({"metrics": {"reopened_or_hotfix_rate": True, "reopened_or_hotfix_rate_n": 5}})),
                ("passed_gt_total", json.dumps({"model_family_verdicts": {"current": {"claude": {"passed": 7, "total": 6}}}})),
            ]
            for name, content in bad_cases:
                with self.subTest(case=name):
                    path = pathlib.Path(tmp) / f"{name}.json"
                    path.write_text(content, encoding="utf-8")
                    res = _run_cli("--snapshot", str(path))
                    self.assertEqual(res.returncode, 2, f"{name}: {res.stdout} {res.stderr}")

            ok_path = pathlib.Path(tmp) / "ok.json"
            ok_path.write_text(json.dumps(_healthy_snapshot()), encoding="utf-8")
            bad_now = _run_cli("--snapshot", str(ok_path), "--now", "not-a-timestamp")
            self.assertEqual(bad_now.returncode, 2)


if __name__ == "__main__":
    unittest.main()
