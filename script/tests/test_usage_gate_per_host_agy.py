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

    def _cli(self, argv):
        env = {
            "USAGE_GATE_STATE": str(self.state),
            "USAGE_GATE_CONFIG": str(self.cfg),
            "HOST_TELEMETRY_FILE": str(self.local_tele),
            "USAGE_GATE_BANNER_FILE": str(self.banner),
            "USAGE_GATE_PRESETS": str(self.presets),
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_SSH": "",
            "FLEET_PULL_CONFIG": str(self.fleet_pull),
            "USAGE_GATE_RUNTIME_PAUSES": str(self.tmp / "no-runtime-pauses.json"),
        }
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(ug, "this_host", return_value="coord"), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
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


if __name__ == "__main__":
    unittest.main()
