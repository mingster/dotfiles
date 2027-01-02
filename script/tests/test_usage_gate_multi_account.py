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
        self._orig_orca = ug.ORCA
        ug.ORCA = "orca"
        self.addCleanup(setattr, ug, "ORCA", self._orig_orca)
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
        self._orig_orca = ug.ORCA
        ug.ORCA = "orca"
        self.addCleanup(setattr, ug, "ORCA", self._orig_orca)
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

    def test_missing_scoped_keychain_on_b_ignores_fresh_last_good_for_a(self):
        # Blocker 1: fresh claude.last-good.json for org-a must never allow managed account B.
        with open(os.path.join(self.state, "claude.last-good.json"), "w", encoding="utf-8") as f:
            json.dump({"pct": 6.0, "resets_at": FUT, "observed_at": NOW - 60, "org_uuid": "org-a"}, f)
        receipt_b = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-b",
            active_limits=_weekly(None, PAST, status="error", failure_kind="stale-token"),
            inactive=[{"accountId": "acct-a", "rateLimits": _weekly(99.0, FUT)}],
        )
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b), \
                mock.patch.object(ug, "claude_refresh", return_value=None):
            res_mismatch = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(res_mismatch["verdict"], "unknown")
        self.assertEqual(res_mismatch.get("org_uuid"), "org-b")
        self.assertNotIn("last_good_pct", res_mismatch)

        # Untagged legacy claude.last-good.json must also fail closed for managed account B.
        with open(os.path.join(self.state, "claude.last-good.json"), "w", encoding="utf-8") as f:
            json.dump({"pct": 6.0, "resets_at": FUT, "observed_at": NOW - 60}, f)
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b), \
                mock.patch.object(ug, "claude_refresh", return_value=None):
            res_untagged = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(res_untagged["verdict"], "unknown")
        self.assertEqual(res_untagged.get("org_uuid"), "org-b")

        # Matching org-b reading in last-good.json remains usable when fresh and under margin.
        with open(os.path.join(self.state, "claude.last-good.json"), "w", encoding="utf-8") as f:
            json.dump({"pct": 6.0, "resets_at": FUT, "observed_at": NOW - 60, "org_uuid": "org-b"}, f)
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b), \
                mock.patch.object(ug, "claude_refresh", return_value=None):
            res_match = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_match["verdict"], res_match["weekly_used"], res_match["carried"]),
                         ("allowed", 6.0, True))

    def test_stale_token_inactive_account_keeps_expired_reset_across_calls(self):
        # Blocker 2: carry_account_readings() must not erase B's expired resets_at across calls.
        saved_path = os.path.join(self.state, "claude-accounts.last-good.json")
        with open(saved_path, "w", encoding="utf-8") as f:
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
            for call_no in (1, 2, 3):
                accts = ug.orca_claude_accounts(now=NOW)
                self.assertEqual([c["id"] for c in accts["reset_eligible"]], ["acct-b"], f"call {call_no}")
                self.assertNotIn("acct-b", accts["out"], f"call {call_no}")
                with open(saved_path, encoding="utf-8") as f:
                    saved = json.load(f)
                self.assertIn("acct-b", saved, f"call {call_no} dropped acct-b from last-good")
                self.assertEqual(saved["acct-b"]["resets_at"], PAST, f"call {call_no}")

    def test_active_stale_token_account_refreshes_self_before_switching(self):
        # Blocker 3: do not abandon active healthy A merely because its token is stale (active is None).
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(None, FUT, status="error", failure_kind="stale-token"),
            inactive=[{"accountId": "acct-b", "rateLimits": _weekly(20.0, FUT)}],
        )
        select_calls = []
        refresh_calls = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                select_calls.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        def fake_refresh_healthy(profile_home=None, org_uuid=None):
            refresh_calls.append((profile_home, org_uuid))
            return {"pct": 12.0, "resets_at": FUT, "observed_at": NOW, "org_uuid": org_uuid}

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "claude_refresh", side_effect=fake_refresh_healthy):
            res = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(refresh_calls, [(self.profile_a, "org-a")])
        self.assertEqual(select_calls, [])
        self.assertEqual((res["verdict"], res["weekly_used"], res["org_uuid"]), ("allowed", 12.0, "org-a"))

        # When A's own refresh fails, switching to B is allowed and stderr must not claim A ran out.
        stderr_buf = io.StringIO()
        select_calls.clear()
        refresh_calls.clear()

        def fake_refresh_fail(profile_home=None, org_uuid=None):
            refresh_calls.append((profile_home, org_uuid))
            return None

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "claude_refresh", side_effect=fake_refresh_fail), \
                contextlib.redirect_stderr(stderr_buf):
            res_fail = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(refresh_calls, [(self.profile_a, "org-a")])
        self.assertEqual(select_calls, [[ug.ORCA, "account", "select", "--agent", "claude", "--account", "acct-b"]])
        self.assertEqual((res_fail["verdict"], res_fail["weekly_used"], res_fail["org_uuid"]),
                         ("allowed", 20.0, "org-b"))
        self.assertNotIn("ran out", stderr_buf.getvalue())
        self.assertNotIn("reached the ceiling", stderr_buf.getvalue())

    def test_untagged_pause_ignored_when_active_b_fresh_healthy_after_refresh_and_a_unreadable(self):
        # Blocker 4: untagged pause from support-bot-health.sh must not keep blocking healthy B
        # even after claude_refresh() updated claude-rate-limits.json with org-b and A is unreadable.
        future = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        created = datetime.fromtimestamp(NOW - 600, tz=timezone.utc).isoformat(timespec="seconds")
        for include_created in (True, False):
            with self.subTest(include_created=include_created):
                entry = {"provider": "claude", "until": future, "reason": "legacy untagged pause"}
                if include_created:
                    entry["created_at"] = created
                with open(self.pauses_path, "w", encoding="utf-8") as f:
                    json.dump({"schema": 1, "pauses": [entry]}, f)
                # claude-rate-limits.json already holds B's org_uuid (matching active_org).
                with open(os.path.join(self.state, "claude-rate-limits.json"), "w", encoding="utf-8") as f:
                    json.dump({"_written_at": int(NOW), "org_uuid": "org-b",
                               "seven_day": {"used_percentage": 6.0, "resets_at": FUT}}, f)
                receipt_b_a_unreadable = _orca_receipt(
                    accounts=self.accounts,
                    active_id="acct-b",
                    active_limits=_weekly(6.0, FUT),
                    inactive=[{
                        "accountId": "acct-a",
                        "rateLimits": _weekly(None, FUT, status="error", failure_kind="stale-token"),
                    }],
                )
                with self._patch_env(), \
                        mock.patch.object(ug, "STATE", self.state), \
                        mock.patch.object(ug, "HOME", self.home), \
                        mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                        mock.patch.object(ug.time, "time", return_value=NOW), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug, "_orca_list", return_value=receipt_b_a_unreadable):
                    res = ug.run("claude", None, 99.0, now=NOW)
                self.assertEqual((res["verdict"], res["org_uuid"]), ("allowed", "org-b"))

    def test_org_tagged_pause_never_allows_work_while_paused_org_is_active(self):
        # Blocker 5: an org-a-tagged host-local pause must never be dropped while org-a stays active.
        future = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "org_uuid": "org-a", "until": future, "reason": "org-a paused"},
            ]}, f)
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(20.0, FUT),
            inactive=[{"accountId": "acct-b", "rateLimits": _weekly(10.0, FUT)}],
        )
        select_calls = []

        # Subcase A: healthy B available and switch succeeds -> moves off org-a to org-b.
        def fake_run_switch_ok(args, **kwargs):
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
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_switch_ok), \
                contextlib.redirect_stderr(io.StringIO()):
            res_switched = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(select_calls, [[ug.ORCA, "account", "select", "--agent", "claude", "--account", "acct-b"]])
        self.assertEqual((res_switched["verdict"], res_switched["org_uuid"]), ("allowed", "org-b"))

        # Subcase B: switch fails -> stays on org-a, MUST remain blocked (never allow org-a).
        def fake_run_switch_fail(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                return mock.Mock(returncode=1, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_switch_fail):
            res_blocked = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_blocked["verdict"], res_blocked.get("org_uuid")), ("blocked", "org-a"))

        # Subcase C: longer untagged pause alongside org-a pause must not mask _account_org_blocked("org-a").
        longer = datetime.fromtimestamp(FUT + 86400, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "org_uuid": "org-a", "until": future, "reason": "org-a paused"},
                {"provider": "claude", "until": longer, "reason": "legacy untagged pause"},
            ]}, f)
        with self._patch_env(), mock.patch.object(ug, "CONFIG", CONFIG_PATH):
            self.assertTrue(ug._account_org_blocked("org-a", NOW))
            self.assertFalse(ug._account_org_blocked("org-b", NOW))

    def test_unreadable_active_b_rejects_mismatched_and_untagged_rate_limits_cache(self):
        # Opus Blocker 1: when orca_claude_accounts() returns None (active B stale & no scoped
        # Keychain, inactive A unavailable until future reset), claude_reading() must reject any
        # shared claude-rate-limits.json entry whose org_uuid != org-b or that is untagged,
        # returning verdict=unknown and never saving A's reading as last_good.
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-b",
            active_limits=_weekly(None, FUT, status="error", failure_kind="stale-token"),
            inactive=[{"accountId": "acct-a", "rateLimits": _weekly(100.0, FUT, status="rate_limited")}],
        )
        cache_path = os.path.join(self.state, "claude-rate-limits.json")
        last_good_path = os.path.join(self.state, "claude.last-good.json")

        for label, cache_doc in (
            ("other_org", {"_written_at": int(NOW), "org_uuid": "org-a",
                           "seven_day": {"used_percentage": 6.0, "resets_at": FUT}}),
            ("untagged", {"_written_at": int(NOW),
                          "seven_day": {"used_percentage": 6.0, "resets_at": FUT}}),
        ):
            with self.subTest(cache=label):
                if os.path.exists(last_good_path):
                    os.unlink(last_good_path)
                with open(cache_path, "w", encoding="utf-8") as f:
                    json.dump(cache_doc, f)
                with self._patch_env(), \
                        mock.patch.object(ug, "STATE", self.state), \
                        mock.patch.object(ug, "HOME", self.home), \
                        mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                        mock.patch.object(ug.time, "time", return_value=NOW), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug, "_orca_list", return_value=receipt), \
                        mock.patch.object(ug, "claude_refresh", return_value=None):
                    self.assertIsNone(ug.orca_claude_accounts(now=NOW))
                    self.assertIsNone(ug.claude_reading())
                    res = ug.run("claude", None, 99.0, now=NOW)
                self.assertEqual(res["verdict"], "unknown")
                self.assertEqual(res.get("org_uuid"), "org-b")
                self.assertFalse(os.path.exists(last_good_path))

        # Matching org-b reading in shared cache remains usable for active managed B.
        with open(cache_path, "w", encoding="utf-8") as f:
            json.dump({"_written_at": int(NOW), "org_uuid": "org-b",
                       "seven_day": {"used_percentage": 12.0, "resets_at": FUT}}, f)
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt), \
                mock.patch.object(ug, "claude_refresh", return_value=None):
            res_match = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_match["verdict"], res_match["weekly_used"], res_match["org_uuid"]),
                         ("allowed", 12.0, "org-b"))

    def test_paused_org_a_with_stale_token_and_different_system_home_stays_blocked(self):
        # Opus Blocker 2: host-local pause tagged org-a, active managed A has stale token & no
        # saved reading, no usable second account, system ~/.claude.json belongs to org-sys-stale.
        # Must stay blocked on org-a even when claude_refresh() would renew & read A as healthy,
        # including when an initial _orca_list() timeout lets claude_refresh() execute.
        future = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "org_uuid": "org-a", "until": future, "reason": "org-a paused"},
            ]}, f)
        receipt = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-a",
            active_limits=_weekly(None, FUT, status="error", failure_kind="stale-token"),
            inactive=[{"accountId": "acct-b", "rateLimits": _weekly(100.0, FUT, status="rate_limited")}],
        )
        refresh_calls = []

        def fake_refresh(profile_home=ug._UNSET, org_uuid=None):
            refresh_calls.append((profile_home, org_uuid))
            return {"pct": 6.0, "resets_at": FUT, "observed_at": NOW, "org_uuid": "org-a"}

        # Subcase A: normal _orca_list() resolves active managed org-a (never system ~/.claude.json).
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt), \
                mock.patch.object(ug, "claude_refresh", side_effect=fake_refresh):
            res_direct = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_direct["verdict"], res_direct.get("paused"), res_direct.get("org_uuid")),
                         ("blocked", True, "org-a"))

        # Subcase B: first _orca_list() calls fail so top pause check falls back to system home,
        # then claude_refresh() renews & reads A as healthy -> post-refresh pause re-check still blocks.
        refresh_calls.clear()
        calls = {"n": 0}

        def flaky_orca_list():
            calls["n"] += 1
            if calls["n"] <= 2:
                raise subprocess.TimeoutExpired(["orca", "account", "list", "--json"], 5)
            return receipt

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", side_effect=flaky_orca_list), \
                mock.patch.object(ug, "claude_refresh", side_effect=fake_refresh):
            res_after_refresh = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual(len(refresh_calls), 1)
        self.assertEqual((res_after_refresh["verdict"], res_after_refresh.get("paused"),
                          res_after_refresh.get("org_uuid")),
                         ("blocked", True, "org-a"))

    def test_longer_org_a_pause_plus_shorter_untagged_pause_does_not_block_healthy_org_b(self):
        # Opus review note: when a pause tagged org-a outlasts an untagged local pause,
        # a healthy active org-b must not be blocked by either pause.
        shorter = datetime.fromtimestamp(FUT, tz=timezone.utc).isoformat(timespec="seconds")
        longer = datetime.fromtimestamp(FUT + 86400, tz=timezone.utc).isoformat(timespec="seconds")
        with open(self.pauses_path, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": [
                {"provider": "claude", "org_uuid": "org-a", "until": longer, "reason": "org-a paused"},
                {"provider": "claude", "until": shorter, "reason": "legacy untagged pause"},
            ]}, f)
        receipt_b = _orca_receipt(
            accounts=self.accounts,
            active_id="acct-b",
            active_limits=_weekly(6.0, FUT),
            inactive=[{"accountId": "acct-a", "rateLimits": _weekly(99.0, FUT)}],
        )
        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=NOW), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b):
            res_b = ug.run("claude", None, 99.0, now=NOW)
        self.assertEqual((res_b["verdict"], res_b.get("weekly_used"), res_b.get("org_uuid")),
                         ("allowed", 6.0, "org-b"))

    def test_stale_token_inactive_account_keeps_future_reset_past_age_cutoff_until_reset_elapses(self):
        # Opus Blocker 1: inactive account B has a saved future resets_at days away whose
        # observed_at is older than last_good_max_age_min. While B's token is stale and before
        # resets_at, carry_account_readings() must keep B's resets_at on disk WITHOUT returning
        # the stale reading as fresh; once time passes resets_at, B becomes reset_eligible and
        # claude_switch() switches to and probes B.
        saved_path = os.path.join(self.state, "claude-accounts.last-good.json")
        with open(saved_path, "w", encoding="utf-8") as f:
            json.dump({"acct-b": {"pct": 100.0, "resets_at": FUT, "observed_at": NOW - 5 * 3600}}, f)

        def make_receipt(ts, active_reset):
            return _orca_receipt(
                accounts=self.accounts,
                active_id="acct-a",
                active_limits=_weekly(99.0, active_reset, updated_at=ts),
                inactive=[{
                    "accountId": "acct-b",
                    "rateLimits": _weekly(None, FUT, status="error", updated_at=ts, failure_kind="stale-token"),
                }],
            )

        # Before reset (and past age cutoff): not treated as fresh, not reset_eligible, resets_at kept on disk.
        for ts in (NOW, NOW + 3600):
            receipt_before = make_receipt(ts, FUT + 2 * 86400)
            with self._patch_env(), \
                    mock.patch.object(ug, "STATE", self.state), \
                    mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                    mock.patch.object(ug.time, "time", return_value=ts), \
                    mock.patch.object(ug, "_orca_list", return_value=receipt_before):
                accts = ug.orca_claude_accounts(now=ts)
            self.assertEqual([o["id"] for o in accts["others"]], [])
            self.assertIn("acct-b", accts["unread"])
            self.assertEqual(accts["reset_eligible"], [])
            with open(saved_path, encoding="utf-8") as f:
                saved = json.load(f)
            self.assertIn("acct-b", saved)
            self.assertEqual(saved["acct-b"]["resets_at"], FUT)
            self.assertNotIn("pct", saved["acct-b"])

        # After reset elapses: B becomes reset_eligible and run() switches to and probes B.
        after_reset = FUT + 60
        receipt_after = make_receipt(after_reset, FUT + 2 * 86400)
        select_calls = []
        probe_calls = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt_after}))
            if args[1:3] == ["account", "select"]:
                select_calls.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        def fake_refresh(profile_home=None, org_uuid=None):
            probe_calls.append((profile_home, org_uuid))
            return {"pct": 6.0, "resets_at": after_reset + 7 * 86400, "observed_at": after_reset, "org_uuid": org_uuid}

        with self._patch_env(), \
                mock.patch.object(ug, "STATE", self.state), \
                mock.patch.object(ug, "HOME", self.home), \
                mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                mock.patch.object(ug.time, "time", return_value=after_reset), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "claude_refresh", side_effect=fake_refresh), \
                contextlib.redirect_stderr(io.StringIO()):
            accts_after = ug.orca_claude_accounts(now=after_reset)
            self.assertEqual([c["id"] for c in accts_after["reset_eligible"]], ["acct-b"])
            self.assertNotIn("acct-b", accts_after["out"])
            res = ug.run("claude", None, 99.0, now=after_reset)
        self.assertEqual(select_calls, [[ug.ORCA, "account", "select", "--agent", "claude", "--account", "acct-b"]])
        self.assertEqual(probe_calls, [(self.profile_b, "org-b")])
        self.assertEqual((res["verdict"], res["weekly_used"], res["org_uuid"]), ("allowed", 6.0, "org-b"))

    def test_managed_account_without_home_fails_closed_without_unscoped_fallback(self):
        # Opus Blocker 2: an Orca-managed account row without `home` must fail closed (None/unknown)
        # across _resolve_claude_profile_context(), claude_credentials(), renew_claude_token(),
        # claude_refresh(), and both probes in claude_switch(), never reading unscoped system
        # credentials or saving unscoped data under org-b.
        import urllib.request

        sys_creds = {"claudeAiOauth": {"accessToken": "sys-poison-token", "expiresAt": int((NOW + 300) * 1000)}}
        with open(os.path.join(self.home, ".claude", ".credentials.json"), "w", encoding="utf-8") as f:
            json.dump(sys_creds, f)
        cache_path = os.path.join(self.state, "claude-rate-limits.json")
        acct_b_no_home = {"id": "acct-b", "organizationUuid": "org-b"}
        acct_a = {"id": "acct-a", "home": self.profile_a, "organizationUuid": "org-a"}

        def make_fake_run(receipt_fn):
            def fake_run(args, **kwargs):
                if args[1:3] == ["account", "list"]:
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt_fn()}))
                if args[1:3] == ["account", "select"]:
                    return mock.Mock(returncode=0, stdout="")
                if args[:3] == ["security", "find-generic-password", "-s"]:
                    raise AssertionError(f"must never query Keychain for home-less managed account: {args[3]}")
                if args[:2] == ["claude", "-p"]:
                    raise AssertionError("must never renew unscoped system token for home-less managed account")
                raise AssertionError(f"unexpected call: {args}")
            return fake_run

        def fail_urlopen(*args, **kwargs):
            raise AssertionError("must never query usage API with unscoped system token")

        # Subcase A: active managed B without `home`, sole account, stale token -> direct & run() fail closed.
        receipt_only_b = _orca_receipt(
            accounts=[acct_b_no_home],
            active_id="acct-b",
            active_limits=_weekly(None, FUT, status="error", failure_kind="stale-token"),
        )
        for plat in ("darwin", "linux"):
            with self.subTest(subcase="sole_active_b", platform=plat), \
                    self._patch_env(), \
                    mock.patch.object(ug.sys, "platform", plat), \
                    mock.patch.object(ug, "STATE", self.state), \
                    mock.patch.object(ug, "HOME", self.home), \
                    mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.object(ug, "live_workers", return_value=[]), \
                    mock.patch.object(ug.subprocess, "run", side_effect=make_fake_run(lambda: receipt_only_b)), \
                    mock.patch.object(urllib.request, "urlopen", side_effect=fail_urlopen):
                self.assertEqual(ug._resolve_claude_profile_context(), (None, "org-b", True))
                if plat == "darwin":
                    self.assertIsNone(ug.claude_credentials())
                ug.renew_claude_token()
                self.assertIsNone(ug.claude_refresh())
                self.assertIsNone(ug.claude_refresh(profile_home=None, org_uuid="org-b"))
                res_a = ug.run("claude", None, 99.0, now=NOW)
            self.assertEqual((res_a["verdict"], res_a.get("org_uuid")), ("unknown", "org-b"))
            self.assertFalse(os.path.exists(cache_path))

        # Subcase B: claude_switch() active-unreadable probe when active managed B has no `home`.
        receipt_probe_active = _orca_receipt(
            accounts=[acct_b_no_home, acct_a],
            active_id="acct-b",
            active_limits=_weekly(None, FUT, status="error", failure_kind="stale-token"),
            inactive=[{"accountId": "acct-a", "rateLimits": _weekly(99.0, FUT)}],
        )
        for plat in ("darwin", "linux"):
            with self.subTest(subcase="probe_active_b", platform=plat), \
                    self._patch_env(), \
                    mock.patch.object(ug.sys, "platform", plat), \
                    mock.patch.object(ug, "STATE", self.state), \
                    mock.patch.object(ug, "HOME", self.home), \
                    mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.object(ug, "live_workers", return_value=[]), \
                    mock.patch.object(ug.subprocess, "run", side_effect=make_fake_run(lambda: receipt_probe_active)), \
                    mock.patch.object(urllib.request, "urlopen", side_effect=fail_urlopen):
                res_b = ug.run("claude", None, 99.0, now=NOW)
            self.assertEqual((res_b["verdict"], res_b.get("org_uuid")), ("unknown", "org-b"))
            self.assertFalse(os.path.exists(cache_path))

        # Subcase C: claude_switch() reset_eligible probe when inactive managed B has no `home`.
        receipt_probe_reset = _orca_receipt(
            accounts=[acct_a, acct_b_no_home],
            active_id="acct-a",
            active_limits=_weekly(99.0, FUT),
            inactive=[{"accountId": "acct-b", "rateLimits": _weekly(100.0, PAST, status="error", failure_kind="stale-token")}],
        )
        for plat in ("darwin", "linux"):
            with self.subTest(subcase="probe_reset_b", platform=plat), \
                    self._patch_env(), \
                    mock.patch.object(ug.sys, "platform", plat), \
                    mock.patch.object(ug, "STATE", self.state), \
                    mock.patch.object(ug, "HOME", self.home), \
                    mock.patch.object(ug, "CONFIG", CONFIG_PATH), \
                    mock.patch.object(ug.time, "time", return_value=NOW), \
                    mock.patch.object(ug, "live_workers", return_value=[]), \
                    mock.patch.object(ug.subprocess, "run", side_effect=make_fake_run(lambda: receipt_probe_reset)), \
                    mock.patch.object(urllib.request, "urlopen", side_effect=fail_urlopen), \
                    contextlib.redirect_stderr(io.StringIO()):
                res_c = ug.run("claude", None, 99.0, now=NOW)
            self.assertEqual((res_c["verdict"], res_c.get("org_uuid")), ("unknown", "org-b"))
            self.assertFalse(os.path.exists(cache_path))


class ActiveAntigravityAccountKeyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.banner_path = os.path.join(self.tmp.name, "antigravity-banners.json")
        self.missing_telemetry = os.path.join(self.tmp.name, "missing-host-telemetry.json")

    def _patch_env(self):
        return mock.patch.dict(
            os.environ, {"HOST_TELEMETRY_FILE": self.missing_telemetry}, clear=False
        )

    def test_active_without_subject_and_other_current_account_returns_active_email(self):
        receipt = {
            "antigravity": {
                "activeAccountId": "acct-a",
                "accounts": [
                    {"id": "acct-a", "email": "a@x.test", "subject": None},
                    {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                ],
                "currentAccount": {"email": "b@x.test", "subject": "sub-b"},
            }
        }
        with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=receipt):
            self.assertEqual(ug._active_antigravity_account_key(NOW), "a@x.test")
            ug._block_pool("gemini-pro", FUT, NOW, path=self.banner_path)

        with open(self.banner_path, encoding="utf-8") as f:
            doc = json.load(f)
        self.assertEqual(doc, {"accounts": {"a@x.test": {"gemini-pro": FUT}}})
        self.assertEqual(ug.read_banners(NOW, path=self.banner_path, account_key="a@x.test"), {"gemini-pro": FUT})
        self.assertEqual(ug.read_banners(NOW, path=self.banner_path, account_key="sub-b"), {})

    def test_active_whitespace_subject_or_emailless_current_never_borrows_other_subject(self):
        for label, acct_sub, cur in (
            ("whitespace_subject", "   ", {"email": "b@x.test", "subject": "sub-b"}),
            ("current_missing_email", None, {"email": None, "subject": "sub-b"}),
        ):
            with self.subTest(case=label):
                receipt = {
                    "antigravity": {
                        "activeAccountId": "acct-a",
                        "accounts": [
                            {"id": "acct-a", "email": "a@x.test", "subject": acct_sub},
                            {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                        ],
                        "currentAccount": cur,
                    }
                }
                with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=receipt):
                    self.assertEqual(ug._active_antigravity_account_key(NOW), "a@x.test")

    def test_active_and_current_same_account_uses_current_subject(self):
        for label, acct_sub in (("none_subject", None), ("whitespace_subject", "   ")):
            with self.subTest(case=label):
                banner_path = os.path.join(self.tmp.name, f"banners-{label}.json")
                receipt = {
                    "antigravity": {
                        "activeAccountId": "acct-a",
                        "accounts": [
                            {"id": "acct-a", "email": "a@x.test", "subject": acct_sub},
                            {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                        ],
                        "currentAccount": {"email": "A@X.TEST", "subject": "sub-a"},
                    }
                }
                with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=receipt):
                    self.assertEqual(ug._active_antigravity_account_key(NOW), "sub-a")
                    ug._block_pool("gemini-pro", FUT, NOW, path=banner_path)
                with open(banner_path, encoding="utf-8") as f:
                    doc = json.load(f)
                self.assertEqual(doc, {"accounts": {"sub-a": {"gemini-pro": FUT}}})

    def test_no_active_account_matches_existing_behavior_without_blocking_other_account(self):
        no_active_receipt = {
            "antigravity": {
                "activeAccountId": None,
                "accounts": [{"id": "acct-b", "email": "b@x.test", "subject": "sub-b"}],
                "currentAccount": {},
            }
        }
        with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=no_active_receipt):
            self.assertIsNone(ug._active_antigravity_account_key(NOW))
            ug._block_pool("gemini-pro", FUT, NOW, path=self.banner_path)
        with open(self.banner_path, encoding="utf-8") as f:
            doc = json.load(f)
        self.assertEqual(doc, {"gemini-pro": FUT})
        self.assertNotIn("accounts", doc)

        whitespace_email_receipt = {
            "antigravity": {
                "activeAccountId": None,
                "accounts": [{"id": "acct-b", "email": None, "subject": "sub-b"}],
                "currentAccount": {"email": "   ", "subject": None},
            }
        }
        ws_banner = os.path.join(self.tmp.name, "banners-ws.json")
        with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=whitespace_email_receipt):
            self.assertIsNone(ug._active_antigravity_account_key(NOW))
            ug._block_pool("gemini-pro", FUT, NOW, path=ws_banner)
        with open(ws_banner, encoding="utf-8") as f:
            ws_doc = json.load(f)
        self.assertEqual(ws_doc, {"gemini-pro": FUT})
        self.assertNotIn("accounts", ws_doc)

        empty_identity_active = {
            "antigravity": {
                "activeAccountId": "acct-a",
                "accounts": [
                    {"id": "acct-a", "email": None, "subject": None},
                    {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                ],
                "currentAccount": {"email": "b@x.test", "subject": "sub-b"},
            }
        }
        empty_id_banner = os.path.join(self.tmp.name, "banners-empty-id.json")
        with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=empty_identity_active):
            self.assertIsNone(ug._active_antigravity_account_key(NOW))
            ug._block_pool("gemini-pro", FUT, NOW, path=empty_id_banner)
        with open(empty_id_banner, encoding="utf-8") as f:
            empty_doc = json.load(f)
        self.assertEqual(empty_doc, {"gemini-pro": FUT})
        self.assertNotIn("accounts", empty_doc)

        current_only_receipt = {
            "antigravity": {
                "activeAccountId": None,
                "accounts": [{"id": "acct-b", "email": "b@x.test", "subject": "sub-b"}],
                "currentAccount": {"email": "b@x.test", "subject": "sub-b"},
            }
        }
        with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=current_only_receipt):
            self.assertEqual(ug._active_antigravity_account_key(NOW), "sub-b")

        empty_accounts_receipt = {
            "antigravity": {"activeAccountId": None, "accounts": [], "currentAccount": {}}
        }
        with self._patch_env(), mock.patch.object(ug, "_orca_list", return_value=empty_accounts_receipt):
            self.assertIsNone(ug._active_antigravity_account_key(NOW))


class SavedAntigravityBlockLookupTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state = os.path.join(self.tmp.name, "state")
        os.makedirs(self.state, exist_ok=True)
        self.banner_path = os.path.join(self.tmp.name, "antigravity-banner.json")
        self.missing_telemetry = os.path.join(self.tmp.name, "missing-host-telemetry.json")
        self.rt_pauses = os.path.join(self.tmp.name, "runtime-pauses.json")
        self.fleet_pauses = os.path.join(self.tmp.name, "fleet-pauses.json")

    def _patch_ctx(self, receipt, banner_path=None):
        bpath = banner_path or self.banner_path
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.dict(os.environ, {
            "HOST_TELEMETRY_FILE": self.missing_telemetry,
            "USAGE_GATE_BANNER_FILE": bpath,
            "USAGE_GATE_RUNTIME_PAUSES": self.rt_pauses,
            "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses,
        }, clear=False))
        stack.enter_context(mock.patch.object(ug, "STATE", self.state))
        stack.enter_context(mock.patch.object(ug, "CONFIG", CONFIG_PATH))
        stack.enter_context(mock.patch.object(ug, "BANNER_FILE", bpath))
        stack.enter_context(mock.patch.object(ug, "HOST_TELEMETRY_FILE", self.missing_telemetry))
        stack.enter_context(mock.patch.object(ug, "_orca_list", return_value=receipt))
        stack.enter_context(mock.patch.object(ug, "live_workers", return_value=[]))
        return stack

    def test_block_saved_for_active_email_only_account_is_found_by_orca_and_fleet_and_run(self):
        for label, acct_sub in (("none_subject", None), ("whitespace_subject", "   ")):
            with self.subTest(case=label):
                banner_path = os.path.join(self.tmp.name, f"banners-{label}.json")
                receipt = {
                    "antigravity": {
                        "activeAccountId": "acct-a",
                        "accounts": [
                            {"id": "acct-a", "email": "a@x.test", "subject": acct_sub},
                            {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                        ],
                        "currentAccount": {"email": "A@X.TEST", "subject": "sub-a"},
                    },
                    "rateLimits": {
                        "antigravity": {
                            "status": "ok",
                            "updatedAt": int(NOW * 1000),
                            "buckets": [
                                {
                                    "group": "Gemini Pro",
                                    "windowName": "weekly",
                                    "usedPercent": 10.0,
                                    "resetsAt": int(FUT * 1000),
                                },
                            ],
                        },
                    },
                }
                with self._patch_ctx(receipt, banner_path=banner_path):
                    ug._block_pool("gemini-pro", FUT, NOW, path=banner_path)
                    accts = ug.orca_antigravity_accounts(now=NOW)
                    fleet = ug._collect_fleet_agy_accounts(
                        NOW, state=self.state, include_orca=True, include_local_telemetry=False,
                    )
                    res = ug.run(
                        "antigravity", None, 90.0, now=NOW, model="gemini-4-neon-high", allow_switch=False,
                    )

                acct_a = next(a for a in accts["accounts"] if a["id"] == "acct-a")
                acct_b = next(a for a in accts["accounts"] if a["id"] == "acct-b")
                self.assertEqual(acct_a["account_key"], "a@x.test")
                self.assertIsNone(acct_a["subject"])
                self.assertEqual(acct_a["aliases"], {"a@x.test", "sub-a"})
                self.assertEqual(acct_a["pools"]["gemini-pro"]["source"], "banner")
                self.assertEqual(acct_a["pools"]["gemini-pro"]["pct"], 100.0)
                self.assertEqual(acct_a["pools"]["gemini-pro"]["resets_at"], FUT)
                self.assertEqual(accts["active"]["gemini-pro"]["source"], "banner")
                self.assertNotIn("gemini-pro", acct_b["pools"])

                fleet_a = next(a for a in fleet["accounts"] if a["id"] == "acct-a")
                fleet_b = next(a for a in fleet["accounts"] if a["id"] == "acct-b")
                self.assertEqual(fleet_a["pools"]["gemini-pro"]["source"], "banner")
                self.assertNotIn("gemini-pro", fleet_b["pools"])
                self.assertEqual(res["verdict"], "blocked")

    def test_preexisting_subject_and_email_blocks_are_both_found_for_email_only_saved_account(self):
        receipt = {
            "antigravity": {
                "activeAccountId": "acct-a",
                "accounts": [
                    {"id": "acct-a", "email": "a@x.test", "subject": None},
                    {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                ],
                "currentAccount": {"email": "a@x.test", "subject": "sub-a"},
            }
        }
        for label, stored_key in (("earlier_version_subject", "sub-a"), ("stored_email", "a@x.test")):
            with self.subTest(stored_key=label):
                banner_path = os.path.join(self.tmp.name, f"preexisting-{label}.json")
                with open(banner_path, "w", encoding="utf-8") as f:
                    json.dump({"accounts": {stored_key: {"gemini-pro": FUT}}}, f)
                with self._patch_ctx(receipt, banner_path=banner_path):
                    accts = ug.orca_antigravity_accounts(now=NOW)
                    acct_a = next(a for a in accts["accounts"] if a["id"] == "acct-a")
                    acct_b = next(a for a in accts["accounts"] if a["id"] == "acct-b")
                    banners_a = ug.read_banners(NOW, path=banner_path, account_key=acct_a["aliases"])
                self.assertEqual(banners_a, {"gemini-pro": FUT})
                self.assertEqual(acct_a["pools"]["gemini-pro"]["source"], "banner")
                self.assertEqual(accts["active"]["gemini-pro"]["source"], "banner")
                self.assertNotIn("gemini-pro", acct_b["pools"])

    def test_current_account_with_other_or_missing_email_does_not_apply_block_to_saved_account(self):
        with open(self.banner_path, "w", encoding="utf-8") as f:
            json.dump({"accounts": {"sub-b": {"gemini-pro": FUT}}}, f)
        for label, current in (
            ("other_email", {"email": "b@x.test", "subject": "sub-b"}),
            ("missing_email", {"email": None, "subject": "sub-b"}),
        ):
            with self.subTest(case=label):
                receipt = {
                    "antigravity": {
                        "activeAccountId": "acct-a",
                        "accounts": [
                            {"id": "acct-a", "email": "a@x.test", "subject": None},
                            {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                        ],
                        "currentAccount": current,
                    }
                }
                with self._patch_ctx(receipt):
                    accts = ug.orca_antigravity_accounts(now=NOW)
                    fleet = ug._collect_fleet_agy_accounts(
                        NOW, state=self.state, include_orca=True, include_local_telemetry=False,
                    )
                acct_a = next(a for a in accts["accounts"] if a["id"] == "acct-a")
                acct_b = next(a for a in accts["accounts"] if a["id"] == "acct-b")
                self.assertNotIn("gemini-pro", acct_a["pools"])
                self.assertIsNone(accts["active"])
                self.assertEqual(acct_b["pools"]["gemini-pro"]["source"], "banner")

                fleet_a = next(a for a in fleet["accounts"] if a["id"] == "acct-a")
                self.assertNotIn("gemini-pro", fleet_a["pools"])

    def test_saved_account_with_own_subject_keeps_own_subject_and_ignores_other_current_subject(self):
        receipt = {
            "antigravity": {
                "activeAccountId": "acct-a",
                "accounts": [
                    {"id": "acct-a", "email": "a@x.test", "subject": "sub-a-own"},
                    {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                ],
                "currentAccount": {"email": "a@x.test", "subject": "sub-other"},
            }
        }
        other_banner = os.path.join(self.tmp.name, "banner-other.json")
        with open(other_banner, "w", encoding="utf-8") as f:
            json.dump({"accounts": {"sub-other": {"gemini-pro": FUT}}}, f)
        with self._patch_ctx(receipt, banner_path=other_banner):
            accts_other = ug.orca_antigravity_accounts(now=NOW)
        acct_a_other = next(a for a in accts_other["accounts"] if a["id"] == "acct-a")
        self.assertEqual(acct_a_other["subject"], "sub-a-own")
        self.assertEqual(acct_a_other["account_key"], "sub-a-own")
        self.assertNotIn("gemini-pro", acct_a_other["pools"])

        own_banner = os.path.join(self.tmp.name, "banner-own.json")
        with open(own_banner, "w", encoding="utf-8") as f:
            json.dump({"accounts": {"sub-a-own": {"gemini-pro": FUT}}}, f)
        with self._patch_ctx(receipt, banner_path=own_banner):
            accts_own = ug.orca_antigravity_accounts(now=NOW)
        acct_a_own = next(a for a in accts_own["accounts"] if a["id"] == "acct-a")
        self.assertEqual(acct_a_own["pools"]["gemini-pro"]["source"], "banner")

        # Email-only account must not steal a subject explicitly owned by another saved account.
        collision_receipt = {
            "antigravity": {
                "activeAccountId": "acct-a",
                "accounts": [
                    {"id": "acct-a", "email": "a@x.test", "subject": None},
                    {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
                ],
                "currentAccount": {"email": "a@x.test", "subject": "sub-b"},
            }
        }
        collision_banner = os.path.join(self.tmp.name, "banner-collision.json")
        with open(collision_banner, "w", encoding="utf-8") as f:
            json.dump({"accounts": {"sub-b": {"gemini-pro": FUT}}}, f)
        with self._patch_ctx(collision_receipt, banner_path=collision_banner):
            self.assertEqual(ug._active_antigravity_account_key(NOW), "a@x.test")
            accts_col = ug.orca_antigravity_accounts(now=NOW)
        acct_a_col = next(a for a in accts_col["accounts"] if a["id"] == "acct-a")
        self.assertEqual(acct_a_col["account_key"], "a@x.test")
        self.assertNotIn("gemini-pro", acct_a_col["pools"])

    def test_switch_from_email_only_account_preserves_stable_key_cooldown_and_saved_reading(self):
        accounts = [
            {"id": "acct-a", "email": "a@x.test", "subject": None},
            {"id": "acct-b", "email": "b@x.test", "subject": "sub-b"},
        ]
        last_good_path = os.path.join(self.state, "antigravity-accounts.last-good.json")
        with open(last_good_path, "w", encoding="utf-8") as f:
            json.dump({
                "a@x.test": {
                    "gemini-pro": {"pct": 15.0, "resets_at": FUT, "observed_at": NOW - 600},
                },
            }, f)

        def rl_ok(pct, ts):
            return {
                "status": "ok",
                "updatedAt": int(ts * 1000),
                "buckets": [{
                    "group": "Gemini Pro",
                    "windowName": "weekly",
                    "usedPercent": pct,
                    "resetsAt": int(FUT * 1000),
                }],
            }

        state_ref = {"active": "acct-a", "a_pct": 95.0, "b_pct": 20.0, "ts": NOW, "a_not_read": False}
        selects = []

        def current_receipt():
            cur = (
                {"email": "a@x.test", "subject": "sub-a"}
                if state_ref["active"] == "acct-a"
                else {"email": "b@x.test", "subject": "sub-b"}
            )
            a_rl = {"status": "not-read"} if state_ref["a_not_read"] else rl_ok(state_ref["a_pct"], state_ref["ts"])
            b_rl = rl_ok(state_ref["b_pct"], state_ref["ts"])
            active_rl = a_rl if state_ref["active"] == "acct-a" else b_rl
            return {
                "antigravity": {
                    "activeAccountId": state_ref["active"],
                    "chatAgySignedOut": False,
                    "accounts": accounts,
                    "currentAccount": cur,
                },
                "rateLimits": {
                    "antigravity": active_rl,
                    "antigravityAccounts": [
                        {"accountId": "acct-a", "email": "a@x.test", "active": state_ref["active"] == "acct-a", "rateLimits": a_rl},
                        {"accountId": "acct-b", "email": "b@x.test", "active": state_ref["active"] == "acct-b", "rateLimits": b_rl},
                    ],
                },
            }

        def fake_subprocess_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": current_receipt()}))
            if args[1:3] == ["account", "select"]:
                selects.append(args[-1])
                state_ref["active"] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected subprocess call: {args}")

        with contextlib.ExitStack() as stack:
            stack.enter_context(mock.patch.dict(os.environ, {
                "HOST_TELEMETRY_FILE": self.missing_telemetry,
                "USAGE_GATE_BANNER_FILE": self.banner_path,
                "USAGE_GATE_RUNTIME_PAUSES": self.rt_pauses,
                "USAGE_GATE_FLEET_PAUSES": self.fleet_pauses,
            }, clear=False))
            stack.enter_context(mock.patch.object(ug, "ORCA", "orca"))
            stack.enter_context(mock.patch.object(ug, "STATE", self.state))
            stack.enter_context(mock.patch.object(ug, "CONFIG", CONFIG_PATH))
            stack.enter_context(mock.patch.object(ug, "BANNER_FILE", self.banner_path))
            stack.enter_context(mock.patch.object(ug, "HOST_TELEMETRY_FILE", self.missing_telemetry))
            stack.enter_context(mock.patch.object(ug, "live_workers", return_value=[]))
            stack.enter_context(mock.patch.object(ug.subprocess, "run", side_effect=fake_subprocess_run))
            stack.enter_context(contextlib.redirect_stderr(io.StringIO()))

            res_sw = ug.run("antigravity", None, 90.0, now=NOW, model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b"])
            self.assertEqual((res_sw["verdict"], res_sw["account_key"]), ("allowed", "sub-b"))

            with open(os.path.join(self.state, "antigravity-switch-state.json"), encoding="utf-8") as f:
                sw_doc = json.load(f)
            self.assertEqual(sw_doc["last_switch_from"], "a@x.test")

            with open(last_good_path, encoding="utf-8") as f:
                lg_doc = json.load(f)
            self.assertIn("a@x.test", lg_doc)
            self.assertNotIn("sub-a", lg_doc)
            self.assertEqual(lg_doc["a@x.test"]["gemini-pro"]["pct"], 95.0)

            state_ref["ts"] = NOW + 60
            state_ref["a_not_read"] = True
            accts_after = ug.orca_antigravity_accounts(now=NOW + 60)
            acct_a_after = next(a for a in accts_after["accounts"] if a["id"] == "acct-a")
            self.assertEqual(acct_a_after["account_key"], "a@x.test")
            self.assertEqual(acct_a_after["pools"]["gemini-pro"]["pct"], 95.0)

            fleet_after = ug._collect_fleet_agy_accounts(
                NOW + 60, state=self.state, include_orca=True, include_local_telemetry=False,
            )
            self.assertEqual(len(fleet_after["accounts"]), 2)

            state_ref["a_not_read"] = False
            state_ref["a_pct"] = 30.0
            state_ref["b_pct"] = 95.0
            res_cd = ug.run("antigravity", None, 90.0, now=NOW + 60, model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b"])
            self.assertEqual((res_cd["verdict"], res_cd["account_key"]), ("blocked", "sub-b"))


if __name__ == "__main__":
    unittest.main()
