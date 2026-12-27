#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# usage-gate.py paces Antigravity pools to their reset and picks gemini-4-neon-high as a verifier (#2231),
# only after Claude (builders) or Grok (Claude-built PRs): its quota is the coordinator's (#2439).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1
export USAGE_GATE_PRESETS="$ROOT/.orca/presets.json" USAGE_GATE_PROJECT_PRESETS=""
out=$(python3 -I - <<'PY'
import importlib.util, json, os, tempfile
from unittest import mock

spec = importlib.util.spec_from_file_location("ug", "script/usage-gate.py")
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
NOW = 1_000_000_000.0
fail = 0

def check(name, ok):
    global fail
    print(("ok   " if ok else "FAIL ") + name)
    fail += 0 if ok else 1

# 1. pace: 40 points left, reset in 2 days = 20 pts/day; 90% used, reset in 2 days = 2.5 pts/day plus a note
pools = {"gemini-pro": {"pct": 55.0, "resets_at": NOW + 2 * 86400, "observed_at": NOW},
         "gemini-flash": {"pct": 90.0, "resets_at": NOW + 2 * 86400, "observed_at": NOW}}
pro = ug.antigravity_result(pools, 95, NOW, pool="gemini-pro")
flash = ug.antigravity_result(pools, 95, NOW, pool="gemini-flash")
check("pace is room per day to the reset", pro["pace"] == 20.0 and pro["verdict"] == "allowed")
check("a low pace slows starts with a pacing note", flash["pace"] == 2.5 and "pacing" in flash.get("note", ""))
check("a healthy pool has no pacing note", "note" not in pro)
slow = ug.antigravity_result(pools, 95, NOW, pool="gemini-flash")
check("a low pace never blocks: only the pool ceiling does", slow["verdict"] == "allowed" and slow["headroom"] == 5.0)
wide = ug.antigravity_result({"gemini-pro": {"pct": 70.0, "resets_at": NOW + 6 * 86400, "observed_at": NOW}}, 95, NOW, pool="gemini-pro")
check("20+ points of headroom at a low pace is allowed, so no refused start alert",
      wide["verdict"] == "allowed" and wide["pace"] < 5 and "blocked_until" not in wide)
table = ug.table([{**pro, "provider": "antigravity/gemini-pro"}, {**flash, "provider": "antigravity/gemini-flash"}])
check("show prints a pace for each pool",
      "pace of antigravity/gemini-pro: 20 pts/day" in table and "pace of antigravity/gemini-flash: 2.5 pts/day" in table)

# 2. verifier pick: neon-high missing from the agy list falls back to its pool
with tempfile.TemporaryDirectory() as t, \
        mock.patch.dict(ug.READERS, {"antigravity": lambda: pools, "claude": lambda: None}), \
        mock.patch.object(ug, "antigravity_models", return_value={"gemini-4-neon-low"}), \
        mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
        mock.patch.object(ug, "claude_switch", return_value=None), \
        mock.patch.object(ug, "grok_result", return_value={"provider": "grok", "verdict": "blocked", "reason": "x"}), \
        mock.patch.object(ug.time, "time", return_value=NOW):
    result = ug.pick("qa-sdet", "claude", None, 95, 1)
sel = result["selected"]
check("qa-sdet avoiding claude selects antigravity gemini-4-neon-high when Grok is blocked",
      bool(sel) and sel["provider"] == "antigravity" and sel["model"] == "gemini-4-neon-high")
check("an unlisted model of a known pool is not 'model not recognized'",
      all(c["verdict"] != "model not recognized" for c in result["candidates"] if c["model"] == "gemini-4-neon-high"))

# 3. a Claude-built PR still gets a Gemini verifier when Gemini is under pace but below the ceiling, on the --auto path
slow_pools = {"gemini-pro": {"pct": 70.0, "resets_at": NOW + 6 * 86400, "observed_at": NOW},
              "gemini-flash": {"pct": 70.0, "resets_at": NOW + 6 * 86400, "observed_at": NOW}}
def pick(role, avoid, pools_in, claude_row):
    real_run = ug.run
    def fake_run(provider, *a, **kw):
        return claude_row if provider == "claude" else real_run(provider, *a, **kw)
    with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools_in}), \
            mock.patch.object(ug, "run", fake_run), \
            mock.patch.object(ug, "antigravity_models", return_value=None), \
            mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
            mock.patch.object(ug, "grok_result", return_value={"provider": "grok", "verdict": "blocked", "reason": "x"}), \
            mock.patch.object(ug.time, "time", return_value=NOW):
        return ug.pick(role, avoid, None, 95, 1, auto=True)["selected"]
claude_ok = {"provider": "claude", "verdict": "allowed", "weekly_used": 10.0, "ceiling": 99, "reserve": 0.0,
             "resets_at": NOW + 3 * 86400}
sel = pick("qa-sdet", "claude", slow_pools, claude_ok)
check("verifier pick ignores pace: Gemini under pace still verifies a Claude build (auto)",
      bool(sel) and sel["provider"] == "antigravity")
fast_pools = {k: {**v, "pct": 10.0} for k, v in slow_pools.items()}
sel = pick("qa-sdet", "claude", fast_pools, claude_ok)
check("a healthy Antigravity verifies a Claude build when Grok is blocked", bool(sel) and sel["provider"] == "antigravity")
# 4. builder pick: Antigravity Gemini first, Claude fallback only when Antigravity is blocked (#3106)
claude_blocked = {**claude_ok, "verdict": "blocked", "weekly_used": 99.0}
agy_blocked = {k: {**v, "pct": 95.0} for k, v in fast_pools.items()}
for role in ("fullstack-dev", "fullstack-dev-small"):
    sel = pick(role, None, fast_pools, claude_ok)
    check(role + " picks Antigravity gemini-helium-high while Claude is healthy",
          bool(sel) and (sel["provider"], sel["model"]) == ("antigravity", "gemini-helium-high"))
    sel = pick(role, None, agy_blocked, claude_ok)
    check(role + " falls back to Claude when Antigravity is blocked",
          bool(sel) and sel["provider"] == "claude")
for kwargs, label in (({"sensitive": True}, "fullstack-dev --sensitive"), ({"tier": "strong"}, "fullstack-dev --tier strong")):
    real_run = ug.run
    def fake_run_blocked(provider, *a, **kw):
        return claude_blocked if provider == "claude" else real_run(provider, *a, **kw)
    with mock.patch.dict(ug.READERS, {"antigravity": lambda: fast_pools}), \
            mock.patch.object(ug, "run", fake_run_blocked), \
            mock.patch.object(ug, "antigravity_models", return_value={"gemini-4-neon-high"}), \
            mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
            mock.patch.object(ug, "grok_result", return_value={"provider": "grok", "verdict": "blocked", "reason": "x"}), \
            mock.patch.object(ug.time, "time", return_value=NOW):
        sel = ug.pick("fullstack-dev", None, None, 95, 1, auto=True, **kwargs)["selected"]
    check(label + " picks Antigravity gemini-4-neon-high when Claude is blocked",
          bool(sel) and (sel["provider"], sel["model"]) == ("antigravity", "gemini-4-neon-high"))
for role, avoid in (("elon", None), ("architect-pm", None), ("secops-finops", None),
                    ("sales-marketing", None), ("qa-sdet", "claude"), ("reviewer", "claude")):
    sel = pick(role, avoid, fast_pools, claude_blocked)
    check(role + " selects Antigravity gemini-4-neon-high",
          bool(sel) and (sel["provider"], sel["model"]) == ("antigravity", "gemini-4-neon-high"))
check("antigravity_pool maps gemini-helium-high and Gemini Helium (High) to gemini-pro",
      ug.antigravity_pool("gemini-helium-high") == "gemini-pro"
      and ug.antigravity_pool("Gemini Helium (High)") == "gemini-pro")
check("antigravity_pool rejects unrecognized Gemini model",
      ug.antigravity_pool("gemini-unknown-high") is None)
check("helium is classified as a strong model in usage-gate.config.json",
      "helium" in ug.load_config()["strong_models"] and ug.worker_weight({"model": "gemini-helium-high"}) == 2.0)
with tempfile.TemporaryDirectory() as t:
    bad_presets = os.path.join(t, "presets.json")
    with open(bad_presets, "w") as handle:
        json.dump({"roles": {"dev": {"chain": [{"provider": "antigravity", "model": "gemini-unknown-high"}]}}}, handle)
    with mock.patch.dict(os.environ, {"USAGE_GATE_PRESETS": bad_presets}), \
            mock.patch.dict(ug.READERS, {"antigravity": lambda: fast_pools}), \
            mock.patch.object(ug, "antigravity_models", return_value={"gemini-helium-high"}), \
            mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
            mock.patch.object(ug.time, "time", return_value=NOW):
        bad_res = ug.pick("dev", None, None, 95, 1)
check("unrecognized Gemini model is rejected by pick as model not recognized",
      bad_res["selected"] is None and bad_res["candidates"][0]["verdict"] == "model not recognized")
sel = pick("elon", None, fast_pools, claude_ok)
check("elon still picks Antigravity first",
      bool(sel) and (sel["provider"], sel["model"]) == ("antigravity", "gemini-4-neon-high"))
raise SystemExit(1 if fail else 0)
PY
)
rc=$?
echo "$out"
exit $rc
