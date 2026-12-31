#!/usr/bin/env bash
# Tests for team-audit.sh against a fake dotfiles tree and a fake project.
# Drift checks, --report, --check and --auto-file. The cold review regressions are in team-audit-regressions.test.sh
# (#2900). script/team-audit-metrics.ts selects only this file.
here=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "${ASDF_DATA_DIR:-}" ]; then
  _py_shim=$(command -v python3 2>/dev/null || true)
  case "$_py_shim" in
    */.asdf/shims/python3)
      _asdf_dir="${_py_shim%/shims/python3}"
      [ -d "$_asdf_dir" ] && export ASDF_DATA_DIR="$_asdf_dir"
      ;;
  esac
  unset _py_shim _asdf_dir
fi
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/team-audit-fixture.sh disable=SC1091
. "$here/tests/lib/team-audit-fixture.sh"

# Override with_pipeline for this test so the unrelated pre-existing stdin finding in
# take-over-coordinator.sh on main does not fail clean-tree checks against the fake dotfiles dir.
with_pipeline() {
  local f base
  for f in "$here"/*; do
    base=$(basename "$f")
    case "$base" in agent-team.sh|tests|take-over-coordinator.sh) continue ;; esac
    [ -e "$D/script/$base" ] || ln -s "$f" "$D/script/$base"
  done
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

setup; rm "$D/.agents/skills/orca-team/worker-watch.sh"
check "missing orca-team helper" 1 'FINDING skills: missing .*worker-watch.sh'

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
  setup; withremote; with_pipeline; for r in "$D" "$P"; do ( cd "$r" && { [ -d .git ] || git init -q; } && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m base ); done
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
  fake_ssh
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

  setup; withremote; with_pipeline; printf -- '---\nname: dev\nskills: [nosuch]\n---\nbody\n' > "$P/.claude/agents/dev.md"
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

# 1. Unified repo discovery from fleet-watch config + always include mingster/dotfiles (#2403)
setup; withremote; with_pipeline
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
setup; withremote; with_pipeline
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
setup; withremote; with_pipeline
printf '{"repo_roots": {}}\n' > "$fw_cfg"
printf '%s\n' "$P" > "$tmp/local.conf"
export AGENT_TEAM_CALLS="$tmp/calls"; : > "$AGENT_TEAM_CALLS"
out=$(FLEET_WATCH_CONFIG="$fw_cfg" TEAM_AUDIT_CONF="$tmp/local.conf" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --check 2>&1); code=$?
assert_match "--check falls back to team-audit.local.conf" "$out" "$code" 0 'team-audit: clean'
if grep -qxF "check $P" "$AGENT_TEAM_CALLS"; then pass=$((pass+1)); echo "ok   --check fallback checked project root"; else fail=$((fail+1)); echo "FAIL --check fallback did not check $P"; fi
unset AGENT_TEAM_CALLS

# 2. Plugged-in checks: pipeline-regression, agent-guide, pipeline-sla, ci-perf
setup; withremote; with_pipeline
rm -f "$D/script/pr-body-gate.py"
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "--check reports missing pr-body-gate.py as pipeline-regression FAIL" "$out" "$code" 1 'FINDING pipeline-regression: pr-body-gate \(missing script/pr-body-gate\.py\)'
assert_not_match "--check does not downgrade missing pr-body-gate.py to WARN" "$out" 'WARN pipeline-regression:'

setup; withremote; with_pipeline
mkdir -p "$D/templates/agent-team/docs/agents" "$D/templates/agent-team/.claude/agents"
printf 'See `does-not-exist.sh` for details.\n' > "$D/templates/agent-team/docs/agents/broken.md"
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "--check detects broken agent-guide reference" "$out" "$code" 1 'FINDING agent-guide: MISSING .*does-not-exist\.sh'

setup; withremote; with_pipeline
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" DOTFILES="$D" "$here/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "--check reports pipeline-sla breach" "$out" "$code" 1 'FINDING pipeline-sla: pr_cycle_time \(P0\)'
assert_match "--check reports ci-perf shellcheck breach" "$out" "$code" 1 'FINDING ci-perf: shellcheck_p95 breach'
assert_match "--check reports ci-perf fallback breach" "$out" "$code" 1 'FINDING ci-perf: pr_full_suite_fallback_rate breach'

# 3a. Clean tree -> no issues created
setup; withremote; with_pipeline; reset_af
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "--auto-file clean exits 0 with no action" "$out" "$code" 0 'AUTO-FILE CLEAN'
if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   --auto-file clean creates 0 issues"; else fail=$((fail+1)); echo "FAIL --auto-file clean created issues"; cat "$FAKE_GH_CREATED"; fi

# 3b. Dry-run creates 0 issues and does not persist state
setup; withremote; with_pipeline; reset_af
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file --dry-run "$P" 2>&1); code=$?
assert_match "--auto-file --dry-run previews filing" "$out" "$code" 0 'AUTO-FILE DRY-RUN FILE'
assert_not_match "--auto-file --dry-run never caps P0/P1 findings" "$out" 'AUTO-FILE RATE-CAP'
if [ ! -s "$FAKE_GH_CREATED" ] && [ ! -f "$tmp/af-state.json" ]; then pass=$((pass+1)); echo "ok   --auto-file --dry-run leaves gh and state untouched"; else fail=$((fail+1)); echo "FAIL --dry-run mutated gh or state"; fi

# 3c. Real --auto-file files every P0/P1 past the 2/day cap (#2873) + passes brief-lint + deduplicates on re-run
setup; withremote; with_pipeline; reset_af
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
created_n=$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')
if [ "$code" = 0 ] && [ "$created_n" = 3 ]; then pass=$((pass+1)); echo "ok   --auto-file files all 3 P0/P1 breaches past the 2/24h cap"; else fail=$((fail+1)); echo "FAIL P0/P1 past 24h cap created=$created_n"; echo "$out"; fi
assert_match "--auto-file says a P1 went past the 24h cap" "$out" "$code" 0 'AUTO-FILE FILED ci-perf:.*labels=P1,.*past the 24h cap 2/2'
assert_not_match "--auto-file never caps a P0/P1 breach" "$out" 'AUTO-FILE RATE-CAP'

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

# Re-run immediately: the 3 open P0/P1 issues must deduplicate
out2=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:30:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
       TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
       TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-breach.json" \
       DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code2=$?
created_n2=$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')
if [ "$code2" = 0 ] && [ "$created_n2" = 3 ]; then pass=$((pass+1)); echo "ok   --auto-file deduplicates open issues on re-run"; else fail=$((fail+1)); echo "FAIL dedup created=$created_n2"; echo "$out2"; fi
assert_match "--auto-file reports DEDUP for open issues" "$out2" "$code2" 0 'AUTO-FILE DEDUP pipeline-sla:pr_cycle_time'

# 3d. A P0 is filed past the 5/week cap (24h cap is 0/2); R9 covers the P2 that stays capped
setup; withremote; with_pipeline; reset_af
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
assert_match "--auto-file files a P0 past the 5/7d cap" "$out" "$code" 0 'AUTO-FILE FILED pipeline-sla:pr_cycle_time: .*labels=P0,.*past the 7d cap 5/5'
if [ "$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')" = 1 ]; then pass=$((pass+1)); echo "ok   --auto-file past the 7d cap creates the P0 issue"; else fail=$((fail+1)); echo "FAIL P0 past the 7d cap not created once"; fi

# 3e. 24h post-close cooldown (blocks at 2h post-close, allows at 25h post-close)
setup; withremote; with_pipeline; reset_af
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

# 3f. 2-strike circuit breaker: 3rd breach in 14d stops auto-filing and escalates to owner
setup; withremote; with_pipeline; reset_af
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
want_labels = ["owner", "P1", "role:ops", "size:S"]
ok = (
    len(rows) == 1
    and rows[0]["labels"] == want_labels
    and "needs-elon" not in rows[0]["labels"]
    and "ready-for-agent" not in rows[0]["labels"]
    and state["fingerprints"]["pipeline-sla:pr_cycle_time"]["circuit_broken"] is True
)
print("OK" if ok else f"BAD rows={rows} state={state}")
PY
)
if [ "$esc_check" = "OK" ]; then pass=$((pass+1)); echo "ok   circuit breaker labels owner, P1, role:ops, size:S without needs-elon or ready-for-agent"; else fail=$((fail+1)); echo "FAIL circuit breaker: $esc_check"; fi

# A later run while the escalation is open does not file a second issue (both cached escalation_issue and title-lookup paths)
out2=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T13:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
       TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
       TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
       DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code2=$?
assert_match "later run dedups open escalation via state" "$out2" "$code2" 0 'AUTO-FILE CIRCUIT-BREAKER pipeline-sla:pr_cycle_time: auto-file stopped, already escalated as #[0-9]+ \(owner\)'
assert_not_match "state circuit-breaker notice omits needs-elon" "$out2" 'needs-elon'
python3 - "$tmp/af-state.json" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["fingerprints"]["pipeline-sla:pr_cycle_time"]["escalation_issue"] = None
json.dump(st, open(sys.argv[1], "w"))
PY
out3=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T14:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
       TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
       TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
       DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code3=$?
assert_match "later run dedups open escalation via title lookup" "$out3" "$code3" 0 'AUTO-FILE CIRCUIT-BREAKER pipeline-sla:pr_cycle_time: auto-file stopped, already escalated as #[0-9]+ \(owner\)'
assert_not_match "title-lookup circuit-breaker notice omits needs-elon" "$out3" 'needs-elon'
assert_not_match "later runs never re-escalate while escalation is open" "$out2$out3" 'AUTO-FILE ESCALATE'
esc_count=$(python3 - "$FAKE_GH_CREATED" <<'PY'
import json, sys
print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["title"] == "team-audit escalate: pipeline-sla pr_cycle_time"))
PY
)
if [ "$esc_count" = 1 ]; then pass=$((pass+1)); echo "ok   later runs while escalation is open create 0 extra escalations"; else fail=$((fail+1)); echo "FAIL duplicate escalation created ($esc_count)"; cat "$FAKE_GH_CREATED"; fi

# Failure path: when gh issue create fails on escalation, report WARN and leave escalation_issue unset
setup; withremote; with_pipeline; reset_af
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
mkdir -p "$tmp/afbin-failcreate"
cat > "$tmp/afbin-failcreate/gh" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "create" ]; then
  echo "simulated gh create failure" >&2
  exit 1
fi
exec "$AF_REAL_GH" "$@"
EOS
chmod +x "$tmp/afbin-failcreate/gh"
out=$(PATH="$tmp/afbin-failcreate:$PATH" AF_REAL_GH="$tmp/afbin/gh" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "failed gh issue create on escalation prints WARN" "$out" "$code" 0 'WARN auto-file: failed to create escalation for pipeline-sla:pr_cycle_time \(simulated gh create failure\)'
esc_fail_ok=$(python3 - "$FAKE_GH_CREATED" "$tmp/af-state.json" <<'PY'
import json, sys
rows = [l for l in open(sys.argv[1]) if l.strip()]
fp = json.load(open(sys.argv[2]))["fingerprints"]["pipeline-sla:pr_cycle_time"]
ok = len(rows) == 0 and fp["escalation_issue"] is None and len(fp["strikes"]) == 2
print("OK" if ok else f"BAD rows={rows} fp={fp}")
PY
)
if [ "$esc_fail_ok" = "OK" ]; then pass=$((pass+1)); echo "ok   failed escalation leaves no issue recorded and keeps 2 strikes"; else fail=$((fail+1)); echo "FAIL escalation create failure state: $esc_fail_ok"; fi

# Strike older than 14d is pruned and must NOT trip the circuit breaker
setup; withremote; with_pipeline; reset_af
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
setup; withremote; with_pipeline; reset_af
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
assert_match "--auto-file files count >= 2 actionable observation" "$out" "$code" 0 'AUTO-FILE FILED observation:repeated-stale-label-drift:'
assert_not_match "--auto-file skips count=1 observation" "$out" 'single-flake-seen-once'
sep_n=$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')
if [ "$sep_n" = 1 ]; then pass=$((pass+1)); echo "ok   digest-only separation filed only 1 actionable issue"; else fail=$((fail+1)); echo "FAIL digest-only separation filed $sep_n issues"; cat "$FAKE_GH_CREATED"; fi

# 4. A hung check is stopped with its children, gives a WARN, and is never a clean pass (#2969)
setup; withremote; with_pipeline; reset_af
hung="$tmp/hung"; mkdir -p "$hung"
for f in team-audit.sh check-agent-guide.sh check-pipeline-sla.py check-ci-perf.py brief-lint.sh; do
  ln -s "$here/$f" "$hung/$f"
done
# Stub pipeline-regression in this timeout fixture so the 12-invariant suite never races TEAM_AUDIT_CHECK_TIMEOUT_S=5.
printf '#!/usr/bin/env bash\nexit 0\n' > "$hung/check-pipeline-regression.sh"
chmod +x "$hung/check-pipeline-regression.sh"
cat > "$hung/stuck" <<'PY'
import os, signal, subprocess, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child = subprocess.Popen(["sleep", "300"])  # holds the output pipe open
with open(os.environ["HUNG_PIDS"], "a") as fh:
    fh.write(f"{os.getpid()}\n{child.pid}\n")
time.sleep(300)
PY
export HUNG_PIDS="$tmp/hung-pids"; : > "$HUNG_PIDS"
run_hung() { # <args...>
  PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
    TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" TEAM_AUDIT_FLEET_HEALTH_JSON="" \
    TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
    DOTFILES="$D" bash "$hung/team-audit.sh" "$@" "$P" 2>&1
}
rm "$hung/check-ci-perf.py"; cp "$hung/stuck" "$hung/check-ci-perf.py"
start=$SECONDS
out=$(TEAM_AUDIT_CHECK_TIMEOUT_S=5 run_hung --check); code=$?
assert_match "a hung check is a WARN and exits 1" "$out" "$code" 1 '^WARN ci-perf: timed out, so its findings are missing$'
assert_match "a hung check marks the run incomplete" "$out" "$code" 1 '^team-audit: incomplete, 1 check\(s\) timed out$'
assert_not_match "a hung check is never a clean pass" "$out" 'team-audit: clean'
if [ $((SECONDS - start)) -lt 60 ]; then pass=$((pass+1)); echo "ok   a hung check ends at its limit"; else fail=$((fail+1)); echo "FAIL a hung check took $((SECONDS - start))s"; fi
left=0; while read -r pid; do kill -0 "$pid" 2>/dev/null && left=$((left+1)); done < "$HUNG_PIDS"
if [ -s "$HUNG_PIDS" ] && [ "$left" = 0 ]; then pass=$((pass+1)); echo "ok   the hung check and its child are stopped"; else fail=$((fail+1)); echo "FAIL $left hung process(es) left"; fi

out=$(TEAM_AUDIT_CHECK_TIMEOUT_S=5 run_hung --auto-file); code=$?
assert_match "--auto-file with a hung check exits 124" "$out" "$code" 124 '^WARN ci-perf: timed out'
assert_match "--auto-file still finishes its summary" "$out" "$code" 124 '^## Auto-file summary'

out=$(TEAM_AUDIT_CHECK_BUDGET_S=0 run_hung --check); code=$?
assert_match "a check past the shared budget is a WARN, not skipped silently" "$out" "$code" 1 '^WARN pipeline-sla: timed out'

rm "$hung/check-ci-perf.py"
printf 'import sys\nprint("check-ci-perf: gh api failed (HTTP 502)", file=sys.stderr)\nsys.exit(2)\n' > "$hung/check-ci-perf.py"
out=$(run_hung --check); code=$?
assert_match "a failed fetch reports its error" "$out" "$code" 0 '^WARN ci-perf: check-ci-perf: gh api failed \(HTTP 502\)$'

# 5. The daily job with a hung check: the real precheck, team-audit.sh and brief on fake gh and orca. The brief is still
# written, whole, and marked incomplete (#2969)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
day="$tmp/daily"; day_dot="$day/dotfiles"; day_state="$day/home/.local/state/agent-team"; brief="$day_state/self-regression-daily.md"
mkdir -p "$day_state" "$day/bin" "$day/proj" "$day_dot/script" "$day_dot/templates/agent-team"
printf '#!/usr/bin/env bash\necho "[]"\n' > "$day/bin/gh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$day/bin/orca"
chmod +x "$day/bin/gh" "$day/bin/orca"
cp "$here/team-audit.sh" "$here/automation-precheck-team-audit-daily.sh" "$here/self-regression-daily-brief.py" \
  "$here/check-pipeline-sla.py" "$here/brief-lint.sh" "$day_dot/script/"
echo "$day/proj" > "$day_dot/script/team-audit.local.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$day_dot/script/agent-team.sh"
daily() {
  env -u TEAM_AUDIT_SKIP_LIVE_CHECKS -u TEAM_AUDIT_SLA_SNAPSHOT -u TEAM_AUDIT_CI_PERF_SNAPSHOT -u TEAM_AUDIT_AUTO_FILE_STATE \
    -u TEAM_AUDIT_LOG HOME="$day/home" DOTFILES="$day_dot" PATH="$day/bin:$PATH" ORCA_CLI_COMMAND="$day/bin/orca" \
    TEAM_AUDIT_DAILY_LOG="$day/daily.log" AUTOMATION_TRACE_SUMMARY_FILE="$day/summary" TEAM_AUDIT_CHECK_TIMEOUT_S=5 \
    bash "$day_dot/script/automation-precheck-team-audit-daily.sh"
}
printf 'print("{}")\n' > "$day_dot/script/check-ci-perf.py"
daily; code=$?
assert_match "a finished daily job writes its brief" "$(cat "$brief")" "$code" 0 '^Coordinator notice: '
assert_not_match "a finished daily job is not marked incomplete" "$(cat "$brief")" 'audit incomplete'

echo "yesterday" > "$brief"
printf 'import time\ntime.sleep(300)\n' > "$day_dot/script/check-ci-perf.py"
daily; code=$?
assert_match "the daily log keeps the WARN" "$(cat "$day/daily.log")" "$code" 0 '^WARN ci-perf: timed out'
assert_match "the daily summary is not clean" "$(cat "$day/summary")" "$code" 0 '^team-audit findings \(exit 124\)'
assert_match "the brief is marked incomplete" "$(cat "$brief")" "$code" 0 'audit incomplete'
assert_match "the brief says why" "$(cat "$brief")" "$code" 0 'did not finish \(exit 124\)'
assert_match "the brief is whole, down to its last line" "$(cat "$brief")" "$code" 0 '^Coordinator notice: '
assert_not_match "the old brief is replaced" "$(cat "$brief")" '^yesterday$'
if [ -z "$(find "$day_state" -name '*.tmp')" ]; then pass=$((pass+1)); echo "ok   no partial brief file is left"; else fail=$((fail+1)); echo "FAIL a partial brief file is left"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
