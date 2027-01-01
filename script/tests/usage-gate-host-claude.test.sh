#!/usr/bin/env bash
# usage-gate.py check/pick --host <remote> evaluates <remote>'s own Claude reading (#2642).
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
python3 - "$root" <<'PY'
import contextlib, importlib.util, io, json, os, shutil, stat, sys, tempfile, time
from unittest import mock

root = sys.argv[1]
spec = importlib.util.spec_from_file_location("ug", os.path.join(root, "script", "usage-gate.py"))
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)

tmp = tempfile.mkdtemp(prefix="ug-host-claude-")
try:
    with open(os.path.join(root, "script", "usage-gate.config.json")) as f:
        cfg = {k: v for k, v in json.load(f).items() if k != "pauses"}
    cfg_path = os.path.join(tmp, "usage-gate.config.json")
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)
    ug.CONFIG = cfg_path
    presets = os.path.join(root, ".orca", "presets.json")
    now = time.time()
    fut = now + 3 * 86400

    def write_reading(path, pct, observed_at=None, resets_at=None):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            json.dump({
                "_written_at": int(now if observed_at is None else observed_at),
                "seven_day": {"used_percentage": pct, "resets_at": fut if resets_at is None else resets_at},
            }, f)

    def make_ssh_stub(name, exit_code, payload=None, log_path=None):
        path = os.path.join(tmp, name)
        body = json.dumps(payload) if payload is not None else ""
        with open(path, "w") as f:
            f.write("#!/usr/bin/env bash\n")
            if log_path:
                f.write(f'printf "%s\\n" "$*" >> "{log_path}"\n')
            if body:
                f.write(f"printf '%s\\n' '{body}'\n")
            f.write(f"exit {exit_code}\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
        return path

    def run_cli(state_dir, argv, ssh_bin="", live_map=None, local_claude_pct=100.0, agy_claude_pct=None,
                agy_gemini_pct=None):
        live_map = live_map or {}
        fleet_cfg = os.path.join(tmp, "fleet-pull.json")
        if not os.path.exists(fleet_cfg):
            with open(fleet_cfg, "w") as f:
                json.dump({"grok_hosts": []}, f)
        env = {
            "USAGE_GATE_CONFIG": cfg_path,
            "USAGE_GATE_STATE": state_dir,
            "USAGE_GATE_PRESETS": presets,
            "USAGE_GATE_PROJECT_PRESETS": "",
            "USAGE_GATE_SSH": ssh_bin,
            "FLEET_PULL_CONFIG": fleet_cfg,
            "USAGE_GATE_GROK_FILE": os.path.join(state_dir, "grok-exhausted.json"),
            "USAGE_GATE_FLEET_PAUSES": os.path.join(tmp, "no-fleet-pauses.json"),
            "USAGE_GATE_RUNTIME_PAUSES": os.path.join(tmp, "no-runtime-pauses.json"),
        }
        ug.STATE = state_dir
        ug.SSH = ssh_bin
        ug.GROK_BLOCK_FILE = env["USAGE_GATE_GROK_FILE"]
        agy = None if agy_claude_pct is None else {
            "claude": {"pct": agy_claude_pct, "resets_at": fut, "observed_at": now}}
        if agy_gemini_pct is not None:
            agy = {**(agy or {}), "gemini-pro": {"pct": agy_gemini_pct, "resets_at": fut, "observed_at": now}}
        with mock.patch.dict(os.environ, env), \
                mock.patch.dict(ug.READERS, {"antigravity": lambda: agy}), \
                mock.patch.object(ug, "ORCA", "false"), \
                mock.patch.object(ug, "this_host", return_value="bluedevil"), \
                mock.patch.object(ug, "orca_claude_accounts", return_value=None), \
                mock.patch.object(ug, "claude_switch", return_value=None), \
                mock.patch.object(ug, "claude_combined", return_value=None), \
                mock.patch.object(ug, "claude_refresh", return_value=None), \
                mock.patch.object(ug, "antigravity_models", return_value=None), \
                mock.patch.object(ug, "live_workers",
                                  side_effect=lambda p, host=None: live_map.get((p, host), [])), \
                contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            write_reading(os.path.join(state_dir, "claude-rate-limits.json"), local_claude_pct)
            rc = ug.main(argv)
        return rc, json.loads(out.getvalue())

    # 1. Multi-account remote allow via per-host reading while coordinator Claude is 100% exhausted.
    st1 = os.path.join(tmp, "st1")
    write_reading(os.path.join(st1, "hosts", "niteking", "claude-rate-limits.json"), 27.0)
    rc, res = run_cli(st1, ["check", "--provider", "claude", "--host", "niteking"], local_claude_pct=100.0)
    assert rc == 0 and res["verdict"] == "allowed", (rc, res)
    assert res["weekly_used"] == 27.0 and res["headroom"] == 72.0 and res["host"] == "niteking", res

    # Local coordinator check still blocks at 100%.
    rc_local, res_local = run_cli(st1, ["check", "--provider", "claude"], local_claude_pct=100.0)
    assert rc_local == 3 and res_local["verdict"] == "blocked", (rc_local, res_local)

    # pick --host niteking selects Claude even though coordinator is 100% exhausted.
    rc_pick, res_pick = run_cli(
        st1,
        ["pick", "--role", "qa-sdet", "--host", "niteking", "--avoid-family", "gemini", "--json"],
        local_claude_pct=100.0,
    )
    assert rc_pick == 0 and res_pick["queue"] is False, (rc_pick, res_pick)
    assert res_pick["selected"]["provider"] == "claude", res_pick["selected"]

    # 2. Multi-account remote allow via SSH refresh + local per-host cache.
    st2 = os.path.join(tmp, "st2")
    ssh_log = os.path.join(tmp, "ssh-allow.log")
    ssh_ok = make_ssh_stub("ssh-ok.sh", 0, {
        "provider": "claude",
        "verdict": "allowed",
        "weekly_used": 27.0,
        "headroom": 72.0,
        "accounts": 2,
        "pace": 12.0,
        "ceiling": 99.0,
        "reserve": 0.0,
        "resets_at": fut,
        "reading_age_min": 0,
        "source": "orca-accounts",
    }, log_path=ssh_log)
    rc, res = run_cli(st2, ["check", "--provider", "claude", "--host", "niteking"], ssh_bin=ssh_ok, local_claude_pct=100.0)
    assert rc == 0 and res["verdict"] == "allowed" and res["weekly_used"] == 27.0 and res["accounts"] == 2, (rc, res)
    assert os.path.isfile(os.path.join(st2, "hosts", "niteking", "claude-rate-limits.json")), "expected cached remote reading"

    # Second check without SSH uses the fresh cached reading.
    rc2, res2 = run_cli(st2, ["check", "--provider", "claude", "--host", "niteking"], ssh_bin="", local_claude_pct=100.0)
    assert rc2 == 0 and res2["verdict"] == "allowed" and res2["weekly_used"] == 27.0, (rc2, res2)

    # 3. Negative case: remote exhausted (100%) refuses even when coordinator is at 10%.
    st3 = os.path.join(tmp, "st3")
    write_reading(os.path.join(st3, "hosts", "niteking", "claude-rate-limits.json"), 100.0)
    rc, res = run_cli(st3, ["check", "--provider", "claude", "--host", "niteking"], local_claude_pct=10.0)
    assert rc == 3 and res["verdict"] == "blocked", (rc, res)

    # With remote Claude exhausted, reviewer_strong --avoid-family gemini omits Grok (#3055) and falls back to agy Claude.
    with mock.patch.object(ug, "grok_cli_here", return_value=True):
        rc_agy_claude, res_agy_claude = run_cli(
            st3,
            ["pick", "--role", "reviewer_strong", "--host", "niteking", "--avoid-family", "gemini", "--json"],
            local_claude_pct=10.0,
            agy_claude_pct=10.0,
        )
    assert rc_agy_claude == 0 and (res_agy_claude["selected"]["provider"], res_agy_claude["selected"]["model"]) == ("antigravity", "claude-opus-5-5-high"), (rc_agy_claude, res_agy_claude)
    assert all(c["provider"] != "grok" for c in res_agy_claude["candidates"]), res_agy_claude["candidates"]

    # With remote Claude exhausted and Grok builder, pick uses Antigravity non-Claude Gemini, never agy Claude (#2790).
    rc_gb, res_gb = run_cli(
        st3,
        ["pick", "--role", "qa-sdet", "--host", "niteking", "--avoid-family", "grok", "--json"],
        local_claude_pct=10.0,
        agy_claude_pct=10.0,
    )
    assert rc_gb == 0 and (res_gb["selected"]["provider"], res_gb["selected"]["model"]) == ("antigravity", "gemini-4-neon-high"), (rc_gb, res_gb)

    rc_pick, res_pick = run_cli(
        st3,
        ["pick", "--role", "qa-sdet", "--host", "niteking", "--avoid-family", "gemini", "--avoid-provider", "grok", "--json"],
        local_claude_pct=10.0,
    )
    picked = res_pick["selected"]
    assert rc_pick == 0 and (picked["provider"], picked["model"]) == ("antigravity", "claude-opus-5-5-high"), (rc_pick, res_pick)

    # With Antigravity's Claude pool exhausted too, the same pick queues.
    rc_pick, res_pick = run_cli(
        st3,
        ["pick", "--role", "qa-sdet", "--host", "niteking", "--avoid-family", "gemini", "--avoid-provider", "grok", "--json"],
        local_claude_pct=10.0,
        agy_claude_pct=100.0,
    )
    assert rc_pick == 3 and res_pick["queue"] is True and res_pick["selected"] is None, (rc_pick, res_pick)

    # 4. Negative case: remote SSH returns blocked (rc=3) while coordinator is at 10%.
    st4 = os.path.join(tmp, "st4")
    ssh_blocked = make_ssh_stub("ssh-blocked.sh", 3, {
        "provider": "claude",
        "verdict": "blocked",
        "reason": "weekly ceiling",
        "weekly_used": 99.0,
        "ceiling": 99.0,
        "reserve": 0.0,
        "resets_at": fut,
        "reading_age_min": 1,
    })
    rc, res = run_cli(st4, ["check", "--provider", "claude", "--host", "niteking"], ssh_bin=ssh_blocked, local_claude_pct=10.0)
    assert rc == 3 and res["verdict"] == "blocked", (rc, res)
    assert os.path.isfile(os.path.join(st4, "hosts", "niteking", "claude-rate-limits.json")), "expected cached blocked remote reading"
    rc4b, res4b = run_cli(st4, ["check", "--provider", "claude", "--host", "niteking"], ssh_bin="", local_claude_pct=10.0)
    assert rc4b == 3 and res4b["verdict"] == "blocked", (rc4b, res4b)

    # 5. Negative case: remote reading missing and SSH unreachable -> unknown (rc=4), never silently allows.
    st5 = os.path.join(tmp, "st5")
    ssh_fail = make_ssh_stub("ssh-fail.sh", 255)
    rc, res = run_cli(st5, ["check", "--provider", "claude", "--host", "niteking"], ssh_bin=ssh_fail, local_claude_pct=10.0)
    assert rc == 4 and res["verdict"] == "unknown", (rc, res)

    # 6. Negative case: remote reading stale (>15m) and SSH failing -> unknown (rc=4), never silently allows.
    st6 = os.path.join(tmp, "st6")
    write_reading(os.path.join(st6, "hosts", "niteking", "claude-rate-limits.json"), 20.0, observed_at=now - 1800)
    rc, res = run_cli(st6, ["check", "--provider", "claude", "--host", "niteking"], ssh_bin=ssh_fail, local_claude_pct=10.0)
    assert rc == 4 and res["verdict"] == "unknown", (rc, res)

    # 7. Negative case: remote reading reaches ceiling with remote host's own running worker reserve.
    st7 = os.path.join(tmp, "st7")
    write_reading(os.path.join(st7, "hosts", "niteking", "claude-rate-limits.json"), 98.0)
    rc, res = run_cli(
        st7,
        ["check", "--provider", "claude", "--host", "niteking"],
        local_claude_pct=10.0,
        live_map={("claude", "niteking"): [{"agent": "claude", "model": "sonnet"}]},
    )
    assert rc == 3 and res["verdict"] == "blocked" and res["reserve"] == 1.0, (rc, res)

    # 8. Invalid host name refuses with unknown (rc=4) without invoking SSH.
    st8 = os.path.join(tmp, "st8")
    bad_log = os.path.join(tmp, "ssh-bad.log")
    ssh_probe = make_ssh_stub("ssh-probe.sh", 0, {"provider": "claude", "verdict": "allowed"}, log_path=bad_log)
    rc, res = run_cli(st8, ["check", "--provider", "claude", "--host", "../escape"], ssh_bin=ssh_probe, local_claude_pct=10.0)
    assert rc == 4 and res["verdict"] == "unknown" and not os.path.exists(bad_log), (rc, res)

    # 9. Low headroom (#2819): Claude at 4 points under its ceiling is skipped for a healthy provider.
    # A Grok builder's verifier chain is Claude, then Antigravity Gemini.
    low_pick = ["pick", "--role", "qa-sdet", "--host", "niteking", "--avoid-family", "grok", "--json"]
    gemini = ("antigravity", "gemini-4-neon-high")
    st9 = os.path.join(tmp, "st9")
    write_reading(os.path.join(st9, "hosts", "niteking", "claude-rate-limits.json"), 95.0)
    rc, res = run_cli(st9, low_pick, local_claude_pct=10.0, agy_gemini_pct=10.0)
    assert rc == 0 and (res["selected"]["provider"], res["selected"]["model"]) == gemini, (rc, res)
    low = [c for c in res["candidates"] if c["provider"] == "claude"][0]
    assert low["low_headroom"] and not low["eligible"] and "low_headroom" in low["reason"], low
    assert not res["low_headroom"] and not res["selected"]["low_headroom"], res

    # Exactly 10 points left is not low: Claude keeps its place.
    st9b = os.path.join(tmp, "st9b")
    write_reading(os.path.join(st9b, "hosts", "niteking", "claude-rate-limits.json"), 89.0)
    rc, res = run_cli(st9b, low_pick, local_claude_pct=10.0, agy_gemini_pct=10.0)
    assert rc == 0 and res["selected"]["provider"] == "claude" and not res["low_headroom"], (rc, res)

    # 10. Every provider under 10 points: pick still answers, flags low_headroom, and keeps the chain order.
    rc, res = run_cli(st9, low_pick, local_claude_pct=10.0, agy_gemini_pct=85.0)
    assert rc == 0 and res["low_headroom"] is True and res["selected"]["provider"] == "claude", (rc, res)
    assert "low_headroom" in res["selected"]["reason"] and res["selected"]["headroom"] > 0, res["selected"]

    # A provider at its ceiling (0 points) is never the pick; the low one is, flagged.
    st10 = os.path.join(tmp, "st10")
    write_reading(os.path.join(st10, "hosts", "niteking", "claude-rate-limits.json"), 100.0)
    rc, res = run_cli(st10, low_pick, local_claude_pct=10.0, agy_gemini_pct=86.0)
    picked = res["selected"]
    assert rc == 0 and (picked["provider"], picked["model"]) == gemini, (rc, res)
    assert res["low_headroom"] is True and picked["headroom"] == 4.0 and "low_headroom" in picked["reason"], res

    # The threshold comes from usage-gate.config.json: at 3 points, 4 left is healthy again.
    with open(cfg_path, "w") as f:
        json.dump({**cfg, "low_headroom_pct": 3.0}, f)
    rc, res = run_cli(st9, low_pick, local_claude_pct=10.0, agy_gemini_pct=10.0)
    assert rc == 0 and res["selected"]["provider"] == "claude" and not res["low_headroom"], (rc, res)
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)

    print("usage-gate-host-claude: 10 passed, 0 failed")
finally:
    shutil.rmtree(tmp, ignore_errors=True)
PY
