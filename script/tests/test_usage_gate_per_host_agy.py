"""Unit tests for per-host Antigravity quota evaluation and routing (#3082)."""
import contextlib
import importlib.util
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
ROOT_DIR = SCRIPT_DIR.parent
sys.path.insert(0, str(TESTS_DIR))
import fleet_watch_test_env  # noqa: F401,E402


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ug = _load("ug_per_host_agy", SCRIPT_DIR / "usage-gate.py")
wp = _load("wp_per_host_agy", SCRIPT_DIR / "worker-placement.py")
fw = _load("fw_per_host_agy", SCRIPT_DIR / "fleet-watch.py")


def _iso(epoch_ts):
    return datetime.fromtimestamp(epoch_ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _write_json(path, payload):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


def _agy_doc(ts, reset_iso, signed_in=True, claude_wk=None, claude_5h=None, gemini_wk=None, gemini_5h=None,
             account_email=None, account_subject=None, account_key=None):
    pools = {}
    if claude_wk is not None or claude_5h is not None:
        entry = {}
        if claude_wk is not None:
            entry["weekly_remaining_pct"] = claude_wk
            entry["weekly_resets_at"] = reset_iso
        if claude_5h is not None:
            entry["five_hour_remaining_pct"] = claude_5h
            entry["five_hour_resets_at"] = reset_iso
        pools["claude"] = entry
    if gemini_wk is not None or gemini_5h is not None:
        entry = {}
        if gemini_wk is not None:
            entry["weekly_remaining_pct"] = gemini_wk
            entry["weekly_resets_at"] = reset_iso
        if gemini_5h is not None:
            entry["five_hour_remaining_pct"] = gemini_5h
            entry["five_hour_resets_at"] = reset_iso
        pools["gemini-pro"] = entry
    agy = {"signed_in": signed_in, "pools": pools}
    if account_email is not None or account_subject is not None or account_key is not None:
        agy["account_email"] = account_email
        agy["account_subject"] = account_subject
        agy["account_key"] = account_key or account_subject or (account_email.lower() if account_email else None)
    return {
        "schema": 1,
        "generated_at": _iso(ts),
        "generated_at_epoch": int(ts),
        "agy": agy,
    }


def _claude_limit_doc(ts, reset_ts, pct):
    return {"_written_at": int(ts), "seven_day": {"used_percentage": pct, "resets_at": reset_ts}}


class PerHostAgyUsageGateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ug-per-host-agy-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.banner = self.tmp / "antigravity-banner.json"
        self.fleet_pull = self.tmp / "fleet-pull.json"
        _write_json(self.fleet_pull, {"grok_hosts": []})
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        self.cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.cfg, raw_cfg)
        self.presets = ROOT_DIR / ".orca" / "presets.json"
        self.now = time.time()
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)
        _write_json(self.state / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, 100.0))

        self._orig_state = ug.STATE
        self._orig_cfg = ug.CONFIG
        self._orig_tele = ug.HOST_TELEMETRY_FILE
        self._orig_banner = ug.BANNER_FILE
        self._orig_ssh = ug.SSH
        ug.STATE = str(self.state)
        ug.CONFIG = str(self.cfg)
        ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        ug.BANNER_FILE = str(self.banner)
        ug.SSH = ""
        self.addCleanup(self._restore)

    def _restore(self):
        ug.STATE = self._orig_state
        ug.CONFIG = self._orig_cfg
        ug.HOST_TELEMETRY_FILE = self._orig_tele
        ug.BANNER_FILE = self._orig_banner
        ug.SSH = self._orig_ssh

    def _cli(self, argv, runtime_pauses=None):
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_PRESETS": str(self.presets),
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_SSH": "",
            "USAGE_GATE_ORCA": "false",
            "FLEET_PULL_CONFIG": str(self.fleet_pull),
            "USAGE_GATE_RUNTIME_PAUSES": str(runtime_pauses or (self.tmp / "no-runtime-pauses.json")),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
        }
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "ORCA", "false"), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
                mock.patch.object(ug, "orca_antigravity_accounts", return_value=None), \
                mock.patch.object(ug, "claude_switch", return_value=None), \
                mock.patch.object(ug, "claude_combined", return_value=None), \
                mock.patch.object(ug, "claude_refresh", return_value=None), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            rc = ug.main(argv)
        return rc, json.loads(out.getvalue())

    def test_check_uses_per_host_quota_and_ignores_local_exhaustion(self):
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=0, gemini_wk=50))
        _write_json(self.banner, {"claude": self.fut_ts})
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=99, gemini_wk=80))
        _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=0, gemini_wk=90))

        rc_local, res_local = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high"])
        self.assertEqual(rc_local, 3)
        self.assertEqual(res_local["verdict"], "blocked")

        rc_b, res_b = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostb"])
        self.assertEqual(rc_b, 0)
        self.assertEqual(res_b["verdict"], "allowed")
        self.assertEqual(res_b["host"], "hostb")
        self.assertEqual(res_b["headroom"], 89.0)
        self.assertIn("hosts/hostb/antigravity-quota.json", res_b["source"])

        rc_a, res_a = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hosta"])
        self.assertEqual(rc_a, 3)
        self.assertEqual(res_a["verdict"], "blocked")
        self.assertEqual(res_a["headroom"], 0.0)

    def test_check_signed_out_blocks_without_falling_back_to_local(self):
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=95))
        _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, signed_in=False, claude_wk=95))
        rc, res = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hosta"])
        self.assertEqual(rc, 3)
        self.assertEqual(res["verdict"], "blocked")
        self.assertTrue(res.get("signed_out"))

    def test_check_corrupt_missing_stale_fallback_and_invalid_host(self):
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=80))
        # Missing per-host file falls back cleanly to local telemetry.
        rc_miss, res_miss = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostmiss"])
        self.assertEqual(rc_miss, 0)
        self.assertEqual(res_miss["headroom"], 70.0)

        # Corrupt per-host file falls back cleanly without crashing.
        corrupt = self.state / "hosts" / "hostbad" / "antigravity-quota.json"
        corrupt.parent.mkdir(parents=True, exist_ok=True)
        corrupt.write_text("{broken json", encoding="utf-8")
        rc_bad, res_bad = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostbad"])
        self.assertEqual(rc_bad, 0)
        self.assertEqual(res_bad["headroom"], 70.0)

        # Stale per-host file falls back cleanly without crashing.
        _write_json(self.state / "hosts" / "hoststale" / "antigravity-quota.json",
                    _agy_doc(self.now - 3600, self.fut_iso, claude_wk=0))
        rc_stale, res_stale = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hoststale"])
        self.assertEqual(rc_stale, 0)
        self.assertEqual(res_stale["headroom"], 70.0)

        # Invalid host name fails closed with unknown (exit 4).
        rc_inv, res_inv = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "../escape"])
        self.assertEqual(rc_inv, 4)
        self.assertEqual(res_inv["verdict"], "unknown")

    def test_pick_routes_per_host_for_gemini_builder_verifier(self):
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=0))
        _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=0))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=99))
        _write_json(self.state / "hosts" / "hosta" / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, 100.0))
        _write_json(self.state / "hosts" / "hostb" / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, 100.0))

        rc_a, res_a = self._cli(["pick", "--role", "qa-sdet", "--avoid-family", "gemini", "--host", "hosta", "--json"])
        self.assertEqual(rc_a, 3)
        self.assertIsNone(res_a["selected"])

        rc_b, res_b = self._cli(["pick", "--role", "qa-sdet", "--avoid-family", "gemini", "--host", "hostb", "--json"])
        self.assertEqual(rc_b, 0)
        self.assertEqual((res_b["selected"]["provider"], res_b["selected"]["model"]),
                         ("antigravity", "claude-opus-5-5-high"))
        self.assertEqual(res_b["selected"]["headroom"], 89.0)

    def test_show_reports_per_host_pools_and_signed_out(self):
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=99, gemini_wk=60))
        _write_json(self.state / "hosts" / "hostout" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, signed_in=False))

        rc, rows = self._cli(["show", "--provider", "antigravity", "--host", "hostb", "--json"])
        self.assertEqual(rc, 0)
        by_pool = {r["provider"]: r for r in rows}
        self.assertEqual(by_pool["antigravity/claude"]["headroom"], 89.0)
        self.assertEqual(by_pool["antigravity/gemini-pro"]["headroom"], 50.0)

        rc_out, rows_out = self._cli(["show", "--provider", "antigravity", "--host", "hostout", "--json"])
        self.assertEqual(rc_out, 0)
        self.assertTrue(all(r["verdict"] == "blocked" and r.get("signed_out") for r in rows_out))

    def test_runtime_pause_does_not_block_remote_agy_but_fleet_and_corrupt_pause_still_do(self):
        rt = self.tmp / "runtime-pauses.json"
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=0, gemini_wk=50))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=99, gemini_wk=80))
        _write_json(self.state / "hosts" / "hostb" / "claude-rate-limits.json",
                    _claude_limit_doc(self.now, self.fut_ts, 100.0))
        _write_json(rt, {"pauses": [{"provider": "antigravity/claude", "until": self.now + 7200, "reason": "local auto-pause"}]})

        # Local check stays blocked by the host-local runtime pause.
        rc_loc, res_loc = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high"], runtime_pauses=rt)
        self.assertEqual(rc_loc, 3)
        self.assertTrue(res_loc.get("paused"))
        self.assertTrue(res_loc.get("runtime_pause"))

        # Missing remote file falls back to local and stays blocked by the host-local runtime pause.
        rc_miss, res_miss = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostmiss"], runtime_pauses=rt)
        self.assertEqual(rc_miss, 3)
        self.assertTrue(res_miss.get("paused"))

        # Remote host with fresh per-host quota bypasses the host-local runtime pause in check, pick, and show.
        rc_b, res_b = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostb"], runtime_pauses=rt)
        self.assertEqual(rc_b, 0)
        self.assertEqual(res_b["verdict"], "allowed")
        self.assertEqual(res_b["headroom"], 89.0)

        rc_p, res_p = self._cli(["pick", "--role", "qa-sdet", "--avoid-family", "gemini", "--host", "hostb", "--json"], runtime_pauses=rt)
        self.assertEqual(rc_p, 0)
        self.assertEqual((res_p["selected"]["provider"], res_p["selected"]["model"]),
                         ("antigravity", "claude-opus-5-5-high"))
        self.assertEqual(res_p["selected"]["headroom"], 89.0)

        rc_s, rows_s = self._cli(["show", "--provider", "antigravity", "--host", "hostb", "--json"], runtime_pauses=rt)
        self.assertEqual(rc_s, 0)
        by_pool = {r["provider"]: r for r in rows_s}
        self.assertEqual(by_pool["antigravity/claude"]["verdict"], "allowed")
        self.assertEqual(by_pool["antigravity/claude"]["headroom"], 89.0)

        # A fleet-wide config pause (even shorter than the runtime pause) must still block remote hosts.
        cfg_data = json.loads(self.cfg.read_text(encoding="utf-8"))
        cfg_data["pauses"] = [{"provider": "antigravity/claude", "until": self.now + 3600, "reason": "fleet pause"}]
        _write_json(self.cfg, cfg_data)
        rc_fc, res_fc = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostb"], runtime_pauses=rt)
        self.assertEqual(rc_fc, 3)
        self.assertTrue(res_fc.get("paused"))
        self.assertNotIn("runtime_pause", res_fc)

        rc_fs, rows_fs = self._cli(["show", "--provider", "antigravity", "--host", "hostb", "--json"], runtime_pauses=rt)
        self.assertEqual(rc_fs, 0)
        by_pool_fs = {r["provider"]: r for r in rows_fs}
        self.assertEqual(by_pool_fs["antigravity/claude"]["verdict"], "blocked")
        self.assertTrue(by_pool_fs["antigravity/claude"].get("paused"))
        self.assertNotIn("runtime_pause", by_pool_fs["antigravity/claude"])

        # Remove config pause; corrupt runtime pause file must fail closed for remote hosts too.
        cfg_data.pop("pauses", None)
        _write_json(self.cfg, cfg_data)
        rt.write_text("{corrupt", encoding="utf-8")
        rc_cc, res_cc = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostb"], runtime_pauses=rt)
        self.assertEqual(rc_cc, 3)
        self.assertTrue(res_cc.get("runtime_pause_error"))

        rc_cs, rows_cs = self._cli(["show", "--provider", "antigravity", "--host", "hostb", "--json"], runtime_pauses=rt)
        self.assertEqual(rc_cs, 0)
        self.assertTrue(all(r.get("runtime_pause_error") for r in rows_cs))

    def test_fleet_scope_runtime_pause_blocks_remote_agy_and_remote_claude(self):
        rt = self.tmp / "runtime-pauses.json"
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=99, gemini_wk=80))
        _write_json(self.state / "hosts" / "hostb" / "claude-rate-limits.json",
                    _claude_limit_doc(self.now, self.fut_ts, 49.0))
        _write_json(rt, {"pauses": [
            {"provider": "antigravity/claude", "until": self.now + 7200, "scope": "fleet", "reason": "fleet agy pause"},
            {"provider": "claude", "until": self.now + 7200, "scope": "fleet", "reason": "fleet claude pause"},
        ]})

        rc_agy, res_agy = self._cli(["check", "--provider", "antigravity", "--model", "claude-opus-5-5-high", "--host", "hostb"], runtime_pauses=rt)
        self.assertEqual(rc_agy, 3)
        self.assertTrue(res_agy.get("paused"))
        self.assertTrue(res_agy.get("fleet_pause"))

        rc_cl, res_cl = self._cli(["check", "--provider", "claude", "--host", "hostb"], runtime_pauses=rt)
        self.assertEqual(rc_cl, 3)
        self.assertTrue(res_cl.get("paused"))
        self.assertTrue(res_cl.get("fleet_pause"))

        rc_show, rows_show = self._cli(["show", "--provider", "antigravity", "--host", "hostb", "--json"], runtime_pauses=rt)
        self.assertEqual(rc_show, 0)
        by_pool = {r["provider"]: r for r in rows_show}
        self.assertEqual(by_pool["antigravity/claude"]["verdict"], "blocked")
        self.assertTrue(by_pool["antigravity/claude"].get("fleet_pause"))
        self.assertEqual(by_pool["antigravity/gemini-pro"]["verdict"], "allowed")

    def test_pick_builder_selects_gemini_over_remote_claude_with_headroom_and_reviewer_picks_claude(self):
        # Even with remote Claude having 1%-50% headroom (and Gemini healthy even with low daily pace),
        # fullstack-dev MUST pick Antigravity Gemini first, and reviewer --avoid-family gemini MUST pick Claude.
        far_reset = _iso(self.now + 6 * 86400)
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, far_reset, claude_wk=50, gemini_wk=30))  # 20% headroom / 6d = 3.3 pts/day (<5)
        for claude_used in (49.0, 98.0):  # 50% headroom and 1% headroom
            with self.subTest(claude_used=claude_used):
                _write_json(self.state / "hosts" / "hostb" / "claude-rate-limits.json",
                            _claude_limit_doc(self.now, self.fut_ts, claude_used))
                rc_b, res_b = self._cli(["pick", "--role", "fullstack-dev", "--host", "hostb", "--json"])
                self.assertEqual(rc_b, 0)
                self.assertEqual((res_b["selected"]["provider"], res_b["selected"]["model"]),
                                 ("antigravity", "gemini-helium-high"))
                self.assertNotIn("grok", [c["provider"] for c in res_b["candidates"]])

        _write_json(self.state / "hosts" / "hostb" / "claude-rate-limits.json",
                    _claude_limit_doc(self.now, self.fut_ts, 49.0))
        rc_r, res_r = self._cli(["pick", "--role", "reviewer", "--avoid-family", "gemini", "--host", "hostb", "--json"])
        self.assertEqual(rc_r, 0)
        self.assertEqual(res_r["selected"]["provider"], "claude")
        self.assertNotIn("grok", [c["provider"] for c in res_r["candidates"]])

    def test_show_invalid_host_returns_unknown_without_local_fallback(self):
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=80, gemini_wk=70))
        rt = self.tmp / "runtime-pauses.json"
        _write_json(rt, {"pauses": [{"provider": "antigravity/claude", "until": self.now + 7200, "reason": "local auto-pause"}]})

        rc, rows = self._cli(["show", "--provider", "antigravity", "--host", "../escape", "--json"], runtime_pauses=rt)
        self.assertEqual(rc, 0)
        self.assertEqual(len(rows), 3)
        self.assertTrue(all(r["verdict"] == "unknown" for r in rows), rows)
        self.assertTrue(all(r["host"] == "../escape" for r in rows), rows)
        self.assertTrue(all("invalid host name" in (r.get("reason") or "") for r in rows), rows)


class WorkerPlacementPerHostAgyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="wp-per-host-agy-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.load_sh = self.tmp / "load.sh"
        self.load_sh.write_text(
            "#!/usr/bin/env bash\n"
            "echo 'hosta cores=8 load=0.2 0.2 0.2 memfree=16'\n"
            "echo 'hostc cores=8 load=0.5 0.5 0.5 memfree=16'\n"
            "echo 'hostb cores=8 load=2.5 2.5 2.5 memfree=16'\n",
            encoding="utf-8",
        )
        self.load_sh.chmod(0o755)
        self.agy_unavail = self.tmp / "agy-unavailable.json"
        self.cfg = {
            "local_host": "coord",
            "host_caps": {"hosta": 4, "hostb": 4, "hostc": 4},
            "host_load_ceilings": {"hosta": 6, "hostb": 6, "hostc": 6},
            "worker_placement": {"order": ["hosta", "hostc", "hostb"], "load_sensor": str(self.load_sh)},
        }
        raw_ug = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_ug.pop("pauses", None)
        self.ug_cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.ug_cfg, raw_ug)
        self.now = time.time()
        self.fut_iso = _iso(self.now + 3 * 86400)

    def _run_pick(self, agent, model=None, gate_cli=None):
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.ug_cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.tmp / "no-banner.json"),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime.json"),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
            "USAGE_GATE_CLI": str(gate_cli or (SCRIPT_DIR / "usage-gate.py")),
            "USAGE_GATE_ORCA": "false",
            "AGY_UNAVAILABLE_STATE": str(self.agy_unavail),
            "WORKER_PLACEMENT_COUNT_WORKERS": "0",
            "WORKER_PLACEMENT_RECENT_FILE": str(self.tmp / "recent.json"),
        }
        with mock.patch.dict(os.environ, env), contextlib.redirect_stderr(io.StringIO()):
            return wp.pick_host(self.cfg, None, agent=agent, model=model)

    def test_ranks_by_highest_headroom_and_skips_zero_percent_host(self):
        _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=0))
        _write_json(self.state / "hosts" / "hostc" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=35))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json",
                    _agy_doc(self.now, self.fut_iso, claude_wk=99))

        res = self._run_pick("antigravity", model="claude-opus-5-5-high")
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["host"], "hostb")

        res_slash = self._run_pick("antigravity/claude-opus-5-5-high")
        self.assertTrue(res_slash["ok"], res_slash)
        self.assertEqual(res_slash["host"], "hostb")

    def test_corrupt_and_missing_quota_json_and_broken_gate_never_crash(self):
        (self.state / "hosts" / "hosta").mkdir(parents=True, exist_ok=True)
        (self.state / "hosts" / "hosta" / "antigravity-quota.json").write_text("{corrupt", encoding="utf-8")
        res = self._run_pick("antigravity", model="claude-opus-5-5-high")
        self.assertTrue(res["ok"], res)
        self.assertIn(res["host"], ("hosta", "hostb", "hostc"))

        broken = self.tmp / "broken-gate.py"
        broken.write_text("import sys; sys.exit(2)\n", encoding="utf-8")
        res_broken = self._run_pick("antigravity", model="claude-opus-5-5-high", gate_cli=broken)
        self.assertTrue(res_broken["ok"], res_broken)
        self.assertEqual(res_broken["host"], "hosta")


class FleetWatchRemoteAgyVerifierTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="fw-remote-agy-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.agy_unavail = self.tmp / "agy-unavailable.json"
        self.patch = mock.patch.dict(os.environ, {"AGY_UNAVAILABLE_STATE": str(self.agy_unavail)})
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def test_find_remote_agy_verifier_picks_highest_headroom_and_skips_zero(self):
        cfg = {
            "local_host": "coord",
            "host_caps": {"coord": 2, "hosta": 2, "hostb": 2, "hostc": 2},
            "worker_placement": {"order": ["coord", "hosta", "hostc", "hostb"]},
        }
        responses = {
            "hosta": {"selected": None, "candidates": [
                {"provider": "antigravity", "model": "claude-opus-5-5-high", "verdict": "blocked", "headroom": 0.0, "eligible": False},
            ]},
            "hostc": {"selected": {"provider": "antigravity", "model": "claude-opus-5-5-high", "verdict": "allowed", "headroom": 25.0, "eligible": True},
                      "candidates": []},
            "hostb": {"selected": {"provider": "antigravity", "model": "claude-opus-5-5-high", "verdict": "allowed", "headroom": 89.0, "eligible": True},
                      "candidates": []},
        }

        def fake_pick(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None):
            return responses[host]

        hit = fw.find_remote_agy_verifier(
            cfg, "qa-sdet", "gemini", None, True, ("antigravity", "gemini-4-neon-high"), set(), fake_pick
        )
        self.assertIsNotNone(hit)
        agent, model, tag, _picked, rhost = hit
        self.assertEqual((agent, model, tag, rhost), ("antigravity", "claude-opus-5-5-high", "", "hostb"))

    def test_babysit_pass_routes_verifier_to_remote_host_when_local_exhausted(self):
        repo_root = self.tmp / "repo"
        repo_root.mkdir()
        cfg = {
            "local_host": "coord",
            "host_caps": {"coord": 2, "hosta": 2, "hostb": 2},
            "worker_placement": {"order": ["coord", "hosta", "hostb"]},
            "babysit": {
                "enabled": True,
                "repos": ["o/r"],
                "startup": str(self.tmp / "worker-startup.sh"),
                "run": "run_1",
                "from_terminal": "term_1",
                "repo_roots": {"o/r": str(repo_root)},
            },
        }
        pr_row = {
            "number": 42,
            "state": "OPEN",
            "isDraft": False,
            "headRefOid": "a" * 40,
            "headRefName": "feat-42",
            "title": "feat",
            "body": "Builder: agent=antigravity model=gemini-4-neon-high",
            "labels": [],
            "statusCheckRollup": [{"state": "SUCCESS", "conclusion": "SUCCESS", "name": "ci"}],
            "comments": [{"body": "Review: PASS head=" + ("a" * 40) + " model=claude-opus-5-5-high", "author": {"login": "bot"}, "createdAt": _iso(time.time())}],
        }
        started = []

        def fake_pick(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None):
            if host is None or host == "hosta":
                return {"selected": None, "candidates": [
                    {"provider": "antigravity", "model": "claude-opus-5-5-high", "verdict": "blocked", "headroom": 0.0, "eligible": False},
                ]}
            return {"selected": {"provider": "antigravity", "model": "claude-opus-5-5-high", "verdict": "allowed", "headroom": 89.0, "eligible": True},
                    "candidates": []}

        def fake_start(cmd):
            started.append(cmd)
            return fw.BabysitStartResult(0, "", "dsp_1")

        with mock.patch.object(fw, "head_checks_status", return_value="SUCCESS"), \
                mock.patch.object(fw, "rework_needed_at_head", return_value=False), \
                mock.patch.object(fw, "review_passed_at_head", return_value=True), \
                mock.patch.object(fw, "pr_open_now", return_value="OPEN"), \
                mock.patch.object(fw, "pr_needs_browser", return_value=False), \
                mock.patch.object(fw, "body_gate_blocks_verifier", return_value=False), \
                mock.patch.object(fw, "live_verifier_for_pr", return_value=False), \
                mock.patch.object(fw, "sibling_fetch", create=True, return_value=[]):
            _notices, lines, log_bits = fw.babysit_pass(
                cfg, {}, [], dry_run=False,
                now=time.time(),
                pr_fetch=lambda _repo: [pr_row],
                pick=fake_pick,
                start_worker=fake_start,
                owner_check=lambda *_a, **_kw: "",
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(len(started), 1, (lines, log_bits))
        cmd = started[0]
        self.assertIn("--on", cmd)
        self.assertEqual(cmd[cmd.index("--on") + 1], "hostb")
        self.assertEqual(cmd[cmd.index("--title") + 1], "#42|qa-sdet")
        self.assertTrue(any("remote_agy_host=42:hostb" in b for b in log_bits), log_bits)

    def test_find_remote_agy_verifier_returns_none_when_pick_lacks_host_support(self):
        cfg = {"local_host": "coord", "host_caps": {"coord": 2, "hostb": 2}}

        def legacy_pick(role, avoid_family=None, avoid_provider=None, no_ui=False):
            return {"selected": {"provider": "antigravity", "model": "claude-opus-5-5-high", "verdict": "allowed", "headroom": 89.0}}

        hit = fw.find_remote_agy_verifier(
            cfg, "qa-sdet", "gemini", None, True, ("antigravity", "gemini-4-neon-high"), set(), legacy_pick
        )
        self.assertIsNone(hit)

    def test_build_babysit_command_on_host_keeps_regular_verifier_title(self):
        cfg = {
            "babysit": {
                "startup": "/tmp/ws.sh",
                "run": "run_1",
                "from_terminal": "term_1",
                "repo_roots": {"o/r": "/tmp/repo"},
            },
        }
        pr_row = {"number": 7, "headRefOid": "b" * 40, "headRefName": "b7", "title": "t", "body": ""}
        cmd = fw.build_babysit_command(cfg, "o/r", pr_row, "verifier", "antigravity", "claude-opus-5-5-high", ("antigravity", "gemini-4-neon-high"), on_host="hostb")
        self.assertEqual(cmd[cmd.index("--on") + 1], "hostb")
        self.assertEqual(cmd[cmd.index("--title") + 1], "#7|qa-sdet")
        self.assertEqual(cmd[cmd.index("--name") + 1], "verify-7")


class PrReviewRemoteAgyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="pr-review-remote-agy-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.fleet_pull = self.tmp / "fleet-pull.json"
        _write_json(self.fleet_pull, {"grok_hosts": []})
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        self.ug_cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.ug_cfg, raw_cfg)
        self.fw_cfg = self.tmp / "fleet-watch.json"
        _write_json(self.fw_cfg, {
            "local_host": "coord",
            "host_caps": {"coord": 2, "hosta": 2, "hostb": 2},
            "worker_placement": {"order": ["coord", "hosta", "hostb"]},
        })
        self.now = time.time()
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)
        _write_json(self.state / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, 100.0))
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, claude_wk=0))
        _write_json(self.state / "hosts" / "hosta" / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, 100.0))
        _write_json(self.state / "hosts" / "hostb" / "claude-rate-limits.json", _claude_limit_doc(self.now, self.fut_ts, 100.0))
        _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json", _agy_doc(self.now, self.fut_iso, claude_wk=0))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(self.now, self.fut_iso, claude_wk=99))

    def test_pr_review_routes_to_remote_host_with_headroom_before_same_family_fallback(self):
        pr_review = (SCRIPT_DIR / "pr-review.sh").read_text(encoding="utf-8")
        start = pr_review.index("pick_remote_reviewer() {")
        end = pr_review.index("\n# Sets review_agent", start)
        func_src = pr_review[start:end]
        runner = self.tmp / "run_pick.sh"
        runner.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            f"gate={str(SCRIPT_DIR / 'usage-gate.py')!r}\n"
            "REVIEW_ROLE=reviewer\n"
            f"PR_REVIEW_DIR={str(SCRIPT_DIR)!r}\n"
            "no_ui_flag=\n"
            "review_failed_hosts=()\n"
            + func_src
            + '\npick_remote_reviewer "$@"\n',
            encoding="utf-8",
        )
        runner.chmod(runner.stat().st_mode | stat.S_IEXEC)
        env = {
            **os.environ,
            "FLEET_WATCH_CONFIG": str(self.fw_cfg),
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.ug_cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.tmp / "no-banner.json"),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime.json"),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
            "USAGE_GATE_PRESETS": str(ROOT_DIR / ".orca" / "presets.json"),
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_SSH": "",
            "USAGE_GATE_ORCA": "false",
            "FLEET_PULL_CONFIG": str(self.fleet_pull),
            "AGY_UNAVAILABLE_STATE": str(self.tmp / "agy-unavailable.json"),
        }
        proc = subprocess.run(
            ["bash", str(runner), "--avoid-family", "gemini", "--avoid-model", "gemini-4-neon-high"],
            env=env, capture_output=True, text=True, timeout=30, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        host, raw_sel = proc.stdout.strip().split("\t", 1)
        sel = json.loads(raw_sel)
        self.assertEqual(host, "hostb")
        self.assertEqual((sel["provider"], sel["model"]), ("antigravity", "claude-opus-5-5-high"))
        self.assertEqual(sel["headroom"], 89.0)

    def test_pick_reviewer_probes_remote_on_same_family_fallback(self):
        pr_review = (SCRIPT_DIR / "pr-review.sh").read_text(encoding="utf-8")
        gp_start = pr_review.index("gate_pick() {")
        end = pr_review.index("\nphase_started=$(now_s)", gp_start)
        funcs_src = pr_review[gp_start:end]

        stub_gate = self.tmp / "stub-gate.py"
        stub_gate.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "args = sys.argv[1:]\n"
            "if '--host' in args:\n"
            "    host = args[args.index('--host') + 1]\n"
            "    if host == 'hostb' and os.environ.get('REMOTE_OK') == '1':\n"
            "        print(json.dumps({'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', "
            "'verdict': 'allowed', 'headroom': 75.0, 'cli_args': ['-m', 'gemini-4-neon-high']}}))\n"
            "        raise SystemExit(0)\n"
            "    print(json.dumps({'selected': None}))\n"
            "    raise SystemExit(3)\n"
            "print(json.dumps({'selected': {'provider': 'claude', 'model': 'opus', 'same_family_fallback': True, "
            "'verdict': 'allowed', 'headroom': 50.0, 'cli_args': ['--model', 'opus']}}))\n",
            encoding="utf-8",
        )
        stub_gate.chmod(0o755)

        runner = self.tmp / "run_pick_reviewer.sh"
        runner.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            f"gate={str(stub_gate)!r}\n"
            "REVIEW_ROLE=reviewer\n"
            f"PR_REVIEW_DIR={str(SCRIPT_DIR)!r}\n"
            "no_ui_flag=\n"
            "size_m_backend=0\n"
            "author_family=claude\n"
            "builder_agent=claude\n"
            "builder_model=sonnet\n"
            "review_failed=()\n"
            "review_failed_hosts=()\n"
            "review_host=\n"
            + funcs_src
            + '\npick_reviewer\n'
            + 'printf "%s\\t%s\\t%s\\n" "$review_host" "$review_agent" "$review_model"\n',
            encoding="utf-8",
        )
        runner.chmod(0o755)
        base_env = {
            **os.environ,
            "FLEET_WATCH_CONFIG": str(self.fw_cfg),
            "AGY_UNAVAILABLE_STATE": str(self.tmp / "agy-unavailable.json"),
        }

        # When remote hostb has cross-family headroom, route to hostb instead of local same-family fallback.
        proc = subprocess.run(["bash", str(runner)], env={**base_env, "REMOTE_OK": "1"},
                              capture_output=True, text=True, timeout=30, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        rhost, agent, model = proc.stdout.rstrip("\n").split("\t")
        self.assertEqual((rhost, agent, model), ("hostb", "antigravity", "gemini-4-neon-high"))

        # When no remote host has headroom, retain the local same-family fallback pick.
        proc_fb = subprocess.run(["bash", str(runner)], env={**base_env, "REMOTE_OK": "0"},
                                 capture_output=True, text=True, timeout=30, check=False)
        self.assertEqual(proc_fb.returncode, 0, proc_fb.stderr)
        rhost_fb, agent_fb, model_fb = proc_fb.stdout.rstrip("\n").split("\t")
        self.assertEqual((rhost_fb, agent_fb, model_fb), ("", "claude", "opus"))

    def test_review_run_invoke_sets_path_over_remote_ssh(self):
        pr_review = (SCRIPT_DIR / "pr-review.sh").read_text(encoding="utf-8")
        start = pr_review.index("review_run_invoke() {")
        end = pr_review.index("\n  case \"$REVIEW_RUN_AGENT\" in\n    claude)", start)
        # Include the whole function up to its closing brace.
        next_fn = pr_review.index("\n}", end)
        func_src = pr_review[start:next_fn + 2]

        fake_home = self.tmp / "remote-home"
        local_bin = fake_home / ".local" / "bin"
        local_bin.mkdir(parents=True)
        fake_claude = local_bin / "claude"
        fake_claude.write_text("#!/usr/bin/env bash\nprintf 'claude_path=%s\\n' \"$PATH\"\n", encoding="utf-8")
        fake_claude.chmod(0o755)
        agy_bin_dir = fake_home / "dotfiles" / "bin"
        agy_bin_dir.mkdir(parents=True)
        fake_agy = agy_bin_dir / "agy"
        fake_agy.write_text("#!/usr/bin/env bash\nprintf 'agy_path=%s\\n' \"$PATH\"\n", encoding="utf-8")
        fake_agy.chmod(0o755)

        stub_ssh = self.tmp / "stub-ssh.sh"
        stub_ssh.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "# Drop ssh flags (-o opt -o opt host) and execute the remote command with stripped PATH.\n"
            "shift 5\n"
            f"HOME={str(fake_home)!r} PATH=/usr/bin:/bin eval \"$1\"\n",
            encoding="utf-8",
        )
        stub_ssh.chmod(0o755)

        workdir = self.tmp / "workdir"
        workdir.mkdir()
        (workdir / "file.txt").write_text("hello", encoding="utf-8")

        runner = self.tmp / "run_invoke.sh"
        runner.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            + func_src
            + '\nREVIEW_RUN_ARGS=(--model opus)\n'
            + 'review_run_invoke\n',
            encoding="utf-8",
        )
        runner.chmod(0o755)

        expected_prefix = f"{fake_home}/.local/bin:/opt/homebrew/bin:/usr/local/bin:"
        for agent, marker in (("claude", "claude_path="), ("antigravity", "agy_path=")):
            env = {
                **os.environ,
                "PR_REVIEW_SSH": str(stub_ssh),
                "REVIEW_RUN_AGENT": agent,
                "REVIEW_RUN_MODEL": "opus" if agent == "claude" else "gemini-4-neon-high",
                "REVIEW_RUN_PROMPT": "review prompt",
                "REVIEW_RUN_WORKDIR": str(workdir),
                "REVIEW_RUN_HOST": "hostb",
            }
            proc = subprocess.run(["bash", str(runner)], env=env, capture_output=True, text=True, timeout=30, check=False)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn(marker + expected_prefix, proc.stdout)


class AntigravityMultiAccountTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ug-agy-multi-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.banner = self.tmp / "antigravity-banner.json"
        self.rt_pauses = self.tmp / "runtime-pauses.json"
        self.fleet_pauses = self.tmp / "fleet-pauses.json"
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        self.cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.cfg, raw_cfg)
        self.now = time.time()
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)

        self._orig = (ug.STATE, ug.CONFIG, ug.HOST_TELEMETRY_FILE, ug.BANNER_FILE, ug.ORCA, ug.AGY_WRAPPER)
        ug.STATE = str(self.state)
        ug.CONFIG = str(self.cfg)
        ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        ug.BANNER_FILE = str(self.banner)
        ug.ORCA = "orca"
        self.addCleanup(self._restore)

    def _restore(self):
        ug.STATE, ug.CONFIG, ug.HOST_TELEMETRY_FILE, ug.BANNER_FILE, ug.ORCA, ug.AGY_WRAPPER = self._orig

    def _env(self):
        return mock.patch.dict(os.environ, {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.rt_pauses),
            "USAGE_GATE_FLEET_PAUSES": str(self.fleet_pauses),
        }, clear=False)

    def _orca_agy(self, active_id="acct-a", accounts=None, inactive_reads=None, signed_out=False, rl_active=None):
        if accounts is None:
            accounts = [
                {"id": "acct-a", "email": "acct-a@example.test", "subject": "sub-a"},
                {"id": "acct-b", "email": "acct-b@example.test", "subject": "sub-b"},
            ]
        active = next((a for a in accounts if a["id"] == active_id), accounts[0])
        if inactive_reads is None:
            inactive_reads = [{"accountId": a["id"], "status": "not-read"} for a in accounts if a["id"] != active_id]
        if rl_active is None:
            rl_active = _orca_rl(
                status="ok",
                updated_at=_iso(self.now),
                buckets=_orca_buckets(self.fut_iso, gemini_pro_used=20, claude_used=10, gemini_flash_used=15),
                reading_account_id=active_id,
            )
        return {
            "antigravity": {
                "accounts": accounts,
                "activeAccountId": active_id,
                "selectedAccountId": active_id,
                "chatAgySignedOut": signed_out,
                "currentAccount": {"email": active.get("email"), "subject": active.get("subject")},
            },
            "rateLimits": {
                "antigravity": rl_active,
                "antigravityAccounts": [],
                "inactiveAntigravityReads": inactive_reads,
            },
        }

    def test_auto_switch_from_exhausted_a_to_healthy_b_via_peer_quota_and_combined_headroom(self):
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0, claude_wk=10,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80, claude_wk=90,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))
        active = ["acct-a"]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=(100 if active[0] == "acct-a" else 20), claude_used=10),
                    reading_account_id=active[0],
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy(active[0], rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected subprocess call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual(res["verdict"], "allowed")
        self.assertEqual(res["account_key"], "sub-b")
        self.assertEqual(res["switched_from"], "sub-a")
        self.assertEqual(res["accounts"], 2)
        self.assertEqual(res["active_headroom"], 70.0)
        self.assertEqual(res["headroom"], 70.0)
        self.assertFalse(res["all_accounts_exhausted"])
        saved = json.loads((self.state / "antigravity-accounts.last-good.json").read_text(encoding="utf-8"))
        self.assertIn("sub-a", saved)
        self.assertIn("sub-b", saved)
        self.assertEqual(saved["sub-b"]["gemini-pro"]["pct"], 20.0)

        # Combined headroom when BOTH accounts have headroom (A=50% rem -> 40pt, B=80% rem -> 70pt = 110pt).
        _write_json(self.local_tele, _agy_doc(
            self.now + 10, self.fut_iso, gemini_wk=50, claude_wk=60,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        active[0] = "acct-a"

        def fake_run_both(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now + 10),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=50, claude_used=40),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_both):
            res_both = ug.run("antigravity", None, 90.0, now=self.now + 10, model="gemini-4-neon-high", allow_switch=False)
        self.assertEqual(res_both["verdict"], "allowed")
        self.assertEqual(res_both["accounts"], 2)
        self.assertEqual(res_both["active_headroom"], 40.0)
        self.assertEqual(res_both["headroom"], 110.0)
        rendered = ug.table([res_both])
        self.assertIn("antigravity combined headroom: 110 points across 2 accounts", rendered)

    def test_account_scoped_pause_and_banner_block_only_account_a(self):
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_key": "sub-a", "until": self.fut_ts, "reason": "acct-a exhausted"},
        ]})
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=50,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))

        with self._env():
            self.assertIsNotNone(ug.active_pause("antigravity/gemini-pro", None, self.now, account_key="sub-a"))
            self.assertIsNone(ug.active_pause("antigravity/gemini-pro", None, self.now, account_key="sub-b"))

        with self._env():
            ug.record_quota_banner("Gemini Pro quota reached. Resets in 4h30m", now=self.now, account_key="sub-a")
            self.assertIn("gemini-pro", ug.read_banners(self.now, account_key="sub-a"))
            self.assertNotIn("gemini-pro", ug.read_banners(self.now, account_key="sub-b"))

        active = ["acct-a"]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual((res["verdict"], res["account_key"]), ("allowed", "sub-b"))

    def test_expired_target_account_triggers_rollback_and_marks_broken(self):
        for mode in ("signed_out", "usage_error", "wrong_account"):
            with self.subTest(mode=mode):
                for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
                    p = self.state / fname
                    if p.exists():
                        p.unlink()
                _write_json(self.local_tele, _agy_doc(
                    self.now, self.fut_iso, gemini_wk=0,
                    account_email="acct-a@example.test", account_subject="sub-a",
                ))
                _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                    self.now, self.fut_iso, gemini_wk=80,
                    account_email="acct-b@example.test", account_subject="sub-b",
                ))
                active = ["acct-a"]
                selects = []

                def fake_run(args, **kwargs):
                    if "agy" in os.path.basename(str(args[0])):
                        raise AssertionError(f"must not call agy: {args}")
                    if args[:4] == ["orca", "account", "list", "--json"]:
                        if active[0] == "acct-a":
                            rl = _orca_rl(
                                status="ok", updated_at=_iso(self.now),
                                buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100),
                                reading_account_id="acct-a",
                            )
                            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
                        if mode == "signed_out":
                            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-b", signed_out=True)}))
                        if mode == "wrong_account":
                            rl = _orca_rl(
                                status="ok", updated_at=_iso(self.now),
                                buckets=_orca_buckets(self.fut_iso, gemini_pro_used=20),
                                reading_account_id="acct-a",
                            )
                            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-b", rl_active=rl)}))
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-b", rl_active=_orca_rl(status="error"))}))
                    if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                        selects.append(args[-1])
                        active[0] = args[-1]
                        return mock.Mock(returncode=0, stdout="", stderr="")
                    raise AssertionError(f"unexpected call: {args}")

                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.time, "sleep", return_value=None), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                        contextlib.redirect_stderr(io.StringIO()):
                    res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
                    res2 = ug.run("antigravity", None, 90.0, now=self.now + 30, model="gemini-4-neon-high")
                    accts = ug.orca_antigravity_accounts(now=self.now + 30)
                self.assertEqual(selects, ["acct-b", "acct-a"])
                self.assertEqual(active[0], "acct-a")
                self.assertEqual(res["verdict"], "blocked")
                self.assertEqual(res2["verdict"], "blocked")
                self.assertIn("sub-b", accts["auth_broken"])
                self.assertIn("sub-b", accts["unread"])

    def test_not_read_inactive_account_is_never_treated_as_zero_percent_used(self):
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            accts = ug.orca_antigravity_accounts(now=self.now)
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertIn("sub-b", accts["unread"])
        self.assertEqual(accts["others"], [])
        self.assertEqual(selects, [])
        self.assertEqual(res["verdict"], "blocked")

    def test_anti_thrash_hysteresis_and_cooldown(self):
        # Account A has 8% headroom (18% remaining -> 82% used vs ceiling 90), Account B has 13% headroom (23% rem -> 77% used).
        # Difference is 5pp (< 10pp min advantage) -> must NOT switch.
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=18,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=23,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))
        active = ["acct-a"]
        used_by_acct = {"acct-a": 82, "acct-b": 70}
        now_box = [self.now]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(now_box[0]),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=used_by_acct[active[0]]),
                    reading_account_id=active[0],
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy(active[0], rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res_no_thrash = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            self.assertEqual(selects, [])
            self.assertEqual(res_no_thrash["account_key"], "sub-a")

            # Now Account B has 20% headroom (30% remaining -> 70% used, 12pp advantage >= 10pp) -> switches.
            now_box[0] = self.now + 5
            _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                now_box[0], self.fut_iso, gemini_wk=30,
                account_email="acct-b@example.test", account_subject="sub-b",
            ))
            res_sw = ug.run("antigravity", None, 90.0, now=now_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b"])
            self.assertEqual(res_sw["account_key"], "sub-b")

            # Within cooldown (60s later): B drops to 8% headroom while A has 25% headroom -> cooldown blocks ping-pong.
            now_box[0] = self.now + 65
            used_by_acct["acct-b"] = 82
            _write_json(self.local_tele, _agy_doc(
                now_box[0], self.fut_iso, gemini_wk=18,
                account_email="acct-b@example.test", account_subject="sub-b",
            ))
            _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json", _agy_doc(
                now_box[0], self.fut_iso, gemini_wk=35,
                account_email="acct-a@example.test", account_subject="sub-a",
            ))
            res_cd = ug.run("antigravity", None, 90.0, now=now_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b"])
            self.assertEqual(res_cd["account_key"], "sub-b")

    def test_null_subject_falls_back_to_normalized_email(self):
        accounts = [
            {"id": "acct-a", "email": "Alpha.User@Example.Test", "subject": None},
            {"id": "acct-b", "email": "Beta.User@Example.Test", "subject": None},
        ]
        self.assertEqual(ug.antigravity_account_key(None, "Alpha.User@Example.Test"), "alpha.user@example.test")
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_email": "ALPHA.USER@example.test", "until": self.fut_ts, "reason": "paused"},
        ]})
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=50,
            account_email="alpha.user@example.test", account_subject=None,
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80,
            account_email="beta.user@example.test", account_subject=None,
        ))
        active = ["acct-a"]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy(active[0], accounts=accounts)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual((res["verdict"], res["account_key"]), ("allowed", "beta.user@example.test"))

    def test_no_mid_turn_clobber_skips_switch_when_live_worker_active(self):
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        for live_val in ([{"agent": "antigravity", "state": "running"}], None):
            with self.subTest(live_val=live_val), \
                    self._env(), \
                    mock.patch.object(ug, "this_host", return_value="coord"), \
                    mock.patch.object(ug, "live_workers", return_value=live_val), \
                    mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                    contextlib.redirect_stderr(io.StringIO()):
                res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            self.assertEqual(selects, [])
            self.assertEqual(res["verdict"], "blocked")
            self.assertEqual(res["account_key"], "sub-a")

    def test_worker_placement_prefers_healthy_account_host_without_switching_local(self):
        load_sh = self.tmp / "load.sh"
        load_sh.write_text(
            "#!/usr/bin/env bash\n"
            "echo 'coord cores=8 load=0.2 0.2 0.2 memfree=16'\n"
            "echo 'hostb cores=8 load=1.5 1.5 1.5 memfree=16'\n",
            encoding="utf-8",
        )
        load_sh.chmod(0o755)
        gate_log = self.tmp / "gate.log"
        gate_stub = self.tmp / "gate-stub.py"
        gate_stub.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            f"open({str(gate_log)!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
            "args = sys.argv[1:]\n"
            "no_switch = '--no-switch' in args\n"
            "host = args[args.index('--host') + 1] if '--host' in args else None\n"
            "mode = os.environ.get('PLACEMENT_MODE', 'peer_healthy')\n"
            "if host == 'hostb':\n"
            "    if mode == 'peer_healthy':\n"
            "        print(json.dumps({'verdict': 'allowed', 'headroom': 80.0, 'active_headroom': 80.0}))\n"
            "        raise SystemExit(0)\n"
            "    print(json.dumps({'verdict': 'blocked', 'headroom': 0.0, 'active_headroom': 0.0}))\n"
            "    raise SystemExit(3)\n"
            "if no_switch:\n"
            "    print(json.dumps({'verdict': 'blocked', 'headroom': 80.0, 'active_headroom': 0.0}))\n"
            "    raise SystemExit(3)\n"
            "print(json.dumps({'verdict': 'allowed', 'headroom': 80.0, 'active_headroom': 80.0}))\n"
            "raise SystemExit(0)\n",
            encoding="utf-8",
        )
        gate_stub.chmod(0o755)
        cfg = {
            "local_host": "coord",
            "host_caps": {"coord": 4, "hostb": 4},
            "host_load_ceilings": {"coord": 6, "hostb": 6},
            "worker_placement": {"order": ["coord", "hostb"], "load_sensor": str(load_sh)},
        }
        base_env = {
            "USAGE_GATE_CLI": str(gate_stub),
            "AGY_UNAVAILABLE_STATE": str(self.tmp / "agy-unavail.json"),
            "WORKER_PLACEMENT_COUNT_WORKERS": "0",
            "WORKER_PLACEMENT_RECENT_FILE": str(self.tmp / "recent.json"),
        }

        fake_fw = mock.Mock()
        fake_fw.head_checks_running.return_value = None
        fake_fw.heavy_gate_slots_held.return_value = 0
        fake_fw.head_checks_gate_lock.return_value = None

        # Case 1: hostb is already healthy -> pick hostb without allowing a switch on coord.
        with mock.patch.dict(os.environ, {**base_env, "PLACEMENT_MODE": "peer_healthy"}), \
                mock.patch.object(wp, "load_fleet_watch", return_value=fake_fw), \
                contextlib.redirect_stderr(io.StringIO()):
            res_peer = wp.pick_host(cfg, None, agent="antigravity", model="gemini-4-neon-high")
        self.assertTrue(res_peer["ok"], res_peer)
        self.assertEqual(res_peer["host"], "hostb")
        calls_peer = gate_log.read_text(encoding="utf-8").splitlines()
        self.assertTrue(all("--no-switch" in line for line in calls_peer), calls_peer)

        # Case 2: every host blocked on current account -> switch idle local coord and place there.
        gate_log.unlink()
        with mock.patch.dict(os.environ, {**base_env, "PLACEMENT_MODE": "all_blocked"}), \
                mock.patch.object(wp, "load_fleet_watch", return_value=fake_fw), \
                contextlib.redirect_stderr(io.StringIO()):
            res_local = wp.pick_host(cfg, None, agent="antigravity", model="gemini-4-neon-high")
        self.assertTrue(res_local["ok"], res_local)
        self.assertEqual(res_local["host"], "coord")
        calls_local = gate_log.read_text(encoding="utf-8").splitlines()
        self.assertTrue(any("--no-switch" not in line and "--host" not in line for line in calls_local), calls_local)

    def test_failed_rollback_persists_non_expiring_block_and_never_falls_through(self):
        for rb_mode in ("rollback_exit_1", "rollback_timeout", "rollback_silent_noop"):
            with self.subTest(rb_mode=rb_mode):
                for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
                    p = self.state / fname
                    if p.exists():
                        p.unlink()
                _write_json(self.local_tele, _agy_doc(
                    self.now, self.fut_iso, gemini_wk=0,
                    account_email="acct-a@example.test", account_subject="sub-a",
                ))
                _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                    self.now, self.fut_iso, gemini_wk=80,
                    account_email="acct-b@example.test", account_subject="sub-b",
                ))
                active = ["acct-a"]
                selects = []

                def fake_run(args, **kwargs):
                    if "agy" in os.path.basename(str(args[0])):
                        raise AssertionError(f"must not call agy: {args}")
                    if args[:4] == ["orca", "account", "list", "--json"]:
                        if active[0] == "acct-b":
                            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-b", signed_out=True)}))
                        rl = _orca_rl(
                            status="ok", updated_at=_iso(now_box[0]),
                            buckets=_orca_buckets(_iso(now_box[0] + 3 * 86400), gemini_pro_used=a_used[0]),
                            reading_account_id="acct-a",
                        )
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
                    if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                        target = args[-1]
                        selects.append(target)
                        if target == "acct-b":
                            active[0] = "acct-b"
                            return mock.Mock(returncode=0, stdout="", stderr="")
                        if allow_recover[0]:
                            active[0] = "acct-a"
                            return mock.Mock(returncode=0, stdout="", stderr="")
                        if rb_mode == "rollback_exit_1":
                            return mock.Mock(returncode=1, stdout="", stderr="orca daemon error")
                        if rb_mode == "rollback_timeout":
                            raise subprocess.TimeoutExpired(args, 5)
                        return mock.Mock(returncode=0, stdout="", stderr="")
                    raise AssertionError(f"unexpected call: {args}")

                now_box = [self.now]
                a_used = [100]
                allow_recover = [False]
                err_buf = io.StringIO()
                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.time, "sleep", return_value=None), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                        contextlib.redirect_stderr(err_buf):
                    res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
                self.assertEqual(selects, ["acct-b", "acct-a"])
                self.assertEqual(res["verdict"], "blocked")
                self.assertTrue(res.get("rollback_failed"))
                self.assertNotIn("rolled back", err_buf.getvalue().lower())
                self.assertIn("FAILED", err_buf.getvalue())

                # >24h later (30h and 7d) with NO telemetry while Orca keeps failing rollback:
                # non-expiring rollback_failed MUST still block with exit 3.
                self.local_tele.unlink()
                for offset in (30 * 3600, 7 * 86400):
                    later = self.now + offset
                    now_box[0] = later
                    with self._env(), \
                            mock.patch.object(ug, "this_host", return_value="coord"), \
                            mock.patch.object(ug, "live_workers", return_value=[]), \
                            mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                            mock.patch.object(ug.time, "sleep", return_value=None), \
                            mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                            mock.patch.object(ug.time, "time", return_value=later), \
                            contextlib.redirect_stdout(io.StringIO()) as out_buf, \
                            contextlib.redirect_stderr(io.StringIO()):
                        res_later = ug.run("antigravity", None, 90.0, now=later, model="gemini-4-neon-high")
                        rc_cli = ug.main(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
                    self.assertEqual(res_later["verdict"], "blocked")
                    self.assertTrue(res_later.get("rollback_failed"))
                    self.assertIn("orca account select --agent antigravity --account acct-a", res_later["reason"])
                    self.assertIn("antigravity-switch-state.json", res_later["reason"])
                    self.assertEqual(rc_cli, 3)
                    self.assertTrue(json.loads(out_buf.getvalue()).get("rollback_failed"))

                # Recovery: once Orca works again and confirms acct-a active, signed in, and ok, the lock clears.
                allow_recover[0] = True
                a_used[0] = 25
                rec_now = self.now + 8 * 86400
                now_box[0] = rec_now
                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.time, "sleep", return_value=None), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                        contextlib.redirect_stderr(io.StringIO()):
                    res_rec = ug.run("antigravity", None, 90.0, now=rec_now, model="gemini-4-neon-high")
                self.assertEqual(res_rec["verdict"], "allowed")
                self.assertFalse(res_rec.get("rollback_failed", False))
                sw_after = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
                self.assertIsNone(sw_after.get("rollback_failed"))

    def test_rollback_command_error_succeeds_when_orca_confirms_previous_account_active(self):
        for rb_exc in ("exit_1", "timeout"):
            with self.subTest(rb_exc=rb_exc):
                for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
                    p = self.state / fname
                    if p.exists():
                        p.unlink()
                _write_json(self.local_tele, _agy_doc(
                    self.now, self.fut_iso, gemini_wk=0,
                    account_email="acct-a@example.test", account_subject="sub-a",
                ))
                _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                    self.now, self.fut_iso, gemini_wk=80,
                    account_email="acct-b@example.test", account_subject="sub-b",
                ))
                active = ["acct-a"]

                def fake_run(args, **kwargs):
                    if "agy" in os.path.basename(str(args[0])):
                        raise AssertionError(f"must not call agy: {args}")
                    if args[:4] == ["orca", "account", "list", "--json"]:
                        if active[0] == "acct-b":
                            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-b", signed_out=True)}))
                        rl = _orca_rl(
                            status="ok", updated_at=_iso(self.now),
                            buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100),
                            reading_account_id="acct-a",
                        )
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
                    if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                        target = args[-1]
                        active[0] = target
                        if target == "acct-a":
                            if rb_exc == "timeout":
                                raise subprocess.TimeoutExpired(args, 5)
                            return mock.Mock(returncode=1, stdout="", stderr="rpc timeout")
                        return mock.Mock(returncode=0, stdout="", stderr="")
                    raise AssertionError(f"unexpected call: {args}")

                err_buf = io.StringIO()
                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.time, "sleep", return_value=None), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                        contextlib.redirect_stderr(err_buf):
                    res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
                self.assertEqual(active[0], "acct-a")
                self.assertEqual(res["verdict"], "blocked")
                self.assertFalse(res.get("rollback_failed", False))
                self.assertIn("rolled back to acct-a", err_buf.getvalue())
                sw = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
                self.assertIsNone(sw.get("rollback_failed"))

    def test_timed_out_first_select_checks_active_account_and_rolls_back_or_blocks(self):
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))
        active = ["acct-a"]
        selects = []

        def fake_run_recover(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active[0] == "acct-b":
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-b", signed_out=True)}))
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                target = args[-1]
                selects.append(target)
                if target == "acct-b":
                    active[0] = "acct-b"
                    raise subprocess.TimeoutExpired(args, 5)
                active[0] = "acct-a"
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        err_a = io.StringIO()
        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_recover), \
                contextlib.redirect_stderr(err_a):
            res_a = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b", "acct-a"])
        self.assertEqual(active[0], "acct-a")
        self.assertEqual(res_a["verdict"], "blocked")
        self.assertFalse(res_a.get("rollback_failed", False))
        self.assertIn("rolled back to acct-a", err_a.getvalue())

        # Subcase B: first select times out AND post-select active check cannot reach Orca AND rollback fails ->
        # persists non-expiring rollback_failed and blocks (exit 3) without logging 'rolled back'.
        for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
            p = self.state / fname
            if p.exists():
                p.unlink()
        list_calls = [0]
        selects_b = []

        def fake_run_unrecoverable(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                list_calls[0] += 1
                if list_calls[0] == 1:
                    rl = _orca_rl(
                        status="ok", updated_at=_iso(self.now),
                        buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100),
                        reading_account_id="acct-a",
                    )
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_agy("acct-a", rl_active=rl)}))
                raise subprocess.TimeoutExpired(args, 5)
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects_b.append(args[-1])
                raise subprocess.TimeoutExpired(args, 5)
            raise AssertionError(f"unexpected call: {args}")

        err_b = io.StringIO()
        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_unrecoverable), \
                contextlib.redirect_stderr(err_b):
            res_b = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects_b, ["acct-b", "acct-a"])
        self.assertEqual(res_b["verdict"], "blocked")
        self.assertTrue(res_b.get("rollback_failed"))
        self.assertNotIn("rolled back", err_b.getvalue().lower())


def _orca_buckets(resets_at, gemini_pro_used=20, claude_used=10, gemini_flash_used=15, five_hour_used=None):
    buckets = []
    for group, used in (
        ("gemini-pro", gemini_pro_used),
        ("gemini-flash", gemini_flash_used),
        ("claude", claude_used),
    ):
        if used is not None:
            buckets.append({
                "group": group,
                "windowName": "Weekly",
                "windowMinutes": 10080,
                "usedPercent": used,
                "resetsAt": resets_at,
            })
            if five_hour_used is not None:
                buckets.append({
                    "group": group,
                    "windowName": "5-hour",
                    "windowMinutes": 300,
                    "usedPercent": five_hour_used,
                    "resetsAt": resets_at,
                })
    return buckets


def _orca_rl(status="ok", updated_at=None, buckets=None, reading_account_id=None, meta_account=None):
    block = {
        "provider": "antigravity",
        "status": status,
        "buckets": buckets if buckets is not None else [],
    }
    if updated_at is not None:
        block["updatedAt"] = updated_at
    meta = {}
    if reading_account_id is not None:
        meta["readingAccount"] = {"accountId": reading_account_id}
    if meta_account is not None:
        meta["account"] = meta_account
    if meta:
        block["usageMetadata"] = meta
    return block


class AntigravitySwitchContractTest(unittest.TestCase):
    """Fail-first contract tests for issue #3449 cases 1-13 via run() / CLI with zero agy calls."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ug-agy-contract-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "usage-gate"
        self.state.mkdir(parents=True)
        self.local_tele = self.tmp / "host-telemetry.json"
        self.banner = self.tmp / "antigravity-banner.json"
        self.rt_pauses = self.tmp / "runtime-pauses.json"
        self.fleet_pauses = self.tmp / "fleet-pauses.json"
        raw_cfg = json.loads((SCRIPT_DIR / "usage-gate.config.json").read_text(encoding="utf-8"))
        raw_cfg.pop("pauses", None)
        self.cfg = self.tmp / "usage-gate.config.json"
        _write_json(self.cfg, raw_cfg)
        self.now = time.time()
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)
        self._orig = (ug.STATE, ug.CONFIG, ug.HOST_TELEMETRY_FILE, ug.BANNER_FILE, ug.ORCA)
        ug.STATE = str(self.state)
        ug.CONFIG = str(self.cfg)
        ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        ug.BANNER_FILE = str(self.banner)
        ug.ORCA = "orca"
        self.addCleanup(self._restore)

    def _restore(self):
        ug.STATE, ug.CONFIG, ug.HOST_TELEMETRY_FILE, ug.BANNER_FILE, ug.ORCA = self._orig

    def _env(self):
        return mock.patch.dict(os.environ, {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.rt_pauses),
            "USAGE_GATE_FLEET_PAUSES": str(self.fleet_pauses),
        }, clear=False)

    def _orca_payload(self, active_id="acct-a", accounts=None, signed_out=False, include_signed_out=True,
                      rl_active=None, rl_accounts=None, current_account=None):
        if accounts is None:
            accounts = [
                {"id": "acct-a", "email": "acct-a@example.test", "subject": "sub-a"},
                {"id": "acct-b", "email": "acct-b@example.test", "subject": "sub-b"},
            ]
        active = next((a for a in accounts if a["id"] == active_id), None)
        if current_account is None:
            current_account = (
                {"email": active.get("email"), "subject": active.get("subject")}
                if active else {"email": "unsaved@example.test", "subject": "sub-unsaved"}
            )
        agy_block = {
            "accounts": accounts,
            "activeAccountId": active_id,
            "selectedAccountId": active_id,
            "currentAccount": current_account,
        }
        if include_signed_out:
            agy_block["chatAgySignedOut"] = signed_out
        if rl_active is None:
            used = 95 if active_id == "acct-a" else 20
            rl_active = _orca_rl(
                status="ok",
                updated_at=_iso(self.now),
                buckets=_orca_buckets(self.fut_iso, gemini_pro_used=used, claude_used=10, gemini_flash_used=15),
                reading_account_id=active_id,
            )
        return {
            "antigravity": agy_block,
            "rateLimits": {
                "antigravity": rl_active,
                "antigravityAccounts": rl_accounts if rl_accounts is not None else [],
            },
        }

    def _seed_exhausted_a_and_peer_b(self):
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0, claude_wk=10,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80, claude_wk=90,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))

    def _cli(self, argv):
        with contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            rc = ug.main(argv)
        return rc, json.loads(out.getvalue())

    def test_case01_healthy_switch_passes_with_zero_agy_calls(self):
        self._seed_exhausted_a_and_peer_b()
        active = ["acct-a"]
        selects = []
        agy_calls = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                agy_calls.append(args)
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(agy_calls, [])
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual(res["verdict"], "allowed")
        self.assertEqual(res["account_key"], "sub-b")
        self.assertEqual(res["switched_from"], "sub-a")

    def test_case02_switch_rolls_back_on_signed_out_bad_status_missing_pool_or_stale_reading_account(self):
        modes = ("signed_out", "status_error", "missing_pool", "reading_account_a", "usage_meta_account_a")
        for mode in modes:
            with self.subTest(mode=mode):
                for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
                    p = self.state / fname
                    if p.exists():
                        p.unlink()
                self._seed_exhausted_a_and_peer_b()
                active = ["acct-a"]
                selects = []

                def fake_run(args, **kwargs):
                    if "agy" in os.path.basename(str(args[0])):
                        raise AssertionError(f"must not call agy: {args}")
                    if args[:4] == ["orca", "account", "list", "--json"]:
                        if active[0] == "acct-a":
                            payload = self._orca_payload("acct-a")
                        elif mode == "signed_out":
                            payload = self._orca_payload("acct-b", signed_out=True)
                        elif mode == "status_error":
                            payload = self._orca_payload("acct-b", rl_active=_orca_rl(status="error"))
                        elif mode == "missing_pool":
                            payload = self._orca_payload(
                                "acct-b",
                                rl_active=_orca_rl(
                                    status="ok", updated_at=_iso(self.now),
                                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=None, claude_used=10, gemini_flash_used=15),
                                    reading_account_id="acct-b",
                                ),
                            )
                        elif mode == "reading_account_a":
                            payload = self._orca_payload(
                                "acct-b",
                                rl_active=_orca_rl(
                                    status="ok", updated_at=_iso(self.now),
                                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=20),
                                    reading_account_id="acct-a",
                                ),
                            )
                        else:  # usage_meta_account_a
                            payload = self._orca_payload(
                                "acct-b",
                                rl_active=_orca_rl(
                                    status="ok", updated_at=_iso(self.now),
                                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=20),
                                    meta_account="acct-a@example.test",
                                ),
                            )
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": payload}))
                    if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                        selects.append(args[-1])
                        active[0] = args[-1]
                        return mock.Mock(returncode=0, stdout="", stderr="")
                    raise AssertionError(f"unexpected call: {args}")

                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.time, "sleep", return_value=None), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                        contextlib.redirect_stderr(io.StringIO()):
                    res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
                self.assertEqual(selects, ["acct-b", "acct-a"])
                self.assertEqual(active[0], "acct-a")
                self.assertEqual(res["verdict"], "blocked")
                self.assertFalse(res.get("rollback_failed", False))

    def test_case03_missing_or_null_chat_agy_signed_out_retries_then_rolls_back_at_deadline(self):
        # Subcase 1: missing/null on first verify poll, then False -> succeeds with zero agy calls.
        self._seed_exhausted_a_and_peer_b()
        active = ["acct-a"]
        b_polls = [0]
        selects = []

        def fake_run_eventual_ok(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active[0] == "acct-b":
                    b_polls[0] += 1
                    if b_polls[0] == 1:
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", include_signed_out=False)}))
                    if b_polls[0] == 2:
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", signed_out=None)}))
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_eventual_ok), \
                contextlib.redirect_stderr(io.StringIO()):
            res_ok = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertGreaterEqual(b_polls[0], 3)
        self.assertEqual(res_ok["verdict"], "allowed")
        self.assertEqual(res_ok["account_key"], "sub-b")

        # Subcase 2: chatAgySignedOut stays missing until time limit ends -> rolls back to A.
        for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
            p = self.state / fname
            if p.exists():
                p.unlink()
        self._seed_exhausted_a_and_peer_b()
        active2 = ["acct-a"]
        b_polls2 = [0]
        selects2 = []

        def fake_run_always_missing(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active2[0] == "acct-b":
                    b_polls2[0] += 1
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", include_signed_out=False)}))
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a")}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects2.append(args[-1])
                active2[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_always_missing), \
                contextlib.redirect_stderr(io.StringIO()):
            res_rb = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertGreaterEqual(b_polls2[0], 2)
        self.assertEqual(selects2, ["acct-b", "acct-a"])
        self.assertEqual(active2[0], "acct-a")
        self.assertEqual(res_rb["verdict"], "blocked")

    def test_case04_verified_switch_saves_every_pool_and_only_updates_agy_telemetry_timestamp(self):
        old_ts = int(self.now - 300)
        old_iso = _iso(old_ts)
        _write_json(self.local_tele, {
            "schema": 1,
            "generated_at": old_iso,
            "generated_at_epoch": old_ts,
            "agy": {
                "installed": True,
                "signed_in": True,
                "account_email": "acct-a@example.test",
                "account_subject": "sub-a",
                "account_key": "sub-a",
                "saved_account_keys": ["sub-a", "sub-b"],
                "pools": {"gemini-pro": {"weekly_remaining_pct": 0, "weekly_resets_at": self.fut_iso}},
                "usage_ok": True,
            },
            "claude": {"installed": True, "logged_in": True, "expires_at": "2027-01-05T00:00:00Z", "updated_at": old_iso},
            "orca": {"installed": True, "version": "1.4.329", "updated_at": old_iso},
        })
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80, claude_wk=90,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))
        active = ["acct-a"]

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active[0] == "acct-b":
                    rl = _orca_rl(
                        status="ok", updated_at=_iso(self.now),
                        buckets=_orca_buckets(self.fut_iso, gemini_pro_used=20, claude_used=35, gemini_flash_used=10),
                        reading_account_id="acct-b",
                    )
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", rl_active=rl)}))
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a")}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res["verdict"], "allowed")
        saved_lg = json.loads((self.state / "antigravity-accounts.last-good.json").read_text(encoding="utf-8"))
        self.assertEqual(set(saved_lg["sub-b"].keys()), {"gemini-pro", "gemini-flash", "claude"})
        tele = json.loads(self.local_tele.read_text(encoding="utf-8"))
        self.assertEqual(tele["generated_at"], old_iso)
        self.assertEqual(tele["generated_at_epoch"], old_ts)
        self.assertEqual(tele["claude"], {"installed": True, "logged_in": True, "expires_at": "2027-01-05T00:00:00Z", "updated_at": old_iso})
        self.assertEqual(tele["orca"], {"installed": True, "version": "1.4.329", "updated_at": old_iso})
        self.assertEqual(tele["agy"]["account_key"], "sub-b")
        self.assertEqual(set(tele["agy"]["pools"].keys()), {"gemini-pro", "gemini-flash", "claude"})
        self.assertEqual(tele["agy"]["updated_at_epoch"], int(self.now))

    def test_case05_pending_switch_saved_before_select_and_recovered_after_crash(self):
        self._seed_exhausted_a_and_peer_b()
        active = ["acct-a"]
        seen_pending_before_select = []
        selects = []

        class SimulatedCrash(BaseException):
            pass

        def fake_run_crash(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                state_before = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
                seen_pending_before_select.append(state_before.get("pending_switch"))
                selects.append(args[-1])
                active[0] = args[-1]
                raise SimulatedCrash("killed right after select B")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_crash), \
                contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SimulatedCrash):
                ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual(active[0], "acct-b")
        self.assertIsNotNone(seen_pending_before_select[0])
        self.assertEqual(seen_pending_before_select[0]["from_id"], "acct-a")
        self.assertEqual(seen_pending_before_select[0]["to_id"], "acct-b")

        # Next idle check sees pending_switch with B active -> selects A again, confirms A, clears pending_switch.
        selects_rec = []

        def fake_run_recover(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects_rec.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_recover), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now + 10, model="gemini-4-neon-high")
        self.assertEqual(selects_rec, ["acct-a"])
        self.assertEqual(active[0], "acct-a")
        self.assertEqual(res["verdict"], "blocked")
        self.assertFalse(res.get("rollback_failed", False))
        sw_after = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
        self.assertIsNone(sw_after.get("pending_switch"))

    def test_case06_pending_switch_recovery_failure_blocks_exit_3(self):
        _write_json(self.state / "antigravity-switch-state.json", {
            "last_switch_at": None, "last_switch_from": None, "last_switch_to": None,
            "broken_accounts": {}, "rollback_failed": None,
            "pending_switch": {"from_id": "acct-a", "from_key": "sub-a", "to_id": "acct-b", "to_key": "sub-b", "started_at": self.now - 5},
        })
        active = ["acct-b"]

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                return mock.Mock(returncode=1, stdout="", stderr="orca unavailable")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            rc, res = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(rc, 3)
        self.assertEqual(res["verdict"], "blocked")
        self.assertTrue(res.get("rollback_failed"))

    def test_case07_nonblocking_lock_held_blocks_parallel_check_without_select_or_cached_allowed(self):
        import fcntl
        # Even when local telemetry has plenty of cached headroom (would otherwise return allowed),
        # holding the switch lock MUST make a parallel check answer blocked with zero select calls.
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=80, claude_wk=90,
            account_email="acct-a@example.test", account_subject="sub-a",
        ))
        lock_path = self.state / "antigravity-switch.lock"
        selects = []

        def fake_run(args, **kwargs):
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
            rl = _orca_rl(
                status="ok", updated_at=_iso(self.now),
                buckets=_orca_buckets(self.fut_iso, gemini_pro_used=20, claude_used=10, gemini_flash_used=15),
                reading_account_id="acct-a",
            )
            return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a", rl_active=rl)}))

        with open(lock_path, "a", encoding="utf-8") as lock_fh:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.time, "time", return_value=self.now), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
                    rc, res = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
            finally:
                fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
        self.assertEqual(rc, 3)
        self.assertEqual(res["verdict"], "blocked")
        self.assertEqual(selects, [])
        self.assertIn("switch in progress", res.get("reason", "").lower())

        # Also verify the lock is held across the entire switch sequence (select + verify):
        # a concurrent run() invoked while select is running must return blocked without calling select.
        self._seed_exhausted_a_and_peer_b()
        active = ["acct-a"]
        concurrent_res = []
        seq_selects = []

        def fake_run_concurrent(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                seq_selects.append(args[-1])
                active[0] = args[-1]
                # Simulate a parallel check arriving mid-switch (even if active is now B with headroom):
                concurrent_res.append(ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high"))
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_concurrent), \
                contextlib.redirect_stderr(io.StringIO()):
            outer = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(seq_selects, ["acct-b"])
        self.assertEqual(outer["verdict"], "allowed")
        self.assertEqual(len(concurrent_res), 1)
        self.assertEqual(concurrent_res[0]["verdict"], "blocked")
        self.assertIn("switch in progress", concurrent_res[0].get("reason", "").lower())

    def test_case08_unwritable_state_file_prevents_select(self):
        self._seed_exhausted_a_and_peer_b()
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a")}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "_save_agy_switch_state", return_value=False), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, [])
        self.assertEqual(res["verdict"], "blocked")

    def test_case09_failed_rollback_blocks_exit_3_and_persists_past_24h_while_orca_fails(self):
        self._seed_exhausted_a_and_peer_b()
        active = ["acct-a"]

        def fake_run_initial(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active[0] == "acct-b":
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", signed_out=True)}))
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a")}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                if args[-1] == "acct-b":
                    active[0] = "acct-b"
                    return mock.Mock(returncode=0, stdout="", stderr="")
                return mock.Mock(returncode=1, stdout="", stderr="orca daemon down")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_initial):
            rc1, res1 = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(rc1, 3)
        self.assertTrue(res1.get("rollback_failed"))

        # More than 24h later while Orca keeps failing -> still blocked, exit 3.
        later = self.now + 30 * 3600
        self.local_tele.unlink()

        def fake_run_orca_down(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            return mock.Mock(returncode=1, stdout="", stderr="orca unavailable")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=later), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_orca_down):
            rc2, res2 = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(rc2, 3)
        self.assertEqual(res2["verdict"], "blocked")
        self.assertTrue(res2.get("rollback_failed"))

    def test_case10_failed_rollback_auto_recovers_when_idle_and_orca_confirms_a_ok(self):
        _write_json(self.state / "antigravity-switch-state.json", {
            "last_switch_at": None, "last_switch_from": None, "last_switch_to": None,
            "broken_accounts": {"sub-b": {"until": self.now + 3600, "reason": "signed out", "recorded_at": self.now - 60}},
            "pending_switch": None,
            "rollback_failed": {
                "expected_account_id": "acct-a", "expected_account_key": "sub-a",
                "actual_account_id": "acct-b", "reason": "rollback select exited 1",
                "recorded_at": self.now - 60,
            },
        })
        active = ["acct-b"]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active[0] == "acct-a":
                    rl = _orca_rl(
                        status="ok", updated_at=_iso(self.now),
                        buckets=_orca_buckets(self.fut_iso, gemini_pro_used=25, claude_used=10, gemini_flash_used=15),
                        reading_account_id="acct-a",
                    )
                    return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a", rl_active=rl)}))
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", signed_out=True)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-a"])
        self.assertEqual(active[0], "acct-a")
        self.assertEqual(res["verdict"], "allowed")
        self.assertFalse(res.get("rollback_failed", False))
        self.assertEqual(res["account_key"], "sub-a")
        sw = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
        self.assertIsNone(sw.get("rollback_failed"))

    def test_case11_failed_rollback_retry_failure_stays_blocked_exit_3(self):
        _write_json(self.state / "antigravity-switch-state.json", {
            "last_switch_at": None, "last_switch_from": None, "last_switch_to": None,
            "broken_accounts": {}, "pending_switch": None,
            "rollback_failed": {
                "expected_account_id": "acct-a", "expected_account_key": "sub-a",
                "actual_account_id": "acct-b", "reason": "rollback select exited 1",
                "recorded_at": self.now - 60,
            },
        })
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b", signed_out=True)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                return mock.Mock(returncode=1, stdout="", stderr="still failing")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            rc, res = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(selects, ["acct-a"])
        self.assertEqual(rc, 3)
        self.assertEqual(res["verdict"], "blocked")
        self.assertTrue(res.get("rollback_failed"))

    def test_case12_failed_rollback_no_select_on_live_worker_unreadable_workers_no_switch_or_show(self):
        rb_state = {
            "last_switch_at": None, "last_switch_from": None, "last_switch_to": None,
            "broken_accounts": {}, "pending_switch": None,
            "rollback_failed": {
                "expected_account_id": "acct-a", "expected_account_key": "sub-a",
                "actual_account_id": "acct-b", "reason": "rollback select exited 1",
                "recorded_at": self.now - 60,
            },
        }
        cases = (
            ("live_worker", [{"agent": "antigravity", "state": "running"}], ["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"]),
            ("unreadable_workers", None, ["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"]),
            ("no_switch", [], ["check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--no-switch"]),
            ("show", [], ["show", "--provider", "antigravity", "--json"]),
        )
        for label, live_val, argv in cases:
            with self.subTest(case=label):
                _write_json(self.state / "antigravity-switch-state.json", rb_state)
                selects = []

                def fake_run(args, **kwargs):
                    if "agy" in os.path.basename(str(args[0])):
                        raise AssertionError(f"must not call agy: {args}")
                    if args[:4] == ["orca", "account", "list", "--json"]:
                        return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a")}))
                    if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                        selects.append(args[-1])
                        return mock.Mock(returncode=0, stdout="", stderr="")
                    raise AssertionError(f"unexpected call: {args}")

                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=live_val), \
                        mock.patch.object(ug.time, "time", return_value=self.now), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
                    rc, payload = self._cli(argv)
                self.assertEqual(selects, [])
                if label == "show":
                    self.assertEqual(rc, 0)
                    self.assertTrue(all(r["verdict"] == "blocked" and r.get("rollback_failed") for r in payload))
                else:
                    self.assertEqual(rc, 3)
                    self.assertEqual(payload["verdict"], "blocked")
                    self.assertTrue(payload.get("rollback_failed"))
                sw = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
                self.assertIsNotNone(sw.get("rollback_failed"))

    def test_case13_unsaved_active_account_exhausted_blocks_without_select(self):
        # Active account is "acct-unsaved" (not in Orca's saved accounts list), while saved acct-b & acct-c have room.
        saved_accounts = [
            {"id": "acct-b", "email": "acct-b@example.test", "subject": "sub-b"},
            {"id": "acct-c", "email": "acct-c@example.test", "subject": "sub-c"},
        ]
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0, claude_wk=0,
            account_email="unsaved@example.test", account_subject="sub-unsaved",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80, claude_wk=90,
            account_email="acct-b@example.test", account_subject="sub-b",
        ))
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=100, claude_used=100, gemini_flash_used=100),
                    reading_account_id="acct-unsaved",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({
                    "result": self._orca_payload("acct-unsaved", accounts=saved_accounts, rl_active=rl),
                }))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            rc, res = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(selects, [])
        self.assertEqual(rc, 3)
        self.assertEqual(res["verdict"], "blocked")

    def test_case14_switch_on_ceiling_pause_banner_and_low_headroom_10pp_advantage(self):
        # Subcase A: A paused -> switches to B and allows.
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_key": "sub-a", "until": self.fut_ts, "reason": "paused A"},
        ]})
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=50, account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=60, account_email="acct-b@example.test", account_subject="sub-b",
        ))
        active = ["acct-a"]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=(50 if active[0] == "acct-a" else 40)),
                    reading_account_id=active[0],
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0], rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res_pause = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual((res_pause["verdict"], res_pause["account_key"]), ("allowed", "sub-b"))

        # Subcase B: A low headroom (8% room = 82% used) and B has only 9pp more (17% room = 73% used) -> no switch;
        # when B has 10pp more (18% room = 72% used) -> switches.
        self.rt_pauses.unlink()
        for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
            (self.state / fname).unlink(missing_ok=True)
        active[0] = "acct-a"
        selects.clear()
        b_used = [73]
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=18, account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=27, account_email="acct-b@example.test", account_subject="sub-b",
        ))

        def fake_run_low(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=(82 if active[0] == "acct-a" else b_used[0])),
                    reading_account_id=active[0],
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0], rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_low), \
                contextlib.redirect_stderr(io.StringIO()):
            res_9 = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            self.assertEqual(selects, [])
            self.assertEqual(res_9["account_key"], "sub-a")

            b_used[0] = 72
            _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                self.now + 5, self.fut_iso, gemini_wk=28, account_email="acct-b@example.test", account_subject="sub-b",
            ))
            res_10 = ug.run("antigravity", None, 90.0, now=self.now + 5, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual((res_10["verdict"], res_10["account_key"]), ("allowed", "sub-b"))

    def test_case15_within_5_points_no_thrash_and_cooldown_blocks_immediate_switch_back(self):
        # A=8% room (82% used), B=13% room (77% used) -> 5pp apart, no switch.
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=18, account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=23, account_email="acct-b@example.test", account_subject="sub-b",
        ))
        active = ["acct-a"]
        selects = []
        t_box = [self.now]
        used_map = {"acct-a": 82, "acct-b": 77}

        def fake_run(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(t_box[0]),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=used_map[active[0]]),
                    reading_account_id=active[0],
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0], rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            ug.run("antigravity", None, 90.0, now=t_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, [])
            # Now A is exhausted and B has room -> switches to B.
            used_map["acct-a"] = 95
            used_map["acct-b"] = 30
            t_box[0] = self.now + 5
            _write_json(self.local_tele, _agy_doc(
                t_box[0], self.fut_iso, gemini_wk=5, account_email="acct-a@example.test", account_subject="sub-a",
            ))
            _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                t_box[0], self.fut_iso, gemini_wk=70, account_email="acct-b@example.test", account_subject="sub-b",
            ))
            ug.run("antigravity", None, 90.0, now=t_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b"])
            # Within cooldown (60s): even if B is now exhausted and A has room, cooldown stops immediate ping-pong to A.
            t_box[0] = self.now + 65
            used_map["acct-b"] = 95
            used_map["acct-a"] = 20
            _write_json(self.local_tele, _agy_doc(
                t_box[0], self.fut_iso, gemini_wk=5, account_email="acct-b@example.test", account_subject="sub-b",
            ))
            _write_json(self.state / "hosts" / "hosta" / "antigravity-quota.json", _agy_doc(
                t_box[0], self.fut_iso, gemini_wk=80, account_email="acct-a@example.test", account_subject="sub-a",
            ))
            res_cd = ug.run("antigravity", None, 90.0, now=t_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b"])
            self.assertEqual(res_cd["verdict"], "blocked")

    def test_case16_live_antigravity_worker_prevents_switch(self):
        self._seed_exhausted_a_and_peer_b()
        selects = []

        def fake_run(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a")}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "antigravity", "state": "running"}]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, [])
        self.assertEqual(res["verdict"], "blocked")

    def test_case17_inactive_orca_ok_reading_age_window_and_not_read_never_zero(self):
        # 1) Inactive B with status=ok and updatedAt 172 min ago (> last_good_max_age_min=120) -> unread, no switch.
        # 2) Inactive B with status=ok, updatedAt 60 min ago (< 120), but resetsAt in the past -> unread, no switch.
        # 3) Inactive B with status=ok, updatedAt 60 min ago (< 120), and resetsAt in the future -> switches to B!
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0, account_email="acct-a@example.test", account_subject="sub-a",
        ))
        cases = (
            ("too_old_172m", self.now - 172 * 60, self.fut_iso, False),
            ("reset_in_past", self.now - 60 * 60, _iso(self.now - 60), False),
            ("valid_60m", self.now - 60 * 60, self.fut_iso, True),
        )
        for label, b_updated, b_resets, expect_switch in cases:
            with self.subTest(case=label):
                for fname in ("antigravity-switch-state.json", "antigravity-accounts.last-good.json"):
                    (self.state / fname).unlink(missing_ok=True)
                active = ["acct-a"]
                selects = []

                def fake_run(args, **kwargs):
                    if "agy" in os.path.basename(str(args[0])):
                        raise AssertionError(f"must not call agy: {args}")
                    if args[:4] == ["orca", "account", "list", "--json"]:
                        rl_accounts = [{
                            "accountId": "acct-b", "active": (active[0] == "acct-b"),
                            "email": "acct-b@example.test",
                            "rateLimits": _orca_rl(
                                status="ok", updated_at=_iso(b_updated),
                                buckets=_orca_buckets(b_resets, gemini_pro_used=20),
                                reading_account_id="acct-b",
                            ),
                        }]
                        return mock.Mock(returncode=0, stdout=json.dumps({
                            "result": self._orca_payload(active[0], rl_accounts=rl_accounts),
                        }))
                    if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                        selects.append(args[-1])
                        active[0] = args[-1]
                        return mock.Mock(returncode=0, stdout="", stderr="")
                    raise AssertionError(f"unexpected call: {args}")

                with self._env(), \
                        mock.patch.object(ug, "this_host", return_value="coord"), \
                        mock.patch.object(ug, "live_workers", return_value=[]), \
                        mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                        contextlib.redirect_stderr(io.StringIO()):
                    res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
                if expect_switch:
                    self.assertEqual(selects, ["acct-b"])
                    self.assertEqual((res["verdict"], res["account_key"]), ("allowed", "sub-b"))
                else:
                    self.assertEqual(selects, [])
                    self.assertEqual(res["verdict"], "blocked")

    def test_case18_peer_quota_matches_tagged_files_and_ignores_untagged(self):
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=0, account_email="acct-a@example.test", account_subject="sub-a",
        ))
        # Peer file WITHOUT account_subject / account_email / account_key must be ignored.
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=85,
        ))
        active = ["acct-a"]
        selects = []

        def fake_run(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload(active[0])}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            res_untagged = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            self.assertEqual(selects, [])
            self.assertEqual(res_untagged["verdict"], "blocked")

            # Add account_email only -> matched to acct-b, switches!
            _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                self.now, self.fut_iso, gemini_wk=85, account_email="acct-b@example.test",
            ))
            res_tagged = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b"])
        self.assertEqual((res_tagged["verdict"], res_tagged["account_key"]), ("allowed", "sub-b"))

    def test_case19_pre_switch_untagged_local_telemetry_never_used_for_new_account(self):
        # Last switch happened at now - 30; untagged local telemetry was written at now - 60 (exhausted 0% rem).
        # Active account is now B with no other reading -> pre-switch untagged telemetry must NOT block B.
        _write_json(self.state / "antigravity-switch-state.json", {
            "last_switch_at": self.now - 30, "last_switch_from": "sub-a", "last_switch_to": "sub-b",
            "broken_accounts": {}, "pending_switch": None, "rollback_failed": None,
        })
        _write_json(self.local_tele, _agy_doc(self.now - 60, self.fut_iso, gemini_wk=0))

        def fake_run(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({
                    "result": self._orca_payload("acct-b", rl_active=_orca_rl(status="not-read")),
                }))
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            # Also when Orca cannot be read at all:
            with mock.patch.object(ug.subprocess, "run", side_effect=OSError("orca down")):
                res_no_orca = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertTrue(res.get("blind"), res)
        self.assertEqual(res["verdict"], "allowed")
        self.assertTrue(res_no_orca.get("blind"), res_no_orca)
        self.assertEqual(res_no_orca["verdict"], "allowed")

    def test_case20_null_subject_uses_lowercase_email_key(self):
        accounts = [
            {"id": "acct-a", "email": "First.User@Example.Test", "subject": None},
            {"id": "acct-b", "email": "Second.User@Example.Test", "subject": None},
        ]
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=60, account_email="first.user@example.test", account_subject=None,
        ))

        def fake_run(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=40),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({
                    "result": self._orca_payload("acct-a", accounts=accounts, rl_active=rl),
                }))
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high", allow_switch=False)
        self.assertEqual(res["verdict"], "allowed")
        self.assertEqual(res["account_key"], "first.user@example.test")

    def test_case21_account_scoped_pauses_and_banners_plus_untagged_pause_blocks_all(self):
        # Tagged pause on sub-a does not block sub-b, while an untagged pause blocks sub-b too.
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_key": "sub-a", "until": self.fut_ts, "reason": "A paused"},
        ]})

        def fake_run_b(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-b")}))
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run_b):
            ug.record_quota_banner("Gemini Pro quota reached. Resets in 4h", now=self.now, account_key="sub-a")
            res_b = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high", allow_switch=False)
            self.assertEqual(res_b["verdict"], "allowed")
            self.assertEqual(res_b["account_key"], "sub-b")

            # Untagged pause blocks every account (including sub-b).
            _write_json(self.rt_pauses, {"pauses": [
                {"provider": "antigravity/gemini-pro", "until": self.fut_ts, "reason": "untagged pause"},
            ]})
            res_untagged = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res_untagged["verdict"], "blocked")
        self.assertTrue(res_untagged.get("paused"))

    def test_case22_saved_blocks_still_apply_when_orca_account_list_unreadable(self):
        def fake_orca_down(args, **kwargs):
            raise OSError("orca unreachable")

        # 1) Saved account-tagged runtime pause applies when Orca fails and telemetry has no identity.
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_key": "sub-a", "until": self.fut_ts, "reason": "paused A"},
        ]})
        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_orca_down):
            rc_p, res_p = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(rc_p, 3)
        self.assertTrue(res_p.get("paused"))
        self.rt_pauses.unlink()

        # 2) Saved account-tagged banner applies when Orca fails and telemetry has no identity.
        with self._env():
            ug.record_quota_banner("Gemini Pro quota reached. Resets in 4h", now=self.now, account_key="sub-a")
        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug, "antigravity_fetch", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_orca_down):
            rc_b, res_b = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(rc_b, 3)
        self.assertEqual(res_b["verdict"], "blocked")
        self.banner.unlink()

        # 3) Saved rollback_failed applies when Orca fails.
        _write_json(self.state / "antigravity-switch-state.json", {
            "last_switch_at": None, "last_switch_from": None, "last_switch_to": None,
            "broken_accounts": {}, "pending_switch": None,
            "rollback_failed": {
                "expected_account_id": "acct-a", "expected_account_key": "sub-a",
                "actual_account_id": "acct-b", "reason": "rollback failed", "recorded_at": self.now - 10,
            },
        })
        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_orca_down):
            rc_rb, res_rb = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high"])
        self.assertEqual(rc_rb, 3)
        self.assertTrue(res_rb.get("rollback_failed"))

    def test_case23_broken_account_persists_despite_peer_healthy_reading_until_ttl_expires(self):
        self._seed_exhausted_a_and_peer_b()
        active = ["acct-a"]
        b_signed_out = [True]
        t_box = [self.now]
        selects = []

        def fake_run(args, **kwargs):
            if "agy" in os.path.basename(str(args[0])):
                raise AssertionError(f"must not call agy: {args}")
            if args[:4] == ["orca", "account", "list", "--json"]:
                if active[0] == "acct-b":
                    rl = _orca_rl(
                        status="ok", updated_at=_iso(t_box[0]),
                        buckets=_orca_buckets(_iso(t_box[0] + 3 * 86400), gemini_pro_used=20),
                        reading_account_id="acct-b",
                    )
                    return mock.Mock(returncode=0, stdout=json.dumps({
                        "result": self._orca_payload("acct-b", signed_out=b_signed_out[0], rl_active=rl),
                    }))
                rl = _orca_rl(
                    status="ok", updated_at=_iso(t_box[0]),
                    buckets=_orca_buckets(_iso(t_box[0] + 3 * 86400), gemini_pro_used=100),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a", rl_active=rl)}))
            if args[:5] == ["orca", "account", "select", "--agent", "antigravity"]:
                selects.append(args[-1])
                active[0] = args[-1]
                return mock.Mock(returncode=0, stdout="", stderr="")
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "sleep", return_value=None), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stderr(io.StringIO()):
            # Switch to B fails (signed out) -> confirmed rollback to A -> B marked broken.
            res1 = ug.run("antigravity", None, 90.0, now=t_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b", "acct-a"])
            self.assertEqual(res1["verdict"], "blocked")

            # Another host writes a brand-new healthy reading for B 60s later -> does NOT clear mark on this host!
            t_box[0] = self.now + 60
            _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                t_box[0], _iso(t_box[0] + 3 * 86400), gemini_wk=95,
                account_email="acct-b@example.test", account_subject="sub-b",
            ))
            res2 = ug.run("antigravity", None, 90.0, now=t_box[0], model="gemini-4-neon-high")
            self.assertEqual(selects, ["acct-b", "acct-a"])
            self.assertEqual(res2["verdict"], "blocked")

            # After TTL expires (> 3600s) and B is signed in again -> B CAN be picked again.
            t_box[0] = self.now + ug.AGY_AUTH_BROKEN_TTL_SEC + 10
            b_signed_out[0] = False
            _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
                t_box[0], _iso(t_box[0] + 3 * 86400), gemini_wk=80,
                account_email="acct-b@example.test", account_subject="sub-b",
            ))
            res3 = ug.run("antigravity", None, 90.0, now=t_box[0], model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b", "acct-a", "acct-b"])
        self.assertEqual((res3["verdict"], res3["account_key"]), ("allowed", "sub-b"))

    def test_case24_check_json_combined_headroom_and_blocked_never_reports_room(self):
        # 1) Allowed: A has 40pt room (50% rem), B has 70pt room (80% rem) -> check --json shows combined 110pt.
        _write_json(self.local_tele, _agy_doc(
            self.now, self.fut_iso, gemini_wk=50, account_email="acct-a@example.test", account_subject="sub-a",
        ))
        _write_json(self.state / "hosts" / "hostb" / "antigravity-quota.json", _agy_doc(
            self.now, self.fut_iso, gemini_wk=80, account_email="acct-b@example.test", account_subject="sub-b",
        ))
        a_used = [50]

        def fake_run(args, **kwargs):
            if args[:4] == ["orca", "account", "list", "--json"]:
                rl = _orca_rl(
                    status="ok", updated_at=_iso(self.now),
                    buckets=_orca_buckets(self.fut_iso, gemini_pro_used=a_used[0]),
                    reading_account_id="acct-a",
                )
                return mock.Mock(returncode=0, stdout=json.dumps({"result": self._orca_payload("acct-a", rl_active=rl)}))
            raise AssertionError(f"unexpected call: {args}")

        with self._env(), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.time, "time", return_value=self.now), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            rc_ok, res_ok = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--no-switch", "--json"])
            self.assertEqual(rc_ok, 0)
            self.assertEqual(res_ok["verdict"], "allowed")
            self.assertEqual(res_ok["accounts"], 2)
            self.assertEqual(res_ok["active_headroom"], 40.0)
            self.assertEqual(res_ok["headroom"], 110.0)

            # 2) Blocked (A exhausted, --no-switch so cannot switch to B): headroom MUST be 0.0, never 70.0!
            a_used[0] = 100
            _write_json(self.local_tele, _agy_doc(
                self.now, self.fut_iso, gemini_wk=0, account_email="acct-a@example.test", account_subject="sub-a",
            ))
            rc_blk, res_blk = self._cli(["check", "--provider", "antigravity", "--model", "gemini-4-neon-high", "--no-switch", "--json"])
        self.assertEqual(rc_blk, 3)
        self.assertEqual(res_blk["verdict"], "blocked")
        self.assertEqual(res_blk["headroom"], 0.0)
        self.assertEqual(res_blk["active_headroom"], 0.0)
        self.assertEqual(res_blk["pace"], 0.0)
        self.assertFalse(res_blk["all_accounts_exhausted"])


if __name__ == "__main__":
    unittest.main()
