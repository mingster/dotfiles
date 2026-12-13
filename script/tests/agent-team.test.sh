#!/usr/bin/env bash
# Guards the agent guide doctor fixes (#2523): no full-check or rerun-until-PASS builder rule, the two
# guides stay under their byte caps with no long dash, an unlabeled issue is not sent to --tier medium,
# bounded Light units keep the Grok, Haiku, Flash chain, the #2525 backend lane needs every closing issue labeled
# size:M, qa-sdet-execution.md runs live-check-server.sh on the PR head (--ref), and the Owner approval
# at intent row keeps the live-store or customer exception for money, legal, privacy, or irreversible effects.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
t="$root/templates/agent-team"
tm="$t/docs/agents/team.md"
mr="$t/.claude/model-routing.md"
qe="$t/docs/agents/qa-sdet-execution.md"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok: $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

if grep -rnE 'full local check|rerun until PASS' "$t" >/dev/null; then bad "a full-check or rerun-until-PASS rule is back"
else ok "no full-check or rerun-until-PASS rule"; fi
[ "$(wc -c <"$mr")" -le 23000 ] && ok "model-routing.md <= 23000 bytes" || bad "model-routing.md over 23000 bytes"
[ "$(wc -c <"$tm")" -le 29000 ] && ok "team.md <= 29000 bytes" || bad "team.md over 29000 bytes"
if grep -q '—' "$mr" "$tm"; then bad "a long dash in team.md or model-routing.md"; else ok "no long dash"; fi
row=$(grep '^| `size:M` or none |' "$tm")
if grep -qF 'unlabeled issue takes the role preset' <<<"$row"; then ok "an unlabeled issue keeps the role preset"
else bad "Size lanes sends an unlabeled issue to --tier medium"; fi
lane=$(grep -o '[^;|]*(#2525)' <<<"$row")
if grep -qF 'only when every closing issue is labeled `size:M`, never an unlabeled one' <<<"$lane"; then
  ok "the #2525 backend lane needs size:M on every closing issue"
else bad "Size lanes lets an unlabeled issue take the #2525 backend lane"; fi
calls=$(grep -o 'live-check-server\.sh[^`]*' "$qe")
if [ -n "$calls" ] && ! grep -v '^live-check-server\.sh --ref <head_sha> ' <<<"$calls" | grep -q .; then
  ok "qa-sdet-execution.md passes --ref <head_sha> to live-check-server.sh"
else bad "qa-sdet-execution.md runs live-check-server.sh without --ref <head_sha>"; fi
light=$(grep '^| Light | With `--bounded`' "$mr")
if grep -qF 'grok-4.7' <<<"$light" && grep -qF 'haiku' <<<"$light" && grep -qF 'gemini-3.8-flash-medium' <<<"$light"; then
  ok "bounded Light chain is Grok, Haiku, Flash"
else bad "bounded Light chain lost an entry"; fi
intent=$(grep '^\| \*\*Owner approval at intent:\*\*' "$tm")
phrase='live-store or customer actions with money, legal, privacy, or irreversible effects'
if grep -qF "$phrase" <<<"$intent"; then
  ok "owner approval keeps the live-store money, legal, privacy, or irreversible exception"
else bad "team.md dropped the live-store or customer owner-approval exception (money, legal, privacy, or irreversible)"; fi
for role in elon fullstack-dev qa-sdet architect-pm secops-finops; do
  grep -qE "^\| $role \|" "$mr" && ok "routing row for $role" || bad "no bare routing row for $role (agent-team.sh pins)"
done
echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
