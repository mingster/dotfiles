#!/usr/bin/env bash
# Every template role file stays within the team-audit word budget, keeps its key rules,
# and each docs/agents pointer it names exists in the template.
here=$(cd "$(dirname "$0")/../.." && pwd)
T="$here/templates/agent-team"
BUDGET="${ROLE_WORD_BUDGET:-800}"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }

for f in "$T"/.claude/agents/*.md; do
  n=$(wc -w < "$f" | tr -d ' ')
  if [ "$n" -le "$BUDGET" ]; then ok "$(basename "$f") within budget ($n)"; else bad "$(basename "$f") $n words (budget $BUDGET)"; fi
done

# Moved detail must still be reachable: role file names the doc, the doc holds the detail.
has() { grep -qF -- "$2" "$1" && ok "$3" || bad "$3"; }
lacks() { grep -qF -- "$2" "$1" && bad "$3" || ok "$3"; }
has "$T/docs/agents/deploy-facts.md" 'Host preflight' "host preflight lives in deploy-facts"
has "$T/docs/agents/release-manager-work.md" 'Production job order' "release-manager-work holds the production job order pointer"
has "$T/docs/agents/coordinator-operations.md" 'Small task method' "small task method lives in coordinator-operations"
has "$T/docs/agents/release-manager-work.md" 'Host preflight' "release-manager-work still names host preflight"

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
# #2858: a theme or refactor approval never silently overwrites an approved screen spec.
for f in "$T"/docs/agents/team.md "$T"/.claude/agents/{fullstack-dev,ux-uat}.md; do
  has "$f" 'No Silent Spec Overwrite' "$(basename "$f") holds No Silent Spec Overwrite"
  has "$f" 'superseded baseline' "$(basename "$f") deletes a superseded baseline"
done
has "$T/docs/agents/team.md" 'before and after screenshots' "team.md asks for before and after hero screenshots"
has "$T/docs/agents/team.md" 'Class: mechanical' "team.md Redesign row follows the review Class line"
has "$T/.claude/agents/qa-sdet.md" 'every fix as its own' "qa-sdet keeps the full FAIL list"
has "$T/docs/agents/engineering-integration.md" 'even a new spec no worker could run' "merge rules keep rerun of a new spec"
has "$T/docs/agents/coordinator-operations.md" '{{PROJECT_NAME}}/<lane>' "small task method keeps the project placeholder"
has "$T/docs/agents/team.md" 'team-facts.md` only' "template team.md says project differences go in team-facts.md only"
has "$T/docs/agents/team-facts.md" 'team-facts.md` only' "template team-facts.md says project differences go in team-facts.md only"

echo "pass=$pass fail=$fail"; [ "$fail" -eq 0 ]
