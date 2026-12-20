#!/usr/bin/env bash
# Tests for team-audit.sh against a fake dotfiles tree and a fake project.
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
D="$tmp/dotfiles" P="$tmp/proj"

setup() { # a clean dotfiles tree and a project synced from it
  rm -rf "$D" "$P"
  mkdir -p "$D/script" "$D/templates/agent-team/.claude/agents" "$D/templates/agent-team/.agents/skills/elon" \
           "$D/.agents/skills/orca-team" "$P/.claude/agents" "$P/docs/agents"
  # Stand-in for agent-team.sh: records its arguments, and fails ("drift") when a team skill was hand edited.
  cat > "$D/script/agent-team.sh" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "${AGENT_TEAM_CALLS:-/dev/null}"
[ "$1" = "check" ] || exit 2
if grep -rqs 'hand edit' "$2/.agents/skills"; then echo "drift: $2/.agents/skills"; exit 1; fi
EOS
  printf -- '---\nname: elon\ndescription: Elon protocol.\n---\n\nThe Tech Lead pushes and merges.\n' > "$D/templates/agent-team/.agents/skills/elon/SKILL.md"
  printf -- '---\nname: orca-team\ndescription: Orca workers.\n---\n' > "$D/.agents/skills/orca-team/SKILL.md"
  for h in worker-panes.sh worker-pane.sh worker-pane-close.sh worker-pane-retry.sh worker-watch.sh role-colors.tsv; do
    touch "$D/.agents/skills/orca-team/$h"
  done
  printf '{"version": 3, "skills": {"orca-cli": {"source": "stablyai/orca"}}}\n' > "$D/.agents/.skill-lock.json"
  printf -- '---\nname: tech-lead\n---\nYou integrate branches and report to Elon.\n' > "$P/.claude/agents/tech-lead.md"
  printf 'The Tech Lead merges every PR.\n' > "$P/docs/agents/team.md"
  mkdir -p "$P/.agents/skills/elon"; cp "$D/templates/agent-team/.agents/skills/elon/SKILL.md" "$P/.agents/skills/elon/"
  mkdir -p "$D/.agents/skills/tdd"; printf -- '---\nname: tdd\ndescription: Test first.\n---\n' > "$D/.agents/skills/tdd/SKILL.md"
  GH_FAIL="" GH_READY="[]"; : > "$GH_CALLS"
}

# Fake gh on PATH. Every call is appended to $GH_CALLS as one line. issue list --label ready-for-agent prints $GH_READY;
# api graphql and the month's issue list print the fixtures; GH_FAIL makes every call fail.
fx="$here/tests/fixtures"
export GH_CALLS="$tmp/gh-calls" GH_FX="$fx"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOS'
#!/usr/bin/env bash
echo "$*" | tr '\n' ' ' >> "$GH_CALLS"; echo >> "$GH_CALLS"
[ -n "$GH_FAIL" ] && exit 1
case "$1 $2" in
  "api graphql") cat "$GH_FX/team-audit-graphql.json" ;;
  "issue list") case " $* " in *" --label ready-for-agent "*) printf '%s' "$GH_READY" ;; *) cat "$GH_FX/team-audit-issues.json" ;; esac ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

withremote() { ( cd "$P" && git init -q && git remote add origin https://github.com/acme/project-alpha.git ); }
commit() { # <repo> <message>: commit everything with a fixed identity
  ( cd "$1" && git add -A && git -c user.name=t -c user.email=t@t commit -qm "$2" )
}

pass=0; fail=0
check() { # name expected_exit output_regex
  out=$(DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1); code=$?
  if [ "$code" = "$2" ] && echo "$out" | grep -qE "$3"; then pass=$((pass+1)); echo "ok   $1"
  else fail=$((fail+1)); echo "FAIL $1 (exit $code)"; echo "$out"; fi
}

setup
check "clean tree passes" 0 'team-audit: clean'

setup; echo 'When a review passes, the Tech Lead merges it.' >> "$P/docs/agents/team.md"
check "lead merging is allowed" 0 'team-audit: clean'

setup; echo 'sales pushes its branch.' >> "$P/docs/agents/team.md"
check "sales pushing is allowed" 0 'team-audit: clean'

setup; echo 'Then release-manager opens the PR.' >> "$P/.claude/agents/tech-lead.md"
check "a role opening a PR is allowed" 0 'team-audit: clean'

setup; echo 'fullstack-dev merges the PR.' >> "$P/docs/agents/team.md"
check "implementation worker merging a PR is banned" 1 'FINDING wording: .*team.md'

setup; echo 'release-manager merges the PR.' >> "$P/docs/agents/team.md"
check "release-manager merging a PR is banned" 1 'FINDING wording: .*team.md'

setup; echo 'Workers open a PR and merge it when checks pass.' >> "$P/docs/agents/team.md"
check "open a PR and merge it is banned" 1 'FINDING wording: .*team.md'

setup; echo 'fullstack-dev merges `main` into the branch.' >> "$P/docs/agents/team.md"
check "merging main into a branch is allowed" 0 'team-audit: clean'

setup; echo 'Keep task_plan.md current.' >> "$P/docs/agents/team.md"
check "task_plan ledger is banned" 1 'FINDING wording: .*task_plan'

setup; echo 'Run orca claude-teams for panes.' >> "$P/docs/agents/team.md"
check "old pane layout is banned" 1 'FINDING wording: .*claude-teams'

setup; echo 'Model routing uses orca claude-teams for dispatch.' >> "$P/.claude/model-routing.md"
check "legacy orca claude-teams wording is banned in model-routing" 1 'FINDING wording: .*model-routing.md'

# A model name like 'gpt-6-luna' is never a wording violation; removing the
# BANNED entry that guarded this would make the test below fail.
setup; mkdir -p "$P/.claude"; echo 'route: gpt-6-luna' >> "$P/.claude/model-routing.md"
check "gpt-6-luna in model-routing is not a wording finding" 0 'team-audit: clean'

setup; echo 'Wait with `check --wait --types worker_done,escalation --timeout-ms 900000`.' >> "$P/docs/agents/team.md"
check "a wait filter without status is banned" 1 'FINDING wording: .*team.md'

setup; echo 'Wait with `check --wait --types worker_done,escalation,status --timeout-ms 900000`.' >> "$P/docs/agents/team.md"
check "a wait filter with status is allowed" 0 'team-audit: clean'

setup; echo 'The lead merges it. <!-- team-audit: allow -->' >> "$P/docs/agents/team.md"
check "allow comment opts a line out" 0 'team-audit: clean'

setup; echo 'hand edit' >> "$P/.agents/skills/elon/SKILL.md"
check "hand edited team skill fails the sync check" 1 'FINDING sync: '

setup; export AGENT_TEAM_CALLS="$tmp/calls"; : > "$AGENT_TEAM_CALLS"
check "clean tree runs agent-team.sh check" 0 'team-audit: clean'
if grep -qxF "check $P" "$AGENT_TEAM_CALLS"; then pass=$((pass+1)); echo "ok   sync check calls agent-team.sh check <project>"
else fail=$((fail+1)); echo "FAIL sync check calls agent-team.sh check <project>"; fi
unset AGENT_TEAM_CALLS

# a project root that resolves to DOTFILES (here via symlink) skips the sync check only
setup; ln -s "$D" "$tmp/dotfiles-link"; export AGENT_TEAM_CALLS="$tmp/calls"; : > "$AGENT_TEAM_CALLS"
out=$(DOTFILES="$D" "$here/team-audit.sh" "$tmp/dotfiles-link" "$P" 2>&1); rc=$?
if [ "$rc" = 0 ] && echo "$out" | grep -q 'team-audit: clean'; then pass=$((pass+1)); echo "ok   DOTFILES project root exits clean"
else fail=$((fail+1)); echo "FAIL DOTFILES project root exits clean"; echo "$out"; fi
if grep -qxF "check $P" "$AGENT_TEAM_CALLS" && ! grep -qxF "check $tmp/dotfiles-link" "$AGENT_TEAM_CALLS" && ! grep -qxF "check $D" "$AGENT_TEAM_CALLS"; then pass=$((pass+1)); echo "ok   sync check skips DOTFILES, still checks other projects"
else fail=$((fail+1)); echo "FAIL sync check skips DOTFILES, still checks other projects"; cat "$AGENT_TEAM_CALLS"; fi
unset AGENT_TEAM_CALLS

# TEAM_AUDIT_RUN_METRICS=1 runs script/team-audit-metrics.ts --repo <owner/name> (fake bun, no network)
cat > "$tmp/bin/bun" <<'EOS'
#!/usr/bin/env bash
echo "bun-called $*"
EOS
chmod +x "$tmp/bin/bun"
setup; withremote
mout=$(TEAM_AUDIT_RUN_METRICS=1 DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1)
if echo "$mout" | grep -qE 'bun-called .*/script/team-audit-metrics\.ts --repo acme/project-alpha$'; then pass=$((pass+1)); echo "ok   metrics run with --repo from the origin remote"
else fail=$((fail+1)); echo "FAIL metrics run with --repo from the origin remote"; echo "$mout"; fi
setup; withremote
mout=$(DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1)
if echo "$mout" | grep -q 'bun-called'; then fail=$((fail+1)); echo "FAIL metrics are off by default"
else pass=$((pass+1)); echo "ok   metrics are off by default"; fi
rm -f "$tmp/bin/bun"

setup; yes word | head -900 | tr '\n' ' ' >> "$P/.claude/agents/tech-lead.md"
check "role file over budget" 1 'FINDING budget: .*tech-lead.md: 9[0-9][0-9] words'

setup; mkdir -p "$D/.agents/skills/bare"; printf -- '---\nname: bare\n---\n' > "$D/.agents/skills/bare/SKILL.md"
check "skill without description" 1 'FINDING skills: .*bare/SKILL.md: no description'

setup; printf '{"version": 3, "skills": {"orchestration": {"source": "stablyai/orca"}}}\n' > "$D/.agents/.skill-lock.json"
check "official orchestration may be tracked" 0 'team-audit: clean'

setup; printf '{"version": 3, "skills": {"orca-team": {"source": "stablyai/orca"}}}\n' > "$D/.agents/.skill-lock.json"
check "lock tracking our orca-team" 1 'FINDING skills: .*tracks orca-team'

setup; rm "$D/.agents/skills/orca-team/worker-panes.sh"
check "missing orca-team helper" 1 'FINDING skills: missing .*worker-panes.sh'

setup; rm "$D/.agents/skills/orca-team/worker-pane-retry.sh"
check "missing pane retry helper" 1 'FINDING skills: missing .*worker-pane-retry.sh'

setup; printf -- '---\nname: dev\nskills: [tdd, orchestration]\n---\nbody\n' > "$D/templates/agent-team/.claude/agents/dev.md"
check "role skills all present" 0 'team-audit: clean'

setup; printf -- '---\nname: dev\nskills: [tdd, nosuch]\n---\nbody\n' > "$P/.claude/agents/dev.md"
check "role names a skill that does not exist" 1 'FINDING skills: .*dev.md: skills: names nosuch'

setup; mkdir -p "$P/.agents/skills/local"; printf -- '---\nname: local\ndescription: x\n---\n' > "$P/.agents/skills/local/SKILL.md"
printf -- '---\nname: dev\nskills: [local]\n---\nbody\n' > "$P/.claude/agents/dev.md"
check "role may name a project skill" 0 'team-audit: clean'

# labels: one gh issue list per project with an origin
setup; withremote; GH_READY='[{"number":5,"labels":[{"name":"ready-for-agent"},{"name":"bug"}]}]'; export GH_READY
check "ready issue without a conflicting label passes" 0 'team-audit: clean'
if [ "$(grep -c '^issue list' "$GH_CALLS")" = 1 ] && ! grep -qv '^issue list' "$GH_CALLS"; then pass=$((pass+1)); echo "ok   labels check makes one gh call and no upstream polling"
else fail=$((fail+1)); echo "FAIL labels check gh calls"; cat "$GH_CALLS"; fi

setup; withremote; GH_READY='[{"number":6,"labels":[{"name":"ready-for-agent"},{"name":"blocked"}]}]'; export GH_READY
check "ready-for-agent with blocked is a label conflict" 1 '^FINDING labels: acme/project-alpha#6 has ready-for-agent and blocked$'

setup; withremote; GH_FAIL=1; export GH_FAIL
check "gh failure on labels is a warning, not a finding" 0 'WARN labels'
unset GH_FAIL

# Acceptance: no drift exits 0; a role to skill mismatch plus a label conflict exits 1 naming both.
setup; withremote
check "fixture with no drift exits 0" 0 'team-audit: clean'
setup; withremote; printf -- '---\nname: dev\nskills: [nosuch]\n---\nbody\n' > "$P/.claude/agents/dev.md"
GH_READY='[{"number":7,"labels":[{"name":"ready-for-agent"},{"name":"blocked"}]}]'; export GH_READY
out=$(DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1); code=$?
if [ "$code" = 1 ] && echo "$out" | grep -q 'FINDING skills: .*names nosuch' && echo "$out" | grep -q 'FINDING labels: acme/project-alpha#7 has ready-for-agent and blocked' \
   && echo "$out" | grep -q 'team-audit: 2 finding(s)'; then pass=$((pass+1)); echo "ok   mismatch and label conflict exit 1 naming both"
else fail=$((fail+1)); echo "FAIL mismatch and label conflict (exit $code)"; echo "$out"; fi
GH_READY="[]"

# receipt: role commits need Owner-approved:, counted after the baseline sha
setup; ( cd "$D" && git init -q ); commit "$D" base
printf -- '---\nname: dev\n---\nbody\n' > "$D/templates/agent-team/.claude/agents/dev.md"; commit "$D" "edit dev role"
check "role commit without a receipt is a finding" 1 'FINDING receipt: .*touches templates/agent-team/.claude/agents without an Owner-approved: trailer \(edit dev role\)'
base=$(git -C "$D" rev-parse HEAD)
out=$(ROLE_RECEIPT_BASE="0000000 $base" DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1); code=$?
if [ "$code" = 0 ]; then pass=$((pass+1)); echo "ok   commits up to the baseline sha are not read"
else fail=$((fail+1)); echo "FAIL baseline sha (exit $code)"; echo "$out"; fi
echo more >> "$D/templates/agent-team/.claude/agents/dev.md"
( cd "$D" && git add -A && git -c user.name=t -c user.email=t@t commit -qm "approved edit" -m "Owner-approved: yes" )
echo again >> "$D/templates/agent-team/.claude/agents/dev.md"; commit "$D" "unapproved edit"
out=$(ROLE_RECEIPT_BASE="$base" DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1); code=$?
if [ "$code" = 1 ] && echo "$out" | grep -q '(unapproved edit)$' && [ "$(echo "$out" | grep -c '^FINDING receipt')" = 1 ]; then
  pass=$((pass+1)); echo "ok   only unapproved commits after the baseline are findings"
else fail=$((fail+1)); echo "FAIL receipt after baseline (exit $code)"; echo "$out"; fi

# 1200. A squash merge puts a blank line before Co-authored-by:, so Owner-approved: is no git trailer. It still counts.
echo squash >> "$D/templates/agent-team/.claude/agents/dev.md"
( cd "$D" && git add -A && git -c user.name=t -c user.email=t@t commit -qm "squash edit" -m "Owner-approved: yes" -m "Co-authored-by: A B <ab@example.com>" )
echo none >> "$D/templates/agent-team/.claude/agents/dev.md"
( cd "$D" && git add -A && git -c user.name=t -c user.email=t@t commit -qm "blank only" -m "Owner-approved:" -m "Co-authored-by: A B <ab@example.com>" )
out=$(ROLE_RECEIPT_BASE="$base" DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1)
if ! echo "$out" | grep -q '(squash edit)' && echo "$out" | grep -q '(blank only)'; then
  pass=$((pass+1)); echo "ok   Owner-approved: above a blank line before Co-authored-by: is a receipt; an empty one is not"
else fail=$((fail+1)); echo "FAIL squash receipt"; echo "$out"; fi

# 2697. With ROLE_RECEIPT_BASE unset the script uses its recorded baseline. A tag named after the first default sha
# stands in for that commit.
setup; ( cd "$D" && git init -q ); commit "$D" base
printf -- '---\nname: dev\n---\nbody\n' > "$D/templates/agent-team/.claude/agents/dev.md"; commit "$D" "reviewed before baseline"
git -C "$D" tag eabe2342
echo after >> "$D/templates/agent-team/.claude/agents/dev.md"; commit "$D" "after baseline"
out=$(env -u ROLE_RECEIPT_BASE DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1); code=$?
if [ "$code" = 1 ] && echo "$out" | grep -q '(after baseline)$' && [ "$(echo "$out" | grep -c '^FINDING receipt')" = 1 ]; then
  pass=$((pass+1)); echo "ok   unset ROLE_RECEIPT_BASE uses the default baseline; later unapproved commits are findings"
else fail=$((fail+1)); echo "FAIL default baseline (exit $code)"; echo "$out"; fi
out=$(ROLE_RECEIPT_BASE="$(git -C "$D" rev-parse HEAD~2)" DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1)
if echo "$out" | grep -q '(reviewed before baseline)$'; then pass=$((pass+1)); echo "ok   ROLE_RECEIPT_BASE env overrides the default"
else fail=$((fail+1)); echo "FAIL env override"; echo "$out"; fi

# --report: checks plus metrics (fake gh counts the calls), real bun runs team-audit-metrics.ts
if ! command -v bun >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL --report tests need bun on PATH"
else
  setup; withremote; for r in "$D" "$P"; do ( cd "$r" && { [ -d .git ] || git init -q; } && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m base ); done
  printf 'date\tfinding\tevidence\tcount\tfix ticket\tstatus\n2026-11-08\tworker skipped the receipt\tPR #9, PR #12\t2\t-\topen\n' > "$tmp/obs.tsv"
  mkdir -p "$tmp/wsstate"
  printf '2026-11-20T10:00:00Z worker-startup run=a duration_s=10\n2026-11-20T11:00:00Z worker-startup run=b duration_s=30\n' > "$tmp/wsstate/durations.log"
  printf 'fleet-pull 2026-11-20T10:00:00Z pr=1 sha=a exit=0 duration_s=20\nok   hostA ~/dotfiles abc\nfleet-pull 2026-11-20T11:00:00Z pr=2 sha=b exit=0 duration_s=60\n' > "$tmp/fp.log"
  rep=$(TEAM_AUDIT_SKIP_LIVE_CHECKS=1 TIER0_AUDIT_LOG="$tmp/no-tier0-audit.tsv" WORKER_STARTUP_STATE="$tmp/wsstate" SHIP_FLEET_PULL_LOG="$tmp/fp.log" TEAM_AUDIT_NOW=2026-11-09T12:00:00Z TEAM_AUDIT_LOG="$tmp/obs.tsv" TEAM_AUDIT_DISPATCHES="$fx/team-audit-dispatches.tsv" \
    DOTFILES="$D" "$here/team-audit.sh" --report "$P" 2>&1); code=$?
  rcheck() { # name regex
    if echo "$rep" | grep -qE -- "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "$rep"; fi
  }
  if [ "$code" = 0 ]; then pass=$((pass+1)); echo "ok   --report on a clean fixture exits 0"; else fail=$((fail+1)); echo "FAIL --report exit $code"; echo "$rep"; fi
  rcheck "--report has the problems section" '^## Problems with evidence$'
  rcheck "--report has the proposals section" '^## Proposals with a recommended option$'
  rcheck "--report has the stage times section" '^## Stage times$'
  rcheck "--report has the tier 0 audit line" "^tier 0 audit .*: no PR picked in the last 14 days$"
  rcheck "--report has worker-startup durations" '^\| worker-startup \| 20(\.0)? \| 30 \| 2 \|$'
  rcheck "--report has fleet-pull durations" '^\| fleet-pull \| 40(\.0)? \| 60 \| 2 \|$'
  rcheck "--report lists TSV rows with evidence" '^- worker skipped the receipt \(logged 2026-11-08, count 2, evidence PR #9, PR #12'
  rcheck "--report recommends a fix ticket at count 2" 'worker skipped the receipt: Recommended: A, open a fix ticket'
  rcheck "--report prints sample and verified counts" '^Samples: 3, fully verified: 2$'
  rcheck "--report queue row" '^\| queue \| 20 \| 30 \| 30 \| 2 \| 2 \|$'
  rcheck "--report build runs from dispatch to first Checks" '^\| build \| 60 \| 90 \| 90 \| 2 \| 2 \|$'
  rcheck "--report merge row" '^\| merge \| 60 \| 120 \| 120 \| 3 \| 2 \|$'
  rcheck "--report delivery metrics" 'Delivery: median_ticket_start_to_merge_minutes=150, first_pass_checks_fail_rate=0.33, first_pass_verdict_rate=unknown'
  rcheck "--report budget hit rate metrics" '^Budget hit rate: budget_hit_rate_S=.*, budget_hit_rate_M=.*, budget_hit_rate_L=.*$'
  rcheck "--report worker starts per PR metrics" '^Worker starts per PR: worker_starts_per_pr_s_median=.*, worker_starts_per_pr_s_p90=.*, worker_starts_per_pr_s_max=.*, worker_starts_per_pr_s_n=.*worker_starts_per_pr_m_median=.*worker_starts_per_pr_l_median=.*$'
  rcheck "--report prints ROLE_RECEIPT_BASE" '^ROLE_RECEIPT_BASE="[0-9a-f]+( [0-9a-f]+)*"$'
  n=$(wc -l < "$GH_CALLS" | tr -d ' ')
  if [ "$n" -le 3 ] && grep -q '^api graphql' "$GH_CALLS" && [ "$(grep -c '^issue list' "$GH_CALLS")" = 2 ]; then
    pass=$((pass+1)); echo "ok   --report makes $n gh calls (at most 3)"
  else fail=$((fail+1)); echo "FAIL --report made $n gh calls"; cat "$GH_CALLS"; fi

  # Off the coordinator host the local durations log is empty: read the coordinator's over ssh (#1641).
  mkdir -p "$tmp/emptyws"
  cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$SSH_CALLS"
[ "${SSH_FAIL:-}" = 1 ] && { echo "ssh: connect to host coord port 22: Connection refused" >&2; exit 255; }
printf '2026-11-20T10:00:00Z worker-startup run=a duration_s=40\n2026-11-20T11:00:00Z worker-startup run=b duration_s=60\n'
EOF
  chmod +x "$tmp/bin/ssh"; export SSH_CALLS="$tmp/ssh-calls"; : > "$SSH_CALLS"
  rep=$(TEAM_AUDIT_SKIP_LIVE_CHECKS=1 WORKER_STARTUP_STATE="$tmp/emptyws" TEAM_AUDIT_COORDINATOR_HOST=coord-host SHIP_FLEET_PULL_LOG="$tmp/fp.log" TEAM_AUDIT_NOW=2026-11-09T12:00:00Z TEAM_AUDIT_LOG="$tmp/obs.tsv" TEAM_AUDIT_DISPATCHES="$fx/team-audit-dispatches.tsv" \
    DOTFILES="$D" "$here/team-audit.sh" --report "$P" 2>&1)
  rcheck "--report off the coordinator reads the coordinator's worker-startup log" '^\| worker-startup \| 50(\.0)? \| 60 \| 2 \|$'
  rcheck "--report names the host it read" '^worker-startup: read from coordinator host coord-host$'
  if grep -q 'coord-host' "$SSH_CALLS"; then pass=$((pass+1)); echo "ok   --report ssh'd to the configured coordinator host"; else fail=$((fail+1)); echo "FAIL no ssh to coord-host"; fi
  rep=$(TEAM_AUDIT_SKIP_LIVE_CHECKS=1 SSH_FAIL=1 WORKER_STARTUP_STATE="$tmp/emptyws" TEAM_AUDIT_COORDINATOR_HOST=coord-host SHIP_FLEET_PULL_LOG="$tmp/fp.log" TEAM_AUDIT_NOW=2026-11-09T12:00:00Z TEAM_AUDIT_LOG="$tmp/obs.tsv" TEAM_AUDIT_DISPATCHES="$fx/team-audit-dispatches.tsv" \
    DOTFILES="$D" "$here/team-audit.sh" --report "$P" 2>&1)
  rcheck "--report says the coordinator host is unreachable" '^worker-startup: coordinator host coord-host unreachable \(.*Connection refused\), no durations read$'
  rcheck "--report keeps unknown when the host is unreachable" '^\| worker-startup \| unknown \| unknown \| 0 \|$'
  : > "$SSH_CALLS"
  rep=$(TEAM_AUDIT_SKIP_LIVE_CHECKS=1 WORKER_STARTUP_STATE="$tmp/wsstate" TEAM_AUDIT_COORDINATOR_HOST=coord-host SHIP_FLEET_PULL_LOG="$tmp/fp.log" TEAM_AUDIT_NOW=2026-11-09T12:00:00Z TEAM_AUDIT_LOG="$tmp/obs.tsv" TEAM_AUDIT_DISPATCHES="$fx/team-audit-dispatches.tsv" \
    DOTFILES="$D" "$here/team-audit.sh" --report "$P" 2>&1)
  if [ ! -s "$SSH_CALLS" ]; then pass=$((pass+1)); echo "ok   --report with a local log makes no ssh call"; else fail=$((fail+1)); echo "FAIL ssh called despite a local log"; fi

  setup; withremote; printf -- '---\nname: dev\nskills: [nosuch]\n---\nbody\n' > "$P/.claude/agents/dev.md"
  rep=$(TEAM_AUDIT_SKIP_LIVE_CHECKS=1 TEAM_AUDIT_NOW=2026-11-09T12:00:00Z TEAM_AUDIT_LOG="$tmp/none.tsv" DOTFILES="$D" "$here/team-audit.sh" --report "$P" 2>&1); code=$?
  if [ "$code" = 1 ]; then pass=$((pass+1)); echo "ok   --report with a finding exits 1"; else fail=$((fail+1)); echo "FAIL --report finding exit $code"; fi
  rcheck "--report lists the FINDING as a problem" '^- skills: .*names nosuch'
  rcheck "--report gives the finding a recommended option" '^  Recommended: A, fix the skill or role file'
  rcheck "--report without a dispatch log has no verified samples" '^Samples: 3, fully verified: 0$'
  metrics_test=$(cd "$here/tests" && pwd)/team-audit-metrics.test.ts
  if bun test "$metrics_test"; then
    pass=$((pass+1)); echo "ok   team-audit-metrics unit tests"
  else
    fail=$((fail+1)); echo "FAIL team-audit-metrics unit tests"
  fi
fi

setup
out=$(DOTFILES="$D" "$here/team-audit.sh" --bogus 2>&1); code=$?
if [ "$code" = 2 ]; then pass=$((pass+1)); echo "ok   unknown flag is a usage error"; else fail=$((fail+1)); echo "FAIL unknown flag (exit $code)"; fi

# --- Phase 1C (#2761): --check unified discovery, plugged-in checks, and safe --auto-file ---

assert_match() { # name actual expected_exit regex
  local name="$1" actual="$2" code="$3" want_code="$4" re="$5"
  if [ "$code" = "$want_code" ] && printf '%s\n' "$actual" | grep -qE -- "$re"; then
    pass=$((pass+1)); echo "ok   $name"
  else
    fail=$((fail+1)); echo "FAIL $name (exit $code, want $want_code)"; printf '%s\n' "$actual"
  fi
}

assert_not_match() { # name actual regex
  local name="$1" actual="$2" re="$3"
  if printf '%s\n' "$actual" | grep -qE -- "$re"; then
    fail=$((fail+1)); echo "FAIL $name (unexpected match for $re)"; printf '%s\n' "$actual"
  else
    pass=$((pass+1)); echo "ok   $name"
  fi
}

# Build clean and breaching offline snapshots for check-pipeline-sla.py and check-ci-perf.py.
cat > "$tmp/sla-clean.json" <<'JSON'
{
  "repos": ["acme/project-alpha", "mingster/dotfiles"],
  "open_prs": [],
  "merged_prs": [],
  "parked_rework": [],
  "backlog": {"supply": 15, "floor": 12, "merged_tickets": []}
}
JSON

cat > "$tmp/sla-breach.json" <<'JSON'
{
  "repos": ["acme/project-alpha", "mingster/dotfiles"],
  "open_prs": [
    {
      "repo": "mingster/dotfiles",
      "number": 501,
      "state": "OPEN",
      "isDraft": false,
      "labels": [{"name": "size:S"}],
      "createdAt": "2026-12-20T10:00:00Z",
      "updatedAt": "2026-12-20T10:00:00Z",
      "comments": []
    }
  ],
  "merged_prs": [],
  "parked_rework": [],
  "backlog": {"supply": 15, "floor": 12, "merged_tickets": []}
}
JSON

python3 - "$tmp/ci-clean.json" "$tmp/ci-breach.json" <<'PY'
import json, sys

clean_path, breach_path = sys.argv[1], sys.argv[2]
base_ts = [f"2026-12-{d:02d}T10:00:00Z" for d in range(14, 21)]

def make_run(idx, ts, sc_dur, test_dur, fallback=False):
    return {
        "repo": "mingster/dotfiles",
        "id": 1000 + idx,
        "event": "pull_request",
        "status": "completed",
        "conclusion": "success",
        "completed_at": ts,
        "fallback": fallback,
        "jobs": [
            {"id": 2000 + idx, "name": "shellcheck", "status": "completed", "conclusion": "success", "duration_s": sc_dur},
            {"id": 3000 + idx, "name": "script-tests", "status": "completed", "conclusion": "success", "duration_s": test_dur, "fallback": fallback},
        ],
    }

clean = {"generated_at": "2026-12-20T12:00:00Z", "repos": ["mingster/dotfiles"], "runs": [make_run(i, ts, 8, 60, False) for i, ts in enumerate(base_ts)]}
breach = {"generated_at": "2026-12-20T12:00:00Z", "repos": ["mingster/dotfiles"], "runs": [make_run(i, ts, 35, 60, True) for i, ts in enumerate(base_ts)]}
open(clean_path, "w").write(json.dumps(clean))
open(breach_path, "w").write(json.dumps(breach))
PY

# 1. Unified repo discovery from fleet-watch config + always include mingster/dotfiles (#2403)
setup; withremote
mkdir -p "$D/templates/agent-team/docs/agents" "$D/templates/agent-team/.claude/agents"
printf 'Guide ok.\n' > "$D/templates/agent-team/docs/agents/guide.md"
fw_cfg="$tmp/fleet-watch.json"
printf '{"repo_roots": {"acme/project-alpha": "%s"}}\n' "$P" > "$fw_cfg"
export AGENT_TEAM_CALLS="$tmp/calls"; : > "$AGENT_TEAM_CALLS"
out=$(FLEET_WATCH_CONFIG="$fw_cfg" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --check 2>&1); code=$?
assert_match "--check reads fleet-watch repo_roots and passes clean" "$out" "$code" 0 'team-audit: clean'
if grep -qxF "check $P" "$AGENT_TEAM_CALLS"; then pass=$((pass+1)); echo "ok   --check discovered project from fleet-watch config"; else fail=$((fail+1)); echo "FAIL --check did not discover $P"; cat "$AGENT_TEAM_CALLS"; fi
unset AGENT_TEAM_CALLS

# Verify mingster/dotfiles is always passed to check-ci-perf.py even when fleet-watch config omits it.
setup; withremote
printf '{"repo_roots": {"acme/project-alpha": "%s"}}\n' "$P" > "$fw_cfg"
mkdir -p "$tmp/fakegh2"
cat > "$tmp/fakegh2/gh" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
case "$1" in
  api) echo '{"workflow_runs":[]}' ;;
  *) echo '[]' ;;
esac
EOS
chmod +x "$tmp/fakegh2/gh"
: > "$GH_CALLS"
out=$(PATH="$tmp/fakegh2:$PATH" FLEET_WATCH_CONFIG="$fw_cfg" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      DOTFILES="$D" "$here/team-audit.sh" --check 2>&1); code=$?
if grep -q 'mingster/dotfiles' "$GH_CALLS" && grep -q 'acme/project-alpha' "$GH_CALLS"; then
  pass=$((pass+1)); echo "ok   --check always includes mingster/dotfiles alongside fleet-watch repos"
else
  fail=$((fail+1)); echo "FAIL --check missing mingster/dotfiles or acme/project-alpha in gh calls"; cat "$GH_CALLS"
fi

# Fallback to team-audit.local.conf when fleet-watch config has no roots
setup; withremote
printf '{"repo_roots": {}}\n' > "$fw_cfg"
printf '%s\n' "$P" > "$tmp/local.conf"
export AGENT_TEAM_CALLS="$tmp/calls"; : > "$AGENT_TEAM_CALLS"
out=$(FLEET_WATCH_CONFIG="$fw_cfg" TEAM_AUDIT_CONF="$tmp/local.conf" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --check 2>&1); code=$?
assert_match "--check falls back to team-audit.local.conf" "$out" "$code" 0 'team-audit: clean'
if grep -qxF "check $P" "$AGENT_TEAM_CALLS"; then pass=$((pass+1)); echo "ok   --check fallback checked project root"; else fail=$((fail+1)); echo "FAIL --check fallback did not check $P"; fi
unset AGENT_TEAM_CALLS

# 2. Plugged-in checks: agent-guide, pipeline-sla, ci-perf
setup; withremote
mkdir -p "$D/templates/agent-team/docs/agents" "$D/templates/agent-team/.claude/agents"
printf 'See `does-not-exist.sh` for details.\n' > "$D/templates/agent-team/docs/agents/broken.md"
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "--check detects broken agent-guide reference" "$out" "$code" 1 'FINDING agent-guide: MISSING .*does-not-exist\.sh'

setup; withremote
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" DOTFILES="$D" "$here/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "--check reports pipeline-sla breach" "$out" "$code" 1 'FINDING pipeline-sla: pr_cycle_time \(P0\)'
assert_match "--check reports ci-perf shellcheck breach" "$out" "$code" 1 'FINDING ci-perf: shellcheck_p95 breach'
assert_match "--check reports ci-perf fallback breach" "$out" "$code" 1 'FINDING ci-perf: pr_full_suite_fallback_rate breach'

# 3. --auto-file stateful fake gh supporting list/view/create and brief-lint verification
mkdir -p "$tmp/afbin"
cat > "$tmp/afbin/gh" <<'EOS'
#!/usr/bin/env python3
import json, os, sys

store_path = os.environ["FAKE_GH_STORE"]
created_path = os.environ["FAKE_GH_CREATED"]

def load_store():
    if os.path.exists(store_path):
        return json.load(open(store_path, encoding="utf-8"))
    return {"next": 100, "issues": []}

def save_store(data):
    json.dump(data, open(store_path, "w", encoding="utf-8"), indent=2)

args = sys.argv[1:]
if args[:2] == ["issue", "list"]:
    data = load_store()
    state = "open"
    search = ""
    i = 2
    while i < len(args):
        if args[i] == "--state":
            state = args[i + 1]; i += 2
        elif args[i] == "--search":
            search = args[i + 1]; i += 2
        elif args[i] in ("--label", "--repo", "--limit", "--json"):
            i += 2
        else:
            i += 1
    rows = []
    for iss in data["issues"]:
        if iss["state"].lower() != state.lower():
            continue
        if search:
            q = search.replace(" in:title", "").strip('"')
            if q and q not in iss["title"]:
                continue
        rows.append({
            "number": iss["number"],
            "title": iss["title"],
            "labels": [{"name": l} for l in iss["labels"]],
            "closedAt": iss.get("closedAt"),
        })
    print(json.dumps(rows))
elif args[:2] == ["issue", "view"]:
    num = int(args[2])
    data = load_store()
    for iss in data["issues"]:
        if iss["number"] == num:
            print(json.dumps({
                "number": iss["number"],
                "state": iss["state"],
                "closedAt": iss.get("closedAt"),
            }))
            sys.exit(0)
    sys.exit(1)
elif args[:2] == ["issue", "create"]:
    title = ""
    labels = []
    body = ""
    i = 2
    while i < len(args):
        if args[i] == "--title":
            title = args[i + 1]; i += 2
        elif args[i] == "--label":
            labels.append(args[i + 1]); i += 2
        elif args[i] == "--body":
            body = args[i + 1]; i += 2
        elif args[i] == "--body-file":
            body = open(args[i + 1], encoding="utf-8").read(); i += 2
        elif args[i] == "--repo":
            i += 2
        else:
            i += 1
    data = load_store()
    num = data["next"]
    data["next"] = num + 1
    rec = {"number": num, "title": title, "labels": labels, "state": "OPEN", "closedAt": None, "body": body}
    data["issues"].append(rec)
    save_store(data)
    with open(created_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec) + "\n")
    print(f"https://github.com/mingster/dotfiles/issues/{num}")
else:
    sys.exit(1)
EOS
chmod +x "$tmp/afbin/gh"

export FAKE_GH_STORE="$tmp/gh-store.json"
export FAKE_GH_CREATED="$tmp/gh-created.jsonl"
reset_af() {
  rm -f "$FAKE_GH_STORE" "$FAKE_GH_CREATED" "$tmp/af-state.json" "$tmp/af-obs.tsv" "$tmp/af-tier0.tsv"
  : > "$FAKE_GH_CREATED"
}

# 3a. Clean tree -> no issues created
setup; withremote; reset_af
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file clean exits 0 with no action" "$out" "$code" 0 'AUTO-FILE CLEAN'
if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   --auto-file clean creates 0 issues"; else fail=$((fail+1)); echo "FAIL --auto-file clean created issues"; cat "$FAKE_GH_CREATED"; fi

# 3b. Dry-run creates 0 issues and does not persist state
setup; withremote; reset_af
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file --dry-run "$P" 2>&1); code=$?
assert_match "--auto-file --dry-run previews filing" "$out" "$code" 0 'AUTO-FILE DRY-RUN FILE'
assert_match "--auto-file --dry-run enforces 2/day cap" "$out" "$code" 0 'AUTO-FILE RATE-CAP .*: skipped \(24h cap 2/2 reached\)'
if [ ! -s "$FAKE_GH_CREATED" ] && [ ! -f "$tmp/af-state.json" ]; then pass=$((pass+1)); echo "ok   --auto-file --dry-run leaves gh and state untouched"; else fail=$((fail+1)); echo "FAIL --dry-run mutated gh or state"; fi

# 3c. Real --auto-file enforces 2/day cap + passes brief-lint + deduplicates on re-run
setup; withremote; reset_af
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
created_n=$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')
if [ "$code" = 0 ] && [ "$created_n" = 2 ]; then pass=$((pass+1)); echo "ok   --auto-file enforces 2/24h cap (created exactly 2 of 3)"; else fail=$((fail+1)); echo "FAIL 2/24h cap created=$created_n"; echo "$out"; fi
assert_match "--auto-file logs 24h rate-cap skip on 3rd breach" "$out" "$code" 0 'AUTO-FILE RATE-CAP .*: skipped \(24h cap 2/2 reached\)'

# Verify every generated issue body passes brief-lint.sh --issue-body --labels
bl_ok=1
while IFS= read -r row; do
  [ -n "$row" ] || continue
  lbls=$(printf '%s' "$row" | python3 -c 'import json,sys; print(",".join(json.load(sys.stdin)["labels"]))')
  printf '%s' "$row" | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["body"])' > "$tmp/bl-body.md"
  if ! bash "$here/brief-lint.sh" --issue-body --labels "$lbls" "$tmp/bl-body.md" "$D" >/dev/null 2>&1; then
    bl_ok=0
    echo "FAIL brief-lint rejected auto-filed body:"
    bash "$here/brief-lint.sh" --issue-body --labels "$lbls" "$tmp/bl-body.md" "$D" 2>&1
  fi
done < "$FAKE_GH_CREATED"
if [ "$bl_ok" = 1 ]; then pass=$((pass+1)); echo "ok   --auto-file bodies pass brief-lint.sh"; else fail=$((fail+1)); fi

# Re-run immediately: existing 2 open issues must deduplicate (still capped on 3rd)
out2=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:30:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
       TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
       TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" \
       DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code2=$?
created_n2=$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')
if [ "$code2" = 0 ] && [ "$created_n2" = 2 ]; then pass=$((pass+1)); echo "ok   --auto-file deduplicates open issues on re-run"; else fail=$((fail+1)); echo "FAIL dedup created=$created_n2"; echo "$out2"; fi
assert_match "--auto-file reports DEDUP for open issues" "$out2" "$code2" 0 'AUTO-FILE DEDUP pipeline-sla:pr_cycle_time'

# 3d. 5/week cap (even when 24h cap is 0/2)
setup; withremote; reset_af
cat > "$tmp/af-state.json" <<'JSON'
{
  "filed_events": [
    {"ts": "2026-12-14T12:00:00Z", "fp": "a:1", "issue": 1, "title": "t1"},
    {"ts": "2026-12-15T12:00:00Z", "fp": "a:2", "issue": 2, "title": "t2"},
    {"ts": "2026-12-16T12:00:00Z", "fp": "a:3", "issue": 3, "title": "t3"},
    {"ts": "2026-12-17T12:00:00Z", "fp": "a:4", "issue": 4, "title": "t4"},
    {"ts": "2026-12-18T12:00:00Z", "fp": "a:5", "issue": 5, "title": "t5"}
  ],
  "fingerprints": {}
}
JSON
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file enforces 5/7d global rate cap" "$out" "$code" 0 'AUTO-FILE RATE-CAP pipeline-sla:pr_cycle_time: skipped \(7d cap 5/5 reached\)'
if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   --auto-file 7d cap creates 0 issues"; else fail=$((fail+1)); echo "FAIL 7d cap created issues"; fi

# 3e. 24h post-close cooldown (blocks at 2h post-close, allows at 25h post-close)
setup; withremote; reset_af
cat > "$FAKE_GH_STORE" <<'JSON'
{
  "next": 200,
  "issues": [
    {
      "number": 150,
      "title": "team-audit: pipeline-sla pr_cycle_time",
      "labels": ["P0", "ready-for-agent", "role:ops", "size:S"],
      "state": "CLOSED",
      "closedAt": "2026-12-20T10:00:00Z",
      "body": "old"
    }
  ]
}
JSON
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file blocks within 24h post-close cooldown" "$out" "$code" 0 'AUTO-FILE COOLDOWN pipeline-sla:pr_cycle_time'
if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   --auto-file cooldown creates 0 issues"; else fail=$((fail+1)); echo "FAIL cooldown created issues"; fi

# Advance clock to 25h after close (2026-12-21T11:00:00Z) -> allowed!
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-21T11:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file files after 24h post-close cooldown expires" "$out" "$code" 0 'AUTO-FILE FILED pipeline-sla:pr_cycle_time'

# 3f. 2-strike circuit breaker: 3rd breach in 14d stops auto-filing and escalates to needs-elon + owner
setup; withremote; reset_af
cat > "$tmp/af-state.json" <<'JSON'
{
  "filed_events": [],
  "fingerprints": {
    "pipeline-sla:pr_cycle_time": {
      "open_issue": null,
      "closed_at": "2026-12-18T10:00:00Z",
      "strikes": ["2026-12-10T10:00:00Z", "2026-12-16T10:00:00Z"],
      "circuit_broken": false,
      "escalation_issue": null,
      "last_title": "team-audit: pipeline-sla pr_cycle_time"
    }
  }
}
JSON
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file trips 2-strike circuit breaker on 3rd breach in 14d" "$out" "$code" 0 'AUTO-FILE ESCALATE pipeline-sla:pr_cycle_time: circuit breaker tripped'
esc_check=$(python3 - "$FAKE_GH_CREATED" "$tmp/af-state.json" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
state = json.load(open(sys.argv[2]))
ok = (
    len(rows) == 1
    and "needs-elon" in rows[0]["labels"]
    and "owner" in rows[0]["labels"]
    and "ready-for-agent" not in rows[0]["labels"]
    and state["fingerprints"]["pipeline-sla:pr_cycle_time"]["circuit_broken"] is True
)
print("OK" if ok else f"BAD rows={rows} state={state}")
PY
)
if [ "$esc_check" = "OK" ]; then pass=$((pass+1)); echo "ok   circuit breaker labels needs-elon + owner without ready-for-agent"; else fail=$((fail+1)); echo "FAIL circuit breaker: $esc_check"; fi

# Strike older than 14d is pruned and must NOT trip the circuit breaker
setup; withremote; reset_af
cat > "$tmp/af-state.json" <<'JSON'
{
  "filed_events": [],
  "fingerprints": {
    "pipeline-sla:pr_cycle_time": {
      "open_issue": null,
      "closed_at": "2026-12-18T10:00:00Z",
      "strikes": ["2026-12-01T10:00:00Z", "2026-12-16T10:00:00Z"],
      "circuit_broken": false,
      "escalation_issue": null,
      "last_title": "team-audit: pipeline-sla pr_cycle_time"
    }
  }
}
JSON
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file prunes strikes older than 14d" "$out" "$code" 0 'AUTO-FILE FILED pipeline-sla:pr_cycle_time: .*strike 2/2'

# 3g. Digest-only / needs-elon domain separation (receipt, verdict drop, architecture hot spot)
setup; withremote; reset_af
( cd "$D" && git init -q ); commit "$D" base
printf -- '---\nname: dev\n---\nbody\n' > "$D/templates/agent-team/.claude/agents/dev.md"; commit "$D" "unapproved role edit"
cat > "$tmp/af-obs.tsv" <<'TSV'
date	finding	evidence	count	fix ticket	status
2026-12-19	model-family verdict drop on gemini	PR #10, PR #11	3	-	open
2026-12-19	architecture hot spot in dispatch loop	fleet-watch.py	2	-	open
2026-12-19	single flake seen once	PR #12	1	-	open
2026-12-19	repeated stale label drift	PR #13, PR #14	2	-	open
TSV
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file keeps receipt findings digest-only" "$out" "$code" 0 'AUTO-FILE DIGEST-ONLY receipt'
assert_match "--auto-file keeps model-family verdict drop digest-only" "$out" "$code" 0 'AUTO-FILE DIGEST-ONLY verdict-drop'
assert_match "--auto-file keeps architecture hot spot digest-only" "$out" "$code" 0 'AUTO-FILE DIGEST-ONLY architecture'
assert_match "--auto-file files count >= 2 actionable observation" "$out" "$code" 0 'AUTO-FILE FILED observation:repeated-stale-label-drift'
assert_not_match "--auto-file skips count=1 observation" "$out" 'single-flake-seen-once'
sep_n=$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')
if [ "$sep_n" = 1 ]; then pass=$((pass+1)); echo "ok   digest-only separation filed only 1 actionable issue"; else fail=$((fail+1)); echo "FAIL digest-only separation filed $sep_n issues"; cat "$FAKE_GH_CREATED"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
