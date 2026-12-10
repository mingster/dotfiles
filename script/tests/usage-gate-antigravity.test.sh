#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# usage-gate.py paces Antigravity pools to their reset and picks gemini-4-neon-high as a verifier (#2231),
# only after Claude (builders) or Copilot and Grok (Claude-built PRs): its quota is the coordinator's (#2439).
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
        mock.patch.object(ug, "copilot_result", return_value={"provider": "copilot", "verdict": "blocked", "reason": "x"}), \
        mock.patch.object(ug.time, "time", return_value=NOW):
    result = ug.pick("qa-sdet", "claude", None, 95, 1)
sel = result["selected"]
check("qa-sdet avoiding claude selects antigravity gemini-4-neon-high when Copilot and Grok are blocked",
      bool(sel) and sel["provider"] == "antigravity" and sel["model"] == "gemini-4-neon-high")
check("an unlisted model of a known pool is not 'model not recognized'",
      all(c["verdict"] != "model not recognized" for c in result["candidates"] if c["model"] == "gemini-4-neon-high"))

# 3. a Claude-built PR still gets a Gemini verifier when Gemini is under pace but below the ceiling, on the --auto path
slow_pools = {"gemini-pro": {"pct": 70.0, "resets_at": NOW + 6 * 86400, "observed_at": NOW},
              "gemini-flash": {"pct": 70.0, "resets_at": NOW + 6 * 86400, "observed_at": NOW}}
def pick(role, avoid, pools_in, claude_row, copilot="blocked"):
    real_run = ug.run
    def fake_run(provider, *a, **kw):
        return claude_row if provider == "claude" else real_run(provider, *a, **kw)
    with mock.patch.dict(ug.READERS, {"antigravity": lambda: pools_in}), \
            mock.patch.object(ug, "run", fake_run), \
            mock.patch.object(ug, "antigravity_models", return_value=None), \
            mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
            mock.patch.object(ug, "grok_result", return_value={"provider": "grok", "verdict": "blocked", "reason": "x"}), \
            mock.patch.object(ug, "copilot_result", return_value={"provider": "copilot", "verdict": copilot, "reason": "x"}), \
            mock.patch.object(ug.time, "time", return_value=NOW):
        return ug.pick(role, avoid, None, 95, 1, auto=True)["selected"]
claude_ok = {"provider": "claude", "verdict": "allowed", "weekly_used": 10.0, "ceiling": 99, "reserve": 0.0,
             "resets_at": NOW + 3 * 86400}
sel = pick("qa-sdet", "claude", slow_pools, claude_ok)
check("verifier pick ignores pace: Gemini under pace still verifies a Claude build (auto)",
      bool(sel) and sel["provider"] == "antigravity")
fast_pools = {k: {**v, "pct": 10.0} for k, v in slow_pools.items()}
sel = pick("qa-sdet", "claude", fast_pools, claude_ok, copilot="allowed")
check("Copilot verifies a Claude build ahead of a healthy Antigravity", bool(sel) and sel["provider"] == "copilot")
# 4. builder pick: Claude first, Antigravity only when Claude is blocked (#2439)
claude_blocked = {**claude_ok, "verdict": "blocked", "weekly_used": 99.0}
for role in ("fullstack-dev", "fullstack-dev-small"):
    sel = pick(role, None, fast_pools, claude_ok)
    check(role + " picks Claude while Antigravity is healthy", bool(sel) and sel["provider"] == "claude")
    sel = pick(role, None, fast_pools, claude_blocked)
    check(role + " falls back to Antigravity when Claude is blocked", bool(sel) and sel["provider"] == "antigravity")
sel = pick("elon", None, fast_pools, claude_ok)
check("elon still picks Antigravity first",
      bool(sel) and (sel["provider"], sel["model"]) == ("antigravity", "gemini-4-neon-high"))
raise SystemExit(1 if fail else 0)
PY
)
rc=$?
echo "$out"
exit $rc
