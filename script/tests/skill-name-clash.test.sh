#!/usr/bin/env bash
# Kept mattpocock-skills and native pstack tdd exist in dotfiles, deleted overlapping Tier-1 skills
# are absent, and no skill name sits in both .agents/skills and templates/agent-team/.agents/skills (#1801, #3177).
here=$(cd "$(dirname "$0")/../.." && pwd)
T1="$here/.agents/skills"
TM="$here/templates/agent-team/.agents/skills"
pass=0; fail=0
t() { if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }

find_clashes() { comm -12 <(ls "$1" | sort) <(ls "$2" | sort); }

for n in tdd domain-modeling codebase-design wizard grilling; do
  t "kept skill $n has a dotfiles folder" '[ -f "$T1/$n/SKILL.md" ] || [ -f "$TM/$n/SKILL.md" ]'
done

for n in writing-for-agents diagnosing-bugs code-review retro create-pr tdd prototype \
  tune-agent-docs handoff resolving-merge-conflicts research; do
  t "deleted overlapping Tier-1 skill $n is absent" '[ ! -e "$T1/$n" ]'
done

clash=$(find_clashes "$T1" "$TM")
t "no skill name in both trees" '[ -z "$clash" ]'
[ -z "$clash" ] || echo "     clash: $clash"

# Failure path: a Tier-1 skill colliding with a vendored template skill name must be caught.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/t1/tdd" "$tmp/tm/tdd" "$tmp/t1/grilling" "$tmp/tm/poteto-mode"
bad_clash=$(find_clashes "$tmp/t1" "$tmp/tm")
t "failure path: detects Tier-1 and template skill name collision" '[ "$bad_clash" = "tdd" ]'

t "tdd is the native pstack skill (Tier 2)" '[ -f "$TM/tdd/SKILL.md" ] && [ ! -e "$T1/tdd" ]'
t "tdd-bugfix rename is removed" '[ ! -e "$TM/tdd-bugfix" ]'
t "tdd name matches its folder" 'grep -qx "name: tdd" "$TM/tdd/SKILL.md"'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
