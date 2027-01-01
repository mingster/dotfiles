"""Unit tests for Gemini same-family-different-model verifier fallback (#3378)."""
import contextlib
import importlib.util
import io
import json
import os
import shutil
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
ROOT_DIR = SCRIPT_DIR.parent


def _load_usage_gate():
    spec = importlib.util.spec_from_file_location("ug_gemini_fallback", SCRIPT_DIR / "usage-gate.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ug = _load_usage_gate()

VERIFIER_ROLES = ("reviewer", "reviewer_strong", "reviewer_light", "qa-sdet")


def _iso(epoch_ts):
    return datetime.fromtimestamp(epoch_ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _write_json(path, payload):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


def _agy_doc(ts, reset_iso, claude_wk=0, gemini_wk=80):
    return {
        "schema": 1,
        "generated_at": _iso(ts),
        "generated_at_epoch": int(ts),
        "agy": {
            "signed_in": True,
            "pools": {
                "claude": {
                    "weekly_remaining_pct": claude_wk,
                    "weekly_resets_at": reset_iso,
                },
                "gemini-pro": {
                    "weekly_remaining_pct": gemini_wk,
                    "weekly_resets_at": reset_iso,
                },
            },
        },
    }


def _claude_limit_doc(ts, reset_ts, pct):
    return {"_written_at": int(ts), "seven_day": {"used_percentage": pct, "resets_at": reset_ts}}


class GeminiSameFamilyFallbackTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ug-gemini-fallback-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.banner = self.tmp / "antigravity-banner.json"
        self.fleet_pull = self.tmp / "fleet-pull.json"
        _write_json(self.fleet_pull, {"grok_hosts": []})
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        self.cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.cfg, raw_cfg)
        self.presets = ROOT_DIR / ".orca" / "presets.json"
        self.now = time.time()
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)

        self._orig_state = ug.STATE
        self._orig_cfg = ug.CONFIG
        self._orig_tele = ug.HOST_TELEMETRY_FILE
        self._orig_banner = ug.BANNER_FILE
        self._orig_ssh = ug.SSH
        ug.STATE = str(self.state)
        ug.CONFIG = str(self.cfg)
        ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        ug.BANNER_FILE = str(self.banner)
        ug.SSH = ""
        self.addCleanup(self._restore)

    def _restore(self):
        ug.STATE = self._orig_state
        ug.CONFIG = self._orig_cfg
        ug.HOST_TELEMETRY_FILE = self._orig_tele
        ug.BANNER_FILE = self._orig_banner
        ug.SSH = self._orig_ssh

    def _set_quota(self, claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80):
        _write_json(self.state / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, claude_used))
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=agy_claude_rem, gemini_wk=agy_gemini_rem))

    def _cli(self, argv):
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_PRESETS": str(self.presets),
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_SSH": "",
            "FLEET_PULL_CONFIG": str(self.fleet_pull),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime-pauses.json"),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
        }
        stdout = io.StringIO()
        stderr = io.StringIO()
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "ORCA", "false"), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
                mock.patch.object(ug, "claude_switch", return_value=None), \
                mock.patch.object(ug, "claude_combined", return_value=None), \
                mock.patch.object(ug, "claude_refresh", return_value=None), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stdout(stdout), \
                contextlib.redirect_stderr(stderr):
            rc = ug.main(argv)
        return rc, json.loads(stdout.getvalue()), stderr.getvalue()

    def test_neon_author_falls_back_to_helium_for_all_verifier_roles(self):
        self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
        for role in VERIFIER_ROLES:
            with self.subTest(role=role):
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-4-neon-high",
                    "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                self.assertFalse(res["queue"])
                sel = res["selected"]
                self.assertIsNotNone(sel)
                self.assertEqual((sel["provider"], sel["model"]), ("antigravity", "gemini-helium-high"))
                self.assertTrue(sel.get("same_family_fallback"))
                self.assertEqual(sel["cli_args"], ["--model", "gemini-helium-high"])
                self.assertIn("same-family-different-model", err)
                self.assertNotIn("grok", [c["provider"] for c in res["candidates"]])

    def test_helium_author_falls_back_to_neon_for_all_verifier_roles(self):
        self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
        for role in VERIFIER_ROLES:
            with self.subTest(role=role):
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-helium-high",
                    "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                self.assertFalse(res["queue"])
                sel = res["selected"]
                self.assertIsNotNone(sel)
                self.assertEqual((sel["provider"], sel["model"]), ("antigravity", "gemini-4-neon-high"))
                self.assertTrue(sel.get("same_family_fallback"))
                self.assertEqual(sel["cli_args"], ["--model", "gemini-4-neon-high"])
                self.assertIn("same-family-different-model", err)
                self.assertNotIn("grok", [c["provider"] for c in res["candidates"]])

    def test_claude_still_wins_when_allowed(self):
        for role in VERIFIER_ROLES:
            with self.subTest(role=role, case="direct-claude"):
                self._set_quota(claude_used=20.0, agy_claude_rem=80, agy_gemini_rem=80)
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-4-neon-high",
                    "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                self.assertEqual(res["selected"]["provider"], "claude")
                self.assertFalse(res["selected"].get("same_family_fallback"))
                self.assertNotIn("same-family-different-model", err)

            with self.subTest(role=role, case="agy-claude"):
                self._set_quota(claude_used=100.0, agy_claude_rem=80, agy_gemini_rem=80)
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-4-neon-high",
                    "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                                 ("antigravity", "claude-opus-5-5-high"))
                self.assertFalse(res["selected"].get("same_family_fallback"))
                self.assertNotIn("same-family-different-model", err)

    def test_queues_when_both_gemini_models_are_blocked_or_failed(self):
        for role in VERIFIER_ROLES:
            with self.subTest(role=role, case="gemini-pool-blocked"):
                self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=0)
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-4-neon-high",
                    "--json",
                ])
                self.assertEqual(rc, 3, (res, err))
                self.assertIsNone(res["selected"])
                self.assertTrue(res["queue"])
                self.assertNotIn("same-family-different-model", err)

            with self.subTest(role=role, case="other-gemini-failed-neon-avoided"):
                self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-4-neon-high",
                    "--failed", "antigravity:gemini-helium-high",
                    "--json",
                ])
                self.assertEqual(rc, 3, (res, err))
                self.assertIsNone(res["selected"])
                self.assertTrue(res["queue"])
                self.assertNotIn("same-family-different-model", err)

            with self.subTest(role=role, case="other-gemini-failed-helium-avoided"):
                self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--avoid-model", "gemini-helium-high",
                    "--failed", "antigravity:gemini-4-neon-high",
                    "--json",
                ])
                self.assertEqual(rc, 3, (res, err))
                self.assertIsNone(res["selected"])
                self.assertTrue(res["queue"])
                self.assertNotIn("same-family-different-model", err)

    def test_never_falls_back_without_avoid_model(self):
        self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
        for role in VERIFIER_ROLES:
            with self.subTest(role=role):
                rc, res, err = self._cli([
                    "pick", "--role", role,
                    "--avoid-family", "gemini",
                    "--json",
                ])
                self.assertEqual(rc, 3, (res, err))
                self.assertIsNone(res["selected"])
                self.assertTrue(res["queue"])
                self.assertNotIn("same-family-different-model", err)

    def test_avoid_model_normalization_and_skip_and_avoid_provider(self):
        self._set_quota(claude_used=100.0, agy_claude_rem=0, agy_gemini_rem=80)
        for avoid_model, expected in (
            ("Gemini 4 Neon (High)", "gemini-helium-high"),
            ("gemini-4-neon-low", "gemini-helium-high"),
            ("Gemini Helium (High)", "gemini-4-neon-high"),
        ):
            with self.subTest(avoid_model=avoid_model):
                rc, res, err = self._cli([
                    "pick", "--role", "reviewer",
                    "--avoid-family", "gemini",
                    "--avoid-model", avoid_model,
                    "--json",
                ])
                self.assertEqual(rc, 0, (res, err))
                self.assertEqual(res["selected"]["model"], expected)
                self.assertTrue(res["selected"].get("same_family_fallback"))

        rc_skip, res_skip, err_skip = self._cli([
            "pick", "--role", "reviewer",
            "--avoid-family", "gemini",
            "--avoid-model", "gemini-4-neon-high",
            "--skip-model", "gemini-helium-high",
            "--json",
        ])
        self.assertEqual(rc_skip, 3, (res_skip, err_skip))
        self.assertIsNone(res_skip["selected"])

        rc_prov, res_prov, err_prov = self._cli([
            "pick", "--role", "reviewer",
            "--avoid-family", "gemini",
            "--avoid-model", "gemini-4-neon-high",
            "--avoid-provider", "antigravity",
            "--json",
        ])
        self.assertEqual(rc_prov, 3, (res_prov, err_prov))
        self.assertIsNone(res_prov["selected"])

    def test_does_not_trigger_when_claude_is_only_failed_not_blocked(self):
        self._set_quota(claude_used=20.0, agy_claude_rem=0, agy_gemini_rem=80)
        rc, res, err = self._cli([
            "pick", "--role", "reviewer",
            "--avoid-family", "gemini",
            "--avoid-model", "gemini-4-neon-high",
            "--failed", "claude:sonnet",
            "--json",
        ])
        self.assertEqual(rc, 4, (res, err))
        self.assertIsNone(res["selected"])
        self.assertNotIn("same-family-different-model", err)


if __name__ == "__main__":
    unittest.main()
