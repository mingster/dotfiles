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


def _agy_doc(ts, reset_iso, signed_in=True, claude_wk=None, claude_5h=None, gemini_wk=None, gemini_5h=None):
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
    return {
        "schema": 1,
        "generated_at": _iso(ts),
        "generated_at_epoch": int(ts),
        "agy": {"signed_in": signed_in, "pools": pools},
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
            "FLEET_PULL_CONFIG": str(self.fleet_pull),
            "USAGE_GATE_RUNTIME_PAUSES": str(runtime_pauses or (self.tmp / "no-runtime-pauses.json")),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
        }
        with mock.patch.dict(os.environ, env), \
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

    def test_probes_without_switching_and_prefers_idle_host_when_all_exhausted(self):
        # Verify worker-placement sets USAGE_GATE_NO_SWITCH=1 when probing Antigravity hosts.
        seen_no_switch = []
        probe_stub = self.tmp / "probe-gate.py"
        probe_log = self.tmp / "probe.log"
        probe_stub.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            f"with open({str(probe_log)!r}, 'a', encoding='utf-8') as f:\n"
            "    f.write(os.environ.get('USAGE_GATE_NO_SWITCH', '') + '\\n')\n"
            "print(json.dumps({'verdict': 'blocked', 'headroom': 0.0}))\n"
            "raise SystemExit(3)\n",
            encoding="utf-8",
        )
        probe_stub.chmod(0o755)
        # hosta is lowest load (0.2) but has 1 pending worker; hostc (0.5) and hostb (2.5) are idle (0 workers).
        recent_file = self.tmp / "recent-busy.json"
        _write_json(recent_file, {"starts": [{"host": "hosta", "at": self.now, "id": "claim-1"}]})
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.ug_cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.tmp / "no-banner.json"),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime.json"),
            "USAGE_GATE_FLEET_PAUSES": str(self.tmp / "no-fleet-pauses.json"),
            "USAGE_GATE_CLI": str(probe_stub),
            "AGY_UNAVAILABLE_STATE": str(self.agy_unavail),
            "WORKER_PLACEMENT_COUNT_WORKERS": "0",
            "WORKER_PLACEMENT_RECENT_FILE": str(recent_file),
        }
        with mock.patch.dict(os.environ, env), contextlib.redirect_stderr(io.StringIO()):
            res = wp.pick_host(self.cfg, None, agent="antigravity", model="gemini-4-neon-high", record=True)
        self.assertTrue(res["ok"], res)
        # Skips busy hosta (1 worker) and picks idle hostc (0 workers, lowest load among idle hosts) for safe switching.
        self.assertEqual(res["host"], "hostc")
        seen_no_switch = probe_log.read_text(encoding="utf-8").splitlines()
        self.assertTrue(seen_no_switch and all(v == "1" for v in seen_no_switch), seen_no_switch)


class MultiAccountAgyAutoSwitchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ug-multi-agy-"))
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
        self.now = 1_800_000_000.0
        self.fut_ts = self.now + 3 * 86400
        self.fut_iso = _iso(self.fut_ts)

        self._orig_state = ug.STATE
        self._orig_cfg = ug.CONFIG
        self._orig_tele = ug.HOST_TELEMETRY_FILE
        self._orig_banner = ug.BANNER_FILE
        self._orig_orca = ug.ORCA
        ug.STATE = str(self.state)
        ug.CONFIG = str(self.cfg)
        ug.HOST_TELEMETRY_FILE = str(self.local_tele)
        ug.BANNER_FILE = str(self.banner)
        ug.ORCA = "orca"
        self.addCleanup(self._restore)

    def _restore(self):
        ug.STATE = self._orig_state
        ug.CONFIG = self._orig_cfg
        ug.HOST_TELEMETRY_FILE = self._orig_tele
        ug.BANNER_FILE = self._orig_banner
        ug.ORCA = self._orig_orca

    def _env(self, extra=None):
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.rt_pauses),
            "USAGE_GATE_FLEET_PAUSES": str(self.fleet_pauses),
            "USAGE_GATE_NO_SWITCH": "",
            "USAGE_GATE_AGY_SWITCH_COOLDOWN": "300",
        }
        if extra:
            env.update(extra)
        return env

    def _agy_doc_with_id(self, ts, reset_iso, signed_in=True, gemini_wk=None, claude_wk=None,
                         email=None, subject=None):
        doc = _agy_doc(ts, reset_iso, signed_in=signed_in, claude_wk=claude_wk, gemini_wk=gemini_wk)
        if email is not None:
            doc["agy"]["account_email"] = email.lower()
        doc["agy"]["account_subject"] = subject
        doc["agy"]["account_key"] = subject or (email.lower() if email else None)
        return doc

    def _orca_agy_receipt(self, active_id="acct-a", accounts=None, inactive_reads=None, agy_accounts_rl=None):
        if accounts is None:
            accounts = [
                {"id": "acct-a", "email": "alpha@example.test", "subject": "sub-alpha"},
                {"id": "acct-b", "email": "beta@example.test", "subject": "sub-beta"},
            ]
        if inactive_reads is None:
            inactive_reads = [
                {"accountId": a["id"], "status": "not-read"}
                for a in accounts if a["id"] != active_id
            ]
        return {
            "antigravity": {
                "accounts": accounts,
                "activeAccountId": active_id,
                "selectedAccountId": active_id,
            },
            "rateLimits": {
                "antigravity": {"status": "ok", "buckets": [], "updatedAt": int(self.now * 1000)},
                "antigravityAccounts": list(agy_accounts_rl or []),
                "inactiveAntigravityReads": list(inactive_reads),
            },
        }

    def test_auto_switch_from_exhausted_a_to_healthy_b_via_peer_quota(self):
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0, claude_wk=50,
                                  email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 30, self.fut_iso, gemini_wk=70, claude_wk=80,
                                  email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selected = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selected.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        verified_pools = {
            "gemini-pro": {"pct": 30.0, "resets_at": self.fut_ts, "observed_at": self.now, "source": "host-telemetry"},
            "claude": {"pct": 20.0, "resets_at": self.fut_ts, "observed_at": self.now, "source": "host-telemetry"},
        }
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=verified_pools) as mock_ref, \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selected, [["orca", "account", "select", "--agent", "antigravity", "--account", "acct-b"]])
        mock_ref.assert_called_once()
        self.assertEqual(res["verdict"], "allowed")
        self.assertTrue(res.get("switched_account"))
        self.assertEqual(res["account_key"], "sub-beta")
        self.assertEqual(res["accounts"], 2)
        self.assertEqual(res["headroom"], 60.0)
        self.assertTrue((self.state / "antigravity-accounts.last-good.json").is_file())
        self.assertTrue((self.state / "antigravity-switch-state.json").is_file())

    def test_combined_multi_account_headroom_reporting(self):
        # Account A has 50% remaining (40% headroom at ceiling 90); Account B has 80% remaining (70% headroom).
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=50, claude_wk=60,
                                  email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 30, self.fut_iso, gemini_wk=80, claude_wk=90,
                                  email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", return_value=receipt), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res["verdict"], "allowed")
        self.assertEqual(res["accounts"], 2)
        self.assertEqual(res["active_headroom"], 40.0)
        self.assertEqual(res["headroom"], 110.0)
        self.assertEqual(res["unread"], [])
        self.assertFalse(res.get("all_accounts_exhausted"))
        rendered = ug.table([{**res, "provider": "antigravity/gemini-pro"}])
        self.assertIn("antigravity/gemini-pro combined headroom: 110 points across 2 accounts", rendered)

    def test_account_scoped_pause_and_banner_only_block_account_a(self):
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_key": "sub-alpha",
             "until": self.now + 7200, "reason": "alpha paused"},
        ]})
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=75, email="beta@example.test", subject="sub-beta"),
        )
        receipt_b = self._orca_agy_receipt(active_id="acct-b")
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_b), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            self.assertIsNotNone(ug.active_pause("antigravity", "gemini-4-neon-high", self.now, account_key="sub-alpha"))
            self.assertIsNone(ug.active_pause("antigravity", "gemini-4-neon-high", self.now, account_key="sub-beta"))
            res_b = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res_b["verdict"], "allowed")
        self.assertEqual(res_b["account_key"], "sub-beta")

        # When Account A is active and paused (with no other healthy account), A stays blocked.
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=80, email="alpha@example.test", subject="sub-alpha"),
        )
        receipt_a = self._orca_agy_receipt(active_id="acct-a")
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", return_value=receipt_a), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            res_a = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res_a["verdict"], "blocked")
        self.assertTrue(res_a.get("paused"))
        self.assertEqual(res_a.get("account_key"), "sub-alpha")

        # Account-scoped banner blocks only Account A, never Account B.
        self.rt_pauses.unlink()
        ug.record_quota_banner("Gemini Pro quota reached. Resets in 5h", now=self.now,
                               path=str(self.banner), account_key="sub-alpha")
        self.assertIn("gemini-pro", ug.read_banners(self.now, path=str(self.banner), account_key="sub-alpha"))
        self.assertEqual(ug.read_banners(self.now, path=str(self.banner), account_key="sub-beta"), {})

    def test_expired_target_triggers_rollback_and_marks_auth_broken(self):
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 30, self.fut_iso, gemini_wk=80, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selects = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selects.append(args[-1])
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            # Subsequent check must not re-attempt the quarantined auth_broken account.
            selects_after_first = list(selects)
            res2 = ug.run("antigravity", None, 90.0, now=self.now + 30, model="gemini-4-neon-high")
        self.assertEqual(selects_after_first, ["acct-b", "acct-a"])
        self.assertEqual(selects, ["acct-b", "acct-a"])
        self.assertEqual(res["verdict"], "blocked")
        self.assertEqual(res2["verdict"], "blocked")
        sw_state = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
        self.assertIn("sub-beta", sw_state["auth_broken"])
        last_good = json.loads((self.state / "antigravity-accounts.last-good.json").read_text(encoding="utf-8"))
        self.assertNotIn("sub-beta", last_good)

    def test_not_read_inactive_account_is_never_treated_as_zero_used(self):
        # Active Account A has 5% headroom (low headroom < 10%); inactive Account B is not-read.
        # Even if Orca antigravityAccounts holds stale buckets with 0% used, not-read MUST NOT be trusted or treated as 0% used.
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=15, email="alpha@example.test", subject="sub-alpha"),
        )
        receipt = self._orca_agy_receipt(
            active_id="acct-a",
            agy_accounts_rl=[{
                "accountId": "acct-b",
                "active": False,
                "rateLimits": {
                    "status": "ok",
                    "updatedAt": int(self.now * 1000),
                    "buckets": [{"id": "gemini-weekly", "group": "Gemini Models",
                                 "usedPercent": 0, "windowMinutes": 10080, "resetsAt": int(self.fut_ts * 1000)}],
                },
            }],
        )
        selects = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selects.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            accts = ug.orca_antigravity_accounts(now=self.now)
            self.assertEqual(accts["unread"], ["acct-b"])
            self.assertEqual(accts["others"][0]["pools"], {})
            comb = ug.antigravity_combined("gemini-pro", 90.0, 0.0, self.now, accounts=accts)
            self.assertEqual(comb["accounts"], 1)
            self.assertEqual(comb["headroom"], 5.0)
            self.assertEqual(comb["unread"], ["acct-b"])
            switched = ug.maybe_switch_antigravity_account("gemini-pro", ceiling=90.0, now=self.now, accounts=accts)
        self.assertIsNone(switched)
        self.assertEqual(selects, [])

    def test_hysteresis_within_5_pct_and_cooldown_prevent_thrash(self):
        # Account A: 15% remaining -> 5% headroom (< 10% low floor).
        # Account B: 20% remaining -> 10% headroom (only +5pp advantage, below 10pp hysteresis).
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=15, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=20, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selects = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selects.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            switched = ug.maybe_switch_antigravity_account("gemini-pro", ceiling=90.0, now=self.now)
        self.assertIsNone(switched)
        self.assertEqual(selects, [])

        # Even with a 35pp advantage, a recent switch within the cooldown window must not thrash.
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=50, email="beta@example.test", subject="sub-beta"),
        )
        _write_json(self.state / "antigravity-switch-state.json", {"last_switch_at": self.now - 60, "auth_broken": {}})
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            switched_cd = ug.maybe_switch_antigravity_account("gemini-pro", ceiling=90.0, now=self.now)
        self.assertIsNone(switched_cd)
        self.assertEqual(selects, [])

    def test_live_antigravity_worker_blocks_mid_turn_switch(self):
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=80, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selects = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selects.append(args)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "antigravity", "state": "running"}]), \
                contextlib.redirect_stderr(io.StringIO()):
            switched = ug.maybe_switch_antigravity_account("gemini-pro", ceiling=90.0, now=self.now)
        self.assertIsNone(switched)
        self.assertEqual(selects, [])

    def test_null_subject_falls_back_to_normalized_lowercase_email(self):
        accounts = [
            {"id": "acct-a", "email": "Alpha@Example.TEST", "subject": "sub-alpha"},
            {"id": "acct-b", "email": "Second.User@Example.TEST", "subject": None},
        ]
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0,
                                  email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=75,
                                  email="second.user@example.test", subject=None),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a", accounts=accounts)
        selected = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selected.append(args[-1])
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        verified_pools = {
            "gemini-pro": {"pct": 25.0, "resets_at": self.fut_ts, "observed_at": self.now, "source": "host-telemetry"},
        }
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=verified_pools), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            accts = ug.orca_antigravity_accounts(now=self.now)
            self.assertEqual(accts["others"][0]["account_key"], "second.user@example.test")
            self.assertIsNone(accts["others"][0]["subject"])
            self.assertIn("gemini-pro", accts["others"][0]["pools"])
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selected, ["acct-b"])
        self.assertEqual(res["verdict"], "allowed")
        self.assertEqual(res["account_key"], "second.user@example.test")

    def test_account_scoped_pause_and_banner_trigger_auto_switch_to_healthy_b(self):
        # Account A has an account-scoped pause, Account B has healthy peer quota -> switches off A to B.
        _write_json(self.rt_pauses, {"pauses": [
            {"provider": "antigravity/gemini-pro", "account_key": "sub-alpha",
             "until": self.now + 7200, "reason": "alpha paused"},
        ]})
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=80, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=70, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selected = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selected.append(args[-1])
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        verified_pools = {
            "gemini-pro": {"pct": 30.0, "resets_at": self.fut_ts, "observed_at": self.now, "source": "host-telemetry"},
        }
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=verified_pools), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            res_pause = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selected, ["acct-b"])
        self.assertEqual(res_pause["verdict"], "allowed")
        self.assertEqual(res_pause["account_key"], "sub-beta")

        # Account-scoped banner on A also triggers switch to healthy B (resetting switch state first).
        self.rt_pauses.unlink()
        (self.state / "antigravity-switch-state.json").unlink()
        selected.clear()
        ug.record_quota_banner("Gemini Pro quota reached. Resets in 5h", now=self.now,
                               path=str(self.banner), account_key="sub-alpha")
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=verified_pools), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            res_banner = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selected, ["acct-b"])
        self.assertEqual(res_banner["verdict"], "allowed")
        self.assertEqual(res_banner["account_key"], "sub-beta")

    def test_low_headroom_switches_when_other_account_has_10pp_advantage(self):
        # Account A: 15% remaining -> 5% headroom (< 10% floor).
        # Account B: 50% remaining -> 40% headroom (+35pp >= 10pp hysteresis).
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=15, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=50, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selected = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selected.append(args[-1])
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        verified_pools = {
            "gemini-pro": {"pct": 50.0, "resets_at": self.fut_ts, "observed_at": self.now, "source": "host-telemetry"},
        }
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=verified_pools), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selected, ["acct-b"])
        self.assertEqual(res["verdict"], "allowed")
        self.assertTrue(res.get("switched_account"))
        self.assertEqual(res["account_key"], "sub-beta")

    def test_refresh_after_switch_preserves_prior_telemetry_on_auth_failure(self):
        # Seed local telemetry with Account A's valid reading.
        prior_doc = self._agy_doc_with_id(
            time.time(), _iso(time.time() + 3 * 86400),
            gemini_wk=10, email="alpha@example.test", subject="sub-alpha",
        )
        _write_json(self.local_tele, prior_doc)
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir(parents=True, exist_ok=True)
        fake_agy = fake_bin / "agy"
        fake_agy.write_text("#!/usr/bin/env bash\necho 'Not signed in'\nexit 1\n", encoding="utf-8")
        fake_agy.chmod(0o755)
        fake_orca = fake_bin / "orca"
        fake_orca.write_text(
            "#!/usr/bin/env bash\n"
            "if [ \"$1\" = \"--version\" ]; then echo 1.4.323; exit 0; fi\n"
            "echo '{\"ok\":true,\"result\":{\"antigravity\":{\"accounts\":[{\"id\":\"acct-b\",\"email\":\"beta@example.test\",\"subject\":\"sub-beta\"}],\"activeAccountId\":\"acct-b\"}}}'\n",
            encoding="utf-8",
        )
        fake_orca.chmod(0o755)
        env = self._env({
            "HOST_TELEMETRY_AGY": str(fake_agy),
            "HOST_TELEMETRY_ORCA": str(fake_orca),
            "HOST_TELEMETRY_CLAUDE": str(fake_bin / "no-claude"),
        })
        with mock.patch.dict(os.environ, env):
            refreshed = ug._refresh_antigravity_after_switch(
                {"id": "acct-b", "email": "beta@example.test", "subject": "sub-beta", "account_key": "sub-beta"},
            )
        self.assertIsNone(refreshed)
        # Prior Account A telemetry must remain intact on disk (never overwritten with signed_in=false).
        still_on_disk = json.loads(self.local_tele.read_text(encoding="utf-8"))
        self.assertEqual(still_on_disk["agy"]["account_key"], "sub-alpha")
        self.assertTrue(still_on_disk["agy"]["signed_in"])

        # Strict post-switch check: telemetry missing target_pool or missing account identity must fail verification.
        fake_agy.write_text(
            "#!/usr/bin/env bash\n"
            "if [ \"$*\" = \"login --status\" ]; then echo 'Signed in as beta@example.test (Google OAuth).'; exit 0; fi\n"
            f"printf 'Claude and GPT models\\tWeekly Limit Remaining\\t80%%\\t{_iso(time.time() + 3 * 86400)}\\n'\n",
            encoding="utf-8",
        )
        fake_agy.chmod(0o755)
        with mock.patch.dict(os.environ, env):
            missing_pool = ug._refresh_antigravity_after_switch(
                {"id": "acct-b", "email": "beta@example.test", "subject": "sub-beta", "account_key": "sub-beta"},
                target_pool="gemini-pro",
            )
        self.assertIsNone(missing_pool)

        fake_orca.write_text("#!/usr/bin/env bash\necho 1.4.323\n", encoding="utf-8")
        fake_orca.chmod(0o755)
        with mock.patch.dict(os.environ, env):
            missing_id = ug._refresh_antigravity_after_switch(
                {"id": "acct-b", "email": "beta@example.test", "subject": "sub-beta", "account_key": "sub-beta"},
                target_pool="claude",
            )
        self.assertIsNone(missing_id)

    def test_failed_rollback_fails_closed_and_never_lies_in_stderr(self):
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=80, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                # Initial select of acct-b succeeds; rollback select of acct-a FAILS.
                return mock.Mock(returncode=0 if args[-1] == "acct-b" else 1, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        stderr_buf = io.StringIO()
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "_refresh_antigravity_after_switch", return_value=None), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(stderr_buf):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
            # Subsequent check must stay blocked (fail closed) even if telemetry looks healthy from before.
            res_next = ug.run("antigravity", None, 90.0, now=self.now + 30, model="gemini-4-neon-high")
        self.assertEqual(res["verdict"], "blocked")
        self.assertTrue(res.get("rollback_failed"))
        self.assertEqual(res_next["verdict"], "blocked")
        self.assertTrue(res_next.get("rollback_failed"))
        self.assertNotIn("rolled back to", stderr_buf.getvalue())
        self.assertIn("rollback to acct-a failed", stderr_buf.getvalue())

        # Fresh healthy telemetry generated AFTER rollback_failed recovers the host cleanly.
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now + 60, self.fut_iso, gemini_wk=75, email="alpha@example.test", subject="sub-alpha"),
        )
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            res_recovered = ug.run("antigravity", None, 90.0, now=self.now + 90, model="gemini-4-neon-high")
        self.assertEqual(res_recovered["verdict"], "allowed")
        self.assertNotIn("rollback_failed", res_recovered)

    def test_first_select_timeout_triggers_rollback_and_quarantine(self):
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=80, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        selects = []

        def fake_run(args, **kwargs):
            if args[1:3] == ["account", "list"]:
                return mock.Mock(returncode=0, stdout=json.dumps({"result": receipt}))
            if args[1:3] == ["account", "select"]:
                selects.append(args[-1])
                if args[-1] == "acct-b":
                    raise subprocess.TimeoutExpired(args, 10)
                return mock.Mock(returncode=0, stdout="")
            raise AssertionError(f"unexpected call: {args}")

        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(selects, ["acct-b", "acct-a"])
        self.assertEqual(res["verdict"], "blocked")
        sw_state = json.loads((self.state / "antigravity-switch-state.json").read_text(encoding="utf-8"))
        self.assertIn("sub-beta", sw_state["auth_broken"])

    def test_saved_account_banner_not_dropped_when_orca_unavailable(self):
        ug.record_quota_banner("Gemini Pro quota reached. Resets in 5h", now=self.now,
                               path=str(self.banner), account_key="sub-alpha")
        # Case 1: Orca fails, local telemetry identifies sub-alpha -> stays blocked.
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=80, email="alpha@example.test", subject="sub-alpha"),
        )
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", side_effect=RuntimeError("orca down")), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            res_a = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res_a["verdict"], "blocked")
        self.assertEqual(res_a["source"], "banner")

        # Case 2: Orca fails AND local telemetry has no account identity -> fail closed (banner enforced).
        _write_json(self.local_tele, _agy_doc(self.now, self.fut_iso, gemini_wk=80))
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", side_effect=RuntimeError("orca down")), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            res_unknown = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res_unknown["verdict"], "blocked")
        self.assertEqual(res_unknown["source"], "banner")

        # Case 3: Orca fails, local telemetry identifies sub-beta -> sub-beta stays allowed.
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=80, email="beta@example.test", subject="sub-beta"),
        )
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", side_effect=RuntimeError("orca down")), \
                mock.patch.object(ug, "live_workers", return_value=[]):
            res_b = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res_b["verdict"], "allowed")

    def test_blocked_verdict_does_not_overwrite_headroom_with_positive_combined_total(self):
        # Active Account A is exhausted (0% headroom) while live worker prevents switching; peer B has 70% headroom.
        _write_json(
            self.local_tele,
            self._agy_doc_with_id(self.now, self.fut_iso, gemini_wk=0, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "peer1" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=80, email="beta@example.test", subject="sub-beta"),
        )
        receipt = self._orca_agy_receipt(active_id="acct-a")
        with mock.patch.dict(os.environ, self._env()), \
                mock.patch.object(ug, "_orca_list", return_value=receipt), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "antigravity", "state": "running"}]), \
                contextlib.redirect_stderr(io.StringIO()):
            res = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high")
        self.assertEqual(res["verdict"], "blocked")
        self.assertEqual(res["headroom"], 0.0)
        self.assertEqual(res["combined_headroom"], 69.0)

    def test_idle_remote_host_switches_over_ssh_and_updates_quota_cache(self):
        # Remote hostb is exhausted on sub-alpha; peer hosta has healthy sub-beta.
        _write_json(
            self.state / "hosts" / "hostb" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=0, email="alpha@example.test", subject="sub-alpha"),
        )
        _write_json(
            self.state / "hosts" / "hosta" / "antigravity-quota.json",
            self._agy_doc_with_id(self.now - 20, self.fut_iso, gemini_wk=75, email="beta@example.test", subject="sub-beta"),
        )
        ssh_calls = []

        def fake_run(args, **kwargs):
            ssh_calls.append((args, kwargs.get("input")))
            return mock.Mock(
                returncode=0,
                stdout=json.dumps({
                    "provider": "antigravity",
                    "verdict": "allowed",
                    "weekly_used": 25.0,
                    "ceiling": 90.0,
                    "headroom": 65.0,
                    "resets_at": self.fut_ts,
                    "resets_at_iso": self.fut_iso,
                    "account_key": "sub-beta",
                    "switched_account": True,
                    "source": "host-telemetry.json agy usage",
                }),
            )

        # 1. Busy remote host must NOT trigger SSH switch.
        with mock.patch.dict(os.environ, self._env({"USAGE_GATE_SSH": "ssh"})), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[{"agent": "antigravity", "state": "running"}]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            res_busy = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high", host="hostb")
        self.assertEqual(res_busy["verdict"], "blocked")
        self.assertEqual(ssh_calls, [])

        # 2. USAGE_GATE_NO_SWITCH=1 (placement probe) must NOT trigger SSH switch.
        with mock.patch.dict(os.environ, self._env({"USAGE_GATE_SSH": "ssh", "USAGE_GATE_NO_SWITCH": "1"})), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            res_probe = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high", host="hostb")
        self.assertEqual(res_probe["verdict"], "blocked")
        self.assertEqual(ssh_calls, [])

        # 3. Idle remote host switches via SSH with peer quota JSON on stdin and refreshes hostb cache.
        with mock.patch.dict(os.environ, self._env({"USAGE_GATE_SSH": "ssh"})), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "live_workers", return_value=[]), \
                mock.patch.object(ug.subprocess, "run", side_effect=fake_run):
            res_ok = ug.run("antigravity", None, 90.0, now=self.now, model="gemini-4-neon-high", host="hostb")
        self.assertEqual(len(ssh_calls), 1)
        sent_peers = json.loads(ssh_calls[0][1])["peers"]
        self.assertTrue(any(p.get("account_key") == "sub-beta" for p in sent_peers), sent_peers)
        self.assertEqual(res_ok["verdict"], "allowed")
        self.assertEqual(res_ok["host"], "hostb")
        self.assertEqual(res_ok["account_key"], "sub-beta")
        self.assertTrue(res_ok.get("switched_account"))
        cached_b = json.loads((self.state / "hosts" / "hostb" / "antigravity-quota.json").read_text(encoding="utf-8"))
        self.assertEqual(cached_b["agy"]["account_key"], "sub-beta")
        self.assertEqual(cached_b["agy"]["pools"]["gemini-pro"]["weekly_remaining_pct"], 75.0)

        # 4. Remote side ingests coordinator stdin peer JSON via USAGE_GATE_AGY_PEER_STDIN=1.
        orig_cache = ug._AGY_PEER_STDIN_CACHE
        ug._AGY_PEER_STDIN_CACHE = ug._UNSET
        try:
            with mock.patch.dict(os.environ, self._env({"USAGE_GATE_AGY_PEER_STDIN": "1"})), \
                    mock.patch.object(ug.sys, "stdin", io.StringIO(ssh_calls[0][1])):
                docs = ug._read_peer_agy_stdin(self.now)
        finally:
            ug._AGY_PEER_STDIN_CACHE = orig_cache
        self.assertTrue(any(d["account_key"] == "sub-beta" and "gemini-pro" in d["pools"] for d in docs), docs)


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


if __name__ == "__main__":
    unittest.main()
