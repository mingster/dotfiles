#!/usr/bin/env bash
# Verifies specialist roles, coordinator operations, team-audit and sdlc-skill-map
# wire the approved pstack skills and playbooks (#3251, #3247 slice 3), and that every
# named skill or playbook file exists under templates/agent-team/.agents/skills/.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
skills_root="$root/templates/agent-team/.agents/skills"
pass=0
fail=0

ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

# check_entry <skills_dir> <guide_file> <skill|playbook> <name>
# Returns 0 only when the guide file names the skill/playbook in backticks AND the target file exists.
check_entry() {
  local sdir=$1 file=$2 kind=$3 name=$4 token target
  case "$kind" in
    skill)
      token="\`$name\`"
      target="$sdir/$name/SKILL.md"
      ;;
    playbook)
      token="\`.agents/skills/poteto-mode/playbooks/$name.md\`"
      target="$sdir/poteto-mode/playbooks/$name.md"
      ;;
    *)
      return 2
      ;;
  esac
  [ -f "$file" ] || return 1
  grep -qF -- "$token" "$file" || return 1
  [ -f "$target" ] || return 1
}

assert_wired() {
  local rel=$1 kind=$2 name=$3
  if check_entry "$skills_root" "$root/$rel" "$kind" "$name"; then
    ok "$rel wires $kind $name and file exists"
  else
    bad "$rel missing $kind $name or missing file under templates/agent-team/.agents/skills/"
  fi
}

# 1. Specialist roles, coordinator-operations, team-audit, and sdlc-skill-map wiring.
assert_wired "templates/agent-team/.claude/agents/secops-finops.md" skill blast-radius

assert_wired "templates/agent-team/.claude/agents/release-manager.md" skill principle-make-operations-idempotent
assert_wired "templates/agent-team/.claude/agents/release-manager.md" skill principle-prove-it-works
assert_wired "templates/agent-team/.claude/agents/release-manager.md" playbook trace-forensics
assert_wired "templates/agent-team/.claude/agents/release-manager.md" skill unslop

assert_wired "templates/agent-team/.claude/agents/ux-uat.md" skill principle-exhaust-the-design-space
assert_wired "templates/agent-team/.claude/agents/ux-uat.md" skill principle-experience-first
assert_wired "templates/agent-team/.claude/agents/ux-uat.md" playbook visual-parity
assert_wired "templates/agent-team/.claude/agents/ux-uat.md" skill unslop

assert_wired "templates/agent-team/docs/agents/coordinator-operations.md" skill principle-guard-the-context-window
assert_wired "templates/agent-team/docs/agents/coordinator-operations.md" skill figure-it-out

assert_wired "templates/agent-team/.agents/skills/team-audit/SKILL.md" skill no-prose
assert_wired "templates/agent-team/.agents/skills/team-audit/SKILL.md" skill thermo-nuclear-code-quality-review
assert_wired "templates/agent-team/.agents/skills/team-audit/SKILL.md" playbook eval

if grep -qF -- "weekly hot spot scan only, never blocks a PR" "$root/templates/agent-team/.agents/skills/team-audit/SKILL.md"; then
  ok "team-audit restricts thermo-nuclear-code-quality-review to weekly hot spot scan only"
else
  bad "team-audit missing weekly hot spot scan qualifier for thermo-nuclear-code-quality-review"
fi

assert_wired "docs/agents/sdlc-skill-map.md" skill fix-merge-conflicts

if grep -qF -- "resolving-merge-conflicts" "$root/docs/agents/sdlc-skill-map.md"; then
  bad "docs/agents/sdlc-skill-map.md still mentions resolving-merge-conflicts"
else
  ok "docs/agents/sdlc-skill-map.md has no resolving-merge-conflicts"
fi

# 2. Total size cap across the six guide files (<= 27382 bytes; baseline 26882 at 85345077).
total_bytes=0
for rel in \
  "templates/agent-team/.claude/agents/secops-finops.md" \
  "templates/agent-team/.claude/agents/release-manager.md" \
  "templates/agent-team/.claude/agents/ux-uat.md" \
  "templates/agent-team/docs/agents/coordinator-operations.md" \
  "templates/agent-team/.agents/skills/team-audit/SKILL.md" \
  "docs/agents/sdlc-skill-map.md"; do
  b=$(wc -c < "$root/$rel" | tr -d ' ')
  total_bytes=$((total_bytes + b))
done
if [ "$total_bytes" -le 27382 ]; then
  ok "six guide files total $total_bytes bytes (limit 27382)"
else
  bad "six guide files total $total_bytes bytes (exceeds limit 27382)"
fi

# 3. Failure paths: fixture naming a skill or playbook with no backing file must fail.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/skills/poteto-mode/playbooks"

printf "Use \`nonexistent-skill\` when testing missing files.\n" > "$tmp/role.md"
if ! check_entry "$tmp/skills" "$tmp/role.md" skill nonexistent-skill; then
  ok "failure path: rejects fixture naming a skill with no file"
else
  bad "failure path: accepted fixture naming a skill with no file"
fi

printf "Use \`.agents/skills/poteto-mode/playbooks/no-such-playbook.md\` when testing.\n" > "$tmp/role-pb.md"
if ! check_entry "$tmp/skills" "$tmp/role-pb.md" playbook no-such-playbook; then
  ok "failure path: rejects fixture naming a playbook with no file"
else
  bad "failure path: accepted fixture naming a playbook with no file"
fi

mkdir -p "$tmp/skills/real-skill"
printf '# real\n' > "$tmp/skills/real-skill/SKILL.md"
printf 'No skill pointer here.\n' > "$tmp/role-missing.md"
if ! check_entry "$tmp/skills" "$tmp/role-missing.md" skill real-skill; then
  ok "failure path: rejects fixture missing the skill pointer"
else
  bad "failure path: accepted fixture missing the skill pointer"
fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
