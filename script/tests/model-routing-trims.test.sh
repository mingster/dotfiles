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
# #3055 (owner 2026-12-26): Saving quota routes bounded docs to Claude then Antigravity (Grok omitted from automatic routing).
saving=$(awk 'BEGIN{p=0} /^## Saving quota/{p=1; next} /^## /{if(p) exit} p' "$mr")
if printf '%s\n' "$saving" | grep -qF 'Bounded docs' \
  && printf '%s\n' "$saving" | grep -qF 'Claude, then Antigravity' \
  && printf '%s\n' "$saving" | grep -qF 'omitted from automatic routing' \
  && printf '%s\n' "$saving" | grep -qF 'Broad or ambiguous docs' \
  && printf '%s\n' "$saving" | grep -qF 'gemini-4-neon-high' \
  && ! printf '%s\n' "$saving" | grep -qF 'Docs, translation, deploys and Playground walkthroughs start on'; then
  echo "ok: Saving quota routes bounded docs to Claude then Antigravity and broad docs to Neon High"
else
  echo "FAIL: Saving quota disagrees with the bounded docs route"; fail=1
fi
exit "$fail"
