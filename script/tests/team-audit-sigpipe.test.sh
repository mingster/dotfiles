#!/usr/bin/env bash
# team-audit.sh gives the same answer on input larger than a pipe holds (#2917). `echo "$big" | grep -q` under
# pipefail fails when grep exits at an early match, so a present field was reported missing.
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/team-audit-fixture.sh disable=SC1091
. "$here/tests/lib/team-audit-fixture.sh"

fake_ssh
export GH_READY # setup fills it and the fake gh prints it; unexported, the labels check only warns

# 400 KB. A pipe holds 64 KB at most by default, so a writer always blocks and then meets the closed pipe.
pad=$(awk 'BEGIN { for (i = 0; i < 10000; i++) printf "pad-%05d: aaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", i }')
skill="$D/.agents/skills/big/SKILL.md"
write_skill() { mkdir -p "${skill%/*}"; printf -- '---\n%s\n---\n' "$1" > "$skill"; } # <frontmatter>

setup; write_skill $'name: big\ndescription: Large.\n'"$pad"
check "large frontmatter with both fields first is clean" 0 'team-audit: clean'

setup; write_skill "$pad"$'\nname: big\ndescription: Large.'
check "large frontmatter with both fields last is clean" 0 'team-audit: clean'

setup; write_skill "$pad"
check "large frontmatter without a name is a finding" 1 'FINDING skills: .*big/SKILL.md: no name in frontmatter'
check "large frontmatter without a description is a finding" 1 'FINDING skills: .*big/SKILL.md: no description in frontmatter'

setup; write_skill $'name:\ndescription: \n'"$pad"
check "large frontmatter with an empty name is a finding" 1 'FINDING skills: .*big/SKILL.md: no name in frontmatter'
check "large frontmatter with an empty description is a finding" 1 'FINDING skills: .*big/SKILL.md: no description in frontmatter'

# receipt: a large commit body with the approval line above a blank line, so git sees no trailer
role="$D/templates/agent-team/.claude/agents/dev.md"
setup; ( cd "$D" && git init -q ); commit "$D" base
base=$(git -C "$D" rev-parse HEAD)
export ROLE_RECEIPT_BASE="$base"
printf -- '---\nname: dev\n---\nbody\n' > "$role"
printf 'approved edit\n\nOwner-approved: yes\n\n%s\n\nlast paragraph\n' "$pad" > "$tmp/msg"
( cd "$D" && git add -A && git -c user.name=t -c user.email=t@t commit -qF "$tmp/msg" )
check "large commit body with Owner-approved: is a receipt" 0 'team-audit: clean'
echo more >> "$role"
printf 'unapproved edit\n\nOwner-approved:\n\n%s\n\nlast paragraph\n' "$pad" > "$tmp/msg"
( cd "$D" && git add -A && git -c user.name=t -c user.email=t@t commit -qF "$tmp/msg" )
check "large commit body with an empty Owner-approved: is a finding" 1 'FINDING receipt: .*\(unapproved edit\)'
unset ROLE_RECEIPT_BASE

# tier 0: a report over the bar whose match comes first, and one that is not over the bar
mkdir -p "$tmp/t0"
for f in team-audit.sh check-pipeline-regression.sh check-agent-guide.sh check-pipeline-sla.py check-ci-perf.py brief-lint.sh; do
  ln -s "$here/$f" "$tmp/t0/$f"
done
printf 'import os\nprint(os.environ["T0_FIRST"])\nprint(open(os.environ["T0_PAD"]).read())\n' > "$tmp/t0/tier0-audit.py"
printf '%s\n' "$pad" > "$tmp/t0/pad"
tier0() { # <first report line>; sets out and code
  setup; withremote; with_pipeline; reset_af
  out=$(PATH="$tmp/afbin:$PATH" T0_FIRST="$1" T0_PAD="$tmp/t0/pad" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
        TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" \
        TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
        DOTFILES="$D" bash "$tmp/t0/team-audit.sh" --auto-file --dry-run "$P" 2>&1); code=$?
}
tier0 '  FAIL rate: 50% (bar 5% or less), over the bar'
assert_match "large tier 0 report over the bar is filed" "$out" "$code" 0 'AUTO-FILE DRY-RUN FILE tier0-audit:acme-project-alpha:'
tier0 '  FAIL rate: 0% (bar 5% or less)'
assert_match "large tier 0 report under the bar runs clean" "$out" "$code" 0 '.'
assert_not_match "large tier 0 report under the bar is not filed" "$out" 'FILE tier0-audit:'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
