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
        self.fleet_pauses_path = os.path.join(self.tmp.name, "usage-gate-pauses.json")
        self.config_path = os.path.join(self.tmp.name, "usage-gate.config.json")
        with open(CONFIG_PATH, encoding="utf-8") as f:
            self.base_cfg = json.load(f)
        self._write_config(self.base_cfg)
        with open(CONFIG_PATH, "rb") as f:
            self.orig_config_bytes = f.read()
        env_patch = mock.patch.dict(os.environ, {"USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path})
        env_patch.start()
        self.addCleanup(env_patch.stop)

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

    def test_fleet_pause_file_blocks_local_and_remote_claude_and_agy(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=4)).isoformat(timespec="seconds")
        with open(self.fleet_pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "until": future, "reason": "operator quota conservation"},
            ]}, f)
        now = datetime.now(timezone.utc).timestamp()
        with mock.patch.dict(os.environ, {
                "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
                "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
                "USAGE_GATE_SSH": "",
            }), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "remote_claude_result", side_effect=AssertionError("must not bypass to remote")), \
                mock.patch.object(ug, "orca_claude_accounts", side_effect=AssertionError("must not bypass via multi-account")):
            res_local = ug.run("claude", None, None, now=now)
            res_remote = ug.run("claude", None, None, now=now, host="remote-host")
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ug.main(["check", "--provider", "claude", "--host", "remote-host"])
        self.assertEqual((res_local["verdict"], res_local["fleet_pause"]), ("blocked", True))
        self.assertEqual((res_remote["verdict"], res_remote["fleet_pause"]), ("blocked", True))
        self.assertEqual(res_remote["source"], self.fleet_pauses_path)
        self.assertEqual(rc, 3)

    def test_runtime_fleet_scope_blocks_remote_claude_and_multi_account_even_with_longer_local_pause(self):
        short_fleet = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat(timespec="seconds")
        long_local = (datetime.now(timezone.utc) + timedelta(hours=10)).isoformat(timespec="seconds")
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": short_fleet, "scope": "fleet", "reason": "fleet pause"},
                {"provider": "claude", "until": long_local, "reason": "local auto-pause"},
            ],
        })
        now = datetime.now(timezone.utc).timestamp()
        accts = {
            "active": {"pct": 99.0, "resets_at": now + 5 * 86400, "observed_at": now},
            "active_id": "acct-a",
            "others": [{"id": "acct-b", "pct": 10.0, "resets_at": now + 86400, "observed_at": now}],
            "unread": [],
            "out": {"acct-a"},
        }
        with mock.patch.dict(os.environ, {
                "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
                "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
                "USAGE_GATE_SSH": "",
            }), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=accts), \
                mock.patch.object(ug, "remote_claude_result", side_effect=AssertionError("must not bypass to remote")):
            res_local = ug.run("claude", None, None, now=now)
            res_remote = ug.run("claude", None, None, now=now, host="remote-host")
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ug.main(["check", "--provider", "claude", "--host", "remote-host"])
        self.assertEqual((res_local["verdict"], res_local["fleet_pause"], res_local["scope"]), ("blocked", True, "fleet"))
        self.assertEqual((res_remote["verdict"], res_remote["fleet_pause"], res_remote["scope"]), ("blocked", True, "fleet"))
        self.assertEqual(rc, 3)

    def test_host_local_runtime_pause_does_not_block_remote_claude(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=4)).isoformat(timespec="seconds")
        self._write_runtime({
            "schema": 1,
            "pauses": [
                {"provider": "claude", "until": future, "reason": "local only"},
            ],
        })
        now = datetime.now(timezone.utc).timestamp()
        fake_remote = {"provider": "claude", "host": "remote-host", "verdict": "allowed", "headroom": 50.0}
        with mock.patch.dict(os.environ, {
                "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
                "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
            }), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "remote_claude_result", return_value=fake_remote) as rem:
            res_remote = ug.run("claude", None, None, now=now, host="remote-host")
        rem.assert_called_once()
        self.assertEqual(res_remote["verdict"], "allowed")

    def test_corrupt_fleet_pause_json_fails_closed_for_local_and_remote(self):
        for body in ("{not valid json", "42", json.dumps({"pauses": "not-a-list"})):
            with self.subTest(body=body):
                with open(self.fleet_pauses_path, "w", encoding="utf-8") as f:
                    f.write(body)
                with mock.patch.dict(os.environ, {
                        "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
                        "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
                    }), \
                        mock.patch.object(ug, "CONFIG", self.config_path), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "remote_claude_result", side_effect=AssertionError("must fail closed")):
                    res_local = ug.run("claude", None, None, now=NOW)
                    res_remote = ug.run("claude", None, None, now=NOW, host="remote-host")
                    buf = io.StringIO()
                    with redirect_stdout(buf):
                        rc = ug.main(["check", "--provider", "claude", "--host", "remote-host"])
                self.assertEqual(res_local["verdict"], "blocked")
                self.assertTrue(res_local["fleet_pause_error"])
                self.assertEqual(res_remote["verdict"], "blocked")
                self.assertTrue(res_remote["fleet_pause_error"])
                self.assertEqual(res_remote["source"], self.fleet_pauses_path)
                self.assertEqual(rc, 3)

    def test_agent_state_dir_default_fleet_pause_path(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat(timespec="seconds")
        state_dir = os.path.join(self.tmp.name, "agent-state")
        os.makedirs(state_dir, exist_ok=True)
        path = os.path.join(state_dir, "usage-gate-pauses.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump({"pauses": [{"provider": "claude", "until": future, "reason": "agent-state pause"}]}, f)
        env = dict(os.environ)
        env.pop("USAGE_GATE_FLEET_PAUSES", None)
        env["AGENT_STATE_DIR"] = state_dir
        env["USAGE_GATE_RUNTIME_PAUSES"] = self.pauses_path
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(ug, "CONFIG", self.config_path):
            self.assertEqual(ug.fleet_pauses_path(), path)
            p = ug.active_pause("claude", None, NOW, include_runtime=False)
            self.assertIsNotNone(p)
            self.assertEqual(p["_source"], path)

    def test_pool_cooldown_blocks_claude_without_blocking_antigravity_or_other_pool(self):
        pools_path = os.path.join(self.tmp.name, "claude-pool-cooldowns.json")
        state_dir = os.path.join(self.tmp.name, "ug-state")
        pool_1 = "11111111-1111-1111-1111-111111111111"
        pool_2 = "22222222-2222-2222-2222-222222222222"
        now = datetime.now(timezone.utc).timestamp()
        fut = now + 7200
        for host, pct, org in (("pool1-a", 20.0, pool_1), ("pool2-a", 55.0, pool_2)):
            host_dir = os.path.join(state_dir, "hosts", host.lower())
            os.makedirs(host_dir, exist_ok=True)
            with open(os.path.join(host_dir, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
                json.dump({
                    "_written_at": int(now),
                    "org_uuid": org,
                    "seven_day": {"used_percentage": pct, "resets_at": fut},
                }, f)
        agy_pools = {"gemini-pro": {"pct": 15.0, "resets_at": fut, "observed_at": now}}
        with mock.patch.dict(os.environ, {
                "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
                "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
                "USAGE_GATE_CLAUDE_POOLS": pools_path,
            }), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.object(ug, "STATE", state_dir), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
                mock.patch.object(ug, "read_claude_json", return_value={}), \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: agy_pools}):
            ug.record_claude_pool_cooldown(pool_1, until=fut, reason="monthly spend limit", now=now)
            p1_claude = ug.run("claude", None, 99.0, now=now, host="pool1-a")
            p2_claude = ug.run("claude", None, 99.0, now=now, host="pool2-a")
            p1_agy = ug.run("antigravity", None, 90.0, now=now, model="gemini-4-neon-high", host="pool1-a")
        self.assertEqual((p1_claude["verdict"], p1_claude["pool_blocked"], p1_claude["org_uuid"]),
                         ("blocked", True, pool_1))
        self.assertEqual((p2_claude["verdict"], p2_claude["org_uuid"]), ("allowed", pool_2))
        self.assertEqual(p1_agy["verdict"], "allowed")

    def test_corrupt_pool_cooldown_json_fails_closed_even_without_runtime_pauses(self):
        pools_path = os.path.join(self.tmp.name, "claude-pool-cooldowns.json")
        with open(pools_path, "w", encoding="utf-8") as f:
            f.write("{corrupt")
        now = datetime.now(timezone.utc).timestamp()
        with mock.patch.dict(os.environ, {
                "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
                "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
                "USAGE_GATE_CLAUDE_POOLS": pools_path,
            }), \
                mock.patch.object(ug, "CONFIG", self.config_path), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "remote_claude_result", side_effect=AssertionError("must fail closed")):
            res = ug.run("claude", None, 99.0, now=now, host="pool1-a")
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ug.main(["check", "--provider", "claude", "--host", "pool1-a"])
        self.assertEqual((res["verdict"], res["pool_cooldown_error"], rc), ("blocked", True, 3))


if __name__ == "__main__":
    unittest.main()
