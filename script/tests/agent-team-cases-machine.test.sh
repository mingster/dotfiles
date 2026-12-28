#!/usr/bin/env bash
# Retired scripts and machine mode.
# Part of the agent-team.sh tests, split from agent-team.test.sh so the parts run in parallel (#1325).
# shellcheck source=script/tests/lib/asdf-pin.sh
# shellcheck disable=SC1091
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/agent-team-cases.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/agent-team-cases.sh"

# ── 1. Retired scripts moved to _outdated/ and wired callers ──────────────────
retired_ok=1
for n in adopt-agent-team init-agent-project sync-team-skills agent-project-autoinit; do
  [ ! -e "$real_dotfiles/script/$n.sh" ] && [ -f "$real_dotfiles/_outdated/script/$n.sh" ] || retired_ok=0
done
[ ! -e "$real_dotfiles/script/agent-project-autoinit.test.sh" ] \
  && [ -f "$real_dotfiles/_outdated/script/agent-project-autoinit.test.sh" ] || retired_ok=0
if [ "$retired_ok" -eq 1 ]; then
  check "retired adoption scripts and autoinit test moved to _outdated/" ok
else
  check "retired adoption scripts and autoinit test moved to _outdated/" bad
fi

if grep -q 'script/agent-team.sh" check' "$real_dotfiles/script/head-checks.sh" \
  && grep -q 'script/agent-team.sh" check' "$real_dotfiles/script/ship.sh"; then
  check "head-checks.sh and ship.sh call script/agent-team.sh check" ok
else
  check "head-checks.sh and ship.sh call script/agent-team.sh check" bad
fi

if ! bash "$SCRIPT" reset "$tmp" >/dev/null 2>&1; then
  check "removed reset subcommand is rejected" ok
else
  check "removed reset subcommand is rejected" bad
fi

# ── 2. machine mode ───────────────────────────────────────────────────────────
export HOME="$tmp/home"
unset FLEET_PULL_CONFIG AGENT_STATE_DIR
mkdir -p "$HOME"

out=$(bash "$SCRIPT" machine --dry-run 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$HOME/.claude" ] && grep -q "would link" <<<"$out"; then
  check "machine --dry-run prints planned links without mutating HOME" ok
else
  check "machine --dry-run prints planned links without mutating HOME" bad
fi


mkdir -p "$HOME/.claude"
cat > "$HOME/.claude/settings.json" <<'JSON'
{
  "env": {"CUSTOM_VAR": "1"},
  "permissions": {
    "defaultMode": "default",
    "allow": ["Bash(custom-allow:*)"],
    "deny": ["Bash(custom-deny:*)"]
  },
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "CustomMatcher",
        "hooks": [{"type": "command", "command": "echo custom"}]
      }
    ]
  }
}
JSON

if bash "$SCRIPT" machine >/dev/null 2>&1 \
  && [ -f "$HOME/.claude/agents/elon.md" ] && [ ! -L "$HOME/.claude/agents/elon.md" ] \
  && [ -f "$HOME/.claude/agents/release-manager.md" ] && [ ! -L "$HOME/.claude/agents/release-manager.md" ] \
  && ! grep -q '{{PROJECT_NAME}}' "$HOME/.claude/agents/elon.md" \
  && [ -f "$HOME/.claude/hooks/session-start.md" ] && [ ! -L "$HOME/.claude/hooks/session-start.md" ] \
  && ! grep -q '{{PROJECT_NAME}}' "$HOME/.claude/hooks/session-start.md" \
  && [ -L "$HOME/.claude/hooks/guard-bash.py" ] \
  && [ -L "$HOME/.claude/bin/state-of-play.sh" ] \
  && [ -L "$HOME/.claude/model-routing.md" ] \
  && [ -L "$HOME/.agents/skills/tdd" ] \
  && [ -L "$HOME/.agents/skills/elon" ] \
  && [ -L "$HOME/.claude/skills/elon" ] \
  && [ ! -e "$HOME/.cursor/skills" ] \
  && python3 - <<'PY'
import json, os
s = json.load(open(os.path.expanduser("~/.claude/settings.json")))
assert s["env"]["CUSTOM_VAR"] == "1"
assert s["permissions"]["defaultMode"] == "bypassPermissions"
assert "Bash(custom-allow:*)" in s["permissions"]["allow"]
assert "Bash(custom-deny:*)" in s["permissions"]["deny"]
assert any(g.get("matcher") == "CustomMatcher" for g in s["hooks"]["PreToolUse"])
assert any("$HOME/.claude/hooks/guard-bash.py" in h.get("command", "") for g in s["hooks"]["PreToolUse"] for h in g.get("hooks", []))
PY
then
  check "machine mode writes rendered roles and session-start, links hooks, bins, Tier 1+2 skills and merges settings" ok
else
  check "machine mode writes rendered roles and session-start, links hooks, bins, Tier 1+2 skills and merges settings" bad
fi

printf '{broken json\n' > "$HOME/.claude/settings.json"
if ! bash "$SCRIPT" machine >/dev/null 2>&1; then
  check "machine mode refuses invalid JSON in ~/.claude/settings.json" ok
else
  check "machine mode refuses invalid JSON in ~/.claude/settings.json" bad
fi
rm -f "$HOME/.claude/settings.json"
bash "$SCRIPT" machine >/dev/null 2>&1


# 1324: machine seeds an empty grok_hosts into an existing fleet config and keeps keys already set.
seed_state="$tmp/seed-state"
mkdir -p "$seed_state"
printf '{"hosts":["box"],"repos":["~/r"]}\n' >"$seed_state/fleet-config.json"
AGENT_STATE_DIR="$seed_state" bash "$SCRIPT" machine >/dev/null 2>&1
if jq -e '.grok_hosts == [] and .hosts == ["box"]' "$seed_state/fleet-config.json" >/dev/null 2>&1; then
  printf '{"hosts":["box"],"grok_hosts":["box"]}\n' >"$seed_state/fleet-config.json"
  AGENT_STATE_DIR="$seed_state" bash "$SCRIPT" machine >/dev/null 2>&1
  if jq -e '.grok_hosts == ["box"]' "$seed_state/fleet-config.json" >/dev/null 2>&1; then
    check "machine seeds grok_hosts into the fleet config and never overwrites it" ok
  else
    check "machine seeds grok_hosts into the fleet config and never overwrites it" bad
  fi
else
  check "machine seeds grok_hosts into the fleet config and never overwrites it" bad
fi

# 3154: machine creates ~/.cache/agent-team/walks/{slot-1,slot-2,archive} and performs a one-time move
# of legacy ~/muggle/ and ~/.claude/state/muggle-scratch/ into walks/archive/.
mig_home="$tmp/mig-home"
mkdir -p "$mig_home/muggle/walk-1" "$mig_home/.claude/state/muggle-scratch/old"
echo 'legacy-walk' >"$mig_home/muggle/walk-1/report.md"
echo 'legacy-scratch' >"$mig_home/.claude/state/muggle-scratch/old/report.md"

mig_dry=$(HOME="$mig_home" bash "$SCRIPT" machine --dry-run 2>&1)
if grep -Fq "would move legacy muggle scratch $mig_home/muggle" <<<"$mig_dry" \
  && grep -Fq "would move legacy muggle scratch $mig_home/.claude/state/muggle-scratch" <<<"$mig_dry" \
  && [ -d "$mig_home/muggle" ] && [ -d "$mig_home/.claude/state/muggle-scratch" ] \
  && [ ! -e "$mig_home/.cache/agent-team/walks" ]; then
  check "machine --dry-run plans legacy muggle move without mutating" ok
else
  check "machine --dry-run plans legacy muggle move without mutating" bad
fi

HOME="$mig_home" bash "$SCRIPT" machine >/dev/null 2>&1
if [ -d "$mig_home/.cache/agent-team/walks/slot-1" ] \
  && [ -d "$mig_home/.cache/agent-team/walks/slot-2" ] \
  && [ -d "$mig_home/.cache/agent-team/walks/archive" ] \
  && [ ! -e "$mig_home/muggle" ] \
  && [ ! -e "$mig_home/.claude/state/muggle-scratch" ] \
  && [ -f "$mig_home/.cache/agent-team/walks/archive/legacy-muggle/walk-1/report.md" ] \
  && [ -f "$mig_home/.cache/agent-team/walks/archive/legacy-muggle-scratch/old/report.md" ]; then
  check "machine creates walk slots and moves legacy muggle dirs into walks/archive" ok
else
  check "machine creates walk slots and moves legacy muggle dirs into walks/archive" bad
fi

# Re-running machine is idempotent and skips symlinked legacy paths.
mkdir -p "$tmp/sym-muggle-target"
echo 'keep' >"$tmp/sym-muggle-target/note.txt"
ln -s "$tmp/sym-muggle-target" "$mig_home/muggle"
HOME="$mig_home" bash "$SCRIPT" machine >/dev/null 2>&1
if [ -L "$mig_home/muggle" ] && [ -f "$tmp/sym-muggle-target/note.txt" ]; then
  check "machine is idempotent and skips symlinked legacy muggle path" ok
else
  check "machine is idempotent and skips symlinked legacy muggle path" bad
fi

# 3156: machine installs a pre-commit guard in each configured fleet repo main clone (both default hooks
# and core.hooksPath repos), skips agent-state, blocks direct main commits, and allows linked worktree commits.
pc_home="$tmp/pc-home"
pc_state="$pc_home/agent-state"
pc_plain="$tmp/pc-plain"
pc_githooks="$tmp/pc-githooks"
pc_wt_plain="$tmp/pc-wt-plain"
pc_wt_gh="$tmp/pc-wt-gh"
mkdir -p "$pc_home" "$pc_state"
git init -q -b main "$pc_state"
git init -q -b main "$pc_plain"
git -C "$pc_plain" config user.email test@example.invalid
git -C "$pc_plain" config user.name Test
echo 'v1' >"$pc_plain/a.txt"
git -C "$pc_plain" add a.txt && git -C "$pc_plain" commit -qm init
git -C "$pc_plain" worktree add -q -b feat-plain "$pc_wt_plain" main

git init -q -b main "$pc_githooks"
git -C "$pc_githooks" config user.email test@example.invalid
git -C "$pc_githooks" config user.name Test
mkdir -p "$pc_githooks/.githooks"
printf '#!/usr/bin/env bash\necho commit-msg-ran >> %q\n' "$tmp/gh-hook.log" >"$pc_githooks/.githooks/commit-msg"
chmod +x "$pc_githooks/.githooks/commit-msg"
echo 'v1' >"$pc_githooks/b.txt"
git -C "$pc_githooks" add .githooks/commit-msg b.txt && git -C "$pc_githooks" commit -qm init
git -C "$pc_githooks" config core.hooksPath .githooks
git -C "$pc_githooks" worktree add -q -b feat-gh "$pc_wt_gh" main

printf '{"hosts":[],"repos":["%s","%s","%s"]}\n' "$pc_plain" "$pc_githooks" "$pc_state" >"$pc_state/fleet-pull.json"

pc_dry=$(HOME="$pc_home" AGENT_STATE_DIR="$pc_state" bash "$SCRIPT" machine --dry-run 2>&1)
pc_plain_real=$(cd -P "$pc_plain" && pwd -P)
pc_githooks_real=$(cd -P "$pc_githooks" && pwd -P)
pc_state_real=$(cd -P "$pc_state" && pwd -P)
if grep -Fq "would install main-checkout pre-commit guard in $pc_plain_real" <<<"$pc_dry" \
  && grep -Fq "would install main-checkout pre-commit guard in $pc_githooks_real" <<<"$pc_dry" \
  && ! grep -Fq "pre-commit guard in $pc_state_real" <<<"$pc_dry" \
  && [ ! -e "$pc_plain/.git/hooks/pre-commit" ] \
  && [ ! -e "$pc_githooks/.git/main-hooks" ]; then
  check "machine --dry-run plans main-checkout pre-commit guard without mutating" ok
else
  check "machine --dry-run plans main-checkout pre-commit guard without mutating" bad
fi

HOME="$pc_home" AGENT_STATE_DIR="$pc_state" bash "$SCRIPT" machine >/dev/null 2>&1
if [ -x "$pc_plain/.git/hooks/pre-commit" ] \
  && [ -x "$pc_githooks/.git/main-hooks/pre-commit" ] \
  && [ ! -e "$pc_state/.git/hooks/pre-commit" ] \
  && [ -z "$(git -C "$pc_plain" status --porcelain)" ] \
  && [ -z "$(git -C "$pc_githooks" status --porcelain)" ]; then
  check "machine installs pre-commit guard in plain and .githooks main clones, skips agent-state, keeps tree clean" ok
else
  check "machine installs pre-commit guard in plain and .githooks main clones, skips agent-state, keeps tree clean" bad
fi

# Direct commit in main clone is refused; linked worktree commit succeeds; ALLOW_MAIN_COMMIT=1 works and chains commit-msg.
echo 'v2' >"$pc_plain/a.txt"
git -C "$pc_plain" add a.txt
echo 'v2' >"$pc_githooks/b.txt"
git -C "$pc_githooks" add b.txt
echo 'wt1' >"$pc_wt_plain/wt.txt"
git -C "$pc_wt_plain" add wt.txt
echo 'wt2' >"$pc_wt_gh/wt.txt"
git -C "$pc_wt_gh" add wt.txt

plain_main_ok=0; git -C "$pc_plain" commit -qm blocked 2>"$tmp/pc-plain.err" && plain_main_ok=1 || true
gh_main_ok=0; git -C "$pc_githooks" commit -qm blocked 2>"$tmp/pc-gh.err" && gh_main_ok=1 || true
if [ "$plain_main_ok" -eq 0 ] && grep -Fq 'main checkout' "$tmp/pc-plain.err" \
  && [ "$gh_main_ok" -eq 0 ] && grep -Fq 'main checkout' "$tmp/pc-gh.err" \
  && git -C "$pc_wt_plain" commit -qm ok-wt >/dev/null 2>&1 \
  && git -C "$pc_wt_gh" commit -qm ok-wt >/dev/null 2>&1 \
  && ALLOW_MAIN_COMMIT=1 git -C "$pc_githooks" commit -qm human-ok >/dev/null 2>&1 \
  && grep -Fq 'commit-msg-ran' "$tmp/gh-hook.log"; then
  check "installed pre-commit blocks main commits, allows linked worktree commits, and chains hooks on ALLOW_MAIN_COMMIT=1" ok
else
  check "installed pre-commit blocks main commits, allows linked worktree commits, and chains hooks on ALLOW_MAIN_COMMIT=1" bad
fi

# weekly-update/* branches in a main clone are exempt when not a worker, while stamped workers stay blocked.
git -C "$pc_plain" checkout -q -B weekly-update/2026-12-28-skills
echo 'wu-1' >"$pc_plain/a.txt"
git -C "$pc_plain" add a.txt
wu_worker_ok=0
ORCA_DISPATCH_ID=ctx_worker git -C "$pc_plain" commit -qm blocked-worker 2>"$tmp/pc-wu-worker.err" && wu_worker_ok=1 || true
wu_role_ok=0
WORKER_ROLE=fullstack-dev git -C "$pc_plain" commit -qm blocked-role 2>"$tmp/pc-wu-role.err" && wu_role_ok=1 || true
if [ "$wu_worker_ok" -eq 0 ] && grep -Fq 'main checkout' "$tmp/pc-wu-worker.err" \
  && [ "$wu_role_ok" -eq 0 ] && grep -Fq 'main checkout' "$tmp/pc-wu-role.err" \
  && env -u ORCA_DISPATCH_ID -u WORKER_ROLE git -C "$pc_plain" commit -qm weekly-ok >/dev/null 2>&1; then
  check "installed pre-commit exempts weekly-update/* automation while keeping workers and main blocked" ok
else
  check "installed pre-commit exempts weekly-update/* automation while keeping workers and main blocked" bad
fi
git -C "$pc_plain" checkout -q main

# Re-running machine is idempotent.
pc_rerun=$(HOME="$pc_home" AGENT_STATE_DIR="$pc_state" bash "$SCRIPT" machine 2>&1)
if ! grep -Fq 'installed main-checkout pre-commit guard' <<<"$pc_rerun"; then
  check "machine main-checkout pre-commit installation is idempotent" ok
else
  check "machine main-checkout pre-commit installation is idempotent" bad
fi

agent_team_cases_done
