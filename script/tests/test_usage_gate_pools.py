import contextlib
import importlib.util
import io
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
UG_PATH = REPO_ROOT / "script" / "usage-gate.py"
FLEET_HEALTH_PATH = REPO_ROOT / "script" / "fleet-health-check.sh"


def _load_ug():
    spec = importlib.util.spec_from_file_location("ug_pools_test", str(UG_PATH))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _write_json(path, data):
    path = pathlib.Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data), encoding="utf-8")


def _iso_utc(ts):
    return datetime.fromtimestamp(float(ts), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _agy_quota_doc(
    obs_ts,
    reset_iso,
    gemini_rem=80,
    claude_rem=0,
    signed_in=True,
    email=None,
    subject=None,
    account_key=None,
    host="hosta",
):
    agy = {
        "signed_in": signed_in,
        "pools": {
            "gemini": {
                "weekly_remaining_pct": gemini_rem,
                "weekly_resets_at": reset_iso,
            },
            "claude": {
                "weekly_remaining_pct": claude_rem,
                "weekly_resets_at": reset_iso,
            },
        },
    }
    if email is not None or subject is not None or account_key is not None:
        agy["account_email"] = email
        agy["account_subject"] = subject
        agy["account_key"] = account_key or subject or (email.lower() if email else None)
    return {
        "schema": 1,
        "host": host,
        "generated_at": _iso_utc(obs_ts),
        "generated_at_epoch": int(obs_ts),
        "agy": agy,
    }


def _claude_doc(obs_ts, reset_ts, pct, org_uuid):
    return {
        "_written_at": int(obs_ts),
        "org_uuid": org_uuid,
        "seven_day": {
            "used_percentage": float(pct),
            "resets_at": float(reset_ts),
        },
    }


def _orca_agy_rl(status="ok", gemini_used=20.0, claude_used=100.0, updated_ms=None, reset_ms=None,
                 account_id=None, email=None):
    buckets = []
    if status == "ok":
        buckets = [
            {
                "id": "gemini-weekly",
                "group": "Gemini Models",
                "windowName": "Weekly Limit Remaining",
                "usedPercent": gemini_used,
                "windowMinutes": 10080,
                "resetsAt": reset_ms,
            },
            {
                "id": "3p-weekly",
                "group": "Claude and GPT models",
                "windowName": "Weekly Limit Remaining",
                "usedPercent": claude_used,
                "windowMinutes": 10080,
                "resetsAt": reset_ms,
            },
        ]
    rl = {
        "provider": "antigravity",
        "status": status,
        "updatedAt": updated_ms,
        "buckets": buckets,
    }
    if account_id or email:
        rl["usageMetadata"] = {
            "account": {k: v for k, v in (("id", account_id), ("email", email)) if v},
            "readingAccount": {"accountId": account_id} if account_id else {},
        }
    return rl


class TestUsageGateAllSubscriptionsPools(unittest.TestCase):
    CLAUDE_1 = "dcb951e1-0557-4d7d-9d71-ee41c425fac7"
    CLAUDE_2 = "dea020a6-a014-4785-8a9b-b1b0e52682a9"
    AGY_1_SUB = "107728379519156035466"
    AGY_2_SUB = "110208660178194209253"

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="ug-pools-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.state = self.tmp / "state"
        self.state.mkdir(parents=True, exist_ok=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.banner = self.tmp / "banner.json"
        self.config_path = self.tmp / "usage-gate.config.json"
        with open(REPO_ROOT / "script" / "usage-gate.config.json", encoding="utf-8") as fh:
            cfg = json.load(fh)
        cfg["pauses"] = []
        _write_json(self.config_path, cfg)
        self.now = time.time()
        self.fut = self.now + 2 * 86400
        self.fut_iso = _iso_utc(self.fut)
        self.ug = _load_ug()
        self.old_state = self.ug.STATE
        self.ug.STATE = str(self.state)
        self.addCleanup(setattr, self.ug, "STATE", self.old_state)
        self.old_banner = self.ug.BANNER_FILE
        self.ug.BANNER_FILE = str(self.banner)
        self.addCleanup(setattr, self.ug, "BANNER_FILE", self.old_banner)
        self.old_tele = self.ug.HOST_TELEMETRY_FILE
        self.ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        self.addCleanup(setattr, self.ug, "HOST_TELEMETRY_FILE", self.old_tele)
        self.old_cfg = self.ug.CONFIG
        self.ug.CONFIG = str(self.config_path)
        self.addCleanup(setattr, self.ug, "CONFIG", self.old_cfg)
        self.old_orca = self.ug.ORCA
        self.ug.ORCA = "orca"
        self.addCleanup(setattr, self.ug, "ORCA", self.old_orca)
        self.env_patch = mock.patch.dict(
            os.environ,
            {
                "USAGE_GATE_STATE": str(self.state),
                "USAGE_GATE_CONFIG": str(self.config_path),
                "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
                "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime-pauses.json"),
                "USAGE_GATE_CLAUDE_POOLS": str(self.tmp / "claude-pools.json"),
                "HOST_TELEMETRY_FILE": str(self.local_tele),
                "USAGE_GATE_ORCA": "orca",
            },
        )
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)
        # The machine running the tests may hold a live agy session or an Orca terminal.
        self.real_agy_session = self.ug.local_antigravity_session
        session_patch = mock.patch.object(self.ug, "local_antigravity_session", return_value=None)
        session_patch.start()
        self.addCleanup(session_patch.stop)

    def _orca_two_agy(self, active_id="acct-1", rl_active=None, rl_inactive=None, active_signed_out=False):
        accounts = [
            {"id": "acct-1", "email": "alpha.owner@example.test", "subject": self.AGY_1_SUB},
            {"id": "acct-2", "email": "beta.owner@example.test", "subject": self.AGY_2_SUB},
        ]
        active_entry = next(a for a in accounts if a["id"] == active_id)
        inactive_entry = next(a for a in accounts if a["id"] != active_id)
        rl_act = rl_active if rl_active is not None else _orca_agy_rl(
            status="ok",
            gemini_used=80.0,
            claude_used=100.0,
            updated_ms=int((self.now - 120) * 1000),
            reset_ms=int(self.fut * 1000),
            account_id=active_entry["id"],
            email=active_entry["email"],
        )
        rl_inact = rl_inactive if rl_inactive is not None else _orca_agy_rl(status="not-read")
        return {
            "claude": {"accounts": []},
            "antigravity": {
                "accounts": accounts,
                "activeAccountId": active_id,
                "selectedAccountId": active_id,
                "currentAccount": {
                    "email": active_entry["email"],
                    "subject": active_entry["subject"],
                },
                "chatAgySignedOut": active_signed_out,
            },
            "rateLimits": {
                "antigravity": rl_act,
                "antigravityAccounts": [
                    {
                        "accountId": active_entry["id"],
                        "email": active_entry["email"],
                        "active": True,
                        "rateLimits": rl_act,
                    },
                    {
                        "accountId": inactive_entry["id"],
                        "email": inactive_entry["email"],
                        "active": False,
                        "rateLimits": rl_inact,
                    },
                ],
            },
        }

    def test_pools_cli_and_json_show_all_four_subscriptions(self):
        # Two Claude pools across hosts.
        _write_json(
            self.state / "hosts" / "bluedevil" / "claude-rate-limits.json",
            _claude_doc(self.now - 180, self.fut, 80.0, self.CLAUDE_1),
        )
        _write_json(
            self.state / "hosts" / "niteking" / "claude-rate-limits.json",
            _claude_doc(self.now - 90, self.fut, 45.0, self.CLAUDE_2),
        )
        # Two AGY accounts across fleet hosts: mini5 has null subject (email-only alias for AGY_1),
        # miniu is active on AGY_2.
        _write_json(
            self.state / "hosts" / "bluedevil" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 120, self.fut_iso, gemini_rem=20, claude_rem=0,
                email="alpha.owner@example.test", subject=self.AGY_1_SUB, host="bluedevil",
            ),
        )
        _write_json(
            self.state / "hosts" / "mini5" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 240, self.fut_iso, gemini_rem=25, claude_rem=0,
                email="alpha.owner@example.test", subject=None,
                account_key="alpha.owner@example.test", host="mini5",
            ),
        )
        _write_json(
            self.state / "hosts" / "miniu" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 60, self.fut_iso, gemini_rem=75, claude_rem=50,
                email="beta.owner@example.test", subject=self.AGY_2_SUB, host="miniu",
            ),
        )

        orca_payload = self._orca_two_agy()
        buf_json = io.StringIO()
        buf_text = io.StringIO()
        with mock.patch.object(self.ug, "_orca_list", return_value=orca_payload), \
                mock.patch.object(self.ug, "read_claude_json", return_value={}), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"):
            with contextlib.redirect_stdout(buf_json):
                rc_json = self.ug.main(["pools", "--json"])
            with contextlib.redirect_stdout(buf_text):
                rc_text = self.ug.main(["pools"])

        self.assertEqual(rc_json, 0)
        self.assertEqual(rc_text, 0)
        payload = json.loads(buf_json.getvalue())

        # Backwards-compatible Claude keys remain intact.
        self.assertIn(self.CLAUDE_1, payload["pools"])
        self.assertIn(self.CLAUDE_2, payload["pools"])
        # New Antigravity pools and unified subscriptions list contain all 4 subscriptions.
        self.assertIn("antigravity_pools", payload)
        self.assertIn("subscriptions", payload)
        self.assertEqual(len(payload["antigravity_pools"]), 2)
        self.assertEqual(len(payload["subscriptions"]), 4)

        agy1 = payload["antigravity_pools"][self.AGY_1_SUB]
        agy2 = payload["antigravity_pools"][self.AGY_2_SUB]
        self.assertEqual(agy1["provider"], "antigravity")
        self.assertEqual(agy1["verdict"], "allowed")
        self.assertEqual(agy1["weekly_used"], 80.0)
        self.assertEqual(agy1["headroom"], 10.0)
        self.assertEqual(agy1["hosts"], ["bluedevil", "mini5"])
        self.assertIsNotNone(agy1["resets_local"])
        self.assertIsNotNone(agy1["reading_age_min"])
        # Raw email must be masked in display field.
        self.assertNotIn("alpha.owner@example.test", agy1["account"])

        self.assertEqual(agy2["provider"], "antigravity")
        self.assertEqual(agy2["verdict"], "allowed")
        self.assertEqual(agy2["weekly_used"], 25.0)
        self.assertEqual(agy2["headroom"], 65.0)
        self.assertEqual(agy2["hosts"], ["miniu"])
        self.assertIsNotNone(agy2["resets_local"])
        self.assertIsNotNone(agy2["reading_age_min"])

        # Every unified subscription row has the required schema keys.
        required_keys = {
            "provider", "account", "account_key", "verdict", "weekly_used",
            "headroom", "resets_local", "reading_age_min", "hosts",
        }
        for sub in payload["subscriptions"]:
            self.assertTrue(required_keys.issubset(sub.keys()), sub)

        # Text output lists both Claude and Antigravity rows with usage, headroom, resets, age, hosts.
        text_out = buf_text.getvalue()
        self.assertIn(self.CLAUDE_1, text_out)
        self.assertIn(self.CLAUDE_2, text_out)
        self.assertIn("antigravity", text_out)
        self.assertIn(self.AGY_1_SUB[:8], text_out)
        self.assertIn(self.AGY_2_SUB[:8], text_out)
        self.assertIn("miniu", text_out)
        self.assertIn("used=25%", text_out)
        self.assertIn("headroom=65%", text_out)
        self.assertIn("resets=", text_out)
        self.assertIn("age=", text_out)

    def test_pools_reads_last_good_cache_for_inactive_agy_account(self):
        # Only host bluedevil has a host quota file (AGY_1); AGY_2 comes from antigravity-accounts.last-good.json.
        _write_json(
            self.state / "hosts" / "bluedevil" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 120, self.fut_iso, gemini_rem=20, claude_rem=0,
                email="alpha.owner@example.test", subject=self.AGY_1_SUB, host="bluedevil",
            ),
        )
        _write_json(
            self.state / "antigravity-accounts.last-good.json",
            {
                self.AGY_2_SUB: {
                    "gemini-pro": {
                        "pct": 30.0,
                        "resets_at": self.fut,
                        "observed_at": self.now - 1800,
                        "source": "probe-agy",
                    },
                    "gemini-flash": {
                        "pct": 30.0,
                        "resets_at": self.fut,
                        "observed_at": self.now - 1800,
                        "source": "probe-agy",
                    },
                },
            },
        )
        orca_payload = self._orca_two_agy()
        buf = io.StringIO()
        with mock.patch.object(self.ug, "_orca_list", return_value=orca_payload), \
                mock.patch.object(self.ug, "read_claude_json", return_value={}), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                contextlib.redirect_stdout(buf):
            rc = self.ug.main(["pools", "--json"])

        self.assertEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        agy2 = payload["antigravity_pools"][self.AGY_2_SUB]
        self.assertEqual(agy2["verdict"], "allowed")
        self.assertEqual(agy2["weekly_used"], 30.0)
        self.assertEqual(agy2["headroom"], 60.0)
        self.assertTrue(agy2["carried"])
        self.assertAlmostEqual(agy2["reading_age_min"], 30.0, delta=0.5)

    def test_show_aggregates_two_accounts_across_fleet_hosts_and_last_good(self):
        # Host bluedevil runs AGY_1 (80% used), host miniu runs AGY_2 (25% used).
        _write_json(
            self.state / "hosts" / "bluedevil" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 120, self.fut_iso, gemini_rem=20, claude_rem=0,
                email="alpha.owner@example.test", subject=self.AGY_1_SUB, host="bluedevil",
            ),
        )
        _write_json(
            self.state / "hosts" / "miniu" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 60, self.fut_iso, gemini_rem=75, claude_rem=60,
                email="beta.owner@example.test", subject=self.AGY_2_SUB, host="miniu",
            ),
        )

        # Case 1: With Orca returning both saved accounts (AGY_2 inactive/not-read locally).
        orca_payload = self._orca_two_agy()
        buf_json = io.StringIO()
        buf_text = io.StringIO()
        with mock.patch.object(self.ug, "_orca_list", return_value=orca_payload), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"):
            with contextlib.redirect_stdout(buf_json):
                rc = self.ug.main(["show", "--provider", "antigravity", "--json"])
            with contextlib.redirect_stdout(buf_text):
                self.ug.main(["show", "--provider", "antigravity"])
        self.assertEqual(rc, 0)
        rows = {r["provider"]: r for r in json.loads(buf_json.getvalue())}
        gpro = rows["antigravity/gemini-pro"]
        self.assertEqual(gpro["accounts"], 2)
        self.assertEqual(gpro["headroom"], 75.0)  # (90-80) + (90-25) = 75
        self.assertEqual(gpro["unread"], [])
        self.assertEqual(len(gpro.get("account_readings") or []), 2)
        self.assertNotIn("not read yet", buf_text.getvalue())
        self.assertIn("combined headroom: 75 points across 2 accounts", buf_text.getvalue())

        # Case 2: Even when Orca is unavailable, show still aggregates both accounts from hosts/*/antigravity-quota.json.
        buf_no_orca = io.StringIO()
        with mock.patch.object(self.ug, "_orca_list", side_effect=RuntimeError("orca down")), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                contextlib.redirect_stdout(buf_no_orca):
            rc_no_orca = self.ug.main(["show", "--provider", "antigravity", "--json"])
        self.assertEqual(rc_no_orca, 0)
        rows2 = {r["provider"]: r for r in json.loads(buf_no_orca.getvalue())}
        gpro2 = rows2["antigravity/gemini-pro"]
        self.assertEqual(gpro2["accounts"], 2)
        self.assertEqual(gpro2["headroom"], 75.0)
        self.assertEqual(gpro2["unread"], [])

    def test_negative_paths_stale_corrupt_missing_degrade_cleanly(self):
        # Corrupt host quota file.
        corrupt = self.state / "hosts" / "badhost" / "antigravity-quota.json"
        corrupt.parent.mkdir(parents=True, exist_ok=True)
        corrupt.write_text("{broken json", encoding="utf-8")

        # Stale host quota file (> MAX_AGE, 3 hours old) for AGY_1.
        _write_json(
            self.state / "hosts" / "stalehost" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 3 * 3600, self.fut_iso, gemini_rem=90, claude_rem=90,
                email="alpha.owner@example.test", subject=self.AGY_1_SUB, host="stalehost",
            ),
        )
        # Corrupt last-good file.
        (self.state / "antigravity-accounts.last-good.json").write_text("not-json", encoding="utf-8")

        # Orca lists AGY_1 (not-read) and AGY_2 (not-read).
        orca_payload = self._orca_two_agy(
            rl_active=_orca_agy_rl(status="not-read"),
            rl_inactive=_orca_agy_rl(status="not-read"),
        )
        buf = io.StringIO()
        with mock.patch.object(self.ug, "_orca_list", return_value=orca_payload), \
                mock.patch.object(self.ug, "read_claude_json", return_value={}), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                contextlib.redirect_stdout(buf):
            rc = self.ug.main(["pools", "--json"])

        # No allowed pool -> exit 4 (not crash!).
        self.assertEqual(rc, 4)
        payload = json.loads(buf.getvalue())
        self.assertGreaterEqual(len(payload["errors"]), 2)
        agy1 = payload["antigravity_pools"][self.AGY_1_SUB]
        agy2 = payload["antigravity_pools"][self.AGY_2_SUB]
        self.assertEqual(agy1["verdict"], "stale")
        self.assertIsNone(agy1["weekly_used"])
        self.assertIsNone(agy1["headroom"])
        self.assertIsNotNone(agy1["reading_age_min"])
        self.assertEqual(agy1["hosts"], ["stalehost"])

        self.assertEqual(agy2["verdict"], "unread")
        self.assertIsNone(agy2["weekly_used"])
        self.assertIsNone(agy2["headroom"])

    def test_probe_stale_agy_refreshes_on_idle_host_and_restores_selection(self):
        # Active account is acct-1 (fresh); acct-2 is unread.
        active = ["acct-1"]
        select_calls = []

        def fake_orca_list(timeout=5):
            if active[0] == "acct-1":
                return self._orca_two_agy(active_id="acct-1")
            return self._orca_two_agy(
                active_id="acct-2",
                rl_active=_orca_agy_rl(
                    status="ok",
                    gemini_used=35.0,
                    claude_used=60.0,
                    updated_ms=int(self.now * 1000),
                    reset_ms=int(self.fut * 1000),
                    account_id="acct-2",
                    email="beta.owner@example.test",
                ),
            )

        def fake_run(args, **kwargs):
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                target = args[-1]
                select_calls.append(target)
                active[0] = target
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected subprocess call: {args}")

        with mock.patch.object(self.ug, "_orca_list", side_effect=fake_orca_list), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(self.ug, "this_host", return_value="miniu"):
            res = self.ug.probe_stale_antigravity_accounts(now=self.now, max_age_min=60.0, live_clock=False)

        self.assertEqual(select_calls, ["acct-2", "acct-1"])
        self.assertEqual(active[0], "acct-1")
        self.assertTrue(res["restored"])
        self.assertEqual(len(res["probed"]), 1)
        self.assertEqual(res["probed"][0]["account_key"], self.AGY_2_SUB)
        self.assertEqual(res["probed"][0]["status"], "ok")

        # Persisted in antigravity-accounts.last-good.json so pools immediately sees both accounts live.
        saved = json.loads((self.state / "antigravity-accounts.last-good.json").read_text(encoding="utf-8"))
        self.assertIn(self.AGY_2_SUB, saved)
        self.assertEqual(saved[self.AGY_2_SUB]["gemini-pro"]["pct"], 35.0)

    def test_probe_stale_agy_never_switches_when_worker_active_or_unreadable(self):
        orca_payload = self._orca_two_agy()
        for worker_state in ([{"agent": "antigravity", "model": "gemini-4-neon-high"}], None):
            with self.subTest(worker_state=worker_state):
                with mock.patch.object(self.ug, "_orca_list", return_value=orca_payload), \
                        mock.patch.object(self.ug, "live_workers", return_value=worker_state), \
                        mock.patch.object(self.ug.subprocess, "run") as run_mock:
                    res = self.ug.probe_stale_antigravity_accounts(now=self.now, max_age_min=60.0, live_clock=False)
                run_mock.assert_not_called()
                self.assertEqual(res["probed"], [])
                self.assertIsNotNone(res["skipped"])

    def test_probe_stale_agy_handles_unreachable_secondary_and_restores_original(self):
        active = ["acct-1"]
        select_calls = []

        def fake_orca_list(timeout=5):
            if active[0] == "acct-1":
                return self._orca_two_agy(active_id="acct-1")
            return self._orca_two_agy(
                active_id="acct-2",
                active_signed_out=True,
                rl_active=_orca_agy_rl(status="error"),
            )

        def fake_run(args, **kwargs):
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                target = args[-1]
                select_calls.append(target)
                active[0] = target
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected subprocess call: {args}")

        with mock.patch.object(self.ug, "_orca_list", side_effect=fake_orca_list), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(self.ug, "this_host", return_value="miniu"):
            res = self.ug.probe_stale_antigravity_accounts(now=self.now, max_age_min=60.0, live_clock=False)

        self.assertEqual(select_calls, ["acct-2", "acct-1"])
        self.assertEqual(active[0], "acct-1")
        self.assertTrue(res["restored"])
        self.assertEqual(res["probed"][0]["status"], "unread")

    def test_probe_stale_agy_remote_host_merges_sanitized_pools(self):
        remote_reply = {
            "host": "miniu",
            "probed": [
                {
                    "account_key": self.AGY_2_SUB,
                    "status": "ok",
                    "pools": {
                        "gemini-pro": {
                            "pct": 15.0,
                            "resets_at": self.fut,
                            "observed_at": self.now,
                            "source": "orca-rate-limits",
                        },
                    },
                },
            ],
            "skipped": None,
            "restored": True,
        }
        proc_mock = mock.Mock(returncode=0, stdout=json.dumps(remote_reply), stderr="")
        with mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                mock.patch.object(self.ug.subprocess, "run", return_value=proc_mock):
            res = self.ug.probe_stale_antigravity_accounts(
                now=self.now, max_age_min=60.0, host="miniu", live_clock=False,
            )
        self.assertTrue(res["restored"])
        saved = json.loads((self.state / "antigravity-accounts.last-good.json").read_text(encoding="utf-8"))
        self.assertEqual(saved[self.AGY_2_SUB]["gemini-pro"]["pct"], 15.0)

    def _probe_remote(self, started_at, observed_at):
        reply = {
            "host": "miniu",
            "probed": [{
                "account_key": self.AGY_2_SUB,
                "status": "ok",
                "pools": {"gemini-pro": {"pct": 15.0, "resets_at": self.fut, "observed_at": observed_at}},
            }],
            "skipped": None,
            "restored": True,
        }
        proc = mock.Mock(returncode=0, stdout=json.dumps(reply), stderr="")
        with mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                mock.patch.object(self.ug.subprocess, "run", return_value=proc):
            return self.ug.probe_stale_antigravity_accounts(now=started_at, host="miniu", live_clock=True)

    def test_remote_probe_keeps_a_reading_stamped_after_a_slow_start(self):
        res = self._probe_remote(started_at=time.time() - 20, observed_at=time.time())
        self.assertEqual(res["probed"][0]["status"], "ok")
        saved = json.loads((self.state / "antigravity-accounts.last-good.json").read_text(encoding="utf-8"))
        self.assertEqual(saved[self.AGY_2_SUB]["gemini-pro"]["pct"], 15.0)

    def test_remote_probe_never_reports_ok_for_a_reading_it_drops(self):
        res = self._probe_remote(started_at=time.time(), observed_at=time.time() + 600)
        self.assertEqual(res["probed"][0]["status"], "unread")
        self.assertFalse((self.state / "antigravity-accounts.last-good.json").exists())

    def _probe_local(self, original_status="ok", restore_works=True, live_workers=None, ps=(0, ""),
                     now=None, secondary_status="ok"):
        now = self.now if now is None else now
        active = ["acct-1"]
        selected = []

        def reading(account_id, email, status):
            if status != "ok":
                return _orca_agy_rl(status=status)
            return _orca_agy_rl(
                status="ok", gemini_used=35.0, claude_used=60.0, updated_ms=int(now * 1000),
                reset_ms=int(self.fut * 1000), account_id=account_id, email=email)

        def fake_orca_list(timeout=5):
            if active[0] == "acct-1":
                return self._orca_two_agy(active_id="acct-1", rl_active=reading(
                    "acct-1", "alpha.owner@example.test", original_status))
            return self._orca_two_agy(active_id="acct-2", rl_active=reading(
                "acct-2", "beta.owner@example.test", secondary_status))

        def fake_run(args, **kwargs):
            if args[0] == "ps":
                return mock.Mock(returncode=ps[0], stdout=ps[1], stderr="")
            self.assertEqual(args[:5], ["orca", "account", "select", "--agent", "antigravity"])
            selected.append(args[-1])
            if args[-1] == "acct-1" and not restore_works:
                return mock.Mock(returncode=1, stdout="", stderr="")
            active[0] = args[-1]
            return mock.Mock(returncode=0, stdout="", stderr="")

        workers = live_workers or mock.Mock(return_value=[])
        with mock.patch.object(self.ug, "_orca_list", side_effect=fake_orca_list), \
                mock.patch.object(self.ug, "live_workers", workers), \
                mock.patch.object(self.ug, "AGY_ROLLBACK_VERIFY_TIMEOUT_SEC", 0), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(self.ug, "this_host", return_value="miniu"):
            res = self.ug.probe_stale_antigravity_accounts(now=now, live_clock=False)
            return res, selected, self.ug._load_agy_switch_state(now)

    @contextlib.contextmanager
    def _real_session_check(self, handle=None, coordinator_runs=None):
        """Run the real session check against a chosen Orca terminal handle and coordinator config."""
        config = self.tmp / "fleet-watch-elon.json"
        config.unlink(missing_ok=True)
        if coordinator_runs is not None:
            _write_json(config, {"runs": coordinator_runs})
        with mock.patch.object(self.ug, "local_antigravity_session", self.real_agy_session), \
                mock.patch.dict(os.environ, {"FLEET_WATCH_COORDINATOR_CONFIG": str(config)}):
            os.environ.pop("ORCA_TERMINAL_HANDLE", None)
            if handle:
                os.environ["ORCA_TERMINAL_HANDLE"] = handle
            yield

    def test_probe_never_switches_while_a_local_antigravity_session_is_live(self):
        agy = "  501 /bin/zsh -l\n42230 /Users/o/.local/bin/agy --dangerously-skip-permissions --model gemini-4-neon-high\n"
        cases = [
            ("agy session", {"ps": (0, agy)}, {}, "active antigravity process running"),
            ("antigravity-cli under node", {"ps": (0, "77 node /opt/x/bin/antigravity-cli chat\n")}, {},
             "active antigravity process running"),
            ("process table unreadable", {"ps": (1, "")}, {}, "antigravity process state unreadable"),
            ("orca terminal", {}, {"handle": "term_abc"}, "coordinator session bound to this host"),
            ("coordinator run", {}, {"coordinator_runs": [{"id": "run_1", "terminal": "term_abc"}]},
             "coordinator session bound to this host"),
        ]
        for label, probe_kw, session_kw, expected in cases:
            with self.subTest(case=label):
                with self._real_session_check(**session_kw):
                    res, selected, _state = self._probe_local(**probe_kw)
                self.assertEqual(selected, [])
                self.assertEqual(res["skipped"], expected)
                self.assertTrue(res["restored"])
                self.assertEqual(res["probed"], [])

        # An idle host: this probe, the sign-in helper and a config with no run are not a session.
        idle = ("1 /sbin/launchd\n88 python3 /Users/o/dotfiles/script/usage-gate.py probe-agy --json\n"
                "89 /Users/o/dotfiles/bin/agy-signin status\n")
        with self._real_session_check(coordinator_runs=[]):
            res, selected, _state = self._probe_local(ps=(0, idle))
        self.assertEqual(selected, ["acct-2", "acct-1"])
        self.assertEqual(res["probed"][0]["status"], "ok")

    def test_probe_sees_live_antigravity_session_behind_node_flags(self):
        live_cases = [
            ("single flag", "77 node --no-warnings /opt/x/bin/antigravity-cli chat\n"),
            ("full node path and multiple flags",
             "78 /opt/homebrew/bin/node --no-warnings --max-old-space-size=4096 /opt/x/bin/antigravity-cli\n"),
            ("flag with value before script",
             "79 node -r /opt/preload.js --no-warnings /opt/x/bin/antigravity-cli\n"),
            ("long require flag before script",
             "80 node --require /opt/preload.js /opt/x/bin/agy\n"),
            ("end of options marker", "81 node --no-warnings -- /opt/x/bin/antigravity-cli\n"),
        ]
        for label, ps_out in live_cases:
            with self.subTest(live=label):
                (self.state / "antigravity-accounts.last-good.json").unlink(missing_ok=True)
                with self._real_session_check(coordinator_runs=[]):
                    res, selected, _state = self._probe_local(ps=(0, ps_out))
                self.assertEqual(selected, [])
                self.assertEqual(res["skipped"], "active antigravity process running")
                self.assertTrue(res["restored"])
                self.assertEqual(res["probed"], [])

        # Negative paths: later arguments to other scripts or commands are not Antigravity sessions.
        idle_cases = [
            ("node running another script with antigravity-cli arg",
             "82 node /opt/other.js /opt/x/bin/antigravity-cli\n"),
            ("node with flag running another script with antigravity-cli arg",
             "83 node --no-warnings /opt/other.js /opt/x/bin/antigravity-cli\n"),
            ("node eval with trailing arg",
             "84 node -e console.log(1) /opt/x/bin/antigravity-cli\n"),
            ("non-node command with flag before arg",
             "85 grep --color /opt/x/bin/antigravity-cli\n"),
            ("python with flag and other script before arg",
             "86 python3 -u /opt/other.py /opt/x/bin/antigravity-cli\n"),
        ]
        for label, ps_out in idle_cases:
            with self.subTest(idle=label):
                (self.state / "antigravity-accounts.last-good.json").unlink(missing_ok=True)
                with self._real_session_check(coordinator_runs=[]):
                    res, selected, _state = self._probe_local(ps=(0, ps_out))
                self.assertEqual(selected, ["acct-2", "acct-1"])
                self.assertEqual(res["probed"][0]["status"], "ok")

        # Unreadable process list still counts as live.
        with self._real_session_check(coordinator_runs=[]), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=OSError("ps missing")):
            self.assertEqual(self.ug.local_antigravity_session(), "antigravity process state unreadable")

    def test_parse_claude_pool_limit_caps_far_future_reset_times(self):
        default_until = self.now + self.ug.CLAUDE_POOL_COOLDOWN_DEFAULT_SEC
        too_far_cases = [
            ("year 9999 ms resetsAt", 'monthly spend limit {"resetsAt": 253402300800000}'),
            ("year 2100 sec resetsAt", 'monthly spend limit {"resetsAt": 4102444800}'),
            ("huge overflow resetsAt", 'rate limit {"resetsAt": 253402300800000000}'),
            ("far future ISO resets at", "monthly spend limit resets at 2099-01-01T00:00:00Z"),
            ("far future resets in days", "monthly spend limit resets in 40d"),
            ("overflow resets in days", f"rate limit resets in {'9' * 400}d"),
            ("just over 32 day cap", f'monthly spend limit {{"resetsAt": {int(self.now + 32 * 86400 + 60)}}}'),
        ]
        for label, text in too_far_cases:
            with self.subTest(too_far=label):
                parsed = self.ug.parse_claude_pool_limit(text, now=self.now)
                self.assertIsNotNone(parsed)
                until, _reason = parsed
                self.assertAlmostEqual(until, default_until, delta=1)

                # Recording from untrusted text stores the default pause and formats until_local safely.
                pools_file = self.tmp / f"pools-{label.replace(' ', '_')}.json"
                rec = self.ug.record_claude_pool_cooldown(
                    self.CLAUDE_1, text=text, now=self.now, path=str(pools_file),
                )
                self.assertAlmostEqual(rec["until"], default_until, delta=1)
                self.assertTrue(rec["until_local"])

        # Negative path: realistic reset times within the monthly window (e.g. 20 days away) are kept.
        twenty_days = int(self.now + 20 * 86400)
        thirty_one_days = int(self.now + 31 * 86400)
        kept_cases = [
            ("20 days epoch sec", f'monthly spend limit {{"resetsAt": {twenty_days}}}', twenty_days),
            ("20 days epoch ms", f'monthly spend limit {{"resetsAt": {twenty_days * 1000}}}', twenty_days),
            ("20 days ISO", f"monthly spend limit resets at {_iso_utc(twenty_days)}", twenty_days),
            ("20 days resets in", "monthly spend limit resets in 20d", self.now + 20 * 86400),
            ("31 days monthly limit", f'monthly spend limit {{"resetsAt": {thirty_one_days}}}', thirty_one_days),
        ]
        for label, text, expected in kept_cases:
            with self.subTest(kept=label):
                parsed = self.ug.parse_claude_pool_limit(text, now=self.now)
                self.assertIsNotNone(parsed)
                until, _reason = parsed
                self.assertAlmostEqual(until, expected, delta=1)

        # Out of scope: an explicit --until set by the owner is not capped by parse_claude_pool_limit.
        explicit_file = self.tmp / "pools-explicit.json"
        rec_explicit = self.ug.record_claude_pool_cooldown(
            self.CLAUDE_1, until=4102444800, reason="manual pause", now=self.now, path=str(explicit_file),
        )
        self.assertAlmostEqual(rec_explicit["until"], 4102444800, delta=1)

    def test_unread_probe_backs_the_account_off_for_an_hour(self):
        res, selected, state = self._probe_local(secondary_status="error")
        self.assertEqual(selected, ["acct-2", "acct-1"])
        self.assertEqual(res["probed"][0]["status"], "unread")
        self.assertTrue(res["restored"])
        self.assertEqual(state["probe_backoff_until"], {self.AGY_2_SUB: self.now + 3600})
        saved = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
        self.assertEqual(saved["probe_backoff_until"], {self.AGY_2_SUB: self.now + 3600})

        # The next fleet-health-fast run, and the last second of the window, select no account.
        for later in (300, 3599):
            with self.subTest(seconds_later=later):
                res, selected, _state = self._probe_local(now=self.now + later)
                self.assertEqual(selected, [])
                self.assertEqual(res["skipped"], "stale accounts in probe back-off")
                self.assertTrue(res["restored"])
                self.assertEqual(res["probed"], [])

    def test_probe_runs_again_after_the_back_off_window(self):
        self._probe_local(secondary_status="error")
        res, selected, state = self._probe_local(now=self.now + 3601)
        self.assertEqual(selected, ["acct-2", "acct-1"])
        self.assertEqual(res["probed"][0]["status"], "ok")
        self.assertEqual(res["probed"][0]["account_key"], self.AGY_2_SUB)
        self.assertTrue(res["restored"])
        self.assertEqual(state["probe_backoff_until"], {})

    def test_a_failed_select_backs_the_account_off_too(self):
        def fake_run(args, **kwargs):
            return mock.Mock(returncode=1 if args[-1] == "acct-2" else 0, stdout="", stderr="")

        with mock.patch.object(self.ug, "_orca_list", return_value=self._orca_two_agy()), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=fake_run):
            res = self.ug.probe_stale_antigravity_accounts(now=self.now, live_clock=False)
        self.assertEqual(res["probed"][0]["status"], "unread")
        self.assertIn(self.AGY_2_SUB, self.ug._load_agy_switch_state(self.now)["probe_backoff_until"])

    def test_probe_does_not_block_a_host_whose_original_account_was_already_unhealthy(self):
        for status in ("error", "not-read"):
            with self.subTest(status=status):
                shutil.rmtree(self.state)
                self.state.mkdir()
                res, selected, switch_state = self._probe_local(original_status=status)
                self.assertEqual(selected, ["acct-2", "acct-1"])
                self.assertTrue(res["restored"])
                self.assertIsNone(switch_state["rollback_failed"])
                self.assertIsNone(switch_state["pending_switch"])

    def test_probe_blocks_the_host_when_the_original_account_is_not_selected_again(self):
        res, _selected, switch_state = self._probe_local(restore_works=False)
        self.assertFalse(res["restored"])
        self.assertEqual(switch_state["rollback_failed"]["expected_account_id"], "acct-1")

    def _run_probe_agy_cli(self, orca_payload=None, live_workers=(), save_state_ok=True):
        buf = io.StringIO()
        orca_val = self._orca_two_agy() if orca_payload is None else orca_payload
        workers_val = [] if live_workers == () else live_workers
        with mock.patch.object(self.ug, "_orca_list", return_value=orca_val), \
                mock.patch.object(self.ug, "live_workers", return_value=workers_val), \
                mock.patch.object(self.ug, "_save_agy_switch_state", return_value=save_state_ok), \
                mock.patch.object(self.ug.subprocess, "run") as run_mock, \
                mock.patch.object(self.ug, "this_host", return_value="miniu"), \
                contextlib.redirect_stdout(buf):
            rc = self.ug.main(["probe-agy", "--json"])
        return rc, json.loads(buf.getvalue()), run_mock

    def test_probe_agy_cli_keeps_restored_false_while_recovery_is_pending(self):
        fresh_both = self._orca_two_agy(
            rl_inactive=_orca_agy_rl(
                status="ok", gemini_used=25.0, claude_used=40.0,
                updated_ms=int((self.now - 60) * 1000), reset_ms=int(self.fut * 1000),
                account_id="acct-2", email="beta.owner@example.test",
            ),
        )
        states = {
            "rollback_failed": {
                "rollback_failed": {
                    "expected_account_id": "acct-1",
                    "expected_account_key": self.AGY_1_SUB,
                    "actual_account_id": "acct-2",
                    "reason": "restore select exited 1",
                    "recorded_at": self.now - 60,
                },
            },
            "pending_switch": {
                "pending_switch": {
                    "from_id": "acct-1",
                    "from_key": self.AGY_1_SUB,
                    "to_id": "acct-2",
                    "to_key": self.AGY_2_SUB,
                    "started_at": self.now - 60,
                },
            },
        }
        for label, sw_doc in states.items():
            for payload_label, orca_payload in (("stale_secondary", self._orca_two_agy()), ("all_fresh", fresh_both)):
                with self.subTest(state=label, accounts=payload_label):
                    (self.state / "antigravity-accounts.last-good.json").unlink(missing_ok=True)
                    _write_json(self.state / "antigravity-switch-state.json", sw_doc)
                    for _run in range(2):
                        rc, payload, run_mock = self._run_probe_agy_cli(orca_payload=orca_payload)
                        self.assertEqual(rc, 1)
                        self.assertFalse(payload["restored"])
                        self.assertEqual(payload["skipped"], "switch recovery pending")
                        self.assertEqual(payload["probed"], [])
                        run_mock.assert_not_called()

                    # Clearing recovery state returns to normal behavior.
                    self.assertTrue(self.ug._clear_agy_rollback_failed(self.now))
                    rc_after, payload_after, run_mock_after = self._run_probe_agy_cli(orca_payload=fresh_both)
                    self.assertEqual(rc_after, 0)
                    self.assertTrue(payload_after["restored"])
                    self.assertEqual(payload_after["skipped"], "all accounts fresh")
                    run_mock_after.assert_not_called()

        # Contrast: an active switch holding the lock with pending_switch written is in progress, not broken.
        (self.state / "antigravity-accounts.last-good.json").unlink(missing_ok=True)
        _write_json(self.state / "antigravity-switch-state.json", states["pending_switch"])
        with self.ug._agy_switch_lock(exclusive=True) as locked:
            self.assertTrue(locked)
            rc_busy, payload_busy, run_mock_busy = self._run_probe_agy_cli()
        self.assertEqual(rc_busy, 0)
        self.assertTrue(payload_busy["restored"])
        self.assertEqual(payload_busy["skipped"], "switch in progress")
        run_mock_busy.assert_not_called()

    def test_probe_agy_cli_other_skips_stay_restored_true_and_exit_zero(self):
        one_acct = self._orca_two_agy()
        one_acct["antigravity"]["accounts"] = [one_acct["antigravity"]["accounts"][0]]
        fresh_both = self._orca_two_agy(
            rl_inactive=_orca_agy_rl(
                status="ok", gemini_used=25.0, claude_used=40.0,
                updated_ms=int((self.now - 60) * 1000), reset_ms=int(self.fut * 1000),
                account_id="acct-2", email="beta.owner@example.test",
            ),
        )
        cases = [
            ("fewer than 2 saved accounts", one_acct, [], True, False),
            ("all accounts fresh", fresh_both, [], True, False),
            ("worker state unreadable", None, None, True, False),
            ("active antigravity workers running", None, [{"agent": "antigravity", "model": "gemini-4-neon-high"}], True, False),
            ("switch in progress", None, [], True, True),
            ("switch state unwritable", None, [], False, False),
        ]
        for expected_skip, orca_payload, workers, save_ok, hold_lock in cases:
            with self.subTest(skipped=expected_skip):
                (self.state / "antigravity-accounts.last-good.json").unlink(missing_ok=True)
                ctx = self.ug._agy_switch_lock(exclusive=True) if hold_lock else contextlib.nullcontext(True)
                with ctx:
                    rc, payload, run_mock = self._run_probe_agy_cli(
                        orca_payload=orca_payload, live_workers=workers, save_state_ok=save_ok,
                    )
                self.assertEqual(rc, 0)
                self.assertTrue(payload["restored"])
                self.assertEqual(payload["skipped"], expected_skip)
                self.assertEqual(payload["probed"], [])
                run_mock.assert_not_called()

    def test_probe_rereads_workers_after_taking_the_lock(self):
        started = [{"agent": "antigravity", "model": "gemini-4-neon-high"}]
        reads = [[], started]
        cache = self.ug.ACTIVE_WORKERS

        def cached_workers(provider, host=None):
            if not cache:
                cache.append(reads.pop(0))
            return cache[0]

        self.addCleanup(cache.clear)
        res, selected, _state = self._probe_local(live_workers=mock.Mock(side_effect=cached_workers))
        self.assertEqual(selected, [])
        self.assertEqual(res["skipped"], "active antigravity workers running")

    def test_probe_stops_when_agy_session_appears_before_lock(self):
        idle = "  1 /sbin/launchd\n"
        agy = "42230 /Users/o/.local/bin/agy --model gemini-4-neon-high\n"
        ps_reads = [(0, idle), (0, agy)]
        selected = []

        def fake_run(args, **kwargs):
            if args[0] == "ps":
                rc, out = ps_reads.pop(0) if ps_reads else (0, agy)
                return mock.Mock(returncode=rc, stdout=out, stderr="")
            selected.append(args[-1])
            return mock.Mock(returncode=0, stdout="", stderr="")

        with self._real_session_check(coordinator_runs=[]), \
                mock.patch.object(self.ug, "_orca_list", return_value=self._orca_two_agy()), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(self.ug, "this_host", return_value="miniu"):
            res = self.ug.probe_stale_antigravity_accounts(now=self.now, live_clock=False)

        self.assertEqual(selected, [])
        self.assertEqual(res["probed"], [])
        self.assertEqual(res["skipped"], "active antigravity process running")
        self.assertTrue(res["restored"])

    def test_probe_stops_before_next_candidate_when_agy_session_appears(self):
        agy_3_sub = "119999999999999999999"
        accounts = [
            {"id": "acct-1", "email": "alpha.owner@example.test", "subject": self.AGY_1_SUB},
            {"id": "acct-2", "email": "beta.owner@example.test", "subject": self.AGY_2_SUB},
            {"id": "acct-3", "email": "gamma.owner@example.test", "subject": agy_3_sub},
        ]
        active = ["acct-1"]
        selected = []
        idle = "  1 /sbin/launchd\n"
        agy = "42230 /Users/o/.local/bin/agy --model gemini-4-neon-high\n"
        session_live = [False]

        def fake_orca_list(timeout=5):
            act = next(a for a in accounts if a["id"] == active[0])
            rl_act = _orca_agy_rl(
                status="ok", gemini_used=35.0, claude_used=60.0,
                updated_ms=int(self.now * 1000), reset_ms=int(self.fut * 1000),
                account_id=act["id"], email=act["email"],
            )
            rl_none = _orca_agy_rl(status="not-read")
            return {
                "claude": {"accounts": []},
                "antigravity": {
                    "accounts": accounts,
                    "activeAccountId": active[0],
                    "selectedAccountId": active[0],
                    "currentAccount": {"email": act["email"], "subject": act["subject"]},
                    "chatAgySignedOut": False,
                },
                "rateLimits": {
                    "antigravity": rl_act,
                    "antigravityAccounts": [
                        {
                            "accountId": a["id"], "email": a["email"], "active": a["id"] == active[0],
                            "rateLimits": rl_act if a["id"] == active[0] else rl_none,
                        }
                        for a in accounts
                    ],
                },
            }

        def fake_run(args, **kwargs):
            if args[0] == "ps":
                return mock.Mock(returncode=0, stdout=agy if session_live[0] else idle, stderr="")
            self.assertEqual(args[:5], ["orca", "account", "select", "--agent", "antigravity"])
            target = args[-1]
            selected.append(target)
            active[0] = target
            if target == "acct-1":
                session_live[0] = True
            return mock.Mock(returncode=0, stdout="", stderr="")

        with self._real_session_check(coordinator_runs=[]), \
                mock.patch.object(self.ug, "_orca_list", side_effect=fake_orca_list), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                mock.patch.object(self.ug, "AGY_ROLLBACK_VERIFY_TIMEOUT_SEC", 0), \
                mock.patch.object(self.ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(self.ug, "this_host", return_value="miniu"):
            res = self.ug.probe_stale_antigravity_accounts(now=self.now, live_clock=False)

        self.assertEqual(selected, ["acct-2", "acct-1"])
        self.assertEqual(active[0], "acct-1")
        self.assertTrue(res["restored"])
        self.assertEqual(res["skipped"], "active antigravity process running")
        self.assertEqual([item["account_key"] for item in res["probed"]], [self.AGY_2_SUB])

    def test_corrupt_or_unreadable_coordinator_config_counts_as_coordinator(self):
        idle = (0, "  1 /sbin/launchd\n")
        config = self.tmp / "coord-check.json"

        def cleanup_config():
            if config.is_dir():
                shutil.rmtree(config)
            elif config.exists():
                config.chmod(0o600)
                config.unlink()

        bad_cases = [("truncated json", '{"runs": ['), ("non-dict json", "[]"), ("directory", None)]
        if os.geteuid() != 0:
            bad_cases.append(("unreadable file", "chmod0"))
        for label, payload in bad_cases:
            with self.subTest(case=label):
                cleanup_config()
                if payload is None:
                    config.mkdir()
                elif payload == "chmod0":
                    config.write_text('{"runs": []}', encoding="utf-8")
                    config.chmod(0o000)
                else:
                    config.write_text(payload, encoding="utf-8")
                try:
                    with mock.patch.object(self.ug, "local_antigravity_session", self.real_agy_session), \
                            mock.patch.dict(os.environ, {"FLEET_WATCH_COORDINATOR_CONFIG": str(config)}):
                        os.environ.pop("ORCA_TERMINAL_HANDLE", None)
                        self.assertTrue(self.ug._coordinator_run_here())
                        res, selected, _state = self._probe_local(ps=idle)
                    self.assertEqual(selected, [])
                    self.assertEqual(res["skipped"], "coordinator session bound to this host")
                    self.assertTrue(res["restored"])
                finally:
                    cleanup_config()

        # Negative path: a missing config file is not a coordinator host, so an idle host still probes.
        with mock.patch.object(self.ug, "local_antigravity_session", self.real_agy_session), \
                mock.patch.dict(os.environ, {"FLEET_WATCH_COORDINATOR_CONFIG": str(config)}):
            os.environ.pop("ORCA_TERMINAL_HANDLE", None)
            self.assertFalse(self.ug._coordinator_run_here())
            res, selected, _state = self._probe_local(ps=idle)
        self.assertEqual(selected, ["acct-2", "acct-1"])
        self.assertEqual(res["probed"][0]["status"], "ok")
        self.assertTrue(res["restored"])

    def test_unopenable_switch_lock_blocks_with_lock_error_not_switch_in_progress(self):
        not_a_dir = self.tmp / "state-is-a-file"
        not_a_dir.write_text("not a directory", encoding="utf-8")
        with mock.patch.object(self.ug, "STATE", str(not_a_dir)), \
                mock.patch.dict(os.environ, {"USAGE_GATE_STATE": str(not_a_dir)}):
            self.assertFalse(self.ug._agy_switch_lock_busy())

            with mock.patch.object(self.ug, "_orca_list", return_value=self._orca_two_agy()), \
                    mock.patch.object(self.ug, "live_workers", return_value=[]), \
                    mock.patch.object(self.ug.subprocess, "run") as run_mock, \
                    mock.patch.object(self.ug, "this_host", return_value="miniu"):
                probe_res = self.ug.probe_stale_antigravity_accounts(now=self.now, live_clock=False)
            run_mock.assert_not_called()
            self.assertEqual(probe_res["probed"], [])
            self.assertTrue(probe_res["restored"])
            self.assertIn("could not be opened", probe_res["skipped"].lower())
            self.assertNotIn("switch in progress", probe_res["skipped"].lower())

            buf_check = io.StringIO()
            with mock.patch.object(self.ug, "_orca_list", return_value=self._orca_two_agy()), \
                    mock.patch.object(self.ug, "live_workers", return_value=[]), \
                    mock.patch.object(self.ug.subprocess, "run") as run_mock2, \
                    contextlib.redirect_stdout(buf_check):
                rc_check = self.ug.main(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--json"])
            run_mock2.assert_not_called()
            self.assertEqual(rc_check, 3)
            check_doc = json.loads(buf_check.getvalue())
            self.assertEqual(check_doc["verdict"], "blocked")
            self.assertIn("could not be opened", check_doc["reason"].lower())
            self.assertNotIn("switch in progress", check_doc["reason"].lower())
            self.assertFalse(check_doc.get("switch_in_progress"))

            buf_show = io.StringIO()
            with mock.patch.object(self.ug, "_orca_list", return_value=self._orca_two_agy()), \
                    mock.patch.object(self.ug, "live_workers", return_value=[]), \
                    contextlib.redirect_stdout(buf_show):
                self.ug.main(["show", "--provider", "antigravity", "--json"])
            show_rows = json.loads(buf_show.getvalue())
            self.assertTrue(show_rows)
            for row in show_rows:
                self.assertEqual(row["verdict"], "blocked")
                self.assertIn("could not be opened", row["reason"].lower())
                self.assertNotIn("switch in progress", row["reason"].lower())
                self.assertFalse(row.get("switch_in_progress"))

            exhausted = self._orca_two_agy(
                rl_active=_orca_agy_rl(
                    status="ok", gemini_used=95.0, claude_used=100.0,
                    updated_ms=int((self.now - 60) * 1000), reset_ms=int(self.fut * 1000),
                    account_id="acct-1", email="alpha.owner@example.test",
                ),
            )
            with mock.patch.object(self.ug, "_orca_list", return_value=exhausted), \
                    mock.patch.object(self.ug, "live_workers", return_value=[]), \
                    mock.patch.object(self.ug.subprocess, "run") as run_mock_sw:
                accts = self.ug.orca_antigravity_accounts(now=self.now)
                sw_res = self.ug.maybe_switch_antigravity_account(
                    "gemini-pro", ceiling=90.0, now=self.now, accounts=accts, live_clock=False,
                )
            run_mock_sw.assert_not_called()
            self.assertIsInstance(sw_res, dict)
            self.assertTrue(sw_res.get("switch_lock_error"))
            self.assertFalse(sw_res.get("switch_in_progress"))

            pending = {"pending_switch": {"from_id": "acct-1", "to_id": "acct-2", "started_at": self.now - 60}}
            with mock.patch.object(self.ug, "_load_agy_switch_state", return_value=pending), \
                    mock.patch.object(self.ug, "live_workers", return_value=[]):
                rec_res = self.ug._recover_agy_switch_state(self.now, allow_switch=True, live_clock=False)
            self.assertEqual(rec_res["verdict"], "blocked")
            self.assertIn("could not be opened", rec_res["reason"].lower())
            self.assertNotIn("switch in progress", rec_res["reason"].lower())
            self.assertFalse(rec_res.get("switch_in_progress"))

        # Negative path: a lock held by another process still reports switch in progress.
        lock_path = self.state / "antigravity-switch.lock"
        holder = subprocess.Popen(
            [
                sys.executable, "-c",
                "import fcntl, sys; fh = open(sys.argv[1], 'a'); "
                "fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB); "
                "print('locked', flush=True); sys.stdin.read()",
                str(lock_path),
            ],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            self.assertEqual(holder.stdout.readline().strip(), "locked")
            self.assertTrue(self.ug._agy_switch_lock_busy())
            with mock.patch.object(self.ug, "_orca_list", return_value=self._orca_two_agy()), \
                    mock.patch.object(self.ug, "live_workers", return_value=[]), \
                    mock.patch.object(self.ug.subprocess, "run") as run_mock3:
                busy_probe = self.ug.probe_stale_antigravity_accounts(now=self.now, live_clock=False)
            run_mock3.assert_not_called()
            self.assertEqual(busy_probe["skipped"], "switch in progress")
            self.assertTrue(busy_probe["restored"])

            buf_busy = io.StringIO()
            with contextlib.redirect_stdout(buf_busy):
                rc_busy = self.ug.main(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--json"])
            self.assertEqual(rc_busy, 3)
            busy_doc = json.loads(buf_busy.getvalue())
            self.assertEqual(busy_doc["verdict"], "blocked")
            self.assertIn("switch in progress", busy_doc["reason"].lower())
            self.assertTrue(busy_doc.get("switch_in_progress"))
        finally:
            if holder.stdin:
                holder.stdin.close()
            holder.wait(timeout=5)
            if holder.stdout:
                holder.stdout.close()
            if holder.stderr:
                holder.stderr.close()

        # Once the other process releases the lock, an idle host probes and restores cleanly.
        res, selected, _state = self._probe_local()
        self.assertEqual(selected, ["acct-2", "acct-1"])
        self.assertEqual(res["probed"][0]["status"], "ok")
        self.assertTrue(res["restored"])

    def test_remote_switch_lock_error_keeps_sticky_remote_state(self):
        # Seed a healthy cached reading for miniu AND a sticky remote state record.
        _write_json(
            self.state / "hosts" / "miniu" / "antigravity-quota.json",
            _agy_quota_doc(
                self.now - 30, self.fut_iso, gemini_rem=80, claude_rem=50,
                email="beta.owner@example.test", subject=self.AGY_2_SUB, host="miniu",
            ),
        )
        rstate_path = self.state / "hosts" / "miniu" / "antigravity-remote-state.json"
        _write_json(rstate_path, {
            "status": "rollback_failed",
            "recorded_at": self.now - 60,
            "reason": "prior rollback failed",
        })
        not_a_dir = self.tmp / "remote-state-file"
        not_a_dir.write_text("not a directory", encoding="utf-8")

        fake_bin = self.tmp / "remote-ssh-bin"
        fake_bin.mkdir(parents=True, exist_ok=True)
        ssh_stub = fake_bin / "ssh"
        ssh_stub.write_text(
            "#!/usr/bin/env bash\n"
            f'USAGE_GATE_STATE="{not_a_dir}" USAGE_GATE_CONFIG="{self.config_path}" '
            f'exec "{sys.executable}" "{UG_PATH}" check --provider antigravity --model gemini-4-neon-high --json\n',
            encoding="utf-8",
        )
        os.chmod(ssh_stub, 0o755)

        buf1 = io.StringIO()
        with mock.patch.dict(os.environ, {"USAGE_GATE_SSH": str(ssh_stub)}), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                contextlib.redirect_stdout(buf1):
            rc1 = self.ug.main([
                "check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--host", "miniu", "--json",
            ])
        self.assertEqual(rc1, 3)
        res1 = json.loads(buf1.getvalue())
        self.assertEqual(res1["verdict"], "blocked")
        self.assertTrue(res1.get("switch_lock_error"))
        self.assertIn("could not be opened", res1["reason"].lower())
        self.assertNotIn("switch in progress", res1["reason"].lower())
        self.assertTrue(rstate_path.is_file(), "sticky remote state must not be cleared on switch_lock_error")

        # Next check (even with switching disabled so cached healthy quota would otherwise allow) must stay blocked.
        buf2 = io.StringIO()
        with mock.patch.dict(os.environ, {"USAGE_GATE_SSH": str(ssh_stub), "USAGE_GATE_NO_SWITCH": "1"}), \
                mock.patch.object(self.ug, "this_host", return_value="bluedevil"), \
                mock.patch.object(self.ug, "live_workers", return_value=[]), \
                contextlib.redirect_stdout(buf2):
            rc2 = self.ug.main([
                "check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--host", "miniu", "--json",
            ])
        self.assertEqual(rc2, 3)
        res2 = json.loads(buf2.getvalue())
        self.assertEqual(res2["verdict"], "blocked")

    def test_replaced_reader_never_reads_live_host_telemetry(self):
        _write_json(self.local_tele, {
            "schema": 1,
            "agy": {
                "updated_at_epoch": self.now - 30,
                "signed_in": True,
                "account_subject": self.AGY_1_SUB,
                "pools": {"gemini": {"weekly_remaining_pct": 80, "weekly_resets_at": self.fut_iso}},
            },
        })
        os.environ.pop("HOST_TELEMETRY_FILE")  # env_patch restores it
        with mock.patch.object(self.ug, "antigravity_fetch", return_value=None):
            self.assertEqual(self.ug.antigravity_reading()["gemini-pro"]["pct"], 20.0)
            with mock.patch.dict(self.ug.READERS, {"antigravity": lambda: None}):
                self.assertIsNone(self.ug.antigravity_reading())
                with mock.patch.dict(os.environ, {"HOST_TELEMETRY_FILE": str(self.local_tele)}):
                    self.assertEqual(self.ug.antigravity_reading()["gemini-pro"]["pct"], 20.0)

    def _fleet_health_probe_env(self, hosts=("bluedevil", "miniu")):
        """Fake ssh and fake hosts (bluedevil local, miniu remote), each with 2 saved AGY accounts and
        active on AGY_1 only (AGY_2 missing). Returns (env, usage-gate stub, probe log, out dir)."""
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir(parents=True, exist_ok=True)
        probe_log = self.tmp / "probe.log"
        ug_stub = fake_bin / "usage-gate"
        ug_stub.write_text(
            "#!/usr/bin/env bash\n"
            f'echo "$*" >> "{probe_log}"\n'
            'if [ "$1" = "probe-agy" ]; then\n'
            f'  printf \'{{"host":"miniu","probed":[{{"account_key":"{self.AGY_2_SUB}","status":"ok"}}],"skipped":null,"restored":true}}\\n\'\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n",
            encoding="utf-8",
        )
        os.chmod(ug_stub, 0o755)

        agy_signin_stub = fake_bin / "agy-signin"
        agy_signin_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        os.chmod(agy_signin_stub, 0o755)

        orca_stub = fake_bin / "orca"
        orca_stub.write_text(
            "#!/usr/bin/env bash\n"
            'if [ "$1" = "--version" ]; then echo "1.0.0"; exit 0; fi\n'
            'echo \'{"result":[]}\'\n'
            "exit 0\n",
            encoding="utf-8",
        )
        os.chmod(orca_stub, 0o755)

        fake_hosts = self.tmp / "fake-hosts"
        for h in hosts:
            od_lib = fake_hosts / h / "dotfiles" / "script" / "lib" / "orca-daemon.sh"
            od_lib.parent.mkdir(parents=True, exist_ok=True)
            od_lib.write_text('orca_liveness_report() { echo "orca_daemon alive"; }\n', encoding="utf-8")
            tpath = fake_hosts / h / ".local" / "state" / "agent-team" / "host-telemetry.json"
            _write_json(
                tpath,
                {
                    "schema": 1,
                    "generated_at": _iso_utc(self.now - 30),
                    "generated_at_epoch": int(self.now - 30),
                    "agy": {
                        "installed": True,
                        "signed_in": True,
                        "account_email": "alpha.owner@example.test",
                        "account_subject": self.AGY_1_SUB,
                        "account_key": self.AGY_1_SUB,
                        "saved_account_keys": [self.AGY_1_SUB, self.AGY_2_SUB],
                        "pools": {
                            "gemini": {"weekly_remaining_pct": 80, "weekly_resets_at": self.fut_iso},
                        },
                        "usage_ok": True,
                    },
                    "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai"},
                    "orca": {"alive": True, "version": "1.0.0", "checked_at": _iso_utc(self.now - 30)},
                },
            )

        ssh_stub = fake_bin / "ssh"
        ssh_stub.write_text(
            "#!/usr/bin/env bash\n"
            "while [ $# -gt 0 ]; do\n"
            "  case \"$1\" in -o) shift 2 ;; *) break ;; esac\n"
            "done\n"
            "host=$1; shift\n"
            f'HOME="{fake_hosts}/$host" FLEET_HEALTH_DOTFILES="{fake_hosts}/$host/dotfiles" '
            f'FLEET_ORCA_CMD="{orca_stub}" exec bash -c "$*"\n',
            encoding="utf-8",
        )
        os.chmod(ssh_stub, 0o755)

        out_dir = self.tmp / "fh-out"
        env = {
            **os.environ,
            "HOME": str(fake_hosts / "bluedevil"),
            "USAGE_GATE_STATE": str(self.state),
            "FLEET_HEALTH_HOSTS": " ".join(hosts),
            "FLEET_HEALTH_LOCAL_HOST": "bluedevil",
            "FLEET_HEALTH_SSH": str(ssh_stub),
            "FLEET_HEALTH_USAGE_GATE": str(ug_stub),
            "FLEET_HEALTH_AGY_SIGNIN": str(agy_signin_stub),
            "FLEET_ORCA_CMD": str(orca_stub),
            "FLEET_HEALTH_NOW": str(int(self.now)),
        }
        env.pop("HOST_TELEMETRY_FILE", None)
        env.pop("FLEET_HEALTH_TELEMETRY_PATH", None)
        env.pop("FLEET_HEALTH_CONFIG", None)
        env.pop("FLEET_PULL_CONFIG", None)
        env.pop("FLEET_HEALTH_PROBE_AGY_LOCAL", None)
        return env, ug_stub, probe_log, out_dir

    def test_fleet_health_check_never_probes_the_local_coordinator_host(self):
        # A remote probe that refreshes nothing must not fall through to the host running the check.
        env, ug_stub, probe_log, out_dir = self._fleet_health_probe_env()
        ug_stub.write_text(
            ug_stub.read_text(encoding="utf-8").replace('"status":"ok"', '"status":"unread"'), encoding="utf-8")
        cmd = ["bash", str(FLEET_HEALTH_PATH), "--tier", "fast", "--out-dir", str(out_dir)]
        proc = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=60)
        self.assertIn(proc.returncode, (0, 1), proc.stdout + "\n" + proc.stderr)
        self.assertEqual(probe_log.read_text(encoding="utf-8").splitlines(),
                         ["probe-agy --max-age-min 60 --json --host miniu"])

        # With no remote host to ask, the missing account is left unread.
        probe_log.unlink()
        env["FLEET_HEALTH_HOSTS"] = "bluedevil"
        proc = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=60)
        self.assertIn(proc.returncode, (0, 1), proc.stdout + "\n" + proc.stderr)
        self.assertFalse(probe_log.exists(), "the local coordinator host must not be probed")

        # The owner can still opt the local host in.
        env["FLEET_HEALTH_PROBE_AGY_LOCAL"] = "1"
        proc = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=60)
        self.assertIn(proc.returncode, (0, 1), proc.stdout + "\n" + proc.stderr)
        self.assertEqual(probe_log.read_text(encoding="utf-8").splitlines(), ["probe-agy --max-age-min 60 --json"])

    def test_fleet_health_check_triggers_probe_agy_only_when_secondary_stale_or_missing(self):
        env, ug_stub, probe_log, out_dir = self._fleet_health_probe_env()
        proc = subprocess.run(
            ["bash", str(FLEET_HEALTH_PATH), "--tier", "fast", "--out-dir", str(out_dir)],
            capture_output=True, text=True, env=env, timeout=60,
        )
        self.assertIn(proc.returncode, (0, 1), proc.stdout + "\n" + proc.stderr)
        logged = probe_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(logged, ["probe-agy --max-age-min 60 --json --host miniu"])
        # Raw email must never appear in fleet-health output.
        self.assertNotIn("alpha.owner@example.test", proc.stdout + proc.stderr)

        # Now seed fresh last-good for AGY_2 and re-run: probe-agy must NOT be called again.
        probe_log.unlink()
        _write_json(
            self.state / "antigravity-accounts.last-good.json",
            {
                self.AGY_2_SUB: {
                    "gemini-pro": {"pct": 20.0, "resets_at": self.fut, "observed_at": self.now - 120},
                },
            },
        )
        proc2 = subprocess.run(
            ["bash", str(FLEET_HEALTH_PATH), "--tier", "fast", "--out-dir", str(out_dir)],
            capture_output=True, text=True, env=env, timeout=60,
        )
        self.assertIn(proc2.returncode, (0, 1), proc2.stdout + "\n" + proc2.stderr)
        self.assertFalse(probe_log.exists(), "probe-agy should not run when all saved accounts are fresh")

        # A host left on the wrong account is reported, and no other host is probed.
        (self.state / "antigravity-accounts.last-good.json").unlink()
        ug_stub.write_text(
            ug_stub.read_text(encoding="utf-8")
            .replace('"restored":true', '"restored":false').replace("  exit 0\n", "  exit 1\n")
            .replace('"status":"ok"', '"status":"unread"'),
            encoding="utf-8",
        )
        proc3 = subprocess.run(
            ["bash", str(FLEET_HEALTH_PATH), "--tier", "fast", "--out-dir", str(out_dir)],
            capture_output=True, text=True, env=env, timeout=60,
        )
        self.assertEqual(probe_log.read_text(encoding="utf-8").splitlines(),
                         ["probe-agy --max-age-min 60 --json --host miniu"])
        self.assertIn("agy_probe", proc3.stdout + proc3.stderr)

    def test_fleet_health_check_keeps_agy_probe_warning_on_second_run(self):
        fake_bin = self.tmp / "fh2-bin"
        fake_bin.mkdir(parents=True, exist_ok=True)
        select_log = self.tmp / "fh2-select.log"
        active_file = self.tmp / "fh2-active.txt"
        active_file.write_text("acct-1", encoding="utf-8")

        acct1_list = json.dumps({"result": self._orca_two_agy(active_id="acct-1")})
        acct2_list = json.dumps({
            "result": self._orca_two_agy(
                active_id="acct-2",
                rl_active=_orca_agy_rl(status="error"),
                rl_inactive=_orca_agy_rl(status="not-read"),
            ),
        })
        orca_stub = fake_bin / "orca"
        orca_stub.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "args = sys.argv[1:]\n"
            f"active_file = pathlib.Path({str(active_file)!r})\n"
            f"select_log = pathlib.Path({str(select_log)!r})\n"
            f"list_by_acct = {{'acct-1': {acct1_list!r}, 'acct-2': {acct2_list!r}}}\n"
            "if args[:1] == ['--version']:\n"
            "    print('1.0.0'); sys.exit(0)\n"
            "if args[:2] == ['orchestration', 'worker-list']:\n"
            "    print('{\"result\":{\"scope\":{\"source\":\"all\"},\"workers\":[],\"hasMore\":false}}'); sys.exit(0)\n"
            "if args[:3] == ['account', 'list', '--json']:\n"
            "    print(list_by_acct[active_file.read_text(encoding='utf-8').strip()]); sys.exit(0)\n"
            "if args[:2] == ['account', 'select']:\n"
            "    target = args[-1]\n"
            "    with select_log.open('a', encoding='utf-8') as fh: fh.write(target + '\\n')\n"
            "    if target == 'acct-2':\n"
            "        active_file.write_text('acct-2', encoding='utf-8')\n"
            "    sys.exit(1)\n"
            "print('{\"result\":[]}'); sys.exit(0)\n",
            encoding="utf-8",
        )
        os.chmod(orca_stub, 0o755)

        agy_signin_stub = fake_bin / "agy-signin"
        agy_signin_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        os.chmod(agy_signin_stub, 0o755)

        fake_home = self.tmp / "fh2-home"
        od_lib = fake_home / "dotfiles" / "script" / "lib" / "orca-daemon.sh"
        od_lib.parent.mkdir(parents=True, exist_ok=True)
        od_lib.write_text('orca_liveness_report() { echo "orca_daemon alive"; }\n', encoding="utf-8")
        _write_json(
            fake_home / ".local" / "state" / "agent-team" / "host-telemetry.json",
            {
                "schema": 1,
                "generated_at": _iso_utc(self.now - 30),
                "generated_at_epoch": int(self.now - 30),
                "agy": {
                    "installed": True,
                    "signed_in": True,
                    "account_email": "alpha.owner@example.test",
                    "account_subject": self.AGY_1_SUB,
                    "account_key": self.AGY_1_SUB,
                    "saved_account_keys": [self.AGY_1_SUB, self.AGY_2_SUB],
                    "pools": {
                        "gemini": {"weekly_remaining_pct": 80, "weekly_resets_at": self.fut_iso},
                    },
                    "usage_ok": True,
                },
                "claude": {"installed": True, "logged_in": True, "auth_method": "claude.ai"},
                "orca": {"alive": True, "version": "1.0.0", "checked_at": _iso_utc(self.now - 30)},
            },
        )

        out_dir = self.tmp / "fh2-out"
        env = {
            **os.environ,
            "HOME": str(fake_home),
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_ORCA": str(orca_stub),
            "FLEET_HEALTH_HOSTS": "bluedevil",
            "FLEET_HEALTH_LOCAL_HOST": "bluedevil",
            "FLEET_HEALTH_DOTFILES": str(fake_home / "dotfiles"),
            "FLEET_HEALTH_USAGE_GATE": str(UG_PATH),
            "FLEET_HEALTH_AGY_SIGNIN": str(agy_signin_stub),
            "FLEET_ORCA_CMD": str(orca_stub),
            "FLEET_HEALTH_NOW": str(int(self.now)),
        }
        env.pop("HOST_TELEMETRY_FILE", None)
        env.pop("FLEET_HEALTH_TELEMETRY_PATH", None)
        env.pop("FLEET_HEALTH_CONFIG", None)
        env.pop("FLEET_PULL_CONFIG", None)
        # This test drives a probe on the local host: opt it in, on a host with no live session.
        ps_stub = fake_bin / "ps"
        ps_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        os.chmod(ps_stub, 0o755)
        env.update({"FLEET_HEALTH_PROBE_AGY_LOCAL": "1", "USAGE_GATE_PS": str(ps_stub)})
        env.pop("ORCA_TERMINAL_HANDLE", None)
        env.pop("FLEET_WATCH_COORDINATOR_CONFIG", None)

        run1 = subprocess.run(
            ["bash", str(FLEET_HEALTH_PATH), "--tier", "fast", "--out-dir", str(out_dir)],
            capture_output=True, text=True, env=env, timeout=60,
        )
        self.assertIn(run1.returncode, (0, 1), run1.stdout + "\n" + run1.stderr)
        self.assertIn("agy_probe", run1.stdout + run1.stderr)
        selects_after_run1 = select_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(selects_after_run1, ["acct-2", "acct-1"])
        sw_state = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
        self.assertEqual(sw_state["rollback_failed"]["expected_account_id"], "acct-1")

        # Second run: recovery is still pending; fleet health still reports agy_probe and selects no account.
        run2 = subprocess.run(
            ["bash", str(FLEET_HEALTH_PATH), "--tier", "fast", "--out-dir", str(out_dir)],
            capture_output=True, text=True, env=env, timeout=60,
        )
        self.assertIn(run2.returncode, (0, 1), run2.stdout + "\n" + run2.stderr)
        self.assertIn("agy_probe", run2.stdout + run2.stderr)
        self.assertEqual(select_log.read_text(encoding="utf-8").splitlines(), selects_after_run1)


if __name__ == "__main__":
    unittest.main()
