"""Tests for check-fleet-agents.py (#2843)."""
import importlib.util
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


if __name__ == "__main__":
    unittest.main()
