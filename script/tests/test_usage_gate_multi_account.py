#!/usr/bin/env python3
"""Unit tests for scoped Keychain lookup, account reset probing, and org-scoped pauses (#3380)."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.py")
CONFIG_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "usage-gate.config.json")

spec = importlib.util.spec_from_file_location("usage_gate_multi", SCRIPT)
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)

NOW = datetime(2026, 12, 31, 12, 0, 0, tzinfo=timezone(timedelta(hours=8))).timestamp()
FUT = NOW + 3 * 86400
PAST = NOW - 3600


def _scoped_service(home):
    return "Claude Code-credentials-" + hashlib.sha256(home.encode("utf-8")).hexdigest()[:8]


def _orca_receipt(accounts, active_id, active_limits, inactive=(), system_org=None):
    return {
        "claude": {
            "accounts": accounts,
            "activeAccountId": active_id,
            **({"systemDefaultOrganizationUuid": system_org} if system_org else {}),
        },
        "rateLimits": {
            "claude": active_limits,
            "inactiveClaudeAccounts": list(inactive),
        },
    }


def _weekly(pct, resets_at, status="ok", updated_at=NOW, failure_kind=None):
    doc = {
        "provider": "claude",
        "weekly": {"usedPercent": pct, "resetsAt": int(resets_at * 1000)} if pct is not None else None,
        "updatedAt": int(updated_at * 1000),
        "status": status,
    }
    if failure_kind:
        doc["usageMetadata"] = {"failureKind": failure_kind}
    return doc


class ScopedKeychainAndRenewTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = os.path.join(self.tmp.name, "sys-home")
        self.profile_a = os.path.join(self.tmp.name, "profiles", "acct-a", "home")
        self.profile_b = os.path.join(self.tmp.name, "profiles", "acct-b", "home")
        self.state = os.path.join(self.tmp.name, "state")
        for d in (os.path.join(self.home, ".claude"), self.profile_a, self.profile_b, self.state):
            os.makedirs(d, exist_ok=True)
        # System home holds a DIFFERENT account's token and org UUID to catch poisoning.
        with open(os.path.join(self.home, ".claude", ".credentials.json"), "w", encoding="utf-8") as f:
            json.dump({"claudeAiOauth": {"accessToken": "sys-poison-token", "expiresAt": int((NOW + 7200) * 1000)}}, f)
        with open(os.path.join(self.home, ".claude.json"), "w", encoding="utf-8") as f:
            json.dump({"oauthAccount": {"organizationUuid": "org-system-poison", "emailAddress": "poison@example.com"}}, f)
        with open(os.path.join(self.profile_a, ".claude.json"), "w", encoding="utf-8") as f:
            json.dump({"oauthAccount": {"organizationUuid": "org-a", "emailAddress": "a@example.com"}}, f)

    def _orca_with_active(self, acct_id="acct-a", home=None, org="org-a"):
        return _orca_receipt(
            accounts=[{"id": acct_id, "home": home or self.profile_a, "organizationUuid": org}],
            active_id=acct_id,
            active_limits=_weekly(6.0, FUT),
        )

    def test_darwin_reads_scoped_keychain_for_active_orca_account(self):
        expected_svc = _scoped_service(self.profile_a)
        seen_services = []
        scoped_creds = {"claudeAiOauth": {"accessToken": "scoped-a-token", "expiresAt": int((NOW + 7200) * 1000)}}

        def fake_run(args, **kwargs):
            if args[:3] == ["security", "find-generic-password", "-s"]:
                seen_services.append(args[3])
                if args[3] == expected_svc:
                    return mock.Mock(returncode=0, stdout=json.dumps(scoped_creds))
                raise AssertionError(f"must never query unscoped or wrong service: {args[3]}")
            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_with_active()}))

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": ""}, clear=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            creds = ug.claude_credentials()
        self.assertEqual(seen_services, [expected_svc])
        self.assertEqual(creds["claudeAiOauth"]["accessToken"], "scoped-a-token")

    def test_darwin_missing_scoped_keychain_fails_closed_without_unscoped_fallback(self):
        expected_svc = _scoped_service(self.profile_a)
        seen_services = []

        def fake_run(args, **kwargs):
            if args[:3] == ["security", "find-generic-password", "-s"]:
                seen_services.append(args[3])
                if args[3] == expected_svc:
                    raise subprocess.CalledProcessError(44, "security")
                raise AssertionError(f"must never fall back to unscoped service: {args[3]}")
            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_with_active()}))

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": ""}, clear=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            creds = ug.claude_credentials()
        self.assertEqual(seen_services, [expected_svc])
        self.assertIsNone(creds)

    def test_darwin_explicit_profile_home_queries_only_scoped_service(self):
        expected_svc = _scoped_service(self.profile_b)
        seen_services = []

        def fake_run(args, **kwargs):
            self.assertEqual(args[:3], ["security", "find-generic-password", "-s"])
            seen_services.append(args[3])
            raise subprocess.CalledProcessError(44, "security")

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            creds = ug.claude_credentials(profile_home=self.profile_b)
        self.assertEqual(seen_services, [expected_svc])
        self.assertIsNone(creds)

    def test_linux_explicit_profile_home_reads_scoped_file_without_subprocess(self):
        cred_file = os.path.join(self.profile_a, ".credentials.json")
        with open(cred_file, "w", encoding="utf-8") as f:
            json.dump({"claudeAiOauth": {"accessToken": "linux-scoped-a", "expiresAt": int((NOW + 7200) * 1000)}}, f)

        with mock.patch.object(ug.sys, "platform", "linux"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug.subprocess, "run") as mock_run:
            creds = ug.claude_credentials(profile_home=self.profile_a)
            missing = ug.claude_credentials(profile_home=self.profile_b)
        mock_run.assert_not_called()
        self.assertEqual(creds["claudeAiOauth"]["accessToken"], "linux-scoped-a")
        self.assertIsNone(missing)

    def test_renew_claude_token_passes_claude_config_dir_for_managed_profile(self):
        exp_soon = int((NOW + 300) * 1000)
        creds = {"claudeAiOauth": {"accessToken": "old", "expiresAt": exp_soon}}
        claude_calls = []

        def fake_run(args, **kwargs):
            if args[:2] == ["claude", "-p"]:
                claude_calls.append((args, kwargs.get("env")))
                return mock.Mock(returncode=0, stdout="ok")
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_with_active()}))
            if args[:3] == ["security", "find-generic-password", "-s"]:
                self.assertEqual(args[3], _scoped_service(self.profile_a))
                return mock.Mock(returncode=0, stdout=json.dumps(creds))
            raise AssertionError(f"unexpected subprocess call: {args}")

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": ""}, clear=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            ug.renew_claude_token()
        self.assertEqual(len(claude_calls), 1)
        self.assertEqual(claude_calls[0][0][:2], ["claude", "-p"])
        self.assertIsNotNone(claude_calls[0][1])
        self.assertEqual(claude_calls[0][1].get("CLAUDE_CONFIG_DIR"), self.profile_a)

    def test_claude_refresh_tags_rate_limits_json_with_queried_profile_org_uuid(self):
        import urllib.request
        scoped_creds = {"claudeAiOauth": {"accessToken": "scoped-a", "expiresAt": int((NOW + 7200) * 1000)}}
        body = io.StringIO(json.dumps({"seven_day": {"utilization": 6.0, "resets_at": FUT}}))

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_with_active(org="org-ultra-a")}))
            if args[:3] == ["security", "find-generic-password", "-s"]:
                self.assertEqual(args[3], _scoped_service(self.profile_a))
                return mock.Mock(returncode=0, stdout=json.dumps(scoped_creds))
            raise AssertionError(f"unexpected subprocess call: {args}")

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": ""}, clear=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(urllib.request, "urlopen", return_value=body):
            reading = ug.claude_refresh()
        self.assertEqual(reading["org_uuid"], "org-ultra-a")
        self.assertEqual(reading["pct"], 6.0)
        cache_path = os.path.join(self.state, "claude-rate-limits.json")
        with open(cache_path, encoding="utf-8") as f:
            cached = json.load(f)
        self.assertEqual(cached["org_uuid"], "org-ultra-a")
        self.assertEqual(cached["seven_day"]["used_percentage"], 6.0)

    def test_claude_config_dir_env_scopes_darwin_and_linux_without_orca(self):
        expected_svc = _scoped_service(self.profile_b)
        scoped_creds = {"claudeAiOauth": {"accessToken": "env-scoped-b", "expiresAt": int((NOW + 7200) * 1000)}}
        seen = []

        def fake_run(args, **kwargs):
            seen.append(args)
            if args[:3] == ["security", "find-generic-password", "-s"] and args[3] == expected_svc:
                return mock.Mock(returncode=0, stdout=json.dumps(scoped_creds))
            raise AssertionError(f"unexpected subprocess call: {args}")

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": self.profile_b}, clear=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            creds = ug.claude_credentials()
        self.assertEqual(creds["claudeAiOauth"]["accessToken"], "env-scoped-b")
        self.assertEqual(seen, [["security", "find-generic-password", "-s", expected_svc, "-w"]])

        with open(os.path.join(self.profile_b, ".credentials.json"), "w", encoding="utf-8") as f:
            json.dump(scoped_creds, f)
        with mock.patch.object(ug.sys, "platform", "linux"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": self.profile_b}, clear=False), \
                mock.patch.object(ug.subprocess, "run") as mock_run:
            creds_linux = ug.claude_credentials()
        mock_run.assert_not_called()
        self.assertEqual(creds_linux["claudeAiOauth"]["accessToken"], "env-scoped-b")

    def test_renew_claude_token_system_default_leaves_env_unset(self):
        exp_soon = int((NOW + 300) * 1000)
        creds = {"claudeAiOauth": {"accessToken": "sys", "expiresAt": exp_soon}}
        claude_envs = []

        def fake_run(args, **kwargs):
            if args[:2] == ["claude", "-p"]:
                claude_envs.append(kwargs.get("env"))
                return mock.Mock(returncode=0, stdout="ok")
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": _orca_receipt(
                    accounts=[{"id": "acct-a", "home": self.profile_a, "organizationUuid": "org-a"}],
                    active_id=None,
                    active_limits=_weekly(10.0, FUT),
                )}))
            if args[:3] == ["security", "find-generic-password", "-s"]:
                self.assertEqual(args[3], "Claude Code-credentials")
                return mock.Mock(returncode=0, stdout=json.dumps(creds))
            raise AssertionError(f"unexpected call: {args}")

        with mock.patch.object(ug.sys, "platform", "darwin"), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": ""}, clear=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            ug.renew_claude_token()
        self.assertEqual(claude_envs, [None])


class InactiveResetAndSwitchingTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state = os.path.join(self.tmp.name, "state")
        self.home = os.path.join(self.tmp.name, "sys-home")
        self.profile_a = os.path.join(self.tmp.name, "profiles", "a", "home")
        self.profile_b = os.path.join(self.tmp.name, "profiles", "b", "home")
        self.pauses_path = os.path.join(self.tmp.name, "usage-gate-runtime-pauses.json")
        self.fleet_pauses_path = os.path.join(self.tmp.name, "usage-gate-pauses.json")
        self.pools_path = os.path.join(self.tmp.name, "claude-pool-cooldowns.json")
        for d in (self.state, os.path.join(self.home, ".claude"), self.profile_a, self.profile_b):
            os.makedirs(d, exist_ok=True)
        with open(os.path.join(self.home, ".claude.json"), "w", encoding="utf-8") as f:
            json.dump({"oauthAccount": {"organizationUuid": "org-sys-stale"}}, f)
        self.accounts = [
            {"id": "acct-a", "home": self.profile_a, "organizationUuid": "org-a"},
            {"id": "acct-b", "home": self.profile_b, "organizationUuid": "org-b"},
        ]

    def _patch_env(self):
        return mock.patch.dict(os.environ, {
            "USAGE_GATE_RUNTIME_PAUSES": self.pauses_path,
            "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses_path,
            "USAGE_GATE_CLAUDE_POOLS": self.pools_path,
            "CLAUDE_CONFIG_DIR": "",
        }, clear=False)

    def test_inactive_account_past_reset_is_switched_to_and_probed(self):
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(99.0, FUT),
            inactive=[{
                "accountId": "acct-b",
                "rateLimits": _weekly(100.0, PAST, status="error", failure_kind="stale-token"),
            }],
        )
        select_calls = []
        probe_calls = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                select_calls.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        def fake_refresh(profile_home=None, org_uuid=None):
            probe_calls.append((profile_home, org_uuid))
            return {"pct": 6.0, "resets_at": FUT, "observed_at": NOW, "org_uuid": org_uuid}

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "claude_refresh", side_effect=fake_refresh), \
                contextlib.redirect_stderr(io.StringIO()):
            accts = ug.orca_claude_accounts()
            self.assertNotIn("acct-b", accts["out"])
            self.assertEqual([c["id"] for c in accts["reset_eligible"]], ["acct-b"])
            res = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(select_calls, [[ug.ORCA, "account", "select", "--agent", "claude", "--account", "acct-b"]])
        self.assertEqual(probe_calls, [(self.profile_b, "org-b")])
        self.assertEqual((res["verdict"], res["weekly_used"], res["org_uuid"]), ("allowed", 6.0, "org-b"))

    def test_inactive_account_rate_limited_past_reset_is_eligible(self):
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(100.0, FUT, status="rate_limited"),
            inactive=[{
                "accountId": "acct-b",
                "rateLimits": _weekly(100.0, PAST, status="rate_limited"),
            }],
        )
        with mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "_orca_list", return_value=receipt):
            accts = ug.orca_claude_accounts()
        self.assertIn("acct-a", accts["out"])
        self.assertNotIn("acct-b", accts["out"])
        self.assertEqual([c["id"] for c in accts["reset_eligible"]], ["acct-b"])

    def test_inactive_account_future_reset_and_exhausted_is_never_switched_to(self):
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(99.0, FUT),
            inactive=[{
                "accountId": "acct-b",
                "rateLimits": _weekly(100.0, FUT, status="ok"),
            }],
        )
        select_calls = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                select_calls.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            res = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(select_calls, [])
        self.assertEqual(res["verdict"], "blocked")

    def test_reset_probe_with_missing_scoped_keychain_fails_closed(self):
        active_id = ["acct-a"]

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                if active_id[0] == "acct-a":
                    receipt = _orca_receipt(
                        accounts=self.accounts,
                        active_id="acct-a",
                        active_limits=_weekly(99.0, FUT),
                        inactive=[{
                            "accountId": "acct-b",
                            "rateLimits": _weekly(100.0, PAST, status="error", failure_kind="stale-token"),
                        }],
                    )
                else:
                    receipt = _orca_receipt(
                        accounts=self.accounts,
                        active_id="acct-b",
                        active_limits=_weekly(None, PAST, status="error", failure_kind="stale-token"),
                        inactive=[{
                            "accountId": "acct-a",
                            "rateLimits": _weekly(99.0, FUT),
                        }],
                    )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                active_id[0] = "acct-b"
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "claude_refresh", return_value=None), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(res["verdict"], "unknown")
        self.assertEqual(res.get("org_uuid"), "org-b")

    def test_org_scoped_runtime_pause_blocks_only_matching_org(self):
        future = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "org_uuid": "org-a", "until": future, "reason": "org-a exhausted"},
            ]}, f)

        with self._patch_env(), mock.patch.object(ug, "CONFIG", CONFIG_PATH):
            self.assertIsNotNone(ug.active_pause("claude", None, NOW, org_uuid="org-a"))
            self.assertIsNone(ug.active_pause("claude", None, NOW, org_uuid="org-b"))
            self.assertIsNotNone(ug.active_pause("claude", None, NOW))

        receipt_b = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-b",
            active_limits=_weekly(6.0, FUT),
            inactive=[{"accountId": "acct-a", "rateLimits": _weekly(99.0, FUT)}],
        )
        receipt_a_only = _orca_receipt(
            accounts=[self.accounts[0]],
            active_id="acct-a",
            active_limits=_weekly(99.0, FUT),
        )
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            with mock.patch.object(ug, "_orca_list", return_value=receipt_b):
                res_b = ug.run("claude", None, 99.0, now=NOW)
            with mock.patch.object(ug, "_orca_list", return_value=receipt_a_only):
                res_a = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_b["verdict"], res_b["org_uuid"]), ("allowed", "org-b"))
        self.assertEqual((res_a["verdict"], res_a["org_uuid"]), ("blocked", "org-a"))

    def test_legacy_unscoped_pause_ignored_after_switching_to_healthy_different_org(self):
        future = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "until": future, "reason": "legacy unscoped pause"},
            ]}, f)
        with open(os.path.join(self.state, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
            json.dump({"_written_at": int(NOW), "org_uuid": "org-a",
                       "seven_day": {"used_percentage": 99.0, "resets_at": FUT}}, f)
        receipt_b = _orca_receipt(
            accounts=[self.accounts[1]],
            active_id="acct-b",
            active_limits=_weekly(6.0, FUT),
        )
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b):
            res_b = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_b["verdict"], res_b["org_uuid"]), ("allowed", "org-b"))

    def test_stale_rate_limits_pool_cooldown_does_not_block_healthy_active_org(self):
        with open(os.path.join(self.state, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
            json.dump({"_written_at": int(NOW), "org_uuid": "org-a",
                       "seven_day": {"used_percentage": 99.0, "resets_at": FUT}}, f)
        ug.record_claude_pool_cooldown("org-a", until=FUT, reason="rate limit", now=NOW, path=self.pools_path)
        receipt_b = _orca_receipt(
            accounts=[self.accounts[1]],
            active_id="acct-b",
            active_limits=_weekly(6.0, FUT),
        )
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b):
            res_b = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_b["verdict"], res_b["org_uuid"]), ("allowed", "org-b"))

    def test_stale_token_without_weekly_uses_expired_last_good_reset(self):
        with open(os.path.join(self.state, "claude-accounts.last-good.json"), "w", encoding="utf-8") as f:
            json.dump({"acct-b": {"pct": 100.0, "resets_at": PAST, "observed_at": PAST - 60}}, f)
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(99.0, FUT),
            inactive=[{
                "accountId": "acct-b",
                "rateLimits": _weekly(None, PAST, status="error", failure_kind="stale-token"),
            }],
        )
        with mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "_orca_list", return_value=receipt):
            accts = ug.orca_claude_accounts()
        self.assertNotIn("acct-b", accts["out"])
        self.assertEqual([c["id"] for c in accts["reset_eligible"]], ["acct-b"])

    def test_fleet_pause_still_blocks_healthy_switched_org(self):
        future = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.fleet_pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "until": future, "reason": "fleet pause"},
            ]}, f)
        with open(os.path.join(self.state, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
            json.dump({"_written_at": int(NOW), "org_uuid": "org-a",
                       "seven_day": {"used_percentage": 99.0, "resets_at": FUT}}, f)
        receipt_b = _orca_receipt(
            accounts=[self.accounts[1]],
            active_id="acct-b",
            active_limits=_weekly(6.0, FUT),
        )
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b):
            res = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res["verdict"], res["fleet_pause"]), ("blocked", True))


if __name__ == "__main__":
    unittest.main()
