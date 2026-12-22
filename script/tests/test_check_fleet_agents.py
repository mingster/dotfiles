"""Tests for check-fleet-agents.py (#2843)."""
import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "cfa", os.path.join(os.path.dirname(__file__), "..", "check-fleet-agents.py"))
cfa = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cfa)

NOW = 1_000_000_000.0


def _make_config(tmp, hosts):
    cfg = {"host_caps": {h: 4 for h in hosts}}
    path = os.path.join(tmp, "fleet-config.json")
    with open(path, "w") as f:
        json.dump(cfg, f)
    return path


class HostCapsLoading(unittest.TestCase):
    def test_reads_host_caps_from_fleet_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["host-a", "host-b"])
            caps = cfa._host_caps(cfg)
        self.assertIn("host-a", caps)
        self.assertIn("host-b", caps)

    def test_missing_config_returns_empty(self):
        self.assertEqual(cfa._host_caps("/nonexistent/path.json"), {})

    def test_empty_config_returns_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "fleet.json")
            with open(path, "w") as f:
                json.dump({}, f)
            self.assertEqual(cfa._host_caps(path), {})


class ThrottleLogic(unittest.TestCase):
    def test_host_probed_recently_is_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["host-a"])
            state = {"host-a": {"at": NOW - 60}}  # only 60s ago
            results, _, alerts = cfa.run_probes(
                {"host-a": 4}, cfg, tmp, state, NOW, force=False)
        self.assertEqual(results, [])

    def test_host_due_is_probed(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["host-a"])
            state = {"host-a": {"at": NOW - 2 * cfa.PROBE_EVERY}}
            called = []
            def fake_probe_host(host, config_path, now):
                called.append(host)
                return {"host": host, "at": now, "claude": {"verdict": "allowed"},
                        "agy_usable": True, "alerts": []}
            with mock.patch.object(cfa, "probe_host", fake_probe_host):
                results, _, alerts = cfa.run_probes(
                    {"host-a": 4}, cfg, tmp, state, NOW, force=False)
        self.assertIn("host-a", called)

    def test_force_probes_regardless_of_last_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["host-b"])
            state = {"host-b": {"at": NOW - 60}}  # recent, normally skipped
            called = []
            def fake_probe_host(host, config_path, now):
                called.append(host)
                return {"host": host, "at": now, "claude": {"verdict": "allowed"},
                        "agy_usable": True, "alerts": []}
            with mock.patch.object(cfa, "probe_host", fake_probe_host):
                results, _, alerts = cfa.run_probes(
                    {"host-b": 4}, cfg, tmp, state, NOW, force=True)
        self.assertIn("host-b", called)


class AlertDetection(unittest.TestCase):
    def _probe(self, claude_payload, agy_usable):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["test-host"])
            with mock.patch.object(cfa, "check_claude", return_value=claude_payload), \
                    mock.patch.object(cfa, "check_agy", return_value=agy_usable):
                return cfa.probe_host("test-host", cfg, NOW)

    def test_account_mismatch_alert(self):
        result = self._probe(
            {"verdict": "allowed", "account_mismatch": True,
             "account_mismatch_hint": "resets_at differs from peer"},
            True)
        self.assertIn("account_mismatch", result["alerts"])

    def test_agy_unavailable_alert(self):
        result = self._probe({"verdict": "allowed"}, False)
        self.assertIn("agy_unavailable", result["alerts"])

    def test_claude_unknown_alert(self):
        result = self._probe({"verdict": "unknown"}, True)
        self.assertIn("claude_unknown", result["alerts"])

    def test_healthy_host_no_alerts(self):
        result = self._probe({"verdict": "allowed"}, True)
        self.assertEqual(result["alerts"], [])

    def test_failed_claude_check_alert(self):
        result = self._probe(None, True)
        self.assertIn("claude_check_failed", result["alerts"])


class StateFile(unittest.TestCase):
    def test_state_persisted_after_probe(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["host-c"])
            state = {}
            def fake_probe_host(host, config_path, now):
                return {"host": host, "at": now, "claude": {"verdict": "allowed"},
                        "agy_usable": True, "alerts": []}
            with mock.patch.object(cfa, "probe_host", fake_probe_host):
                _, new_state, _ = cfa.run_probes(
                    {"host-c": 4}, cfg, tmp, state, NOW, force=True)
            cfa._write_state(tmp, new_state)
            loaded = cfa._read_state(tmp)
        self.assertIn("host-c", loaded)
        self.assertAlmostEqual(loaded["host-c"]["at"], NOW)


class PublishToStale(unittest.TestCase):
    def test_publishes_to_stale_same_org_peer(self):
        with tempfile.TemporaryDirectory() as tmp:
            # write a fresh local reading with org_uuid
            local_body = {
                "_written_at": int(NOW),
                "org_uuid": "org-x",
                "seven_day": {"used_percentage": 30.0, "resets_at": NOW + 86400},
            }
            os.makedirs(tmp, exist_ok=True)
            with open(os.path.join(tmp, "claude-rate-limits.json"), "w") as f:
                json.dump(local_body, f)
            # write a stale peer cache (same org)
            peer_dir = os.path.join(tmp, "hosts", "stale-peer")
            os.makedirs(peer_dir, exist_ok=True)
            peer_body = {
                "_written_at": int(NOW - 20 * 60),  # 20 min old = stale
                "org_uuid": "org-x",
                "seven_day": {"used_percentage": 25.0, "resets_at": NOW + 86400},
            }
            with open(os.path.join(peer_dir, "claude-rate-limits.json"), "w") as f:
                json.dump(peer_body, f)
            with mock.patch.object(cfa, "_run", return_value=("", 0)):
                result = cfa.publish_to_stale(tmp, NOW)
            self.assertIn("stale-peer", result)

    def _publish_without_local_org(self, claude_json):
        """statusline.sh writes the local reading without org_uuid; the peer cache has org-x."""
        with tempfile.TemporaryDirectory() as tmp:
            week = {"used_percentage": 30.0, "resets_at": NOW + 86400}
            peer_dir = os.path.join(tmp, "hosts", "stale-peer")
            os.makedirs(peer_dir)
            with open(os.path.join(tmp, "claude-rate-limits.json"), "w") as f:
                json.dump({"_written_at": int(NOW), "seven_day": week}, f)
            with open(os.path.join(peer_dir, "claude-rate-limits.json"), "w") as f:
                json.dump({"_written_at": int(NOW - 20 * 60), "org_uuid": "org-x", "seven_day": week}, f)
            if claude_json is not None:
                with open(os.path.join(tmp, ".claude.json"), "w") as f:
                    f.write(claude_json)
            with mock.patch.dict(os.environ, {"HOME": tmp}), \
                    mock.patch.object(cfa, "_run", return_value=("", 0)):
                return cfa.publish_to_stale(tmp, NOW)

    def test_local_org_falls_back_to_claude_json(self):
        self.assertEqual(self._publish_without_local_org(
            '{"oauthAccount": {"organizationUuid": "org-x"}}'), ["stale-peer"])

    def test_no_publish_when_local_org_differs_or_is_unknown(self):
        for claude_json in ('{"oauthAccount": {"organizationUuid": "org-y"}}',
                            '{"oauthAccount": null}', "[]", "not json", None):
            with self.subTest(claude_json=claude_json):
                self.assertEqual(self._publish_without_local_org(claude_json), [])

    def test_skips_fresh_peer(self):
        with tempfile.TemporaryDirectory() as tmp:
            local_body = {
                "_written_at": int(NOW),
                "org_uuid": "org-x",
                "seven_day": {"used_percentage": 30.0, "resets_at": NOW + 86400},
            }
            with open(os.path.join(tmp, "claude-rate-limits.json"), "w") as f:
                json.dump(local_body, f)
            peer_dir = os.path.join(tmp, "hosts", "fresh-peer")
            os.makedirs(peer_dir, exist_ok=True)
            peer_body = {
                "_written_at": int(NOW - 5 * 60),  # 5 min old = still fresh
                "org_uuid": "org-x",
                "seven_day": {"used_percentage": 25.0, "resets_at": NOW + 86400},
            }
            with open(os.path.join(peer_dir, "claude-rate-limits.json"), "w") as f:
                json.dump(peer_body, f)
            result = cfa.publish_to_stale(tmp, NOW)
            self.assertEqual(result, [])

    def test_skips_mismatched_org_peer(self):
        with tempfile.TemporaryDirectory() as tmp:
            local_body = {
                "_written_at": int(NOW),
                "org_uuid": "org-x",
                "seven_day": {"used_percentage": 30.0, "resets_at": NOW + 86400},
            }
            with open(os.path.join(tmp, "claude-rate-limits.json"), "w") as f:
                json.dump(local_body, f)
            peer_dir = os.path.join(tmp, "hosts", "other-org-peer")
            os.makedirs(peer_dir, exist_ok=True)
            peer_body = {
                "_written_at": int(NOW - 20 * 60),
                "org_uuid": "org-y",  # different org
                "seven_day": {"used_percentage": 25.0, "resets_at": NOW + 86400},
            }
            with open(os.path.join(peer_dir, "claude-rate-limits.json"), "w") as f:
                json.dump(peer_body, f)
            result = cfa.publish_to_stale(tmp, NOW)
            self.assertEqual(result, [])

    def _state(self, tmp, local=None, **peers):
        """Write the local cache and one cache per peer; a body that is not a dict is written as it is."""
        week = {"used_percentage": 30.0, "resets_at": NOW + 86400}
        base = {"_written_at": NOW, "org_uuid": "org-x", "seven_day": week}
        for path, body in [("", local or {})] + [("hosts/" + p, b) for p, b in peers.items()]:
            os.makedirs(os.path.join(tmp, path), exist_ok=True)
            with open(os.path.join(tmp, path, "claude-rate-limits.json"), "w") as f:
                json.dump({**base, **body} if isinstance(body, dict) else body, f)

    def _published(self, tmp, **kwargs):
        with mock.patch.object(cfa, "_run", return_value=("", 0)) as run:
            return cfa.publish_to_stale(tmp, NOW, **kwargs), run

    def test_target_hosts_limits_the_publish_and_passes_the_state_dir(self):
        stale = {"_written_at": NOW - 1200}
        with tempfile.TemporaryDirectory() as tmp:
            self._state(tmp, mini1=stale, mini2=stale)
            published, run = self._published(tmp, target_hosts=["Mini1"])
        self.assertEqual(published, ["Mini1"])
        self.assertEqual(run.call_args.args[0][-3:], ["publish", "--host", "Mini1"])
        self.assertEqual(run.call_args.kwargs["env"]["USAGE_GATE_STATE"], tmp)
        self.assertEqual(run.call_count, 1)

    def test_malformed_caches_do_not_crash(self):
        with tempfile.TemporaryDirectory() as tmp:
            self._state(tmp, list_peer=[1], text_peer="x", garbage_peer={"_written_at": "garbage"},
                        none_peer={"_written_at": None}, future_peer={"_written_at": NOW + 9999})
            self.assertEqual(sorted(self._published(tmp)[0]), ["future_peer", "garbage_peer", "none_peer"])
            for local in ([1], "x", {"_written_at": "garbage"}, {"_written_at": {}},
                          {"_written_at": NOW + 9999}, {"_written_at": NOW - 1200}):
                with self.subTest(local=local):
                    self._state(tmp, local=local)
                    self.assertEqual(self._published(tmp)[0], [])

    def test_single_host_mode_publishes_to_that_host_only(self):
        """fleet-watch always calls with --host, so this is the only automatic publish."""
        healthy = {"host": "mini1", "at": NOW, "claude": {"verdict": "allowed"}, "agy_usable": True, "alerts": []}
        with tempfile.TemporaryDirectory() as tmp:
            cfg = _make_config(tmp, ["mini1", "mini2"])
            stale = {"_written_at": NOW - 1200}
            self._state(tmp, mini1=stale, mini2=stale)
            out = io.StringIO()
            with mock.patch.object(cfa, "probe_host", return_value=healthy), \
                    mock.patch.object(cfa.time, "time", return_value=NOW), \
                    mock.patch.object(cfa, "_run", return_value=("", 0)), \
                    contextlib.redirect_stdout(out):
                rc = cfa.main(["--host", "mini1", "--state", tmp, "--fleet-config", cfg, "--json"])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out.getvalue())["published_to"], ["mini1"])


class FleetConfigPathDiscovery(unittest.TestCase):
    def test_fleet_config_preferred_over_fleet_pull(self):
        with tempfile.TemporaryDirectory() as tmp:
            fleet_cfg = os.path.join(tmp, "fleet-config.json")
            fleet_pull = os.path.join(tmp, "fleet-pull.json")
            with open(fleet_cfg, "w") as f:
                f.write("{}")
            with open(fleet_pull, "w") as f:
                f.write("{}")
            with mock.patch.dict(os.environ, {"AGENT_STATE_DIR": tmp},
                                 clear=False):
                os.environ.pop("FLEET_WATCH_CONFIG", None)  # patch.dict restores it
                result = cfa._fleet_config_path()
        self.assertEqual(result, fleet_cfg)

    def test_env_override_wins(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = os.path.join(tmp, "my-config.json")
            with open(cfg, "w") as f:
                f.write("{}")
            with mock.patch.dict(os.environ, {"FLEET_WATCH_CONFIG": cfg},
                                 clear=False):
                result = cfa._fleet_config_path()
        self.assertEqual(result, cfg)


if __name__ == "__main__":
    unittest.main()
