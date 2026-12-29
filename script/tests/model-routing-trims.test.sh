#!/usr/bin/env bash
# #1201: the contradicted verifier rule and the refused small title rule stay out of the team templates.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
fail=0
if git -C "$root" grep -nE 'never in PR comments|fullstack-dev-small - ' -- templates/agent-team/ >/dev/null; then
  echo "FAIL: a removed rule is back in templates/agent-team/"; fail=1
else echo "ok: contradicted and refused rules are absent"; fi
if grep -q 'post-verdict.sh' "$root/templates/agent-team/.claude/model-routing.md"; then echo "ok: the verifier rule names post-verdict.sh"
else echo "FAIL: verifier rule lacks post-verdict.sh"; fail=1; fi
if grep -q 'fleet-pull.sh' "$root/templates/agent-team/docs/agents/coordinator-operations.md"; then
  echo "FAIL: coordinator-operations.md still tells the coordinator to run fleet-pull.sh"; fail=1
else echo "ok: no per-wake fleet-pull.sh"; fi
# #2398: model-routing.md and team.md stay aligned with task-fit routing in usage-gate.py.
mr="$root/templates/agent-team/.claude/model-routing.md"
tm="$root/templates/agent-team/docs/agents/team.md"
if grep -qF -- '--bounded' "$mr" && grep -qF -- '--no-ui' "$mr"; then
  echo "ok: model-routing.md documents --bounded and --no-ui task-fit routing"
else
  echo "FAIL: model-routing.md missing --bounded or --no-ui task-fit routing"; fail=1
fi
if grep -qE 'drops Grok as a builder|it never builds \(owner 2026-12-03\)' "$mr"; then
  echo "FAIL: stale Grok builder ban is back in model-routing.md"; fail=1
else
  echo "ok: stale Grok builder ban is absent from model-routing.md"
fi
if grep -E '^\| fullstack-dev \|' "$tm" | grep -qF -- '--bounded' \
  && ! grep -E '^\| fullstack-dev \|' "$tm" | grep -qF 'Antigravity, then Grok'; then
  echo "ok: team.md fullstack-dev row matches task-fit routing"
else
  echo "FAIL: team.md fullstack-dev row disagrees with task-fit routing"; fail=1
fi
# #3055 + #3106 + #3216: Saving quota routes bounded docs to Antigravity gemini-helium-high then Claude (Grok omitted from automatic routing).
saving=$(awk 'BEGIN{p=0} /^## Saving quota/{p=1; next} /^## /{if(p) exit} p' "$mr")
if printf '%s\n' "$saving" | grep -qF 'Bounded docs' \
  && printf '%s\n' "$saving" | grep -qF 'Antigravity `gemini-helium-high`, then Claude' \
  && printf '%s\n' "$saving" | grep -qF 'omitted from automatic routing' \
  && printf '%s\n' "$saving" | grep -qF 'Broad or ambiguous docs' \
  && printf '%s\n' "$saving" | grep -qF 'gemini-4-neon-high' \
  && ! printf '%s\n' "$saving" | grep -qF 'Bounded docs take Claude, then Antigravity' \
  && ! printf '%s\n' "$saving" | grep -qF 'Docs, translation, deploys and Playground walkthroughs start on'; then
  echo "ok: Saving quota routes bounded docs to Antigravity gemini-helium-high then Claude and broad docs to Neon High"
else
  echo "FAIL: Saving quota disagrees with the bounded docs route"; fail=1
fi
# #3216: presets.json, model-routing.md, and ORCA-ADAPTER.md agree on demoting fable and removing stale Grok chains.
oa="$root/templates/agent-team/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
if python3 - "$root/.orca/presets.json" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
roles = p["roles"]
assert p["default_chain"] == ["antigravity", "claude"], p["default_chain"]
assert all(e["provider"] != "grok" and e.get("model") != "grok-4.7"
           for r in roles.values() for e in r.get("chain", [])), "stale grok entry in presets.json"
assert [(e["provider"], e["model"]) for e in roles["architect-pm"]["chain"]] == [
    ("antigravity", "gemini-4-neon-high"), ("claude", "opus")
], roles["architect-pm"]["chain"]
for role in ("qa-sdet", "reviewer_strong"):
    assert [(e["provider"], e["model"]) for e in roles[role]["chain"]] == [
        ("claude", "opus"), ("claude", "fable"), ("antigravity", "gemini-4-neon-high")
    ], (role, roles[role]["chain"])
for role, model in (("fullstack-dev", "gemini-helium-high"), ("fullstack-dev-sensitive", "gemini-4-neon-high"),
                    ("fullstack-dev-strong", "gemini-4-neon-high"), ("fullstack-dev-small", "gemini-helium-high"),
                    ("release-manager", "gemini-helium-high"), ("support-csm", "gemini-4-neon-high"),
                    ("sales-marketing", "gemini-4-neon-high"), ("ux-uat", "gemini-4-neon-high")):
    first = roles[role]["chain"][0]
    assert (first["provider"], first["model"]) == ("antigravity", model), (role, first)
PY
then
  echo "ok: presets.json matches #3106/#3055/#3216 routing with no grok entries"
else
  echo "FAIL: presets.json disagrees with #3106/#3055/#3216 routing"; fail=1
fi
if grep -E '^\| architect-pm \|' "$mr" | grep -qF 'gemini-4-neon-high' \
  && grep -E '^\| architect-pm \|' "$mr" | grep -qF -- '--tier strong' \
  && grep -E '^\| architect-pm \|' "$mr" | grep -qF 'never Fable' \
  && grep -E '^\| qa-sdet \|' "$mr" | grep -qF '`opus` high ahead of `fable` high' \
  && grep -E '^\| release-manager \|' "$mr" | grep -qF 'gemini-helium-high' \
  && grep -E '^\| support-csm \|' "$mr" | grep -qF 'gemini-4-neon-high' \
  && ! grep -E '^\| support-csm \|' "$mr" | grep -qF 'gemini-helium-high' \
  && ! grep -qF 'Claude/GPT' "$mr"; then
  echo "ok: model-routing.md matches #3216/#3240 architect-pm, qa-sdet/reviewer_strong and support-csm chains"
else
  echo "FAIL: model-routing.md disagrees with #3216/#3240 routing"; fail=1
fi
if ! grep -qE 'Implementation workers run on Claude Opus, then Antigravity, then Grok|a Claude author gets Grok when a Grok slot is free|Grok only when Claude is blocked' "$oa" \
  && grep -qF 'Implementation workers walk Antigravity Gemini first, then Claude, never Grok' "$oa" \
  && grep -qF 'architect-pm --tier strong' "$oa" \
  && grep -qF '`opus` high ahead of `fable` high' "$oa"; then
  echo "ok: ORCA-ADAPTER.md matches #3106/#3055/#3216 routing with no stale Grok chains"
else
  echo "FAIL: ORCA-ADAPTER.md still carries stale pre-#3106 or Grok routing"; fail=1
fi
exit "$fail"
