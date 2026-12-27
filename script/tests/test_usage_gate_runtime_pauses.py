#!/usr/bin/env python3
"""Unit tests for host-local runtime pause merging in script/usage-gate.py (#3074)."""
import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
SPEC = importlib.util.spec_from_file_location("usage_gate", os.path.join(ROOT, "script", "usage-gate.py"))
ug = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ug)


class TestUsageGateRuntimePauses(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.tmp = self.tmpdir.name
        self.config_path = os.path.join(self.tmp, "usage-gate.config.json")
        self.runtime_path = os.path.join(self.tmp, "usage-gate-runtime-pauses.json")
        self.state_dir = os.path.join(self.tmp, "state")
        os.makedirs(self.state_dir, exist_ok=True)
        with open(os.path.join(ROOT, "script", "usage-gate.config.json")) as f:
            self.base_config = json.load(f)
        self.write_config(self.base_config)
        self.now = ug.datetime(2026, 12, 27, 12, 0).timestamp()
        self.healthy = {"pct": 10.0, "resets_at": self.now + 86400, "observed_at": self.now}
        self.agy = {"claude": self.healthy, "gemini-flash": self.healthy, "gemini-pro": self.healthy}
        self.readers = {
            "claude": lambda: self.healthy,
            "antigravity": lambda: self.agy,
            "cursor": lambda: self.healthy,
        }

    def tearDown(self):
        self.tmpdir.cleanup()

    def write_config(self, data):
        with open(self.config_path, "w") as f:
            json.dump(data, f)

    def write_runtime(self, payload):
        with open(self.runtime_path, "w") as f:
            if isinstance(payload, str):
                f.write(payload)
            else:
                json.dump(payload, f)

    def run_cli(self, argv, now=None):
        ts = self.now if now is None else now
        stderr = io.StringIO()
        stdout = io.StringIO()
        with mock.patch.multiple(
            ug,
            CONFIG=self.config_path,
            RUNTIME_PAUSES=self.runtime_path,
            STATE=self.state_dir,
        ), mock.patch.dict(ug.READERS, self.readers), \
                mock.patch.object(ug.time, "time", return_value=ts), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
                contextlib.redirect_stdout(stdout), \
                contextlib.redirect_stderr(stderr):
            rc = ug.main(argv)
        return rc, stdout.getvalue(), stderr.getvalue()

    def test_merges_active_runtime_pause_with_config_pause(self):
        until = self.now + 3600
        self.write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": until, "reason": "auto-paused at ceiling"}
            ],
        })
        with open(self.config_path) as f:
            before = f.read()
        rc_claude, out_claude, _ = self.run_cli(["check", "--provider", "claude"])
        rc_grok, out_grok, _ = self.run_cli(["check", "--provider", "grok"])
        with open(self.config_path) as f:
            after = f.read()

        self.assertEqual(before, after, "committed config must never be modified")
        claude_row = json.loads(out_claude)
        grok_row = json.loads(out_grok)
        self.assertEqual((rc_claude, claude_row["verdict"]), (3, "blocked"))
        self.assertEqual(claude_row["source"], self.runtime_path)
        self.assertAlmostEqual(claude_row["blocked_until"], until, places=2)
        self.assertIn("auto-paused at ceiling", claude_row["reason"])
        self.assertEqual((rc_grok, grok_row["verdict"]), (3, "blocked"))
        self.assertEqual(grok_row["source"], self.config_path)

    def test_supports_iso_timestamp_and_date_only_and_auto_expires(self):
        self.write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": "2026-12-27T13:25:00+08:00", "reason": "iso reset"},
            ],
        })
        before_reset = ug.datetime.fromisoformat("2026-12-27T13:20:00+08:00").timestamp()
        after_reset = ug.datetime.fromisoformat("2026-12-27T13:25:00+08:00").timestamp()

        rc1, out1, _ = self.run_cli(["check", "--provider", "claude"], now=before_reset)
        self.assertEqual((rc1, json.loads(out1)["verdict"]), (3, "blocked"))
        self.assertIn("iso reset", json.loads(out1)["reason"])

        self.healthy["observed_at"] = after_reset
        self.healthy["resets_at"] = after_reset + 86400
        rc2, out2, _ = self.run_cli(["check", "--provider", "claude"], now=after_reset)
        self.assertEqual((rc2, json.loads(out2)["verdict"]), (0, "allowed"))

    def test_pool_scoped_runtime_pause_blocks_only_that_pool_in_check_and_show(self):
        until = self.now + 5100
        self.write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "antigravity/claude", "until": until, "reason": "pool ceiling"}
            ],
        })
        rc_agy_claude, out_agy_claude, _ = self.run_cli(
            ["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high"]
        )
        rc_agy_neon, out_agy_neon, _ = self.run_cli(
            ["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"]
        )
        rc_show, out_show, _ = self.run_cli(["show", "--json"])

        self.assertEqual((rc_agy_claude, json.loads(out_agy_claude)["verdict"]), (3, "blocked"))
        self.assertEqual(json.loads(out_agy_claude)["source"], self.runtime_path)
        self.assertEqual((rc_agy_neon, json.loads(out_agy_neon)["verdict"]), (0, "allowed"))
        self.assertEqual(rc_show, 0)
        by_provider = {row["provider"]: row for row in json.loads(out_show)}
        self.assertEqual(by_provider["antigravity/claude"]["verdict"], "blocked")
        self.assertEqual(by_provider["antigravity/claude"]["source"], self.runtime_path)
        self.assertEqual(by_provider["antigravity/gemini-pro"]["verdict"], "allowed")
        self.assertEqual(by_provider["antigravity/gemini-flash"]["verdict"], "allowed")

    def test_whole_antigravity_pause_blocks_all_pools(self):
        self.write_runtime([{"provider": "antigravity", "until": self.now + 3600, "reason": "outage"}])
        _, out_show, _ = self.run_cli(["show", "--json"])
        by_provider = {row["provider"]: row for row in json.loads(out_show)}
        for pool in ("antigravity/claude", "antigravity/gemini-flash", "antigravity/gemini-pro"):
            self.assertEqual(by_provider[pool]["verdict"], "blocked", pool)
            self.assertEqual(by_provider[pool]["source"], self.runtime_path)

    def test_corrupt_or_invalid_runtime_pause_file_never_crashes_and_keeps_config_pauses(self):
        for bad in ("{not json", "42", '"text"', json.dumps({"schema": 1, "pauses": "nope"})):
            with self.subTest(bad=bad):
                self.write_runtime(bad)
                rc_grok, out_grok, _ = self.run_cli(["check", "--provider", "grok"])
                rc_show, out_show, err = self.run_cli(["show", "--json"])
                self.assertEqual((rc_grok, json.loads(out_grok)["verdict"]), (3, "blocked"))
                self.assertEqual(json.loads(out_grok)["source"], self.config_path)
                self.assertEqual(rc_show, 0)
                self.assertTrue(json.loads(out_show))
                self.assertIn("runtime pauses file", err)

    def test_malformed_entries_skipped_while_valid_entry_applies(self):
        self.write_runtime({
            "schema": 1,
            "pauses": [
                None,
                "claude",
                {"provider": "claude"},
                {"provider": "claude", "until": True},
                {"provider": "claude", "until": "2026-1-1"},
                {"provider": "claude", "until": float("nan")},
                {"provider": "claude", "until": self.now - 10, "reason": "expired"},
                {"provider": "claude", "until": self.now + 3600, "reason": "valid runtime pause"},
            ],
        })
        rc, out, _ = self.run_cli(["check", "--provider", "claude"])
        row = json.loads(out)
        self.assertEqual((rc, row["verdict"]), (3, "blocked"))
        self.assertIn("valid runtime pause", row["reason"])


if __name__ == "__main__":
    unittest.main()
