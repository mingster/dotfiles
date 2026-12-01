#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# usage-gate.py paces Antigravity pools to their reset and picks gemini-4-argon-high as a verifier (#2231).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1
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
auto = ug.antigravity_result(pools, 95, NOW, pool="gemini-flash", auto=True)
check("an automatic start is blocked on a low pace until midnight", auto["verdict"] == "blocked" and auto["reason"] == "daily pace")
check("an automatic start on a healthy pool is allowed", ug.antigravity_result(pools, 95, NOW, pool="gemini-pro", auto=True)["verdict"] == "allowed")
table = ug.table([{**pro, "provider": "antigravity/gemini-pro"}, {**flash, "provider": "antigravity/gemini-flash"}])
check("show prints a pace for each pool",
      "pace of antigravity/gemini-pro: 20 pts/day" in table and "pace of antigravity/gemini-flash: 2.5 pts/day" in table)

# 2. verifier pick: argon-high missing from the agy list falls back to its pool
with tempfile.TemporaryDirectory() as t, \
        mock.patch.dict(ug.READERS, {"antigravity": lambda: pools, "claude": lambda: None}), \
        mock.patch.object(ug, "antigravity_models", return_value={"gemini-4-argon-low"}), \
        mock.patch.object(ug, "running_reserve", return_value=(0, 0.0)), \
        mock.patch.object(ug, "claude_switch", return_value=None), \
        mock.patch.object(ug, "grok_result", return_value={"provider": "grok", "verdict": "blocked", "reason": "x"}), \
        mock.patch.object(ug.time, "time", return_value=NOW):
    result = ug.pick("qa-sdet", "claude", None, 95, 1)
sel = result["selected"]
check("qa-sdet avoiding claude selects antigravity gemini-4-argon-high",
      bool(sel) and sel["provider"] == "antigravity" and sel["model"] == "gemini-4-argon-high")
check("an unlisted model of a known pool is not 'model not recognized'",
      all(c["verdict"] != "model not recognized" for c in result["candidates"] if c["model"] == "gemini-4-argon-high"))
raise SystemExit(1 if fail else 0)
PY
)
rc=$?
echo "$out"
exit $rc
