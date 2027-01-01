#!/usr/bin/env bash
# Verifies PM, dispatch, and human-facing role guides wire approved pstack skills,
# playbooks, and owner additions (#3250, #3247 slice 2), collapse repeated rules to
# team.md pointers, and keep statechart restricted to TLA+ and Lean 4 only.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
tpl="$root/templates/agent-team"
skills_root="$tpl/.agents/skills"

pm="$tpl/.claude/agents/architect-pm.md"
pm_work="$tpl/docs/agents/architect-pm-work.md"
dispatch="$tpl/docs/agents/elon-dispatch.md"
triage="$tpl/docs/agents/triage-worker-brief.md"
fail_pm="$tpl/docs/agents/fail-to-pm-brief.md"
elon="$tpl/.claude/agents/elon.md"
csm="$tpl/.claude/agents/support-csm.md"
sales="$tpl/.claude/agents/sales-marketing.md"
muggle="$tpl/.claude/agents/muggle.md"
bot_core="$root/docs/agents/support-bot-core.md"

pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

# check_skill_in_files <skills_dir> <skill|playbook> <name> <file...>
# Succeeds when backing file exists and at least one listed file names it in backticks.
check_skill_in_files() {
  local sdir=$1 kind=$2 name=$3 token target f found=0
  shift 3
  case "$kind" in
    skill)
      token="\`$name\`"
      target="$sdir/$name/SKILL.md"
      ;;
    playbook)
      token="\`.agents/skills/poteto-mode/playbooks/$name.md\`"
      target="$sdir/poteto-mode/playbooks/$name.md"
      ;;
    *) return 2 ;;
  esac
  [ -f "$target" ] || return 1
  for f in "$@"; do
    if [ -f "$f" ] && grep -qF -- "$token" "$f"; then
      found=1
      break
    fi
  done
  [ "$found" -eq 1 ]
}

# check_statechart_guard <file...>
# Allows at most one line mentioning statechart across the files, and that line
# must restrict statechart to TLA+ and Lean 4 only (never a daily design skill).
check_statechart_guard() {
  local matches count line
  matches=$(grep -nh -- 'statechart' "$@" || true)
  if [ -z "$matches" ]; then
    return 0
  fi
  count=$(printf '%s\n' "$matches" | wc -l | tr -d ' ')
  [ "$count" -le 1 ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      *"TLA+ and Lean 4 only"*) ;;
      *) return 1 ;;
    esac
  done <<< "$matches"
  return 0
}

has() {
  local file=$1 needle=$2 label=$3
  if grep -qF -- "$needle" "$file"; then ok "$label"; else bad "$label"; fi
}

lacks() {
  local file=$1 needle=$2 label=$3
  if grep -qF -- "$needle" "$file"; then bad "$label"; else ok "$label"; fi
}

assert_in_file() {
  local file=$1 kind=$2 name=$3 label
  label="$(basename "$file") wires $kind $name and file exists"
  if check_skill_in_files "$skills_root" "$kind" "$name" "$file"; then ok "$label"; else bad "$label"; fi
}

assert_in_pm() {
  local kind=$1 name=$2 label
  label="architect-pm or architect-pm-work wires $kind $name and file exists"
  if check_skill_in_files "$skills_root" "$kind" "$name" "$pm" "$pm_work"; then ok "$label"; else bad "$label"; fi
}

# 1. statechart restriction and principle-model-the-domain in both design lists.
if check_statechart_guard "$pm" "$pm_work"; then
  ok "statechart appears at most once across architect-pm and architect-pm-work, marked TLA+ and Lean 4 only"
else
  bad "statechart appears more than once or without TLA+ and Lean 4 only"
fi
assert_in_file "$pm" skill principle-model-the-domain
assert_in_file "$pm_work" skill principle-model-the-domain

# 2. Every skill and playbook named in Requirement 1 appears in architect-pm.md or architect-pm-work.md.
for skill in \
  architect how why figure-it-out no-prose technical-writing blast-radius \
  thermo-nuclear-code-quality-review principle-the-algorithm principle-boundary-discipline \
  principle-exhaust-the-design-space principle-foundational-thinking \
  principle-guard-the-context-window principle-migrate-callers-then-delete-legacy-apis \
  principle-make-operations-idempotent principle-build-the-lever \
  principle-minimize-reader-load principle-explain-the-number \
  principle-encode-lessons-in-structure principle-attack-the-premise; do
  assert_in_pm skill "$skill"
done
assert_in_pm playbook authoring-a-skill
has "$pm_work" '`thermo-nuclear-code-quality-review` (`needs-redesign` only)' "thermo-nuclear-code-quality-review scoped to needs-redesign only"

# 3. architect-pm-work rules: Adopt existing first, data writers, renamed keys, trigger lists.
has "$pm_work" 'Adopt existing first (pstack)' "architect-pm-work points to Adopt existing first (pstack)"
has "$pm_work" 'team.md' "architect-pm-work points Adopt existing first at team.md"
has "$pm_work" 'data writers and side effects' "architect-pm-work widens One decision, one owner to data writers and side effects"
has "$pm_work" 'seed, import, cron, or backfill' "architect-pm-work names seed/import/cron/backfill writers"
has "$pm_work" 'never leave two parallel writers' "architect-pm-work forbids two parallel writers"
has "$pm_work" 'e2e/' "architect-pm-work searches e2e/ for renamed/removed contracts"
has "$pm_work" 'ios/' "architect-pm-work searches ios/ for renamed/removed contracts"
has "$pm_work" 'locales/' "architect-pm-work searches locales/ for renamed/removed contracts"
has "$pm_work" 'Allowed files' "architect-pm-work adds affected specs and locales to Allowed files"
has "$pm_work" 'wallet/ledger' "architect-pm-work keeps shared modules trigger list"
has "$pm_work" 'tenancy, money, auth, deletion' "architect-pm-work keeps risk trigger list"

# 4. Owner additions (2026-12-30): sharpen, what-did-i-get-done, unslop.
for f in "$pm" "$pm_work" "$dispatch"; do
  assert_in_file "$f" skill sharpen
  has "$f" 'rawest source material' "$(basename "$f") sharpen names rawest source material"
  has "$f" 'external verification oracle' "$(basename "$f") sharpen names external verification oracle"
  has "$f" 'prototype experiment-settleable choices' "$(basename "$f") sharpen names prototyping experiment-settleable choices"
done

for f in "$elon" "$dispatch"; do
  assert_in_file "$f" skill what-did-i-get-done
  has "$f" 'real date/time range' "$(basename "$f") what-did-i-get-done names real date/time range"
  has "$f" '2 to 5 bullets' "$(basename "$f") what-did-i-get-done names 2 to 5 bullets"
  has "$f" 'merged team commits across active repos' "$(basename "$f") what-did-i-get-done includes Orca multi-repo overlay"
done

for f in "$elon" "$pm" "$csm" "$sales" "$muggle" "$bot_core"; do
  assert_in_file "$f" skill unslop
done

# 5. muggle.md unslop scope: own sentences only, exact screen words, all 7 finding fields complete.
has "$muggle" 'only to your own sentences' "muggle.md limits unslop to its own sentences"
has "$muggle" 'words copied from the screen stay exact verbatim' "muggle.md keeps screen words exact verbatim"
has "$muggle" 'all 7 finding fields stay complete' "muggle.md keeps all 7 finding fields complete"

# 6. support-bot-core.md keeps existing Reply voice rules and stricter rule wins.
for heading in '### Reply shape' '### AI identity' '### Taiwan wording' '### Upset or complaining customers'; do
  has "$bot_core" "$heading" "support-bot-core.md keeps $heading"
done
has "$bot_core" 'stricter rule wins' "support-bot-core.md states stricter rule wins"

# 7. Collapsed copies point at team.md and autonomous-run.md while keeping outcomes and unique commands.
for f in "$pm" "$dispatch" "$triage" "$fail_pm"; do
  has "$f" 'team.md' "$(basename "$f") Verify-existing-fix points to team.md"
  has "$f" 'Confirmed' "$(basename "$f") keeps Confirmed outcome"
  has "$f" 'Insufficient fix' "$(basename "$f") keeps Insufficient fix outcome"
  has "$f" 'Inconclusive' "$(basename "$f") keeps Inconclusive outcome"
  lacks "$f" 'verify baseline vs candidate' "$(basename "$f") drops repeated baseline vs candidate prose"
done

has "$pm" 'Work rules 6 and Pre-Dispatch Collision Gate' "architect-pm.md points collision gate to team.md"
has "$dispatch" 'Work rules 2 and Starts' "elon-dispatch.md points multi-lane fill to team.md"
has "$dispatch" 'Work rules 4 and Starts' "elon-dispatch.md points concurrency to team.md"
has "$dispatch" 'Work rules 6 and Pre-Dispatch Collision Gate' "elon-dispatch.md points collision gate to team.md"
assert_in_file "$dispatch" playbook autonomous-run
has "$dispatch" 'decisions.tsv' "elon-dispatch.md keeps decisions.tsv path"
has "$dispatch" '/show-me-your-work' "elon-dispatch.md keeps morning cross-family audit"

# 8. Size checks: role files use the word budget of role-word-budget.test.sh, so the two tests cannot disagree.
# support-bot-core.md is not a role file, so it keeps a byte cap (600 over its size at #3492).
role_budget="${ROLE_WORD_BUDGET:-800}"
# check_max_size <-w|-c> <file> <limit> <label>: -w counts words, -c counts bytes.
check_max_size() {
  local unit=$1 file=$2 limit=$3 label=$4 size
  size=$(wc "$unit" < "$file" | tr -d ' ')
  if [ "$size" -le "$limit" ]; then
    ok "$label ($size <= $limit)"
  else
    bad "$label ($size > $limit)"
  fi
}
check_max_size -w "$elon" "$role_budget" "elon.md within the word budget"
check_max_size -w "$csm" "$role_budget" "support-csm.md within the word budget"
check_max_size -w "$sales" "$role_budget" "sales-marketing.md within the word budget"
check_max_size -w "$muggle" "$role_budget" "muggle.md within the word budget"
check_max_size -c "$bot_core" 38344 "support-bot-core.md within the byte cap"

# 9. Failure paths: fixture listing statechart as a design skill, duplicate statechart, or missing skill must fail.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/bad-design-statechart.md" <<'EOF'
Core design discipline lives in `poteto-mode` (`principle-fix-root-causes`, `statechart`).
EOF
if ! check_statechart_guard "$tmp/bad-design-statechart.md"; then
  ok "failure path: rejects fixture listing statechart as a design skill"
else
  bad "failure path: accepted fixture listing statechart as a design skill"
fi

cat > "$tmp/dup-statechart.md" <<'EOF'
Use `statechart` (TLA+ and Lean 4 only).
Also check `statechart` (TLA+ and Lean 4 only).
EOF
if ! check_statechart_guard "$tmp/dup-statechart.md"; then
  ok "failure path: rejects fixture with more than one statechart mention"
else
  bad "failure path: accepted fixture with more than one statechart mention"
fi

mkdir -p "$tmp/skills/poteto-mode/playbooks"
printf 'Use `not-a-real-pm-skill`.\n' > "$tmp/missing-skill.md"
if ! check_skill_in_files "$tmp/skills" skill not-a-real-pm-skill "$tmp/missing-skill.md"; then
  ok "failure path: rejects fixture naming a skill with no SKILL.md"
else
  bad "failure path: accepted fixture naming a skill with no SKILL.md"
fi

# Each fixture check runs in a command substitution, so its expected FAIL stays out of the real count.
awk 'BEGIN { for (i = 0; i < 801; i++) printf "word " }' > "$tmp/big.md"
case "$(check_max_size -w "$tmp/big.md" 800 big)" in
  FAIL*) ok "failure path: rejects a role file over the word budget" ;;
  *) bad "failure path: accepted a role file over the word budget" ;;
esac
case "$(check_max_size -c "$tmp/big.md" 4004 big)" in
  FAIL*) ok "failure path: rejects a file over its byte cap" ;;
  *) bad "failure path: accepted a file over its byte cap" ;;
esac

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
