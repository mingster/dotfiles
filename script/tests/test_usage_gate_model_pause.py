#!/usr/bin/env python3
"""Unit tests for model-scoped Claude pauses in script/usage-gate.py (#3212)."""
import importlib.util
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from unittest import mock

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.py")
CONFIG_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.config.json")
PRESETS_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".orca", "presets.json")

spec = importlib.util.spec_from_file_location("usage_gate_mp", SCRIPT)
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)

NOW = datetime(2026, 12, 29, 15, 0, 0, tzinfo=timezone(timedelta(hours=8))).timestamp()
FUTURE_ISO = "2027-01-04T03:00:00+08:00"
PAST_ISO = "2026-12-29T14:59:59+08:00"
FABLE_REASON = "Fable weekly limit reached"


class ClaudeModelPauseTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state_dir = os.path.join(self.tmp.name, "state")
        os.makedirs(self.state_dir, exist_ok=True)
        self.runtime_pauses = os.path.join(self.tmp.name, "usage-gate-runtime-pauses.json")
        self.fleet_pauses = os.path.join(self.tmp.name, "usage-gate-pauses.json")
        self.pools_path = os.path.join(self.tmp.name, "claude-pool-cooldowns.json")
        self.config_path = os.path.join(self.tmp.name, "usage-gate.config.json")
        self.telemetry_path = os.path.join(self.tmp.name, "no-host-telemetry.json")
        with open(CONFIG_PATH, encoding="utf-8") as f:
            self.base_cfg = json.load(f)
        with open(self.config_path, "w", encoding="utf-8") as f:
            json.dump(self.base_cfg, f)

        self.claude_ok = {"pct": 63.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW}
        self.agy_ok = {
            "gemini-pro": {"pct": 15.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
            "gemini-flash": {"pct": 10.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
            "claude": {"pct": 20.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
        }
        self.agy_blocked = {
            "gemini-pro": {"pct": 100.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
            "gemini-flash": {"pct": 100.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
            "claude": {"pct": 100.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
        }

    def _write_json(self, path, payload):
        with open(path, "w", encoding="utf-8") as f:
            json.dump(payload, f)

    def _env_and_patches(self, now=NOW, agy=None, presets=PRESETS_PATH, accts=None):
        agy_pools = self.agy_ok if agy is None else agy
        env = {
            "USAGE_GATE_RUNTIME_PAUSES": self.runtime_pauses,
            "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses,
            "USAGE_GATE_CLAUDE_POOLS": self.pools_path,
            "USAGE_GATE_PRESETS": presets,
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_ORCA": "false",
            "USAGE_GATE_SSH": "",
            "HOST_TELEMETRY_FILE": self.telemetry_path,
        }
        return [
            mock.patch.dict(os.environ, env),
            mock.patch.object(ug, "CONFIG", self.config_path),
            mock.patch.object(ug, "STATE", self.state_dir),
            mock.patch.object(ug, "this_host", return_value="coord"),
            mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)),
            mock.patch.object(ug, "orca_claude_accounts", return_value=accts),
            mock.patch.object(ug, "claude_switch", return_value=None),
            mock.patch.object(ug, "read_claude_json", return_value={}),
            mock.patch.object(ug, "antigravity_models", return_value=None),
            mock.patch.object(ug, "live_workers", return_value=[]),
            mock.patch.object(ug.time, "time", return_value=now),
            mock.patch.dict(ug.READERS, {
                "claude": lambda: dict(self.claude_ok),
                "antigravity": lambda: dict(agy_pools),
            }),
        ]

    def _with_stack(self, patches, fn):
        from contextlib import ExitStack
        with ExitStack() as stack:
            for p in patches:
                stack.enter_context(p)
            return fn()

    def _run_cli(self, argv, **patch_kw):
        buf = io.StringIO()
        err = io.StringIO()

        def call():
            from contextlib import redirect_stderr
            with redirect_stdout(buf), redirect_stderr(err):
                return ug.main(argv)

        rc = self._with_stack(self._env_and_patches(**patch_kw), call)
        return rc, buf.getvalue(), err.getvalue()

    def test_check_blocks_paused_fable_and_allows_opus_sonnet_and_provider(self):
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON}],
        })
        for model in ("fable", "claude-fable-5-2-high", "Fable"):
            with self.subTest(blocked_model=model):
                rc, out, _ = self._run_cli(["check", "--provider", "claude", "--model", model])
                data = json.loads(out)
                self.assertEqual(rc, 3)
                self.assertEqual(data["verdict"], "blocked")
                self.assertTrue(data["paused"])
                self.assertIn(FUTURE_ISO, data["reason"])
                self.assertIn(FABLE_REASON, data["reason"])
                self.assertEqual(data["model"], "fable")

        for model in ("opus", "claude-opus-5-5-high", "sonnet", "haiku", None):
            with self.subTest(allowed_model=model):
                argv = ["check", "--provider", "claude"] + (["--model", model] if model else [])
                rc, out, _ = self._run_cli(argv)
                data = json.loads(out)
                self.assertEqual(rc, 0)
                self.assertEqual(data["verdict"], "allowed")

    def test_pick_skips_paused_fable_across_roles_and_selects_opus(self):
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON}],
        })
        # Roles where Claude Fable is in the chain: must skip paused fable and pick opus.
        for role, extra_args in (
            ("secops-finops", []),
            ("qa-sdet", []),
            ("qa-sdet", ["--avoid-family", "gemini"]),
            ("qa-sdet", ["--sensitive"]),
            ("reviewer_strong", []),
            ("reviewer_strong", ["--avoid-family", "gemini"]),
            ("reviewer_strong", ["--sensitive"]),
        ):
            with self.subTest(role=role, extra=extra_args):
                rc, out, _ = self._run_cli(["pick", "--role", role, "--json", *extra_args])
                self.assertEqual(rc, 0)
                res = json.loads(out)
                self.assertEqual((res["selected"]["provider"], res["selected"]["model"]), ("claude", "opus"))
                by_model = {(c["provider"], c["model"]): c for c in res["candidates"]}
                self.assertEqual(by_model[("claude", "fable")]["verdict"], "blocked")
                self.assertIn(FABLE_REASON, by_model[("claude", "fable")]["reason"])
                self.assertEqual(by_model[("claude", "opus")]["verdict"], "allowed")

        # architect-pm never includes fable (#3216): routine picks Neon high (or Opus when agy blocked),
        # --tier strong picks Opus high directly.
        rc_a, out_a, _ = self._run_cli(["pick", "--role", "architect-pm", "--json"])
        self.assertEqual(rc_a, 0)
        res_a = json.loads(out_a)
        self.assertEqual((res_a["selected"]["provider"], res_a["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))
        self.assertNotIn("fable", [c["model"] for c in res_a["candidates"]])

        rc_as, out_as, _ = self._run_cli(["pick", "--role", "architect-pm", "--tier", "strong", "--json"])
        self.assertEqual(rc_as, 0)
        res_as = json.loads(out_as)
        self.assertEqual((res_as["selected"]["provider"], res_as["selected"]["model"]), ("claude", "opus"))
        self.assertNotIn("fable", [c["model"] for c in res_as["candidates"]])

        # Roles that prefer Antigravity Gemini first (elon, --tier strong): when Antigravity is
        # blocked, they fall through to Claude, skip paused fable, and select opus.
        for label, argv in (
            ("elon", ["pick", "--role", "elon", "--json"]),
            ("tier-strong", ["pick", "--role", "fullstack-dev", "--tier", "strong", "--json"]),
        ):
            with self.subTest(role=label):
                rc, out, _ = self._run_cli(argv, agy=self.agy_blocked)
                self.assertEqual(rc, 0)
                res = json.loads(out)
                self.assertEqual((res["selected"]["provider"], res["selected"]["model"]), ("claude", "opus"))
                by_model = {(c["provider"], c["model"]): c for c in res["candidates"]}
                self.assertEqual(by_model[("claude", "fable")]["verdict"], "blocked")

    def test_pick_cascades_fable_opus_sonnet_fallback_and_haiku(self):
        custom_presets = os.path.join(self.tmp.name, "presets.json")
        self._write_json(custom_presets, {
            "roles": {
                "secops-finops": {
                    "tier": "strong",
                    "chain": [
                        {"provider": "claude", "model": "fable", "effort": "high"},
                        {"provider": "claude", "model": "opus", "effort": "high"},
                        {"provider": "claude", "model": "sonnet", "effort": "high"},
                        {"provider": "antigravity", "model": "gemini-4-neon-high"},
                    ],
                },
                "reviewer_light": {
                    "tier": "light",
                    "chain": [
                        {"provider": "claude", "model": "haiku"},
                        {"provider": "antigravity", "model": "gemini-helium-high"},
                    ],
                },
            }
        })
        # Pause fable + opus -> selects sonnet
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [
                {"provider": "claude/fable", "until": FUTURE_ISO, "reason": "fable out"},
                {"provider": "claude/opus", "until": FUTURE_ISO, "reason": "opus out"},
            ],
        })
        rc, out, _ = self._run_cli(["pick", "--role", "secops-finops", "--json"], presets=custom_presets)
        self.assertEqual(rc, 0)
        res = json.loads(out)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]), ("claude", "sonnet"))

        # Pause sonnet too -> falls back to antigravity
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [
                {"provider": "claude/fable", "until": FUTURE_ISO, "reason": "fable out"},
                {"provider": "claude/opus", "until": FUTURE_ISO, "reason": "opus out"},
                {"provider": "claude/sonnet", "until": FUTURE_ISO, "reason": "sonnet out"},
            ],
        })
        rc, out, _ = self._run_cli(["pick", "--role", "secops-finops", "--json"], presets=custom_presets)
        self.assertEqual(rc, 0)
        res = json.loads(out)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                         ("antigravity", "gemini-4-neon-high"))

        # Pause haiku -> reviewer_light skips haiku to antigravity
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/haiku", "until": FUTURE_ISO, "reason": "haiku out"}],
        })
        rc, out, _ = self._run_cli(["pick", "--role", "reviewer_light", "--json"], presets=custom_presets)
        self.assertEqual(rc, 0)
        res = json.loads(out)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]),
                         ("antigravity", "gemini-helium-high"))

    def test_qa_sdet_same_family_fallback_skips_paused_fable_and_picks_opus(self):
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON}],
        })
        rc, out, _ = self._run_cli(
            ["pick", "--role", "qa-sdet", "--avoid-family", "claude", "--json"],
            agy=self.agy_blocked,
        )
        self.assertEqual(rc, 0)
        res = json.loads(out)
        self.assertEqual((res["selected"]["provider"], res["selected"]["model"]), ("claude", "opus"))
        self.assertTrue(res["selected"].get("same_family_fallback"))

    def test_local_model_pause_not_bypassed_by_multi_account_headroom(self):
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON}],
        })
        accts = {
            "active": {"pct": 63.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW},
            "active_id": "acct-a",
            "others": [{"id": "acct-b", "pct": 30.0, "resets_at": NOW + 5 * 86400, "observed_at": NOW}],
            "unread": [],
            "out": set(),
        }
        rc_f, out_f, _ = self._run_cli(["check", "--provider", "claude", "--model", "fable"], accts=accts)
        rc_o, out_o, _ = self._run_cli(["check", "--provider", "claude", "--model", "opus"], accts=accts)
        self.assertEqual((rc_f, json.loads(out_f)["verdict"]), (3, "blocked"))
        self.assertEqual((rc_o, json.loads(out_o)["verdict"]), (0, "allowed"))

    def test_fleet_scoped_model_pause_applies_to_remote_host_from_both_files(self):
        remote_dir = os.path.join(self.state_dir, "hosts", "worker-2")
        os.makedirs(remote_dir, exist_ok=True)
        self._write_json(os.path.join(remote_dir, "claude-rate-limits.json"), {
            "_written_at": int(NOW),
            "seven_day": {"used_percentage": 63.0, "resets_at": NOW + 5 * 86400},
        })

        for source_name, write_fn in (
            ("runtime-fleet-scope", lambda: self._write_json(self.runtime_pauses, {
                "schema": 1,
                "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "scope": "fleet", "reason": FABLE_REASON}],
            })),
            ("agent-state-fleet-file", lambda: (
                os.path.exists(self.runtime_pauses) and os.unlink(self.runtime_pauses),
                self._write_json(self.fleet_pauses, {
                    "schema": 1,
                    "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON}],
                }),
            )),
        ):
            with self.subTest(source=source_name):
                write_fn()
                rc_f, out_f, _ = self._run_cli(
                    ["check", "--provider", "claude", "--model", "fable", "--host", "worker-2"]
                )
                data_f = json.loads(out_f)
                self.assertEqual(rc_f, 3)
                self.assertEqual(data_f["verdict"], "blocked")
                self.assertTrue(data_f["fleet_pause"])
                self.assertEqual(data_f["scope"], "fleet")

                rc_o, out_o, _ = self._run_cli(
                    ["check", "--provider", "claude", "--model", "opus", "--host", "worker-2"]
                )
                self.assertEqual((rc_o, json.loads(out_o)["verdict"]), (0, "allowed"))

                rc_p, out_p, _ = self._run_cli(
                    ["pick", "--role", "secops-finops", "--host", "worker-2", "--json"]
                )
                res_p = json.loads(out_p)
                self.assertEqual(rc_p, 0)
                self.assertEqual((res_p["selected"]["provider"], res_p["selected"]["model"]), ("claude", "opus"))

    def test_host_local_model_pause_does_not_block_remote_host(self):
        remote_dir = os.path.join(self.state_dir, "hosts", "worker-2")
        os.makedirs(remote_dir, exist_ok=True)
        self._write_json(os.path.join(remote_dir, "claude-rate-limits.json"), {
            "_written_at": int(NOW),
            "seven_day": {"used_percentage": 63.0, "resets_at": NOW + 5 * 86400},
        })
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": "local only"}],
        })
        rc, out, _ = self._run_cli(["check", "--provider", "claude", "--model", "fable", "--host", "worker-2"])
        self.assertEqual((rc, json.loads(out)["verdict"]), (0, "allowed"))

    def test_show_displays_active_claude_model_pause_while_keeping_claude_allowed(self):
        self._write_json(self.fleet_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON}],
        })
        rc_json, out_json, _ = self._run_cli(["show", "--json"])
        self.assertEqual(rc_json, 0)
        rows = json.loads(out_json)
        by_provider = {r["provider"]: r for r in rows}
        self.assertEqual(by_provider["claude"]["verdict"], "allowed")
        self.assertIn("claude/fable", by_provider)
        self.assertEqual(by_provider["claude/fable"]["verdict"], "blocked")
        self.assertTrue(by_provider["claude/fable"]["paused"])
        self.assertIn(FUTURE_ISO, by_provider["claude/fable"]["reason"])
        self.assertIn(FABLE_REASON, by_provider["claude/fable"]["reason"])

        rc_txt, out_txt, _ = self._run_cli(["show"])
        self.assertEqual(rc_txt, 0)
        self.assertRegex(out_txt, r"(?m)^claude\s+allowed\b")
        self.assertRegex(out_txt, r"(?m)^claude/fable\s+blocked\b")
        self.assertIn(FUTURE_ISO, out_txt)
        self.assertIn(FABLE_REASON, out_txt)

        # Fleet-scoped model pause appears on --host <remote>; host-local does not.
        remote_dir = os.path.join(self.state_dir, "hosts", "worker-2")
        os.makedirs(remote_dir, exist_ok=True)
        self._write_json(os.path.join(remote_dir, "claude-rate-limits.json"), {
            "_written_at": int(NOW),
            "seven_day": {"used_percentage": 63.0, "resets_at": NOW + 5 * 86400},
        })
        rc_rem, out_rem, _ = self._run_cli(["show", "--provider", "claude", "--host", "worker-2", "--json"])
        self.assertEqual(rc_rem, 0)
        rem_by_provider = {r["provider"]: r for r in json.loads(out_rem)}
        self.assertEqual(rem_by_provider["claude"]["verdict"], "allowed")
        self.assertEqual(rem_by_provider["claude/fable"]["verdict"], "blocked")
        self.assertEqual(rem_by_provider["claude/fable"]["host"], "worker-2")

        os.unlink(self.fleet_pauses)
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [{"provider": "claude/fable", "until": FUTURE_ISO, "reason": "local only"}],
        })
        rc_rem_local, out_rem_local, _ = self._run_cli(["show", "--provider", "claude", "--host", "worker-2", "--json"])
        self.assertEqual(rc_rem_local, 0)
        rem_local = json.loads(out_rem_local)
        self.assertIsInstance(rem_local, dict)
        self.assertEqual((rem_local["provider"], rem_local["verdict"]), ("claude", "allowed"))

    def test_expired_model_pause_lifts_automatically(self):
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [
                {"provider": "claude/fable", "until": PAST_ISO, "reason": "expired iso"},
                {"provider": "claude/opus", "until": "2026-12-29", "reason": "expired date"},
                {"provider": "claude/sonnet", "until": NOW - 1, "reason": "expired epoch"},
            ],
        })
        rc_c, out_c, _ = self._run_cli(["check", "--provider", "claude", "--model", "fable"])
        self.assertEqual((rc_c, json.loads(out_c)["verdict"]), (0, "allowed"))

        rc_p, out_p, _ = self._run_cli(["pick", "--role", "secops-finops", "--json"])
        res_p = json.loads(out_p)
        self.assertEqual(rc_p, 0)
        self.assertEqual((res_p["selected"]["provider"], res_p["selected"]["model"]), ("claude", "fable"))

        rc_s, out_s, _ = self._run_cli(["show", "--json"])
        self.assertEqual(rc_s, 0)
        providers = [r["provider"] for r in json.loads(out_s)]
        self.assertIn("claude", providers)
        self.assertNotIn("claude/fable", providers)

    def test_corrupt_pause_json_still_fails_closed(self):
        for label, target in (("runtime", self.runtime_pauses), ("fleet", self.fleet_pauses)):
            for body in ("{corrupt json", "42", json.dumps({"pauses": "not-a-list"})):
                with self.subTest(source=label, body=body):
                    for path in (self.runtime_pauses, self.fleet_pauses):
                        if os.path.exists(path):
                            os.unlink(path)
                    with open(target, "w", encoding="utf-8") as f:
                        f.write(body)
                    for model in ("fable", "opus"):
                        rc, out, _ = self._run_cli(["check", "--provider", "claude", "--model", model])
                        data = json.loads(out)
                        self.assertEqual(rc, 3)
                        self.assertEqual(data["verdict"], "blocked")
                        self.assertTrue(data["paused"])
                    rc_p, out_p, _ = self._run_cli(["pick", "--role", "architect-pm", "--json"])
                    self.assertEqual(rc_p, 3)
                    self.assertIsNone(json.loads(out_p)["selected"])

    def test_blocked_gemini_and_paused_opus_fail_closed_without_falling_back_to_paused_fable_or_grok(self):
        self._write_json(self.runtime_pauses, {
            "schema": 1,
            "pauses": [
                {"provider": "claude/opus", "until": FUTURE_ISO, "reason": "opus paused"},
                {"provider": "claude/fable", "until": FUTURE_ISO, "reason": FABLE_REASON},
            ],
        })
        for argv in (
            ["pick", "--role", "architect-pm", "--json"],
            ["pick", "--role", "architect-pm", "--tier", "strong", "--json"],
            ["pick", "--role", "qa-sdet", "--json"],
            ["pick", "--role", "reviewer_strong", "--json"],
        ):
            with self.subTest(argv=argv):
                rc, out, _ = self._run_cli(argv, agy=self.agy_blocked)
                res = json.loads(out)
                self.assertEqual((rc, res["queue"], res["selected"]), (3, True, None))
                self.assertNotIn("grok", [c["provider"] for c in res["candidates"]])


if __name__ == "__main__":
    unittest.main()
