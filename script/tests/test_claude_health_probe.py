"""Tests for claude_health_probe_notices in fleet-watch.py (#2843)."""
import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_753_000_000.0


def _probe_payload(host, alerts=None):
    return {"probed": [{"host": host, "alerts": alerts or [],
                        "claude": {"verdict": "allowed"}, "agy_usable": True}]}


class ClaudeHealthProbeNotices(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.cfa = str(Path(SCRIPT).parent / 'check-fleet-agents.py')

    def _config(self, hosts):
        return {"host_caps": {h: 4 for h in hosts}, "_config_path": "/fake/fleet-config.json"}

    def _fake_cfa(self, exists=True):
        m = mock.MagicMock()
        m.is_file.return_value = exists
        return m

    def test_no_check_fleet_agents_returns_empty(self):
        config = self._config(["host-a"])
        state = {}
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa(exists=False)):
            result = fw.claude_health_probe_notices(config, state, NOW)
        self.assertEqual(result, [])

    def test_account_mismatch_emits_notice(self):
        config = self._config(["host-a"])
        state = {}
        payload = {"probed": [{"host": "host-a", "alerts": ["account_mismatch"],
                               "claude": {"verdict": "allowed",
                                          "account_mismatch_hint": "resets_at differs"},
                               "agy_usable": True}]}
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa()), \
                mock.patch.object(fw.subprocess, 'run',
                                  return_value=mock.Mock(stdout=json.dumps(payload))):
            notices = fw.claude_health_probe_notices(config, state, NOW)
        self.assertEqual(len(notices), 1)
        self.assertIn("account mismatch", notices[0])

    def test_agy_unavailable_suppressed(self):
        config = self._config(["host-a"])
        state = {}
        payload = _probe_payload("host-a", alerts=["agy_unavailable"])
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa()), \
                mock.patch.object(fw.subprocess, 'run',
                                  return_value=mock.Mock(stdout=json.dumps(payload))):
            notices = fw.claude_health_probe_notices(config, state, NOW)
        self.assertEqual(notices, [])

    def test_alert_dedup_within_cooldown(self):
        config = self._config(["host-a"])
        state = {"claude_health_probe": {
            "host-a": {"at": NOW - fw.CLAUDE_HEALTH_PROBE_EVERY - 1,
                       "emitted": {"account_mismatch": NOW - 100}}
        }}
        payload = {"probed": [{"host": "host-a", "alerts": ["account_mismatch"],
                               "claude": {"verdict": "allowed"}, "agy_usable": True}]}
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa()), \
                mock.patch.object(fw.subprocess, 'run',
                                  return_value=mock.Mock(stdout=json.dumps(payload))):
            notices = fw.claude_health_probe_notices(config, state, NOW)
        self.assertEqual(notices, [])

    def test_alert_emitted_after_cooldown_expires(self):
        config = self._config(["host-a"])
        state = {"claude_health_probe": {
            "host-a": {"at": NOW - fw.CLAUDE_HEALTH_PROBE_EVERY - 1,
                       "emitted": {"account_mismatch": NOW - fw._ALERT_COOLDOWN - 1}}
        }}
        payload = {"probed": [{"host": "host-a", "alerts": ["account_mismatch"],
                               "claude": {"verdict": "allowed",
                                          "account_mismatch_hint": "resets differs"},
                               "agy_usable": True}]}
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa()), \
                mock.patch.object(fw.subprocess, 'run',
                                  return_value=mock.Mock(stdout=json.dumps(payload))):
            notices = fw.claude_health_probe_notices(config, state, NOW)
        self.assertEqual(len(notices), 1)

    def test_timeout_still_updates_cache_timestamp(self):
        config = self._config(["host-a"])
        state = {}
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa()), \
                mock.patch.object(fw.subprocess, 'run', side_effect=Exception("timeout")):
            fw.claude_health_probe_notices(config, state, NOW)
        cache = state.get("claude_health_probe", {})
        self.assertIn("host-a", cache)
        self.assertEqual(cache["host-a"].get("at"), NOW)

    def _pass(self, config, state, now, stdout, stderr=''):
        """One pass; returns (host probed, notices, stderr text)."""
        err = io.StringIO()
        with mock.patch.object(fw, '_CHECK_FLEET_AGENTS', self._fake_cfa()), \
                mock.patch.object(fw.subprocess, 'run',
                                  return_value=mock.Mock(stdout=stdout, stderr=stderr)) as run, \
                contextlib.redirect_stderr(err):
            notices = fw.claude_health_probe_notices(config, state, now)
        cmd = run.call_args.args[0]
        return cmd[cmd.index('--host') + 1], notices, err.getvalue()

    def test_crash_is_logged_and_keeps_the_probe_due(self):
        for stdout in ('', 'not json', '[]'):
            with self.subTest(stdout=stdout):
                state = {'claude_health_probe': {'host-a': {'at': NOW - 7200, 'emitted': {'x': 1}}}}
                _host, notices, err = self._pass(self._config(['host-a']), state, NOW, stdout,
                                                 'Traceback\nValueError: boom\n')
                self.assertEqual(notices, [])
                self.assertIn('ValueError: boom', err)
                entry = state['claude_health_probe']['host-a']
                self.assertEqual((entry['at'], entry['emitted']), (NOW - 7200, {'x': 1}))

    def test_a_crashing_host_does_not_starve_the_others(self):
        config, state = self._config(['host-a', 'host-b']), {}
        probed = [self._pass(config, state, NOW + i * 300, '', 'boom')[0] for i in range(4)]
        self.assertEqual(probed, ['host-a', 'host-b', 'host-a', 'host-b'])
        self._pass(config, state, NOW + 1200, json.dumps(_probe_payload('host-a')))
        self.assertEqual(state['claude_health_probe']['host-a'], {'at': NOW + 1200, 'emitted': {}})


if __name__ == "__main__":
    unittest.main()
