#!/usr/bin/env bash
# Every template role file stays within the team-audit word budget, keeps its key rules,
# and each docs/agents pointer it names exists in the template.
here=$(cd "$(dirname "$0")/../.." && pwd)
T="$here/templates/agent-team"
BUDGET="${ROLE_WORD_BUDGET:-800}"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }

check_role_budget() {
  local file=$1 limit=$2 n
  n=$(wc -w < "$file" | tr -d ' ')
  [ "$n" -le "$limit" ]
}

for f in "$T"/.claude/agents/*.md; do
  n=$(wc -w < "$f" | tr -d ' ')
  if check_role_budget "$f" "$BUDGET"; then ok "$(basename "$f") within budget ($n)"; else bad "$(basename "$f") $n words (budget $BUDGET)"; fi
done

# Moved detail must still be reachable: role file names the doc, the doc holds the detail.
has() { grep -qF -- "$2" "$1" && ok "$3" || bad "$3"; }
lacks() { grep -qF -- "$2" "$1" && bad "$3" || ok "$3"; }
has "$T/docs/agents/deploy-facts.md" 'Host preflight' "host preflight lives in deploy-facts"
has "$T/docs/agents/release-manager-work.md" 'Production job order' "release-manager-work holds the production job order pointer"
has "$T/docs/agents/release-manager-work.md" 'Host preflight' "release-manager-work still names host preflight"
lacks "$T/docs/agents/coordinator-operations.md" 'Small task method' "stale Grok Small task method removed from coordinator-operations"
lacks "$T/docs/agents/coordinator-operations.md" 'poteto-mode/playbooks/orchestrate.md' "dead orchestrate.md ref removed from coordinator-operations"
lacks "$T/.claude/agents/elon.md" 'orchestrate.md' "dead orchestrate.md ref removed from elon.md"
lacks "$T/docs/agents/team.md" 'WIP cap:' "obsolete WIP cap removed from team.md"
lacks "$T/docs/agents/persistent-memory-protocol.md" 'bun run lint' "bun run lint removed from persistent-memory-protocol.md"
lacks "$T/docs/agents/qa-sdet-execution.md" '<worktree>/.scratch/' "legacy scratch path removed from qa-sdet-execution.md"
for f in "$T/docs/agents/team.md" "$T/.claude/agents/ux-uat.md" "$T/.claude/agents/sales-marketing.md"; do
  lacks "$f" 'blueDevil' "$(basename "$f") does not hardcode blueDevil"
done

# Parser-locked lines must stay verbatim (#3178).
check_parser_locked() {
  local dir=$1
  grep -Fxq '* Production data: production holds only test data' "$dir/docs/agents/deploy-facts.md" || return 1
  grep -Fxq '* `team {{PROJECT_NAME}}`.' "$dir/docs/agents/team-facts.md" || return 1
}
check_parser_locked "$T" && ok "parser-locked lines preserved in deploy-facts.md and team-facts.md" || bad "parser-locked lines missing"

# FOR_AGENTS.md operational upgrades present (#3178).
has "$T/docs/agents/team.md" 'Pack vs project config boundary' "team.md defines pack vs project config boundary"
for f in "$T/docs/agents/triage-worker-brief.md" "$T/docs/agents/fail-to-pm-brief.md" "$T/.claude/agents/architect-pm.md" "$T/docs/agents/qa-sdet-execution.md" "$T/docs/agents/elon-dispatch.md"; do
  has "$f" 'Insufficient fix' "$(basename "$f") includes verify-existing-fix mode"
done
has "$T/docs/agents/qa-sdet-execution.md" 'read-only state cross-check' "qa-sdet-execution holds double repro and read-only cross-check"
has "$T/.claude/agents/qa-sdet.md" 'read-only state cross-check' "qa-sdet holds double repro and read-only cross-check"
has "$here/docs/agents/support-bot-core.md" 'Confident duplicate' "support-bot-core holds 4-tier dedupe"
has "$here/docs/agents/support-bot-core.md" 'Thread-coordinate freeze' "support-bot-core holds thread-coordinate freeze"
has "$T/docs/agents/elon-dispatch.md" 'decisions.tsv' "elon-dispatch holds overnight decisions.tsv"
has "$T/docs/agents/daily-run.md" 'decisions.tsv' "daily-run audits overnight decisions.tsv"
has "$T/docs/agents/daily-run.md" 'bot:sales-agent' "daily-run routes sales to bot:sales-agent"
lacks "$T/docs/agents/daily-run.md" 'sales-marketing' "daily-run has no stale sales-marketing ref"

# Rules that must survive the trim.
has "$T/.claude/agents/release-manager.md" 'A production rollback is a production deploy' "rm keeps rollback guard"
has "$T/.claude/agents/release-manager.md" 'Never invoke `bin/owner-approve.sh`' "rm keeps owner-approve guard"
has "$T/.claude/agents/release-manager.md" 'Never stop a process by name' "rm keeps kill guard"
has "$T/.claude/agents/elon.md" 'ship.sh' "elon keeps ship rule"
has "$T/docs/agents/engineering-integration.md" 'One writer per branch' "merge rules keep one writer rule"
has "$T/.claude/agents/elon.md" 'User decisions (' "elon keeps user decisions list"
has "$T/.claude/agents/elon.md" 'Traditional Chinese' "elon keeps owner language rule"

# Every docs/agents/<file>.md named in a role file exists, and team docs point at ~/dotfiles/templates/agent-team/docs/agents/.
for f in "$T"/.claude/agents/*.md; do
  for p in $(grep -oE '(~/dotfiles/(templates/agent-team/)?)?docs/agents/[a-z0-9-]+\.md' "$f" | sort -u); do
    rel=${p#"~/dotfiles/templates/agent-team/"}
    rel=${rel#"~/dotfiles/"}
    [ -f "$T/$rel" ] || [ -f "$here/$rel" ] || bad "$(basename "$f") names missing $rel"
    case "$rel" in
      docs/agents/issue-tracker.md|docs/agents/triage-labels.md|docs/agents/domain.md|docs/agents/team-facts.md|docs/agents/deploy-facts.md)
        [ "$p" = "$rel" ] && ok "$(basename "$f") keeps project path $rel" || bad "$(basename "$f") must keep project path $rel (got $p)" ;;
      *)
        # Dotfiles' own docs/agents files (not part of the template) keep the ~/dotfiles/ path.
        if [ "$p" = "~/dotfiles/$rel" ] && [ ! -f "$T/$rel" ] && [ -f "$here/$rel" ]; then ok "$(basename "$f") points at dotfiles $rel"; continue; fi
        [ "$p" = "~/dotfiles/templates/agent-team/$rel" ] && ok "$(basename "$f") points at template $rel" || bad "$(basename "$f") points at project $p instead of ~/dotfiles/templates/agent-team/$rel" ;;
    esac
  done
done

# Every skill in templates/agent-team/.agents/skills/ points at ~/dotfiles/templates/agent-team/docs/agents/<file> for the 9 team docs.
if grep -rnE '(^|[^/])docs/agents/(team|coordinator-operations|engineering-integration|architect-pm-work|elon-dispatch|qa-sdet-execution|release-manager-work|persistent-memory-protocol|pstack-attribution)\.md' "$T/.agents/skills" >/dev/null; then
  bad "template skills still point at project copies of team docs"
else
  ok "template skills point at ~/dotfiles/templates/agent-team/docs/agents/ for team docs"
fi

# Adoption seeds only team-facts.md and deploy-facts.md under docs/agents/ (preserving existing files) and copies no team docs.
A=$(mktemp -d); trap 'rm -rf "$A"' EXIT
mkdir -p "$A/proj/docs/agents"; echo "# project owned" > "$A/proj/docs/agents/deploy-facts.md"
git -C "$A/proj" init -q
DOTFILES="$here" bash "$here/script/agent-team.sh" project "$A/proj" --project-name acme >/dev/null 2>&1
[ -f "$A/proj/docs/agents/team-facts.md" ] && [ "$(cat "$A/proj/docs/agents/deploy-facts.md")" = "# project owned" ] \
  && ok "adoption seeds team-facts.md and preserves deploy-facts.md" \
  || bad "adoption failed to seed team-facts.md or preserve deploy-facts.md"
# agent-team.sh syncs team.md, elon-dispatch.md and release-manager-work.md into projects (TEMPLATE_SYNC_FILES); the rest stay in the template.
for d in coordinator-operations.md engineering-integration.md architect-pm-work.md qa-sdet-execution.md persistent-memory-protocol.md pstack-attribution.md; do
  [ ! -e "$A/proj/docs/agents/$d" ] && ok "adoption does not copy $d" || bad "adoption still copies $d into project docs/agents/"
done
has "$T/docs/agents/coordinator-operations.md" 'Production job order' "template coordinator-operations holds the production job order"
has "$T/docs/agents/release-manager-work.md" 'coordinator-operations.md`, Production job order' "release-manager-work points the job order at coordinator-operations"
has "$T/.claude/agents/release-manager.md" '~/dotfiles/templates/agent-team/docs/agents/release-manager-work.md' "release-manager role file points at template release-manager-work"
has "$T/.claude/agents/qa-sdet.md" '~/dotfiles/templates/agent-team/docs/agents/qa-sdet-execution.md' "qa-sdet role file points at template qa-sdet-execution"
has "$T/.claude/agents/fullstack-dev.md" '## Self-check' "fullstack-dev keeps the Self-check line"
has "$T/.claude/agents/fullstack-dev.md" 'boundary tests' "fullstack-dev keeps the pre-PR boundary scan"
has "$T/.claude/agents/fullstack-dev.md" 'Class: mechanical' "fullstack-dev follows the review Class line"
# #2855: real UI proof and honest errors.
has "$T/.claude/agents/fullstack-dev.md" 'lazy-test' "fullstack-dev follows the lazy-test class"
has "$T/.claude/agents/fullstack-dev.md" 'A pure helper test NEVER proves a control' "fullstack-dev bans helper only UI proof"
has "$T/.claude/agents/fullstack-dev.md" 'empty or invalid state' "fullstack-dev taps the empty or invalid state"
has "$T/.claude/agents/fullstack-dev.md" 'No Lying Errors' "fullstack-dev bans lying errors"
has "$T/.claude/agents/fullstack-dev.md" 'negative-path test per cause' "fullstack-dev tests each failure cause"
# #2878: the muggle walks and qa-sdet scripts and stages, so the front door rules sit with those two. ux-uat walks nothing.
has "$T/.claude/agents/qa-sdet.md" 'Walk the Real Front Door' "qa-sdet scripts the real front door"
has "$T/.claude/agents/qa-sdet.md" 'UITestStub' "qa-sdet never relies on stubs alone"
for r in muggle qa-sdet; do
  has "$T/.claude/agents/$r.md" 'signed out' "$r starts a lane signed out"
done
has "$T/.claude/agents/muggle.md" 'Never ask for a token, a test login or a shortcut' "muggle takes no shortcut past sign-in"
has "$T/.claude/agents/muggle.md" 'zero findings means look again' "muggle distrusts a clean walk"
has "$T/.claude/agents/muggle.md" 'never straight to GitHub' "muggle files nothing itself"
has "$T/.claude/agents/muggle.md" '200k' "muggle documents the 200k context cap"
has "$T/.claude/agents/muggle.md" 'orca emulator wait --label' "muggle prefers emulator wait over sleep"
has "$T/.claude/agents/muggle.md" 'agent-browser wait <selector>' "muggle prefers browser wait over sleep"
has "$T/.claude/agents/muggle.md" 'snapshot -i -c' "muggle copies words from ax or snapshot"
has "$T/.claude/agents/muggle.md" '<seq>-<unit>-<screen>.png' "muggle uses neutral screenshot filenames"
has "$T/.claude/agents/muggle.md" 'No mid-typing screenshots' "muggle skips mid-typing screenshots"
lacks "$T/.claude/agents/ux-uat.md" 'UI-WALK-MOBILE' "ux-uat posts no retired walk token"
has "$T/.claude/agents/ux-uat.md" 'Walk a live build or post `UX-UI-WALK`' "ux-uat is told it walks no live build"
# Every role carries its own anti-laziness line.
while IFS='|' read -r r line; do
  has "$T/.claude/agents/$r.md" "$line" "$r holds: $line"
done <<'ROLES'
elon|Challenge lazy band-aids
architect-pm|Never specify brute force by default
fullstack-dev|Reject blind polling and band-aids
ux-uat|Skeptical owner mindset
qa-sdet|Heavy and slow data
sales-marketing|Start from real merchant pain
secops-finops|Waste is a defect
release-manager|Verify the real artifact users receive
support-csm|Never hand out a workaround alone
ROLES
W="$here/.agents/skills/ux-ui-walk/SKILL.md"
has "$W" 'Error-Message Fact-Check Gate' "ux-ui-walk holds the error fact check"
has "$W" 'P1 Trust Defect' "ux-ui-walk makes a lying error a P1 HOLD"
has "$W" 'Real-Merchant Edit Torture' "ux-ui-walk holds the edit torture"
has "$W" 'mode: delta' "ux-ui-walk verdict carries the mode"
has "$W" 'platform: web' "ux-ui-walk verdict carries the platform"
has "$W" 'any confirmed confusion on a changed screen' "ux-ui-walk holds on confusion on a changed screen (5B)"
has "$W" 'Warnings never block' "ux-ui-walk reports warnings without blocking"
lacks "$W" 'UI-WALK-MOBILE: PASS' "ux-ui-walk posts no separate mobile token"
has "$W" 'existing confirmed booking' "ux-ui-walk cross-edits a confirmed booking"
has "$W" '20 seconds' "ux-ui-walk holds an edit dialog open"
has "$W" 'just because an error appeared' "ux-ui-walk never passes on an error alone"
has "$W" 'signed out' "ux-ui-walk starts signed out"
for q in 'Q1 Real user from zero' 'Q2 Honest reaction' 'Q3 Annoyance' "Q4 Owner's 5 seconds" 'exact buttons tapped' 'No Lying Errors:'; do
  has "$T/docs/agents/quality-gates.md" "$q" "quality-gates holds: $q"
done
for f in "$T"/.claude/agents/{fullstack-dev,ux-uat,qa-sdet}.md "$W"; do
  has "$f" '~/dotfiles/templates/agent-team/docs/agents/quality-gates.md' "$(basename "$f") points at the four questions"
done
has "$T/.claude/agents/ux-uat.md" 'zero friction notes' "ux-uat.md distrusts a clean PASS"
has "$W" 'zero friction notes' "ux-ui-walk distrusts a clean PASS"
has "$W" 'the test passed' "ux-ui-walk never defends bad UX"
# #2858 / #3178: team.md holds canonical No Silent Spec Overwrite (including superseded baseline); roles point to it.
has "$T/docs/agents/team.md" 'No Silent Spec Overwrite' "team.md holds No Silent Spec Overwrite"
has "$T/docs/agents/team.md" 'superseded baseline' "team.md deletes a superseded baseline"
for f in "$T"/.claude/agents/{fullstack-dev,ux-uat}.md; do
  has "$f" 'No Silent Spec Overwrite' "$(basename "$f") points to No Silent Spec Overwrite"
done
has "$T/docs/agents/team.md" 'before and after screenshots' "team.md asks for before and after hero screenshots"
has "$T/docs/agents/team.md" 'Class: mechanical' "team.md Redesign row follows the review Class line"
has "$T/.claude/agents/qa-sdet.md" 'every fix as its own' "qa-sdet keeps the full FAIL list"
has "$T/docs/agents/engineering-integration.md" 'even a new spec no worker could run' "merge rules keep rerun of a new spec"
has "$T/docs/agents/team.md" 'team-facts.md` only' "template team.md says project differences go in team-facts.md only"
has "$T/docs/agents/team-facts.md" 'team-facts.md` only' "template team-facts.md says project differences go in team-facts.md only"

# #3247: pstack adoption in team.md, fullstack-dev.md, qa-sdet, ORCA-ADAPTER.md and opening-a-pr.md.
has "$T/docs/agents/team.md" 'Adopt existing first (pstack)' "team.md holds Adopt existing first rule"
has "$T/docs/agents/team.md" 'unslop' "team.md holds shared unslop rule"
has "$T/docs/agents/team.md" 'Verify-existing-fix mode' "team.md holds canonical Verify-existing-fix mode"
has "$T/docs/agents/team.md" 'verify-this' "team.md Verify-existing-fix points at verify-this"
has "$T/docs/agents/team.md" 'Duplicate producer' "team.md holds Duplicate producer class"
has "$T/docs/agents/team.md" 'Dropped source field' "team.md holds Dropped source field class"
has "$T/docs/agents/team.md" 'Orphaned downstream reference' "team.md holds Orphaned downstream reference class"
has "$T/docs/agents/team.md" '.agents/skills/poteto-mode/playbooks/visual-parity.md' "team.md No Silent Spec Overwrite points at visual-parity.md"
grep '^| \*\*Strikes:\*\*' "$T/docs/agents/team.md" | grep -qF 'principle-attack-the-premise' \
  && ok "team.md Strikes row wires principle-attack-the-premise on Strike 2" \
  || bad "team.md Strikes row missing principle-attack-the-premise"
lacks "$T/docs/agents/team.md" '40 to 60 lines' "team.md removes repeated 40 to 60 lines"
lacks "$T/.claude/agents/fullstack-dev.md" '40 to 60 lines' "fullstack-dev.md removes repeated 40 to 60 lines"

for tok in \
  '.agents/skills/tdd/SKILL.md' 'architect' 'typescript-best-practices' 'fix-merge-conflicts' 'blast-radius' \
  'principle-type-system-discipline' 'principle-boundary-discipline' 'principle-make-operations-idempotent' \
  'principle-migrate-callers-then-delete-legacy-apis' 'principle-model-the-domain' 'principle-build-the-lever' \
  'principle-foundational-thinking' 'principle-minimize-reader-load' 'principle-fix-root-causes' \
  'principle-explain-the-number' 'principle-laziness-protocol' 'principle-prove-it-works' \
  'principle-test-behavior-not-implementation' 'principle-attack-the-premise' 'make-pr-easy-to-review' \
  '.agents/skills/poteto-mode/playbooks/perf-issue.md' '.agents/skills/poteto-mode/playbooks/hillclimb.md' \
  '.agents/skills/poteto-mode/playbooks/authoring-a-skill.md' '.agents/skills/poteto-mode/playbooks/visual-parity.md' \
  'Pre-PR Step-Back scan' 'e2e/' 'source vs saved fields' 'producer'; do
  has "$T/.claude/agents/fullstack-dev.md" "$tok" "fullstack-dev.md holds $tok"
done

for tok in \
  'blast-radius' 'principle-build-the-lever' 'principle-explain-the-number' \
  '.agents/skills/poteto-mode/playbooks/trace-forensics.md' \
  'Blocking carelessness classes' 'principle-attack-the-premise'; do
  has "$T/.claude/agents/qa-sdet.md" "$tok" "qa-sdet.md holds $tok"
done
has "$T/docs/agents/qa-sdet-execution.md" 'verify-this' "qa-sdet-execution.md points Verify-existing-fix at verify-this"
lacks "$T/docs/agents/qa-sdet-execution.md" 'baseline vs candidate' "qa-sdet-execution.md drops repeated baseline vs candidate prose"
has "$T/docs/agents/qa-sdet-execution.md" 'Verdict: PASS|PASS+NOTES|FAIL' "qa-sdet-execution.md keeps Verdict format"

OA="$T/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
OP="$T/.agents/skills/orca-adapter/playbooks/opening-a-pr.md"
has "$OP" 'make-pr-easy-to-review' "opening-a-pr overlay names make-pr-easy-to-review"
has "$OP" 'no History Cleanup, interactive rebase or force push' "opening-a-pr overlay bans history rewrite on agent branches"
for tok in 'make-pr-easy-to-review' 'what-did-i-get-done' 'thermo-nuclear-code-quality-review' '40 to 60 lines'; do
  has "$OA" "$tok" "ORCA-ADAPTER.md holds $tok"
done

# #3257: explicit deslop/unslop PR split and plain muggle-readable app release notes.
check_unslop_rules() {
  local dir=$1 op rm sm f
  op="$dir/.agents/skills/orca-adapter/playbooks/opening-a-pr.md"
  rm="$dir/.claude/agents/release-manager.md"
  sm="$dir/.claude/agents/sales-marketing.md"
  grep -F -- '`deslop`' "$op" | grep -qF -- 'code diff' || return 1
  grep -F -- '`unslop`' "$op" | grep -qF -- 'PR description' || return 1
  grep -F -- '`unslop`' "$op" | grep -qF -- 'changelog.d/' || return 1
  for f in "$rm" "$sm"; do
    grep -F -- "What's New" "$f" | grep -qF -- 'App Store' || return 1
    grep -F -- "What's New" "$f" | grep -qF -- 'Google Play' || return 1
    grep -F -- "What's New" "$f" | grep -qF -- 'plain everyday words' || return 1
    grep -F -- "What's New" "$f" | grep -qF -- 'muggle' || return 1
    grep -F -- "What's New" "$f" | grep -qF -- 'engineering jargon' || return 1
    grep -F -- "What's New" "$f" | grep -qF -- 'ticket numbers' || return 1
    grep -F -- "What's New" "$f" | grep -qF -- '`unslop`' || return 1
  done
}
check_unslop_rules "$T" \
  && ok "opening-a-pr, release-manager and sales-marketing wire deslop/unslop and muggle-readable release notes" \
  || bad "opening-a-pr, release-manager or sales-marketing missing deslop/unslop or muggle-readable release notes"

# Every principle-* name and poteto-mode/playbooks/<file> path in template roles and team docs must exist.
check_pstack_refs() {
  local dir=$1 skills_dir=$2 bad_found=0 f name pb
  for f in "$dir"/.claude/agents/*.md "$dir"/docs/agents/*.md; do
    [ -f "$f" ] || continue
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      if [ ! -f "$skills_dir/$name/SKILL.md" ]; then
        bad_found=1
      fi
    done < <(grep -oE 'principle-[a-z0-9]+(-[a-z0-9]+)*' "$f" | sort -u || true)
    while IFS= read -r pb; do
      [ -n "$pb" ] || continue
      if [ ! -f "$skills_dir/poteto-mode/playbooks/$pb" ]; then
        bad_found=1
      fi
    done < <(grep -oE 'poteto-mode/playbooks/[a-z0-9-]+(\.[a-z0-9-]+)*' "$f" | sed 's|^poteto-mode/playbooks/||' | sort -u || true)
  done
  [ "$bad_found" -eq 0 ]
}
check_pstack_refs "$T" "$T/.agents/skills" \
  && ok "all principle-* names and poteto-mode/playbooks/ paths resolve to files" \
  || bad "missing principle-* skill or poteto-mode/playbooks/ file"

# Failure-path proofs (#3178, #3247): over-budget role file, missing parser-locked lines, and missing pstack refs must fail.
mkdir -p "$A/fail-role" "$A/fail-tpl/docs/agents" "$A/fail-pstack-p/.claude/agents" "$A/fail-pstack-pb/docs/agents"
awk 'BEGIN { for (i = 0; i < 805; i++) printf "word " }' > "$A/fail-role/big.md"
! check_role_budget "$A/fail-role/big.md" "$BUDGET" && ok "failure path: role over budget fails" || bad "failure path: role over budget passed"
grep -vFx '* Production data: production holds only test data' "$T/docs/agents/deploy-facts.md" > "$A/fail-tpl/docs/agents/deploy-facts.md"
cp "$T/docs/agents/team-facts.md" "$A/fail-tpl/docs/agents/team-facts.md"
! check_parser_locked "$A/fail-tpl" && ok "failure path: missing Production data line fails" || bad "failure path: missing Production data line passed"
cp "$T/docs/agents/deploy-facts.md" "$A/fail-tpl/docs/agents/deploy-facts.md"
grep -vFx '* `team {{PROJECT_NAME}}`.' "$T/docs/agents/team-facts.md" > "$A/fail-tpl/docs/agents/team-facts.md"
! check_parser_locked "$A/fail-tpl" && ok "failure path: missing team shortcut line fails" || bad "failure path: missing team shortcut line passed"
printf 'Use `principle-not-a-real-skill` here.\n' > "$A/fail-pstack-p/.claude/agents/fake.md"
! check_pstack_refs "$A/fail-pstack-p" "$T/.agents/skills" && ok "failure path: made-up principle name rejected" || bad "failure path: made-up principle name passed"
printf 'See `.agents/skills/poteto-mode/playbooks/not-a-real-playbook.md`.\n' > "$A/fail-pstack-pb/docs/agents/fake.md"
! check_pstack_refs "$A/fail-pstack-pb" "$T/.agents/skills" && ok "failure path: made-up playbook path rejected" || bad "failure path: made-up playbook path passed"

# #3257 negative paths: removing unslop from opening-a-pr.md, release-manager.md or sales-marketing.md must fail.
for rel in \
  ".agents/skills/orca-adapter/playbooks/opening-a-pr.md" \
  ".claude/agents/release-manager.md" \
  ".claude/agents/sales-marketing.md"; do
  U="$A/fail-unslop-$(basename "$rel" .md)"
  mkdir -p "$U/.agents/skills/orca-adapter/playbooks" "$U/.claude/agents"
  cp "$T/.agents/skills/orca-adapter/playbooks/opening-a-pr.md" "$U/.agents/skills/orca-adapter/playbooks/opening-a-pr.md"
  cp "$T/.claude/agents/release-manager.md" "$U/.claude/agents/release-manager.md"
  cp "$T/.claude/agents/sales-marketing.md" "$U/.claude/agents/sales-marketing.md"
  sed 's/unslop//g' "$T/$rel" > "$U/$rel"
  ! check_unslop_rules "$U" \
    && ok "failure path: removing unslop from $(basename "$rel") fails" \
    || bad "failure path: removing unslop from $(basename "$rel") passed"
done

echo "pass=$pass fail=$fail"; [ "$fail" -eq 0 ]
