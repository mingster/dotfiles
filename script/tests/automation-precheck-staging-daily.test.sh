#!/usr/bin/env bash
# shellcheck disable=SC2015
# Tests for script/automation-precheck-staging-daily.sh and docs/agents/orca-automations.md.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
script="$root/script/automation-precheck-staging-daily.sh"
wrapper="$root/script/automation-precheck-wrapper.sh"
doc="$root/docs/agents/orca-automations.md"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0
check() {
  local desc=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
    echo "ok   $desc"
  else
    fail=$((fail + 1))
    echo "FAIL $desc"
  fi
}

check 'precheck script exists and is executable' test -x "$script"
if [ -f "$script" ]; then
  shellcheck -x --severity=error "$script"
  check 'shellcheck passes on automation-precheck-staging-daily.sh' true
else
  check 'shellcheck passes on automation-precheck-staging-daily.sh' false
fi

mkdir -p "$tmp/bin" "$tmp/state" "$tmp/config"
export PATH="$tmp/bin:$PATH"
export ORCA_LOG="$tmp/orca-calls.log"
export ORCA_CLI_COMMAND="$tmp/bin/orca"

cat >"$tmp/bin/orca" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ORCA_LOG:?}"
if [ "${1:-}" = "orchestration" ] && [ "${2:-}" = "run-list" ]; then
  printf '{"ok":true,"result":{"runs":[{"id":"run_from_list"}]}}\n'
  exit 0
fi
printf '{"ok":true,"result":{"sent":true}}\n'
EOS
chmod +x "$tmp/bin/orca"

export FLEET_WATCH_CONFIG="$tmp/config/fleet-watch.json"
cat >"$FLEET_WATCH_CONFIG" <<'EOF'
{
  "runs": [
    {
      "id": "run_coord_1900",
      "terminal": "term_coord_1900"
    }
  ]
}
EOF

make_repo_with_origin() {
  local bare=$1 work=$2
  git init --bare -q -b main "$bare"
  git clone -q "$bare" "$work"
  git -C "$work" config user.email "test@example.com"
  git -C "$work" config user.name "Test"
  echo "initial" >"$work/file.txt"
  git -C "$work" add file.txt
  git -C "$work" commit -qm "initial commit"
  git -C "$work" push -q -u origin main
}

advance_bare_branch() {
  local bare=$1 branch=$2 msg=$3 clone
  clone="$tmp/work-$(basename "$bare" .git)-$$-$RANDOM"
  git clone -q -b "$branch" "$bare" "$clone"
  git -C "$clone" config user.email "test@example.com"
  git -C "$clone" config user.name "Test"
  printf '%s\n' "$msg" >>"$clone/file.txt"
  git -C "$clone" commit -qam "$msg"
  git -C "$clone" push -q origin "$branch"
  rm -rf "$clone"
}

# --- 1. Wake for the program but skip the staging deploy when origin/main == origin/staging ---
repo_a_bare="$tmp/repo-a.git"
repo_a="$tmp/repo-a"
make_repo_with_origin "$repo_a_bare" "$repo_a"
git -C "$repo_a" push -q origin main:staging

# Advance both main and staging in origin so precheck must fetch origin first
advance_bare_branch "$repo_a_bare" main "synced advance"
git --git-dir="$repo_a_bare" update-ref refs/heads/staging refs/heads/main

log1="$tmp/staging-daily-1.log"
: >"$ORCA_LOG"
rc1=0
FLEET_STAGING_REPOS="$repo_a" STAGING_DAILY_LOG="$log1" bash "$script" >/dev/null 2>&1 || rc1=$?
check 'equal main and staging exits 0' test "$rc1" -eq 0
check 'equal main and staging logs skip of the staging deploy' grep -q 'skip: staging deploy, staging equals main' "$log1"
check 'equal main and staging still wakes the coordinator' grep -q 'orchestration send' "$ORCA_LOG"
check 'equal main and staging wake targets active coordinator run' grep -q 'run:run_coord_1900' "$ORCA_LOG"
check 'equal main and staging wake names the kickoff file' grep -q 'docs/agents/daily-run.md' "$ORCA_LOG"
check 'equal main and staging wake asks for no staging deploy' bash -c '! grep -q "/deploy staging" "$1"' _ "$ORCA_LOG"

# Verify wrapper exits 1 for Orca precheck contract and traces the wake summary
log1_wrap="$tmp/staging-daily-1-wrap.log"
wrap_rc=0
FLEET_STAGING_REPOS="$repo_a" STAGING_DAILY_LOG="$log1_wrap" \
  bash "$wrapper" daily-program-1900 "$log1_wrap" -- bash "$script" || wrap_rc=$?
check 'wrapper exits 1 so Orca skips LLM run' test "$wrap_rc" -eq 1
check 'wrapper records the program wake in summary' grep -q 'summary=wake: program; staging equals main' "$log1_wrap"

# --- 2. Wake coordinator when origin/main is ahead of origin/staging ---
advance_bare_branch "$repo_a_bare" main "new feature on main"
log2="$tmp/staging-daily-2.log"
: >"$ORCA_LOG"
rc2=0
FLEET_STAGING_REPOS="$repo_a" STAGING_DAILY_LOG="$log2" bash "$script" >/dev/null 2>&1 || rc2=$?
check 'ahead origin/main exits 0' test "$rc2" -eq 0
check 'ahead origin/main records ahead repo name in log' grep -q 'repo-a' "$log2"
check 'ahead origin/main sends orchestration wake message' grep -q 'orchestration send' "$ORCA_LOG"
check 'wake message targets active coordinator run' grep -q 'run:run_coord_1900' "$ORCA_LOG"
check 'wake message names ahead repo' grep -q 'repo-a' "$ORCA_LOG"
check 'ahead wake names the kickoff file' grep -q 'docs/agents/daily-run.md' "$ORCA_LOG"
check 'ahead wake asks for the staging deploy' grep -q '/deploy staging' "$ORCA_LOG"
check 'wake message instructs coordinator to dispatch release-manager' grep -q 'release-manager' "$ORCA_LOG"
check 'wake message asks for the swarm live lanes' grep -q 'swarm live lanes' "$ORCA_LOG"
check 'wake message asks for the Walk on a UI release and names the deploy skill' grep -q 'the Walk (.agents/skills/deploy/SKILL.md' "$ORCA_LOG"
check 'wake message states production deploy remains gated on owner approval' grep -qi 'production.*owner' "$ORCA_LOG"

# go_live_date (#1281): before it production is promoted at once, on or after it production waits for the owner.
gl_cfg="$tmp/config/fleet-watch-golive.json"
sed 's|"runs": \[|"go_live_date": "2026-12-01", "runs": [|' "$FLEET_WATCH_CONFIG" >"$gl_cfg"
for gl_today in 2026-11-21 2026-12-01 2026-12-02; do
  : >"$ORCA_LOG"
  FLEET_WATCH_CONFIG="$gl_cfg" STAGING_DAILY_TODAY="$gl_today" FLEET_STAGING_REPOS="$repo_a" \
    STAGING_DAILY_LOG="$tmp/gl-$gl_today.log" bash "$script" >/dev/null 2>&1 || true
  if [ "$gl_today" = 2026-11-21 ]; then
    check 'before go live the wake says to promote the passing sha at once' grep -q 'promote the regression-passing sha to production at once' "$ORCA_LOG"
    check 'before go live the wake does not wait for the owner' bash -c '! grep -qi "owner" "$1"' _ "$ORCA_LOG"
  else
    check "on or after go live ($gl_today) production waits for the owner's approval" grep -q "Production deploy on the owner's approval" "$ORCA_LOG"
    check "on or after go live ($gl_today) the wake does not promote at once" bash -c '! grep -q "at once" "$1"' _ "$ORCA_LOG"
  fi
done

# --- 3. Per-component <component>/staging branches in .claude/hooks/guard-config.json & fleet-pull.json ---
repo_b_bare="$tmp/repo-b.git"
repo_b="$tmp/repo-b"
make_repo_with_origin "$repo_b_bare" "$repo_b"
mkdir -p "$repo_b/.claude/hooks"
cat >"$repo_b/.claude/hooks/guard-config.json" <<'EOF'
{
  "stage_branches": [
    "web2/staging",
    "web2/production",
    "api/staging",
    "api/production"
  ]
}
EOF
git -C "$repo_b" add .claude/hooks/guard-config.json
git -C "$repo_b" commit -qm "add guard-config"
git -C "$repo_b" push -q origin main
git -C "$repo_b" push -q origin main:web2/staging
git -C "$repo_b" push -q origin main:api/staging

cat >"$tmp/state/fleet-pull.json" <<EOF
{
  "hosts": [],
  "repos": ["$repo_b"]
}
EOF

# 3a. All component staging branches equal origin/main -> wake without staging deploy
log3a="$tmp/staging-daily-3a.log"
: >"$ORCA_LOG"
rc3a=0
env -u FLEET_STAGING_REPOS AGENT_STATE_DIR="$tmp/state" STAGING_DAILY_LOG="$log3a" bash "$script" >/dev/null 2>&1 || rc3a=$?
check 'component staging branches equal to main exits 0' test "$rc3a" -eq 0
check 'component staging branches equal to main logs skip' grep -q 'skip: staging deploy, staging equals main' "$log3a"
check 'component staging branches equal to main still wakes' grep -q 'orchestration send' "$ORCA_LOG"
check 'component staging branches equal to main wake asks for no staging deploy' bash -c '! grep -q "/deploy staging" "$1"' _ "$ORCA_LOG"

# 3b. Advance origin/main and origin/api/staging, leaving origin/web2/staging behind -> wake naming web2/staging
advance_bare_branch "$repo_b_bare" main "web2 change on main"
git --git-dir="$repo_b_bare" update-ref refs/heads/api/staging refs/heads/main

log3b="$tmp/staging-daily-3b.log"
: >"$ORCA_LOG"
rc3b=0
env -u FLEET_STAGING_REPOS AGENT_STATE_DIR="$tmp/state" STAGING_DAILY_LOG="$log3b" bash "$script" >/dev/null 2>&1 || rc3b=$?
check 'behind component staging branch exits 0' test "$rc3b" -eq 0
check 'behind component staging branch wakes coordinator' grep -q 'orchestration send' "$ORCA_LOG"
check 'wake message records ahead component web2/staging' grep -q 'web2/staging' "$ORCA_LOG"
if grep -q 'api/staging' "$ORCA_LOG"; then
  check 'up-to-date component api/staging is not listed as ahead' false
else
  check 'up-to-date component api/staging is not listed as ahead' true
fi

# --- 3c. Configured staging branch missing on origin logs warn and wakes without staging deploy ---
repo_c_bare="$tmp/repo-c.git"
repo_c="$tmp/repo-c"
make_repo_with_origin "$repo_c_bare" "$repo_c"
mkdir -p "$repo_c/.claude/hooks"
cat >"$repo_c/.claude/hooks/guard-config.json" <<'EOF'
{
  "stage_branches": [
    "uncreated/staging"
  ]
}
EOF
git -C "$repo_c" add .claude/hooks/guard-config.json
git -C "$repo_c" commit -qm "add guard-config with uncreated staging branch"
git -C "$repo_c" push -q origin main

log3c="$tmp/staging-daily-3c.log"
: >"$ORCA_LOG"
rc3c=0
FLEET_STAGING_REPOS="$repo_c" STAGING_DAILY_LOG="$log3c" bash "$script" >/dev/null 2>&1 || rc3c=$?
check 'missing configured staging branch on origin exits 0' test "$rc3c" -eq 0
check 'missing configured staging branch on origin logs warn' grep -q 'warn:.*origin/uncreated/staging' "$log3c"
check 'missing configured staging branch on origin logs skip' grep -q 'skip: staging deploy, staging equals main' "$log3c"
check 'missing configured staging branch on origin still wakes' grep -q 'orchestration send' "$ORCA_LOG"

# --- 3d. Missing coordinator run id in fleet-watch config logs error and exits without sending ---
empty_fw="$tmp/config/fleet-watch-empty.json"
cat >"$empty_fw" <<'EOF'
{
  "runs": []
}
EOF
log3d="$tmp/staging-daily-3d.log"
: >"$ORCA_LOG"
rc3d=0
FLEET_WATCH_CONFIG="$empty_fw" FLEET_STAGING_REPOS="$repo_a" STAGING_DAILY_LOG="$log3d" bash "$script" >/dev/null 2>&1 || rc3d=$?
check 'missing coordinator run id exits non-zero' test "$rc3d" -ne 0
check 'missing coordinator run id logs error' grep -q 'error:.*coordinator run id' "$log3d"
check 'missing coordinator run id does not call orca' test ! -s "$ORCA_LOG"

# --- 3e. Repo resolution uses only fleet-pull config repos (plus FLEET_STAGING_REPOS) and ignores other fallbacks ---
fallback_state="$tmp/fallback-state"
mkdir -p "$fallback_state"
cat >"$fallback_state/fleet-config.json" <<EOF
{
  "repos": ["$repo_a"]
}
EOF
fw_with_roots="$tmp/config/fleet-watch-roots.json"
cat >"$fw_with_roots" <<EOF
{
  "runs": [{"id": "run_coord_1900"}],
  "issue_scan": {
    "repo_roots": {"owner/repo-a": "$repo_a"}
  }
}
EOF
log3e="$tmp/staging-daily-3e.log"
: >"$ORCA_LOG"
rc3e=0
env -u FLEET_STAGING_REPOS AGENT_STATE_DIR="$fallback_state" FLEET_WATCH_CONFIG="$fw_with_roots" STAGING_DAILY_LOG="$log3e" bash "$script" >/dev/null 2>&1 || rc3e=$?
check 'ignores non-fleet-pull fallbacks exits 0' test "$rc3e" -eq 0
check 'ignores fleet-config.json and fleet-watch repo_roots fallbacks (no repo-a)' bash -c '! grep -q "repo-a" "$1"' _ "$ORCA_LOG"
check 'no configured repositories still wakes the coordinator' grep -q 'orchestration send' "$ORCA_LOG"
check 'ignores non-fleet-pull fallbacks and logs no configured repositories' grep -q 'no configured repositories' "$log3e"

# --- 3b. A scheduled run has no Orca terminal: the wake must pass --from and log why a send fails ---
cat >"$tmp/bin/orca" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ORCA_LOG:?}"
case " $* " in
  *" --from term_coord_1900 "*) printf '{"ok":true}\n'; exit 0 ;;
esac
echo 'error: no_active_sender_terminal: pass --from' >&2
exit 1
EOS
log3f="$tmp/staging-daily-3f.log"
: >"$ORCA_LOG"
rc3f=0
FLEET_STAGING_REPOS="$repo_a" STAGING_DAILY_LOG="$log3f" bash "$script" >/dev/null 2>&1 || rc3f=$?
check 'wake without a sender terminal passes the coordinator terminal as --from' grep -q -- '--from term_coord_1900' "$ORCA_LOG"
check 'wake with --from succeeds' test "$rc3f" -eq 0
log3g="$tmp/staging-daily-3g.log"
rc3g=0
FLEET_WATCH_CONFIG="$fw_with_roots" FLEET_STAGING_REPOS="$repo_a" STAGING_DAILY_LOG="$log3g" bash "$script" >/dev/null 2>&1 || rc3g=$?
check 'wake failure exits 1' test "$rc3g" -eq 1
check 'wake failure logs the Orca error text' grep -q 'no_active_sender_terminal' "$log3g"

# --- 4. Documentation in docs/agents/orca-automations.md ---
check 'docs/agents/orca-automations.md documents daily-program-1900' grep -q 'daily-program-1900' "$doc"
check 'docs/agents/orca-automations.md drops staging-daily-1900' bash -c '! grep -q "staging-daily-1900" "$1"' _ "$doc"
check 'docs/agents/orca-automations.md documents 0 19 * * *' grep -q '0 19 \* \* \*' "$doc"
check 'docs/agents/orca-automations.md documents Asia/Taipei' grep -q 'Asia/Taipei' "$doc"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
