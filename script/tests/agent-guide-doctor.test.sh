#!/usr/bin/env bash
# Guards the agent guide doctor fixes (#2523): no full-check or rerun-until-PASS builder rule, the two
# guides stay under their byte caps with no long dash, an unlabeled issue is not sent to --tier medium,
# the Light row keeps gemini-helium-high first and haiku second (#3055, #3106, #3255), the #2525 backend lane needs every closing issue labeled
# size:M, qa-sdet-execution.md runs live-check-server.sh on the PR head (--ref), and the Owner approval
# at intent row keeps the live-store or customer exception for money, legal, privacy, or irreversible effects.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
t="$root/templates/agent-team"
tm="$t/docs/agents/team.md"
mr="$t/.claude/model-routing.md"
qe="$t/docs/agents/qa-sdet-execution.md"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok: $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

check_light_row() {
  local file=$1 light
  light=$(awk '/^## Provider chains[[:space:]]*$/{in_sec=1; next} /^## /{in_sec=0} in_sec && /^\| Light \|/{print}' "$file")
  [ -n "$light" ] || return 1
  [ "$(printf '%s\n' "$light" | wc -l)" -eq 1 ] || return 1
  grep -qi 'grok' <<<"$light" && return 1
  awk '
    {
      h = index($0, "gemini-helium-high")
      k = index($0, "haiku")
      if (h > 0 && k > 0 && h < k) ok = 1
    }
    END { exit ok ? 0 : 1 }
  ' <<<"$light"
}

mutate_light_row() { # <out_file> <replacement_or_empty_to_delete>
  local out=$1 repl=$2
  awk -v repl="$repl" '
    /^## Provider chains[[:space:]]*$/ { in_sec = 1 }
    in_sec && /^## / && !/^## Provider chains[[:space:]]*$/ { in_sec = 0 }
    in_sec && /^\| Light \|/ {
      if (repl != "") print repl
      next
    }
    { print }
  ' "$mr" >"$out"
}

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
if check_light_row "$mr"; then
  ok "Light chain is gemini-helium-high first, haiku second"
else bad "Light chain must list gemini-helium-high first and haiku second"; fi
mutate_light_row "$tmp/missing-row.md" ""
if ! check_light_row "$tmp/missing-row.md"; then
  ok "Light row check rejects missing Light row"
else bad "Light row check passed with Light row missing"; fi
mutate_light_row "$tmp/missing-helium.md" '| Light | With or without `--bounded`: Claude `haiku`, then queue |'
if ! check_light_row "$tmp/missing-helium.md"; then
  ok "Light row check rejects missing gemini-helium-high"
else bad "Light row check passed without gemini-helium-high"; fi
mutate_light_row "$tmp/missing-haiku.md" '| Light | With or without `--bounded`: Antigravity `gemini-helium-high`, then queue |'
if ! check_light_row "$tmp/missing-haiku.md"; then
  ok "Light row check rejects missing haiku"
else bad "Light row check passed without haiku"; fi
mutate_light_row "$tmp/swapped.md" '| Light | With or without `--bounded`: Claude `haiku`, then Antigravity `gemini-helium-high`, then queue |'
if ! check_light_row "$tmp/swapped.md"; then
  ok "Light row check rejects swapped order"
else bad "Light row check passed with haiku before gemini-helium-high"; fi
mutate_light_row "$tmp/with-grok.md" '| Light | With or without `--bounded`: Antigravity `gemini-helium-high`, then Claude `haiku`, then Grok `grok-4.7` |'
if ! check_light_row "$tmp/with-grok.md"; then
  ok "Light row check rejects Grok in Light row"
else bad "Light row check passed with Grok in Light row"; fi
intent=$(grep '^| \*\*Owner approval at intent:\*\*' "$tm")
phrase='live-store or customer actions with money, legal, privacy, or irreversible effects'
if grep -qF "$phrase" <<<"$intent"; then
  ok "owner approval keeps the live-store money, legal, privacy, or irreversible exception"
else bad "team.md dropped the live-store or customer owner-approval exception (money, legal, privacy, or irreversible)"; fi
for role in elon fullstack-dev qa-sdet architect-pm secops-finops; do
  grep -qE "^\| $role \|" "$mr" && ok "routing row for $role" || bad "no bare routing row for $role (agent-team.sh pins)"
done
echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
