#!/usr/bin/env python3
"""Unit tests for host-local runtime pause support in script/usage-gate.py (#3074)."""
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

spec = importlib.util.spec_from_file_location("usage_gate_rp", SCRIPT)
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)

NOW = datetime(2026, 12, 27, 13, 0, 0, tzinfo=timezone(timedelta(hours=8))).timestamp()


class RuntimePausesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.pauses_path = os.path.join(self.tmp.name, "usage-gate-runtime-pauses.json")
        self.config_path = os.path.join(self.tmp.name, "usage-gate.config.json")
        with open(CONFIG_PATH, encoding="utf-8") as f:
            self.base_cfg = json.load(f)
        self._write_config(self.base_cfg)
        with open(CONFIG_PATH, "rb") as f:
            self.orig_config_bytes = f.read()

    def _write_config(self, cfg):
        with open(self.config_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)

    def _write_runtime(self, payload):
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump(payload, f)

    def test_missing_runtime_pause_file_preserves_config_pauses(self):
        with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                mock.patch.object(ug, "CONFIG", self.config_path):
            self.assertIsNone(ug.active_pause("claude", None, NOW))
            grok_pause = ug.active_pause("grok", "grok-4.7", NOW)
            self.assertIsNotNone(grok_pause)
            self.assertEqual(grok_pause["provider"], "grok")

    def test_active_iso_pause_blocks_exact_provider_and_pool_only(self):
        future = "2026-12-27T13:25:00+08:00"
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "antigravity/claude", "until": future, "reason": "429 RESOURCE_EXHAUSTED"},
            ],
        })
        with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                mock.patch.object(ug, "CONFIG", self.config_path):
            # antigravity/claude pool is blocked
            p_agy_claude = ug.active_pause("antigravity", "claude-opus-5-5-high", NOW)
            self.assertIsNotNone(p_agy_claude)
            res = ug.paused_result("antigravity/claude", p_agy_claude)
            self.assertEqual(res["verdict"], "blocked")
            self.assertTrue(res["paused"])
            self.assertTrue(res["runtime_pause"])
            self.assertEqual(res["source"], self.pauses_path)
            self.assertIn("2026-12-27T13:25:00+08:00", res["reason"])

            # pool arg and antigravity/<pool> provider form both work (used by `show`)
            self.assertIsNotNone(ug.active_pause("antigravity/claude", None, NOW))
            self.assertIsNotNone(ug.active_pause("antigravity", None, NOW, pool="claude"))
            # antigravity/gemini-pro remains allowed
            self.assertIsNone(ug.active_pause("antigravity", "gemini-4-neon-high", NOW))
            self.assertIsNone(ug.active_pause("antigravity/gemini-pro", None, NOW))
            # direct claude CLI remains allowed (match_family not set)
            self.assertIsNone(ug.active_pause("claude", "sonnet", NOW))

    def test_expired_runtime_pauses_are_ignored(self):
        past_iso = "2026-12-27T12:59:59+08:00"
        past_date = "2026-12-27"
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": past_iso, "reason": "expired iso"},
                {"provider": "antigravity/gemini-pro", "until": past_date, "reason": "expired date"},
                {"provider": "antigravity/gemini-flash", "until": NOW - 1, "reason": "expired epoch"},
            ],
        })
        with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                mock.patch.object(ug, "CONFIG", self.config_path):
            self.assertIsNone(ug.active_pause("claude", None, NOW))
            self.assertIsNone(ug.active_pause("antigravity", "gemini-4-neon-high", NOW))
            self.assertIsNone(ug.active_pause("antigravity", "gemini-3.8-flash", NOW))

    def test_merges_config_and_runtime_pauses_picks_latest_expiry(self):
        cfg = dict(self.base_cfg)
        cfg["pauses"] = [
            {"provider": "claude", "until": "2026-12-28", "reason": "config pause"},
            {"provider": "grok", "until": "2099-12-31", "reason": "owner pause"},
        ]
        self._write_config(cfg)
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": "2026-12-29T12:00:00+08:00", "reason": "runtime longer"},
            ],
        })
        with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                mock.patch.object(ug, "CONFIG", self.config_path):
            claude_p = ug.active_pause("claude", None, NOW)
            self.assertEqual(claude_p["reason"], "runtime longer")
            grok_p = ug.active_pause("grok", "grok-4.7", NOW)
            self.assertEqual(grok_p["reason"], "owner pause")

    def test_corrupt_runtime_pause_json_fails_closed(self):
        for body in ("{not valid json", "42", json.dumps({"pauses": "not-a-list"})):
            with self.subTest(body=body):
                with open(self.pauses_path, "w", encoding="utf-8") as f:
                    f.write(body)
                with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                        mock.patch.object(ug, "CONFIG", self.config_path):
                    p = ug.active_pause("claude", None, NOW)
                    self.assertIsNotNone(p)
                    res = ug.paused_result("claude", p)
                    self.assertEqual(res["verdict"], "blocked")
                    self.assertTrue(res["runtime_pause_error"])
                    self.assertEqual(res["source"], self.pauses_path)

                    # run() and main() must fail closed (exit 3) without crashing.
                    out = ug.run("claude", None, None, now=NOW)
                    self.assertEqual(out["verdict"], "blocked")
                    self.assertTrue(out["runtime_pause_error"])
                    buf = io.StringIO()
                    with redirect_stdout(buf):
                        rc = ug.main(["check", "--provider", "claude"])
                    self.assertEqual(rc, 3)

    def test_show_reflects_antigravity_runtime_pause(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat(timespec="seconds")
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "antigravity/claude", "until": future, "reason": "429 test"},
            ],
        })
        fake_pools = {
            "gemini-pro": {"pct": 20.0, "resets_at": datetime.now(timezone.utc).timestamp() + 86400, "observed_at": datetime.now(timezone.utc).timestamp()},
            "claude": {"pct": 100.0, "resets_at": datetime.now(timezone.utc).timestamp() + 7200, "observed_at": datetime.now(timezone.utc).timestamp()},
        }
        import io
        from contextlib import redirect_stdout
        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: fake_pools}), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                redirect_stdout(buf):
            rc = ug.main(["show", "--provider", "antigravity", "--json"])
        self.assertEqual(rc, 0)
        rows = json.loads(buf.getvalue())
        by_provider = {r["provider"]: r for r in rows}
        self.assertEqual(by_provider["antigravity/claude"]["verdict"], "blocked")
        self.assertTrue(by_provider["antigravity/claude"]["runtime_pause"])
        self.assertEqual(by_provider["antigravity/gemini-pro"]["verdict"], "allowed")

    def test_runtime_pause_does_not_block_healthy_multi_account_claude(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=4)).isoformat(timespec="seconds")
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": future, "reason": "stale auto-pause"},
            ],
        })
        now = datetime.now(timezone.utc).timestamp()
        accts = {
            "active": {"pct": 99.0, "resets_at": now + 5 * 86400, "observed_at": now},
            "active_id": "acct-a",
            "others": [{"id": "acct-b", "pct": 30.0, "resets_at": now + 86400, "observed_at": now}],
            "unread": [],
            "out": {"acct-a"},
        }
        with mock.patch.dict(os.environ, {"USAGE_GATE_RUNTIME_PAUSES": self.pauses_path}), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=accts), \
                mock.patch.object(ug, "claude_switch", return_value=accts["others"][0]), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                mock.patch.object(ug, "save_last_good"), \
                mock.patch.object(ug, "read_claude_json", return_value={}):
            res = ug.run("claude", None, None, now=now, role="elon")
        self.assertEqual(res["verdict"], "allowed")
        self.assertFalse(res["all_accounts_exhausted"])
        self.assertAlmostEqual(res["earliest_resets_at"], now + 86400, delta=2)

    def test_claude_combined_reports_all_exhausted_and_earliest_reset(self):
        now = datetime.now(timezone.utc).timestamp()
        accts = {
            "active": {"pct": 99.0, "resets_at": now + 5 * 86400, "observed_at": now},
            "active_id": "acct-a",
            "others": [{"id": "acct-b", "pct": 99.0, "resets_at": now + 3600, "observed_at": now}],
            "unread": [],
            "out": set(),
        }
        with mock.patch.object(ug, "orca_claude_accounts", return_value=accts):
            combined = ug.claude_combined(99.0, 0.0, now)
        self.assertTrue(combined["all_accounts_exhausted"])
        self.assertAlmostEqual(combined["earliest_resets_at"], now + 3600, delta=2)

    def test_tracked_config_is_never_modified(self):
        with open(CONFIG_PATH, "rb") as f:
            self.assertEqual(f.read(), self.orig_config_bytes)


if __name__ == "__main__":
    unittest.main()
