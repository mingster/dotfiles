#!/usr/bin/env bash
# team-audit.sh regressions R1 to R9: auto-file state, fingerprints, backlog floor, cooldowns, bad JSON, tier 0 and caps.
# Split from team-audit.test.sh so the parts run on different CI shards (#2900).
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/team-audit-fixture.sh disable=SC1091
. "$here/tests/lib/team-audit-fixture.sh"

# Override with_pipeline for this test so the unrelated pre-existing stdin finding in
# take-over-coordinator.sh on main does not fail clean-tree checks against the fake dotfiles dir (#3364).
with_pipeline() {
  local f base
  for f in "$here"/*; do
    base=$(basename "$f")
    case "$base" in agent-team.sh|tests|take-over-coordinator.sh) continue ;; esac
    [ -e "$D/script/$base" ] || ln -s "$f" "$D/script/$base"
  done
}

fake_ssh
export GH_READY # setup fills it and the fake gh prints it; unexported, the labels check only warns

# --- Round 2 cold-review regression tests (#2765) ---

# R1. Blocker 1: corrupt or unreadable auto-file state fails closed without overwriting state
setup; withremote; with_pipeline; reset_af
printf '{not valid json' > "$tmp/af-state.json"
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "corrupt auto-file state fails closed (exit 2)" "$out" "$code" 2 'cannot read auto-file state'
if [ ! -s "$FAKE_GH_CREATED" ] && [ "$(cat "$tmp/af-state.json")" = "{not valid json" ]; then
  pass=$((pass+1)); echo "ok   corrupt state creates 0 issues and is not overwritten"
else
  fail=$((fail+1)); echo "FAIL corrupt state mutated gh or state"
fi

printf '[]\n' > "$tmp/af-state.json"
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "non-object auto-file state fails closed (exit 2)" "$out" "$code" 2 'invalid auto-file state'

mkdir -p "$tmp/af-state-dir"
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state-dir" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "directory path auto-file state fails closed (exit 2)" "$out" "$code" 2 'cannot read auto-file state'

if [ "$(id -u)" -ne 0 ]; then
  printf '{"filed_events":[],"fingerprints":{}}\n' > "$tmp/af-state-unreadable.json"
  chmod 000 "$tmp/af-state-unreadable.json"
  out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state-unreadable.json" \
        TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
        TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
        DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
  chmod 600 "$tmp/af-state-unreadable.json"
  assert_match "unreadable auto-file state fails closed (exit 2)" "$out" "$code" 2 'cannot read auto-file state'
fi

# R2. Blocker 2: observation fingerprint stays stable across --log date/count/evidence bumps
setup; withremote; with_pipeline; reset_af
cat > "$tmp/af-obs.tsv" <<'TSV'
date	finding	evidence	count	fix ticket	status
2026-12-19	repeated stale label drift	PR #13, PR #14	2	-	open
TSV
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "observation uses stable fingerprint without date/count" "$out" "$code" 0 'AUTO-FILE FILED observation:repeated-stale-label-drift:'
assert_not_match "observation fingerprint omits logged date suffix" "$out" 'observation:repeated-stale-label-drift-logged'

# Bump via --log (new date, count=3, new evidence) -> must DEDUP against the open issue
TEAM_AUDIT_DATE="2026-12-20" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" DOTFILES="$D" "$here/team-audit.sh" --log "repeated stale label drift" "PR #15" >/dev/null
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T13:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "bumped observation deduplicates against open issue" "$out" "$code" 0 'AUTO-FILE DEDUP observation:repeated-stale-label-drift:'
if [ "$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')" = 1 ]; then pass=$((pass+1)); echo "ok   bumped observation creates 0 duplicate issues"; else fail=$((fail+1)); echo "FAIL bumped observation filed duplicate"; cat "$FAKE_GH_CREATED"; fi

# Close issue at 2026-12-20T14:00:00Z, bump via --log on 2026-12-21 with PR #16 -> must hit 24h COOLDOWN
python3 - "$FAKE_GH_STORE" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["issues"][0]["state"] = "CLOSED"
d["issues"][0]["closedAt"] = "2026-12-20T14:00:00Z"
json.dump(d, open(p, "w"))
PY
TEAM_AUDIT_DATE="2026-12-21" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" DOTFILES="$D" "$here/team-audit.sh" --log "repeated stale label drift" "PR #16" >/dev/null
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T16:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "bumped observation respects 24h cooldown" "$out" "$code" 0 'AUTO-FILE COOLDOWN observation:repeated-stale-label-drift:'

# After cooldown expires, 2nd breach files strike 2/2; closing and bumping again trips circuit breaker
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-21T15:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "bumped observation reaches strike 2/2 on same fingerprint" "$out" "$code" 0 'AUTO-FILE FILED observation:repeated-stale-label-drift: .*strike 2/2'
python3 - "$FAKE_GH_STORE" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["issues"][1]["state"] = "CLOSED"
d["issues"][1]["closedAt"] = "2026-12-21T16:00:00Z"
json.dump(d, open(p, "w"))
PY
TEAM_AUDIT_DATE="2026-12-22" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" DOTFILES="$D" "$here/team-audit.sh" --log "repeated stale label drift" "PR #17" >/dev/null
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-22T17:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "bumped observation trips 2-strike circuit breaker on same fingerprint" "$out" "$code" 0 'AUTO-FILE ESCALATE observation:repeated-stale-label-drift: circuit breaker tripped'

# R3. Blocker 3: --config and --root keep backlog_floor active and child --check preserves pr_watch/issue_scan repos
setup; withremote; with_pipeline; reset_af
mkdir -p "$P/docs/intent/sample"
printf '# Ticket\n' > "$P/docs/intent/sample/tickets.md"
( cd "$P" && git add -A && git -c user.name=t -c user.email=t@t commit -qm "add tickets" && git update-ref refs/remotes/origin/main HEAD )
cat > "$tmp/fw-backlog.json" <<JSON
{
  "work_order": {"backlog_floor": 20},
  "repo_roots": {"acme/project-alpha": "$P"},
  "pr_watch": {"repos": ["acme/pr-only"]},
  "issue_scan": {"repos": ["acme/issue-only"]}
}
JSON
mkdir -p "$tmp/slabing"
cat > "$tmp/slabing/gh" <<'EOS'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["GH_CALLS"], "a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\n")
if args[:2] == ["issue", "list"]:
    if "ready-for-agent" in args:
        if "acme/project-alpha" in args:
            print(json.dumps([
                {"number": i, "labels": [{"name": "ready-for-agent"}], "assignees": []}
                for i in range(1, 16)
            ]))
        else:
            print("[]")
    else:
        print("[]")
elif args[:2] == ["pr", "list"]:
    print("[]")
elif args[:2] == ["api", "graphql"]:
    print(open(os.environ["GH_FX"] + "/team-audit-graphql.json").read())
elif args[:1] == ["api"]:
    print('{"workflow_runs":[]}')
else:
    print("[]")
EOS
chmod +x "$tmp/slabing/gh"

: > "$GH_CALLS"
out=$(PATH="$tmp/slabing:$PATH" FLEET_WATCH_CONFIG="$tmp/fw-backlog.json" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --check 2>&1); code=$?
assert_match "--check passes --config and --root so backlog_floor breaches at 15 < 20" "$out" "$code" 1 'FINDING pipeline-sla: backlog_floor'
if grep -q 'acme/pr-only' "$GH_CALLS" && grep -q 'acme/issue-only' "$GH_CALLS"; then
  pass=$((pass+1)); echo "ok   --check includes pr_watch.repos and issue_scan.repos"
else
  fail=$((fail+1)); echo "FAIL --check dropped pr_watch or issue_scan repos"; cat "$GH_CALLS"
fi

: > "$GH_CALLS"
out=$(PATH="$tmp/slabing:$PATH" FLEET_WATCH_CONFIG="$tmp/fw-backlog.json" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_LOG="$tmp/obs-empty.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --report 2>&1); code=$?
assert_match "--report child --check keeps backlog_floor active" "$out" "$code" 1 'backlog_floor'
if grep -q 'acme/pr-only' "$GH_CALLS" && grep -q 'acme/issue-only' "$GH_CALLS"; then
  pass=$((pass+1)); echo "ok   --report child --check preserves pr_watch.repos and issue_scan.repos"
else
  fail=$((fail+1)); echo "FAIL --report child --check dropped pr_watch or issue_scan repos"; cat "$GH_CALLS"
fi

: > "$GH_CALLS"
out=$(PATH="$tmp/slabing:$PATH" FLEET_WATCH_CONFIG="$tmp/fw-backlog.json" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --auto-file --dry-run 2>&1); code=$?
assert_match "--auto-file child --check keeps backlog_floor active" "$out" "$code" 0 'AUTO-FILE DRY-RUN FILE pipeline-sla:backlog_floor'
if grep -q 'acme/pr-only' "$GH_CALLS" && grep -q 'acme/issue-only' "$GH_CALLS"; then
  pass=$((pass+1)); echo "ok   --auto-file child --check preserves pr_watch.repos and issue_scan.repos"
else
  fail=$((fail+1)); echo "FAIL --auto-file child --check dropped pr_watch or issue_scan repos"; cat "$GH_CALLS"
fi

# R4. Blocker 4: escalation 24h post-close cooldown + 14d strike expiry resets circuit_broken
setup; withremote; with_pipeline; reset_af
cat > "$FAKE_GH_STORE" <<'JSON'
{
  "next": 300,
  "issues": [
    {
      "number": 250,
      "title": "team-audit escalate: pipeline-sla pr_cycle_time",
      "labels": ["owner", "P1", "role:ops", "size:S"],
      "state": "CLOSED",
      "closedAt": "2026-12-20T10:00:00Z",
      "body": "escalated"
    }
  ]
}
JSON
cat > "$tmp/af-state.json" <<'JSON'
{
  "filed_events": [],
  "fingerprints": {
    "pipeline-sla:pr_cycle_time": {
      "open_issue": null,
      "closed_at": "2026-12-18T10:00:00Z",
      "strikes": ["2026-12-10T10:00:00Z", "2026-12-16T10:00:00Z", "2026-12-18T10:00:00Z"],
      "circuit_broken": true,
      "escalation_issue": 250,
      "last_title": "team-audit: pipeline-sla pr_cycle_time"
    }
  }
}
JSON
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "closed escalation enforces 24h cooldown" "$out" "$code" 0 'AUTO-FILE COOLDOWN pipeline-sla:pr_cycle_time'
if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   closed escalation cooldown creates 0 issues"; else fail=$((fail+1)); echo "FAIL escalation cooldown bypassed"; cat "$FAKE_GH_CREATED"; fi

# After 25h (still within 14d of strikes), re-escalation is allowed
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-21T11:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "closed escalation re-escalates after 24h cooldown while strikes remain" "$out" "$code" 0 'AUTO-FILE ESCALATE pipeline-sla:pr_cycle_time'

# Advance 25 days past all strikes -> circuit_broken must reset to false and resume normal strike 1/2
python3 - "$FAKE_GH_STORE" "$tmp/af-state.json" <<'PY'
import json, sys
store_p, state_p = sys.argv[1], sys.argv[2]
st = json.load(open(store_p))
for iss in st["issues"]:
    iss["state"] = "CLOSED"
    iss["closedAt"] = "2026-12-22T10:00:00Z"
json.dump(st, open(store_p, "w"))
PY
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2027-01-10T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "expired strikes reset circuit_broken and resume strike 1/2 filing" "$out" "$code" 0 'AUTO-FILE FILED pipeline-sla:pr_cycle_time: .*strike 1/2'
cb_reset=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["fingerprints"]["pipeline-sla:pr_cycle_time"]["circuit_broken"])' "$tmp/af-state.json")
if [ "$cb_reset" = "False" ]; then pass=$((pass+1)); echo "ok   circuit_broken persisted as false after strike expiry"; else fail=$((fail+1)); echo "FAIL circuit_broken stayed $cb_reset"; fi

# R5. Note 2: invalid JSON on exit 1 from check-pipeline-sla.py and check-ci-perf.py emits WARN
setup; withremote; with_pipeline
rm -rf "$tmp/badjson" && mkdir -p "$tmp/badjson"
ln -s "$here/team-audit.sh" "$tmp/badjson/team-audit.sh"
ln -s "$here/check-pipeline-regression.sh" "$tmp/badjson/check-pipeline-regression.sh"
ln -s "$here/check-agent-guide.sh" "$tmp/badjson/check-agent-guide.sh"
cat > "$tmp/badjson/check-pipeline-sla.py" <<'PY'
import sys
print("not-json{")
sys.exit(1)
PY
cat > "$tmp/badjson/check-ci-perf.py" <<'PY'
import sys
print("still-not-json{")
sys.exit(1)
PY
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" bash "$tmp/badjson/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "invalid JSON from check-pipeline-sla.py emits WARN" "$out" "$code" 0 'WARN pipeline-sla: invalid JSON'
assert_match "invalid JSON from check-ci-perf.py emits WARN" "$out" "$code" 0 'WARN ci-perf: invalid JSON'

# R6. Note 3: skills check does not double-scan DOTFILES
setup; withremote; with_pipeline
mkdir -p "$D/.agents/skills/dup"
printf -- '---\nname: dup\n---\n' > "$D/.agents/skills/dup/SKILL.md"
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" DOTFILES="$D" "$here/team-audit.sh" --check "$D" "$P" 2>&1); code=$?
dup_hits=$(printf '%s\n' "$out" | grep -c 'dup/SKILL.md: no description')
if [ "$code" = 1 ] && [ "$dup_hits" = 1 ]; then
  pass=$((pass+1)); echo "ok   skills check scans DOTFILES once (1 finding, not 2)"
else
  fail=$((fail+1)); echo "FAIL skills double-scan hits=$dup_hits (exit $code)"; echo "$out"
fi

# R7. Note 4: tier0-audit auto-files over-bar FAIL rate, honors TEAM_AUDIT_SKIP_LIVE_CHECKS=1, and WARNs on failure
setup; withremote; with_pipeline; reset_af
now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '2026-W50\tacme/project-alpha\t42\t0123456789abcdef0123456789abcdef01234567\t%s\n' "$now_iso" > "$tmp/af-tier0.tsv"
mkdir -p "$tmp/t0bin"
cat > "$tmp/t0bin/gh" <<'EOS'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["GH_CALLS"], "a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\n")
if args[:3] == ["pr", "view", "42"]:
    print(json.dumps({"comments": [{"body": "Audit: FAIL merged=0123456789abcdef0123456789abcdef01234567", "isMinimized": False, "includesCreatedEdit": False}]}))
elif args[:2] in (["issue", "list"], ["issue", "view"], ["issue", "create"]):
    os.execv(os.environ["AF_REAL_GH"], [os.environ["AF_REAL_GH"]] + args)
else:
    print("[]")
EOS
chmod +x "$tmp/t0bin/gh"
: > "$GH_CALLS"
out=$(PATH="$tmp/t0bin:$PATH" AF_REAL_GH="$tmp/afbin/gh" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "tier0-audit over bar auto-files issue" "$out" "$code" 0 'AUTO-FILE FILED tier0-audit:acme-project-alpha:'
if [ "$(wc -l < "$FAKE_GH_CREATED" | tr -d ' ')" = 1 ]; then pass=$((pass+1)); echo "ok   tier0-audit created 1 issue"; else fail=$((fail+1)); echo "FAIL tier0-audit created wrong count"; cat "$FAKE_GH_CREATED"; fi

: > "$GH_CALLS"
out=$(PATH="$tmp/t0bin:$PATH" AF_REAL_GH="$tmp/afbin/gh" TEAM_AUDIT_SKIP_LIVE_CHECKS=1 TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" \
      TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state-skip.json" TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "TEAM_AUDIT_SKIP_LIVE_CHECKS=1 skips tier0-audit with WARN" "$out" "$code" 0 'WARN tier0-audit: skipped \(TEAM_AUDIT_SKIP_LIVE_CHECKS=1\)'
if ! grep -q '^pr view' "$GH_CALLS"; then pass=$((pass+1)); echo "ok   TEAM_AUDIT_SKIP_LIVE_CHECKS=1 made no gh pr view call"; else fail=$((fail+1)); echo "FAIL gh pr view called under TEAM_AUDIT_SKIP_LIVE_CHECKS=1"; cat "$GH_CALLS"; fi

rm -rf "$tmp/t0fail" && mkdir -p "$tmp/t0fail"
ln -s "$here/team-audit.sh" "$tmp/t0fail/team-audit.sh"
ln -s "$here/check-pipeline-regression.sh" "$tmp/t0fail/check-pipeline-regression.sh"
ln -s "$here/check-agent-guide.sh" "$tmp/t0fail/check-agent-guide.sh"
ln -s "$here/check-pipeline-sla.py" "$tmp/t0fail/check-pipeline-sla.py"
ln -s "$here/check-ci-perf.py" "$tmp/t0fail/check-ci-perf.py"
ln -s "$here/brief-lint.sh" "$tmp/t0fail/brief-lint.sh"
cat > "$tmp/t0fail/tier0-audit.py" <<'PY'
import sys
print("boom", file=sys.stderr)
sys.exit(1)
PY
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state-t0err.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
      DOTFILES="$D" bash "$tmp/t0fail/team-audit.sh" --auto-file "$P" 2>&1); code=$?
assert_match "tier0-audit.py failure emits WARN" "$out" "$code" 0 'WARN tier0-audit: report failed for .*boom'

# R8. Note 5: ci-perf respects severity (P2 for single_test_file_outlier)
python3 - "$tmp/ci-outlier.json" <<'PY'
import json, sys
base_ts = [f"2026-12-{d:02d}T10:00:00Z" for d in range(14, 21)]
runs = [
    {
        "repo": "mingster/dotfiles",
        "id": 4000 + i,
        "event": "pull_request",
        "status": "completed",
        "conclusion": "success",
        "completed_at": ts,
        "fallback": False,
        "jobs": [
            {"id": 5000 + i, "name": "shellcheck", "status": "completed", "conclusion": "success", "duration_s": 8},
            {"id": 6000 + i, "name": "script-tests", "status": "completed", "conclusion": "success", "duration_s": 130, "log": "Timed script/tests/slow.test.sh: 120.0s, exit 0\n"},
        ],
    }
    for i, ts in enumerate(base_ts)
]
open(sys.argv[1], "w").write(json.dumps({"generated_at": "2026-12-20T12:00:00Z", "repos": ["mingster/dotfiles"], "runs": runs}))
PY
setup; withremote; with_pipeline; reset_af
out=$(TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" \
      TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-outlier.json" DOTFILES="$D" "$here/team-audit.sh" --check "$P" 2>&1); code=$?
assert_match "--check preserves P2 severity for single_test_file_outlier" "$out" "$code" 1 'FINDING ci-perf: single_test_file_outlier breach \(P2\):'
out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
      TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
      TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-outlier.json" \
      DOTFILES="$D" "$here/team-audit.sh" --auto-file --dry-run "$P" 2>&1); code=$?
assert_match "--auto-file labels single_test_file_outlier as P2" "$out" "$code" 0 'AUTO-FILE DRY-RUN FILE ci-perf:single_test_file_outlier: .*labels=P2,ready-for-agent,role:ops,size:S'

# R9. #2873: the rate caps still hold back a P2, at both limits, and create nothing
cap_p2() { # cap_p2 <name> <expected cap text> <filed_events timestamp>...
  local name=$1 want=$2; shift 2
  setup; withremote; with_pipeline; reset_af
  python3 - "$tmp/af-state.json" "$@" <<'PY'
import json, sys
events = [{"ts": ts, "fp": f"a:{i}", "issue": i, "title": f"t{i}"} for i, ts in enumerate(sys.argv[2:], 1)]
json.dump({"filed_events": events, "fingerprints": {}}, open(sys.argv[1], "w"))
PY
  out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
        TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
        TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-outlier.json" \
        DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
  assert_match "$name" "$out" "$code" 0 "AUTO-FILE RATE-CAP ci-perf:single_test_file_outlier: skipped .$want reached"
  if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   $name, 0 issues created"; else fail=$((fail+1)); echo "FAIL $name created issues"; cat "$FAKE_GH_CREATED"; fi
}
cap_p2 "P2 stays under the 24h cap" "24h cap 2/2" 2026-12-20T08:00:00Z 2026-12-20T09:00:00Z
cap_p2 "P2 stays under the 7d cap" "7d cap 5/5" 2026-12-14T12:00:00Z 2026-12-15T12:00:00Z 2026-12-16T12:00:00Z 2026-12-17T12:00:00Z 2026-12-18T12:00:00Z

# R10. #2951: sync drift is expected after a template merge, so it keeps filing and never escalates to the owner.
# A non-sync fingerprint with the same history in the same run still trips the breaker.
setup; withremote; with_pipeline; reset_af
echo 'hand edit' >> "$P/.agents/skills/elon/SKILL.md"
cat > "$tmp/af-state.json" <<'JSON'
{
  "filed_events": [],
  "fingerprints": {
    "sync:proj": {
      "open_issue": null,
      "closed_at": "2026-12-18T10:00:00Z",
      "strikes": ["2026-12-10T10:00:00Z", "2026-12-14T10:00:00Z", "2026-12-16T10:00:00Z"],
      "circuit_broken": true,
      "escalation_issue": null,
      "last_title": "team-audit: sync proj"
    },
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
sync_run() {
  out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
        TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" \
        TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-breach.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
        DOTFILES="$D" "$here/team-audit.sh" --auto-file "$P" 2>&1); code=$?
}
sync_run
assert_match "sync drift on the 4th breach in 14d still files" "$out" "$code" 0 'AUTO-FILE FILED sync:proj: '
assert_not_match "sync drift never trips the circuit breaker" "$out" 'AUTO-FILE (ESCALATE|CIRCUIT-BREAKER) sync:'
assert_match "a non-sync fingerprint still trips the breaker on strike 3" "$out" "$code" 0 'AUTO-FILE ESCALATE pipeline-sla:pr_cycle_time: circuit breaker tripped'
sync_check=$(python3 - "$FAKE_GH_CREATED" "$tmp/af-state.json" <<'PY'
import json, sys
rows = {r["title"]: r for r in (json.loads(l) for l in open(sys.argv[1]) if l.strip())}
state = json.load(open(sys.argv[2]))["fingerprints"]
sync = rows.get("team-audit: sync proj", {"labels": [], "body": ""})
esc = rows.get("team-audit escalate: pipeline-sla pr_cycle_time", {"labels": []})
ok = (
    len(rows) == 2
    and "ready-for-agent" in sync["labels"]
    and not {"needs-elon", "owner"} & set(sync["labels"])
    and "/2 in 14d" not in sync["body"]
    and esc["labels"] == ["owner", "P1", "role:ops", "size:S"]
    and "needs-elon" not in esc["labels"]
    and "ready-for-agent" not in esc["labels"]
    and state["sync:proj"]["circuit_broken"] is False
    and state["pipeline-sla:pr_cycle_time"]["circuit_broken"] is True
)
print("OK" if ok else f"BAD rows={rows} state={state}")
PY
)
if [ "$sync_check" = "OK" ]; then pass=$((pass+1)); echo "ok   sync issue is ready-for-agent, only the non-sync one goes to the owner"; else fail=$((fail+1)); echo "FAIL sync labels: $sync_check"; fi
sync_run
assert_match "an open sync issue is still deduplicated" "$out" "$code" 0 'AUTO-FILE DEDUP sync:proj: already open as #'

# R11. #2995: a script that reads all of stdin and ignores its file argument is a finding, a safe one is not
setup
mkdir -p "$P/bin/tests" "$P/script"
put() { cat > "$P/$1"; }
# Flagged: bad-*
put bin/bad-ts.ts <<'EOS'
// Usage: bun bin/bad-ts.ts < body   (process.argv[2] is not read)
const body = await Bun.stdin.text();
if (!body) process.exit(1);
EOS
put bin/bad-fd.mjs <<'EOS'
import fs from "node:fs";
const conf = fs.readFileSync("conf.json", "utf8");
const strict = process.argv.includes("--strict");
console.log(conf, strict, fs.readFileSync(0, "utf8"));
EOS
put bin/bad-tty.ts <<'EOS'
if (process.stdin.isTTY) console.log("waiting for input");
console.log(await Bun.stdin.text());
EOS
put script/bad-py.py <<'EOS'
import argparse, sys
parser = argparse.ArgumentParser()
parser.add_argument("cmd", choices=["a", "b"])
parser.add_argument("--conf")
args = parser.parse_args()
print(open(args.conf).read(), sys.stdin.read())
EOS
put script/bad-json.py <<'EOS'
import json, sys
print(json.load(sys.stdin))
EOS
put script/bad-dev.py <<'EOS'
print(open("/dev/stdin").read())
EOS
put script/bad-sh.sh <<'EOS'
#!/usr/bin/env bash
name=$1
body="$(cat)"
echo "$name $body"
EOS
put bin/bad-plain <<'EOS'
#!/usr/bin/env bash
cat > "$TMPDIR/copy"
EOS
# Safe: ok-*
put bin/ok-argv.ts <<'EOS'
const file = process.argv[2];
const body = file ? await Bun.file(file).text() : await Bun.stdin.text();
EOS
put bin/ok-tty.ts <<'EOS'
if (process.stdin.isTTY) {
  console.error("Usage: bun bin/ok-tty.ts < body");
  process.exit(2);
}
console.log(await Bun.stdin.text());
EOS
put script/ok-argv.py <<'EOS'
import argparse, sys
parser = argparse.ArgumentParser()
parser.add_argument("file", nargs="?")
args = parser.parse_args()
print(open(args.file).read() if args.file else sys.stdin.read())
EOS
put script/ok-tty.py <<'EOS'
import sys
if sys.stdin.isatty():
    sys.exit("usage: ok-tty.py < body")
print(sys.stdin.read())
EOS
put script/ok-argv.sh <<'EOS'
file=${1:-}
if [ -n "$file" ]; then body=$(cat "$file"); else body=$(cat); fi
EOS
put script/ok-tty.sh <<'EOS'
[ ! -t 0 ] || { echo "usage: ok-tty.sh < body" >&2; exit 2; }
body=$(cat)
EOS
put script/ok-fed.sh <<'EOS'
# body=$(cat) in a comment
cat > "$TMPDIR/a" <<'INNER'
body=$(cat)
INNER
cat >&2 <<<"$1"
echo "$1" | cat
echo "$1" |
  cat > "$TMPDIR/b"
echo '{}' | python3 -c 'import json, sys; print(json.load(sys.stdin))'
EOS
put bin/tests/ok-skipped.ts <<'EOS'
console.log(await Bun.stdin.text());
EOS
put script/ok-listed.py <<'EOS'
import sys
print(sys.stdin.read())
EOS
put script/stdin-filters.list <<'EOS'
# path, then the reason
script/ok-listed.py a git hook feeds it
script/bad-json.py
EOS
scan_p() { out=$(python3 "$here/lib/check-stdin-scripts.py" "$@" 2>&1 </dev/null); code=$?; }
scan_p "$P"
flagged=$(sed -nE 's/^F.([^ ]+) in .*/\1/p' <<<"$out" | LC_ALL=C sort | tr '\n' ' ')
want="bin/bad-fd.mjs bin/bad-plain bin/bad-ts.ts bin/bad-tty.ts script/bad-dev.py script/bad-json.py script/bad-py.py script/bad-sh.sh "
if [ "$code" = 1 ] && [ "$flagged" = "$want" ]; then
  pass=$((pass+1)); echo "ok   only scripts that ignore a file argument and wait on stdin are flagged (exit 1)"
else
  fail=$((fail+1)); echo "FAIL check-stdin-scripts (exit $code) got: $flagged"; echo "     want: $want"
fi
rm "$P"/bin/bad-* "$P"/script/bad-*
scan_p "$P"
if [ "$code" = 0 ] && [ -z "$out" ]; then
  pass=$((pass+1)); echo "ok   safe scripts pass (exit 0, no output)"
else
  fail=$((fail+1)); echo "FAIL safe scripts (exit $code): $out"
fi
# Pre-existing finding on main: script/take-over-coordinator.sh (#3141); ignore only that file until fixed (#3364).
scan_p "$here/.."
other=$(printf '%s\n' "$out" | grep -vE '^F[[:space:]]+script/take-over-coordinator\.sh in ' | grep -v '^$' || true)
if [ "$code" -le 1 ] && [ -z "$other" ]; then
  pass=$((pass+1)); echo "ok   this repo's own scripts pass (excluding pre-existing take-over-coordinator.sh)"
else
  fail=$((fail+1)); echo "FAIL this repo's own scripts (exit $code): $other"
fi
scan_p
assert_match "no repo root is a usage error" "$out" "$code" 2 '^Usage: '
Q="$tmp/next-repo"; mkdir -p "$Q/bin"; printf 'console.log(await Bun.stdin.text());\n' > "$Q/bin/bad-next.ts"
scan_p "$tmp/no-such-repo"
assert_match "a missing repo path fails instead of passing silently" "$out" "$code" 2 '^W.*/no-such-repo was not checked \(FileNotFoundError\)$'
scan_p "$tmp/no-such-repo" "$Q"
assert_match "the repo after a missing one is still checked" "$out" "$code" 2 '^F.bin/bad-next.ts in '
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$tmp/locked/bin"; chmod 000 "$tmp/locked/bin"
  scan_p "$tmp/locked"
  chmod 700 "$tmp/locked/bin"
  assert_match "an unreadable repo folder fails" "$out" "$code" 2 '^W.*/locked was not checked \(PermissionError\)$'
fi
printf 'def broken(:\n' > "$P/script/ok-argv.py"
scan_p "$P"
assert_match "a script that cannot be parsed is a warning" "$out" "$code" 0 '^W.script/ok-argv.py in .* was not checked \(SyntaxError\)$'
printf '\377\n' > "$P/script/stdin-filters.list"
scan_p "$P" "$Q"
assert_match "an unreadable allowlist is a warning" "$out" "$code" 1 '^W.script/stdin-filters.list in .* was not read'
assert_match "the repo after an unreadable allowlist is still checked" "$out" "$code" 1 '^F.bin/bad-next.ts in '

# The audit runs that check on every project and keeps it for the digest: a finding names files, and issues are public (#2999).
setup; withremote; with_pipeline; reset_af
mkdir -p "$P/bin" "$P/script"
audit_p() { # <flag>...
  out=$(PATH="$tmp/afbin:$PATH" TEAM_AUDIT_NOW="2026-12-20T12:00:00Z" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/af-state.json" \
        TEAM_AUDIT_LOG="$tmp/af-obs.tsv" TIER0_AUDIT_LOG="$tmp/af-tier0.tsv" TEAM_AUDIT_SKIP_LIVE_CHECKS=1 \
        TEAM_AUDIT_SLA_SNAPSHOT="$tmp/sla-clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/ci-clean.json" \
        DOTFILES="$D" "$here/team-audit.sh" "$@" 2>&1); code=$?
}
audit_p --check "$P"
assert_match "--check with no stdin script stays clean" "$out" "$code" 0 '^team-audit: clean$'
assert_not_match "--check with no stdin script prints no stdin-scripts line" "$out" 'stdin-scripts'
printf 'def broken(:\n' > "$P/script/broken.py"
audit_p --check "$P"
assert_match "--check prints a stdin-scripts warning, which is not a finding" "$out" "$code" 0 '^WARN stdin-scripts: script/broken.py in .* was not checked \(SyntaxError\)$'
printf 'console.log(await Bun.stdin.text());\n' > "$P/bin/bad.ts"
audit_p --check "$P"
assert_match "--check reports a script that waits on stdin" "$out" "$code" 1 '^FINDING stdin-scripts: bin/bad.ts in .* reads all of stdin'
audit_p --check "$tmp/no-such-repo" "$P"
assert_match "--check warns about a missing repo (exit 2 of the check)" "$out" "$code" 1 '^WARN stdin-scripts: .*/no-such-repo was not checked'
assert_match "--check still reports the repo after a missing one" "$out" "$code" 1 '^FINDING stdin-scripts: bin/bad.ts in '
audit_p --auto-file "$P"
assert_match "--auto-file keeps a stdin-scripts finding for the digest" "$out" "$code" 0 'AUTO-FILE.*DIGEST.*stdin-scripts'
if [ ! -s "$FAKE_GH_CREATED" ]; then pass=$((pass+1)); echo "ok   --auto-file files no issue for stdin-scripts"; else fail=$((fail+1)); echo "FAIL stdin-scripts was filed"; cat "$FAKE_GH_CREATED"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
