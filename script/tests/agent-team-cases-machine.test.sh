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

# 3156: machine installs a pre-commit guard in each configured fleet repo main clone (skipping agent-state),
# preserves existing hooks and core.hooksPath via worktree config, allows linked worktrees and ALLOW_MAIN_COMMIT=1
# for non-workers, and blocks ordinary main-checkout commits and stamped workers.
mc_home="$tmp/mc-home"
mc_repo="$tmp/mc-repo"
mc_hooks_repo="$tmp/mc-hooks-repo"
mc_state_repo="$tmp/agent-state"
mc_wt="$tmp/mc-repo-wt"
mc_hooks_wt="$tmp/mc-hooks-repo-wt"
mkdir -p "$mc_home" "$mc_repo" "$mc_hooks_repo/.githooks" "$mc_state_repo"
for r in "$mc_repo" "$mc_hooks_repo" "$mc_state_repo"; do
  git -C "$r" init -q -b main
  git -C "$r" config user.email test@example.invalid
  git -C "$r" config user.name Test
  echo init >"$r/README.md"
  git -C "$r" add README.md
  git -C "$r" commit -qm init
done
printf '#!/usr/bin/env bash\necho prior-local-hook >> "%s/hook-runs.log"\n' "$tmp" >"$mc_repo/.git/hooks/pre-commit"
chmod +x "$mc_repo/.git/hooks/pre-commit"
printf '#!/usr/bin/env bash\necho githooks-pre-commit >> "%s/githooks.log"\n' "$tmp" >"$mc_hooks_repo/.githooks/pre-commit"
printf '#!/usr/bin/env bash\necho githooks-commit-msg >> "%s/githooks.log"\n' "$tmp" >"$mc_hooks_repo/.githooks/commit-msg"
chmod +x "$mc_hooks_repo/.githooks/pre-commit" "$mc_hooks_repo/.githooks/commit-msg"
git -C "$mc_hooks_repo" config core.hooksPath .githooks
git -C "$mc_repo" worktree add -q -b feat/wt "$mc_wt" main
git -C "$mc_hooks_repo" worktree add -q -b feat/hooks-wt "$mc_hooks_wt" main
cat >"$tmp/mc-fleet.json" <<EOF
{"hosts":[],"repos":["$mc_repo","$mc_hooks_repo","$mc_state_repo"]}
EOF

mc_dry=$(HOME="$mc_home" DOTFILES="$DOTFILES" FLEET_PULL_CONFIG="$tmp/mc-fleet.json" AGENT_STATE_DIR="$mc_state_repo" bash "$SCRIPT" machine --dry-run 2>&1)
if grep -Fq "would install main-checkout pre-commit guard in" <<<"$mc_dry" \
  && ! grep -q '# agent-team-main-checkout-pre-commit-guard' "$mc_repo/.git/hooks/pre-commit" \
  && [ ! -d "$mc_hooks_repo/.git/main-hooks" ]; then
  check "3156: machine --dry-run plans main pre-commit guard without mutating repos" ok
else
  check "3156: machine --dry-run plans main pre-commit guard without mutating repos" bad
fi

HOME="$mc_home" DOTFILES="$DOTFILES" FLEET_PULL_CONFIG="$tmp/mc-fleet.json" AGENT_STATE_DIR="$mc_state_repo" bash "$SCRIPT" machine >/dev/null 2>&1
if grep -q '# agent-team-main-checkout-pre-commit-guard' "$mc_repo/.git/hooks/pre-commit" \
  && [ -x "$mc_repo/.git/hooks/pre-commit.local" ] \
  && [ -x "$mc_hooks_repo/.git/main-hooks/pre-commit" ] \
  && [ ! -e "$mc_state_repo/.git/hooks/pre-commit" ]; then
  check "3156: machine installs pre-commit guard in fleet main clones, preserves prior hook, and skips agent-state" ok
else
  check "3156: machine installs pre-commit guard in fleet main clones, preserves prior hook, and skips agent-state" bad
fi

# Re-running machine is idempotent for pre-commit guards.
mc_second=$(HOME="$mc_home" DOTFILES="$DOTFILES" FLEET_PULL_CONFIG="$tmp/mc-fleet.json" AGENT_STATE_DIR="$mc_state_repo" bash "$SCRIPT" machine 2>&1)
if ! grep -Fq "installed main-checkout pre-commit guard" <<<"$mc_second"; then
  check "3156: re-running machine is idempotent for main pre-commit guards" ok
else
  check "3156: re-running machine is idempotent for main pre-commit guards" bad
fi

# Ordinary main-checkout commit fails without ALLOW_MAIN_COMMIT=1; ALLOW_MAIN_COMMIT=1 succeeds and chains prior hook;
# stamped workers are blocked even with ALLOW_MAIN_COMMIT=1; linked worktree commits succeed without ALLOW_MAIN_COMMIT=1.
echo a >>"$mc_repo/README.md"; git -C "$mc_repo" add README.md
if ! env -u ALLOW_MAIN_COMMIT -u ORCA_DISPATCH_ID -u WORKER_ROLE git -C "$mc_repo" commit -qm blocked >/dev/null 2>&1; then
  check "3156: ordinary main-checkout commit is refused without ALLOW_MAIN_COMMIT=1" ok
else
  check "3156: ordinary main-checkout commit is refused without ALLOW_MAIN_COMMIT=1" bad
fi

if ! env ALLOW_MAIN_COMMIT=1 ORCA_DISPATCH_ID=disp_1 git -C "$mc_repo" commit -qm worker-blocked >/dev/null 2>&1 \
  && ! env ALLOW_MAIN_COMMIT=1 WORKER_ROLE=fullstack-dev git -C "$mc_repo" commit -qm worker-role-blocked >/dev/null 2>&1; then
  check "3156: stamped worker commit in main checkout is refused even with ALLOW_MAIN_COMMIT=1" ok
else
  check "3156: stamped worker commit in main checkout is refused even with ALLOW_MAIN_COMMIT=1" bad
fi

: >"$tmp/hook-runs.log"
if env -u ORCA_DISPATCH_ID -u WORKER_ROLE ALLOW_MAIN_COMMIT=1 git -C "$mc_repo" commit -qm allowed >/dev/null 2>&1 \
  && grep -qx 'prior-local-hook' "$tmp/hook-runs.log"; then
  check "3156: ALLOW_MAIN_COMMIT=1 allows owner/automation commit and chains prior hook" ok
else
  check "3156: ALLOW_MAIN_COMMIT=1 allows owner/automation commit and chains prior hook" bad
fi

echo b >>"$mc_wt/README.md"; git -C "$mc_wt" add README.md
if env -u ALLOW_MAIN_COMMIT ORCA_DISPATCH_ID=disp_1 WORKER_ROLE=fullstack-dev git -C "$mc_wt" commit -qm wt-ok >/dev/null 2>&1; then
  check "3156: linked worktree commit succeeds without ALLOW_MAIN_COMMIT=1" ok
else
  check "3156: linked worktree commit succeeds without ALLOW_MAIN_COMMIT=1" bad
fi

# Repo with core.hooksPath=.githooks: main checkout blocks ordinary commit, ALLOW_MAIN_COMMIT=1 runs both .githooks hooks,
# and linked worktree is unaffected.
echo c >>"$mc_hooks_repo/README.md"; git -C "$mc_hooks_repo" add README.md
: >"$tmp/githooks.log"
if ! env -u ALLOW_MAIN_COMMIT -u ORCA_DISPATCH_ID -u WORKER_ROLE git -C "$mc_hooks_repo" commit -qm blocked >/dev/null 2>&1 \
  && env -u ORCA_DISPATCH_ID -u WORKER_ROLE ALLOW_MAIN_COMMIT=1 git -C "$mc_hooks_repo" commit -qm allowed >/dev/null 2>&1 \
  && grep -qx 'githooks-pre-commit' "$tmp/githooks.log" \
  && grep -qx 'githooks-commit-msg' "$tmp/githooks.log"; then
  check "3156: core.hooksPath repo enforces main guard and chains .githooks on ALLOW_MAIN_COMMIT=1" ok
else
  check "3156: core.hooksPath repo enforces main guard and chains .githooks on ALLOW_MAIN_COMMIT=1" bad
fi

echo d >>"$mc_hooks_wt/README.md"; git -C "$mc_hooks_wt" add README.md
if env -u ALLOW_MAIN_COMMIT ORCA_DISPATCH_ID=disp_2 git -C "$mc_hooks_wt" commit -qm hooks-wt-ok >/dev/null 2>&1; then
  check "3156: core.hooksPath repo linked worktree commit succeeds" ok
else
  check "3156: core.hooksPath repo linked worktree commit succeeds" bad
fi

agent_team_cases_done
