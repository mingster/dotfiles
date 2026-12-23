#!/usr/bin/env bash
# Project on an empty repo, drifted fixture migration, second run, check failure conditions.
# Part of the agent-team.sh tests, split from agent-team.test.sh so the parts run in parallel (#1325).
# shellcheck source=script/tests/lib/asdf-pin.sh
# shellcheck disable=SC1091
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/agent-team-cases.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/agent-team-cases.sh"

# ── 3. AC 1: project <dir> --project-name <name> on an empty temp git repo ───
empty_repo="$tmp/empty-repo"
mkdir -p "$empty_repo"
git -C "$empty_repo" init -q
git -C "$empty_repo" remote add origin "https://github.com/example-org/alpha-widget.git"

# Stub gh for --labels test
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$GH_LABELS_LOG"
exit 0
EOS
chmod +x "$tmp/bin/gh"
export GH_LABELS_LOG="$tmp/gh-labels.log"

if PATH="$tmp/bin:$PATH" bash "$SCRIPT" project "$empty_repo" --project-name alpha-widget --labels >/dev/null 2>&1; then
  check "project on empty git repo exits 0" ok
else
  check "project on empty git repo exits 0" bad
fi

if [ -f "$empty_repo/AGENTS.md" ] \
  && [ -f "$empty_repo/CLAUDE.md" ] \
  && [ "$(cat "$empty_repo/CLAUDE.md")" = "@AGENTS.md" ] \
  && [ -f "$empty_repo/docs/agents/issue-tracker.md" ] \
  && [ -f "$empty_repo/docs/agents/triage-labels.md" ] \
  && [ -f "$empty_repo/docs/agents/domain.md" ] \
  && [ -f "$empty_repo/docs/agents/team-facts.md" ] \
  && [ -f "$empty_repo/docs/agents/deploy-facts.md" ] \
  && [ -f "$empty_repo/docs/agents/team.md" ] \
  && [ -f "$empty_repo/docs/agents/elon-dispatch.md" ] \
  && [ -f "$empty_repo/docs/agents/release-manager-work.md" ] \
  && [ -f "$empty_repo/.claude/hooks/guard-config.json" ] \
  && [ -f "$empty_repo/.claude/settings.project.json" ] \
  && [ -f "$empty_repo/.claude/settings.json" ] \
  && [ -f "$empty_repo/.claude/model-routing.md" ] \
  && [ -f "$empty_repo/.cursor/changelog-hook.json" ] \
  && [ -x "$empty_repo/bin/changelog-compile.sh" ] \
  && [ -x "$empty_repo/bin/changelog-compile.test.sh" ] \
  && [ -x "$empty_repo/bin/check-commit-trailers.sh" ] \
  && [ -x "$empty_repo/.githooks/commit-msg" ] \
  && [ -f "$empty_repo/changelog.d/README.md" ] \
  && grep -q "alpha-widget" "$empty_repo/docs/agents/team-facts.md" \
  && grep -q "alpha-widget" "$empty_repo/docs/agents/deploy-facts.md" \
  && [ "$(wc -l < "$GH_LABELS_LOG" | tr -d ' ')" -eq 24 ]; then
  check "project on empty repo seeds layout, renders project name, compiles settings, and creates 24 labels" ok
else
  check "project on empty repo seeds layout, renders project name, compiles settings, and creates 24 labels" bad
fi

if [ ! -e "$empty_repo/.claude/agents" ] \
  && [ ! -e "$empty_repo/.claude/hooks/guard-bash.py" ] \
  && [ ! -e "$empty_repo/.claude/hooks/strikes.py" ] \
  && [ ! -e "$empty_repo/.claude/hooks/worker-budget.py" ] \
  && [ ! -e "$empty_repo/.claude/hooks/session-start.md" ] \
  && [ ! -e "$empty_repo/.claude/bin" ] \
  && [ ! -e "$empty_repo/.agents/skills" ] \
  && [ ! -e "$empty_repo/.claude/skills" ] \
  && [ ! -e "$empty_repo/.cursor/skills" ]; then
  check "project on empty repo creates zero canonical role, shared hook, or Tier 2 skill copies/links" ok
else
  check "project on empty repo creates zero canonical role, shared hook, or Tier 2 skill copies/links" bad
fi

# ── 4. AC 2 & AC 3: Drifted fixture repo (--dry-run first, then migration) ───
drifted="$tmp/drifted-repo"
mkdir -p "$drifted/.claude/agents" "$drifted/.claude/hooks" "$drifted/.claude/bin" \
  "$drifted/.claude/agent-team-baseline" \
  "$drifted/.agents/skills/elon" "$drifted/.agents/skills/team-audit" "$drifted/.agents/skills/deploy" \
  "$drifted/.agents/skills/custom-tier3" \
  "$drifted/.claude/skills" "$drifted/.cursor/skills" "$drifted/bin"
git -C "$drifted" init -q
git -C "$drifted" config user.name "Test"
git -C "$drifted" config user.email "test@example.invalid"

# Populate canonical roles with project-specific lines + stale transition clause
for r in elon architect-pm fullstack-dev qa-sdet secops-finops release-manager sales-marketing ux-uat support-csm muggle; do
  if [ -f "$real_dotfiles/templates/agent-team/.claude/agents/$r.md" ]; then
    sed 's/{{PROJECT_NAME}}/beta-service/g' "$real_dotfiles/templates/agent-team/.claude/agents/$r.md" \
      > "$drifted/.claude/agents/$r.md"
  else
    printf -- '---\nname: %s\ndescription: Stub canonical role fixture.\n---\n' "$r" > "$drifted/.claude/agents/$r.md"
  fi
  shasum -a 256 < "$drifted/.claude/agents/$r.md" | cut -d' ' -f1 > "$drifted/.claude/agent-team-baseline/$r.md.sha256"
done
printf '\n- Always run ./bin/beta-preflight.sh before opening a PR.\n' >> "$drifted/.claude/agents/fullstack-dev.md"
printf '\n- Verify smoke check on port 4199 after staging deploy.\n' >> "$drifted/.claude/agents/release-manager.md"

# Non-canonical project role (must be preserved)
cat > "$drifted/.claude/agents/stream-health.md" <<'MD'
---
name: stream-health
description: Project-specific stream health specialist.
---
# Stream Health Role
Monitor stream pipelines.
MD

# Forked guard-bash.py with # PROJECT CONFIG constants + production-hosts.txt
cat > "$drifted/.claude/hooks/guard-bash.py" <<'PY'
#!/usr/bin/env python3
# ── PROJECT CONFIG ────────────────────────────────────────────────────────────
import re
PRODUCTION_HOSTS = {"prod-alpha.example.invalid"}
STAGE_BRANCHES = ("stage", "staging", "preview")
STAGE_BRANCH_COMPONENTS = {"stage": "web", "staging": "worker"}
PROMOTE_RULES = {
    "deploy-stage.sh": {"free_stages": {"local", "staging"}, "component": 1, "sha": 2},
}
PROMOTE_SCRIPTS = ("bin/promote-prod.sh",)
ROLLBACK_SCRIPTS = ("bin/rollback-prod.sh",)
APPLY_SCRIPTS = ("bin/apply-sql.sh",)
SCHEMA_OVERRIDE = "BETA_SCHEMA_OK"
APPROVAL_NAMESPACE = "beta-service"
APPROVAL_FILE = "/tmp/beta-service-owner-approved"
BLOCKED_SCRIPTS = ("bin/reprovision-node.sh",)
SECRETS_DIR = re.compile(r"(?:^|[/\s='\"<(])\.secrets(?:/|$|[\s'\"\)])")
SECRETS_STDIN_OK = [re.compile(r"openssl.*-passin")]
PY
printf '# Production hosts\nprod-beta.example.invalid\n' > "$drifted/.claude/hooks/production-hosts.txt"
cp "$real_dotfiles/templates/agent-team/.claude/hooks/strikes.py" "$drifted/.claude/hooks/strikes.py"
cp "$real_dotfiles/templates/agent-team/.claude/hooks/worker-budget.py" "$drifted/.claude/hooks/worker-budget.py"
cp "$real_dotfiles/templates/agent-team/.claude/hooks/session-start.md" "$drifted/.claude/hooks/session-start.md"

# Standalone project hook (must be preserved)
cat > "$drifted/.claude/hooks/warn-elon-fullstack.py" <<'PY'
#!/usr/bin/env python3
import sys
sys.exit(0)
PY

# Shared .claude/bin copies (must be removed)
cp "$real_dotfiles/templates/agent-team/.claude/bin/env-peek.py" "$drifted/.claude/bin/env-peek.py"
cp "$real_dotfiles/templates/agent-team/.claude/bin/state-of-play.sh" "$drifted/.claude/bin/state-of-play.sh"

# Tier 2 skill copies + links (must be removed) and Tier 3 skill (must be preserved)
printf -- '---\nname: elon\n---\n' > "$drifted/.agents/skills/elon/SKILL.md"
printf -- '---\nname: team-audit\n---\n' > "$drifted/.agents/skills/team-audit/SKILL.md"
printf -- '---\nname: deploy\n---\n' > "$drifted/.agents/skills/deploy/SKILL.md"
ln -s "../../.agents/skills/elon" "$drifted/.claude/skills/elon"
ln -s "../../.agents/skills/elon" "$drifted/.cursor/skills/elon"
ln -s "../../.agents/skills/team-audit" "$drifted/.claude/skills/team-audit"
ln -s "../../.agents/skills/deploy" "$drifted/.cursor/skills/deploy"
printf -- '---\nname: custom-tier3\ndescription: Custom project skill.\n---\n# Custom Tier 3\n' \
  > "$drifted/.agents/skills/custom-tier3/SKILL.md"

# Per-project bin/team-audit-metrics.ts (must be removed)
printf 'export const metrics = true;\n' > "$drifted/bin/team-audit-metrics.ts"

# Drifted .claude/settings.json with extra allow, deny, and standalone project hook
python3 - "$real_dotfiles/templates/agent-team/.claude/settings.json" "$drifted/.claude/settings.json" <<'PY'
import json, sys
tpl = json.load(open(sys.argv[1]))
tpl["permissions"]["allow"].append("Bash(./bin/beta-preflight.sh*)")
tpl["permissions"]["deny"].append("Bash(bin/reprovision-node.sh*)")
tpl["hooks"]["PreToolUse"].append({
    "matcher": "Edit|Write",
    "hooks": [{"type": "command", "command": "python3 \"$CLAUDE_PROJECT_DIR/.claude/hooks/warn-elon-fullstack.py\""}]
})
with open(sys.argv[2], "w") as f:
    json.dump(tpl, f, indent=2)
    f.write("\n")
PY

git -C "$drifted" add -A
git -C "$drifted" commit -qm "initial drifted state"

# AC 3: --dry-run before migration lists planned removals and extracted facts while leaving git status unchanged
dry_out=$(bash "$SCRIPT" project "$drifted" --project-name beta-service --dry-run 2>&1)
dry_rc=$?
porcelain_after_dry=$(git -C "$drifted" status --porcelain)
if [ "$dry_rc" -eq 0 ] \
  && [ -z "$porcelain_after_dry" ] \
  && echo "$dry_out" | grep -Fq "extract .claude/hooks/guard-config.json: production_hosts=" \
  && echo "$dry_out" | grep -Fq "extract .claude/hooks/guard-config.json: promote_scripts=" \
  && echo "$dry_out" | grep -Fq "extract .claude/settings.project.json permissions.allow: Bash(./bin/beta-preflight.sh*)" \
  && echo "$dry_out" | grep -Fq "extract .claude/settings.project.json permissions.deny: Bash(bin/reprovision-node.sh*)" \
  && echo "$dry_out" | grep -Fq "extract .claude/settings.project.json hooks.PreToolUse:" \
  && echo "$dry_out" | grep -Fq "warn-elon-fullstack.py" \
  && echo "$dry_out" | grep -Fq "extract docs/agents/team-facts.md (## Role facts / ### fullstack-dev):" \
  && echo "$dry_out" | grep -Fq "would remove .claude/agents/fullstack-dev.md" \
  && echo "$dry_out" | grep -Fq "would remove .claude/hooks/guard-bash.py" \
  && echo "$dry_out" | grep -Fq "would remove .claude/bin/state-of-play.sh" \
  && echo "$dry_out" | grep -Fq "would remove .agents/skills/elon" \
  && echo "$dry_out" | grep -Fq "would remove bin/team-audit-metrics.ts"; then
  check "project --dry-run lists every planned removal and extracted fact and leaves git status clean" ok
else
  echo "DRY_RC=$dry_rc PORCELAIN=$porcelain_after_dry" >&2
  echo "$dry_out" >&2
  check "project --dry-run lists every planned removal and extracted fact and leaves git status clean" bad
fi

# AC 2: Run migration on drifted fixture repo
if bash "$SCRIPT" project "$drifted" --project-name beta-service >/dev/null 2>&1; then
  check "project migration on drifted fixture repo exits 0" ok
else
  check "project migration on drifted fixture repo exits 0" bad
fi

# Verify extracted guard-config.json, settings.project.json, and team-facts.md Role facts
if python3 - "$drifted" <<'PY'
import json, os, sys
root = sys.argv[1]
g = json.load(open(os.path.join(root, ".claude/hooks/guard-config.json")))
assert set(g["production_hosts"]) == {"prod-alpha.example.invalid", "prod-beta.example.invalid"}, g
assert g["stage_branches"] == {"stage": "web", "staging": "worker", "preview": "preview"}, g
assert g["promote_scripts"]["deploy-stage.sh"]["free_stages"] == ["local", "staging"], g
assert "bin/promote-prod.sh" in g["promote_scripts"] or "promote-prod.sh" in g["promote_scripts"], g
assert g["rollback_scripts"] == ["bin/rollback-prod.sh"], g
assert g["apply_scripts"] == ["bin/apply-sql.sh"], g
assert g["schema_override"] == "BETA_SCHEMA_OK", g
assert g["approval_namespace"] == "beta-service", g
assert g["approval_file"] == "/tmp/beta-service-owner-approved", g
assert g["blocked_scripts"] == ["bin/reprovision-node.sh"], g
assert g["secrets_dir"] == ".secrets", g
assert g["secrets_stdin_ok"] == ["openssl.*-passin"], g

sp = json.load(open(os.path.join(root, ".claude/settings.project.json")))
assert "Bash(./bin/beta-preflight.sh*)" in sp["permissions"]["allow"], sp
assert "Bash(bin/reprovision-node.sh*)" in sp["permissions"]["deny"], sp
assert any("warn-elon-fullstack.py" in h.get("command", "") for grp in sp["hooks"].get("PreToolUse", []) for h in grp.get("hooks", [])), sp

tf = open(os.path.join(root, "docs/agents/team-facts.md")).read()
assert "## Role facts" in tf, tf
assert "### fullstack-dev" in tf and "./bin/beta-preflight.sh" in tf, tf
assert "### release-manager" in tf and "port 4199" in tf, tf
PY
then
  check "migration extracts guard-config.json, settings.project.json, and team-facts.md Role facts" ok
else
  check "migration extracts guard-config.json, settings.project.json, and team-facts.md Role facts" bad
fi

# Verify removals and preserved project extensions
if [ ! -e "$drifted/.claude/agents/elon.md" ] \
  && [ ! -e "$drifted/.claude/agents/fullstack-dev.md" ] \
  && [ ! -e "$drifted/.claude/agents/release-manager.md" ] \
  && [ ! -e "$drifted/.claude/agents/ux-uat.md" ] \
  && [ ! -e "$drifted/.claude/agents/muggle.md" ] \
  && [ ! -e "$drifted/.claude/agent-team-baseline" ] \
  && [ ! -e "$drifted/.claude/hooks/guard-bash.py" ] \
  && [ ! -e "$drifted/.claude/hooks/strikes.py" ] \
  && [ ! -e "$drifted/.claude/hooks/worker-budget.py" ] \
  && [ ! -e "$drifted/.claude/hooks/session-start.md" ] \
  && [ ! -e "$drifted/.claude/hooks/production-hosts.txt" ] \
  && [ ! -e "$drifted/.claude/bin" ] \
  && [ ! -e "$drifted/.agents/skills/elon" ] \
  && [ ! -e "$drifted/.agents/skills/team-audit" ] \
  && [ ! -e "$drifted/.agents/skills/deploy" ] \
  && [ ! -L "$drifted/.claude/skills/elon" ] \
  && [ ! -L "$drifted/.cursor/skills/elon" ] \
  && [ ! -e "$drifted/bin/team-audit-metrics.ts" ] \
  && [ -f "$drifted/.claude/agents/stream-health.md" ] \
  && [ -f "$drifted/.claude/hooks/warn-elon-fullstack.py" ] \
  && [ -f "$drifted/.agents/skills/custom-tier3/SKILL.md" ]; then
  check "migration removes canonical roles, shared hooks/bins, Tier 2 skills, and metrics script while preserving non-canonical role, standalone hook, and Tier 3 skill" ok
else
  check "migration removes canonical roles, shared hooks/bins, Tier 2 skills, and metrics script while preserving non-canonical role, standalone hook, and Tier 3 skill" bad
fi

# ── 5. AC 4: Second run is a no-op and check exits 0 on both repos ───────────
git -C "$empty_repo" add -A && git -C "$empty_repo" -c user.name=t -c user.email=t@t commit -qm "seeded"
git -C "$drifted" add -A && git -C "$drifted" commit -qm "migrated"

out_empty_2=$(bash "$SCRIPT" project "$empty_repo" --project-name alpha-widget 2>&1)
rc_empty_2=$?
out_drifted_2=$(bash "$SCRIPT" sync "$drifted" --project-name beta-service 2>&1)
rc_drifted_2=$?

if [ "$rc_empty_2" -eq 0 ] \
  && [ "$rc_drifted_2" -eq 0 ] \
  && [ -z "$(git -C "$empty_repo" status --porcelain)" ] \
  && [ -z "$(git -C "$drifted" status --porcelain)" ] \
  && [ -z "$out_empty_2" ] \
  && [ -z "$out_drifted_2" ] \
  && bash "$SCRIPT" check "$empty_repo" "$drifted" >/dev/null 2>&1; then
  check "second project/sync run is a no-op and check exits 0 on both repos" ok
else
  check "second project/sync run is a no-op and check exits 0 on both repos" bad
fi

# ── 6. AC 5: check <dir> failure conditions ──────────────────────────────────
# 6a. Canonical role file placed in <dir>/.claude/agents/
mkdir -p "$empty_repo/.claude/agents"
printf '# drifted role\n' > "$empty_repo/.claude/agents/elon.md"
if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1; then
  check "check exits 1 when a canonical role file is placed in .claude/agents/" ok
else
  check "check exits 1 when a canonical role file is placed in .claude/agents/" bad
fi
rm -rf "$empty_repo/.claude/agents"

# 6a2. ux-uat.md (#2794) and muggle.md (#2878) are canonical roles to both check and guard-bash.py
for canon in ux-uat muggle; do
  mkdir -p "$empty_repo/.claude/agents"
  printf '# drifted %s role\n' "$canon" > "$empty_repo/.claude/agents/$canon.md"
  if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1 \
    && python3 -c "import importlib.util, sys; s = importlib.util.spec_from_file_location('gb', sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m); assert sys.argv[2] + '.md' in m.CANONICAL_ROLES" \
      "$real_dotfiles/templates/agent-team/.claude/hooks/guard-bash.py" "$canon"; then
    check "check flags $canon.md in .claude/agents/ and guard-bash.py includes $canon.md in CANONICAL_ROLES" ok
  else
    check "check flags $canon.md in .claude/agents/ and guard-bash.py includes $canon.md in CANONICAL_ROLES" bad
  fi
  rm -rf "$empty_repo/.claude/agents"
done

# 6b. settings.project.json weakens a template deny entry
cp "$empty_repo/.claude/settings.project.json" "$tmp/sp.bak"
cat > "$empty_repo/.claude/settings.project.json" <<'JSON'
{
  "permissions": {
    "allow": ["Read(.env)"],
    "deny": []
  },
  "hooks": {}
}
JSON
if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1 \
  && ! bash "$SCRIPT" project "$empty_repo" >/dev/null 2>&1; then
  check "check and project exit 1 when settings.project.json weakens a template deny entry" ok
else
  check "check and project exit 1 when settings.project.json weakens a template deny entry" bad
fi

# 6c. settings.project.json weakens or overrides a template hook entry
cat > "$empty_repo/.claude/settings.project.json" <<'JSON'
{
  "permissions": {
    "allow": [],
    "deny": []
  },
  "hooks": {
    "PreToolUse": []
  }
}
JSON
if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1; then
  check "check exits 1 when settings.project.json weakens a template hook entry" ok
else
  check "check exits 1 when settings.project.json weakens a template hook entry" bad
fi
cp "$tmp/sp.bak" "$empty_repo/.claude/settings.project.json"

# 6d. .claude/settings.json differs from compiled merge
cp "$empty_repo/.claude/settings.json" "$tmp/s.bak"
printf '{\n  "permissions": {}\n}\n' > "$empty_repo/.claude/settings.json"
if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1; then
  check "check exits 1 when .claude/settings.json differs from compiled merge" ok
else
  check "check exits 1 when .claude/settings.json differs from compiled merge" bad
fi
cp "$tmp/s.bak" "$empty_repo/.claude/settings.json"

# 6e. Hand-edited template-managed file fails check, and sync restores it
echo "drift" >> "$empty_repo/docs/agents/team.md"
if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1 \
  && bash "$SCRIPT" sync "$empty_repo" >/dev/null 2>&1 \
  && bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1; then
  check "hand-edited template doc fails check and sync restores it" ok
else
  check "hand-edited template doc fails check and sync restores it" bad
fi

# 6e2. fleet-watch.md is copied on sync and check flags drift (#984).
# The template copy is owner-owned and absent, so this case plants the dotfiles
# doc into a scratch template tree. cp never follows a symlink into templates/.
fleet_df="$tmp/fleet-dotfiles"
mkdir -p "$fleet_df"
for entry in "$real_dotfiles"/* "$real_dotfiles"/.[!.]*; do
  [ "$(basename "$entry")" = .git ] || ln -s "$entry" "$fleet_df/"
done
rm "$fleet_df/templates"
mkdir "$fleet_df/templates"
for entry in "$real_dotfiles/templates"/*; do
  ln -s "$entry" "$fleet_df/templates/$(basename "$entry")"
done
rm "$fleet_df/templates/agent-team"
mkdir "$fleet_df/templates/agent-team"
for entry in "$real_dotfiles/templates/agent-team"/* "$real_dotfiles/templates/agent-team"/.[!.]*; do
  [ -e "$entry" ] || continue
  ln -s "$entry" "$fleet_df/templates/agent-team/$(basename "$entry")"
done
rm "$fleet_df/templates/agent-team/docs"
mkdir "$fleet_df/templates/agent-team/docs"
for entry in "$real_dotfiles/templates/agent-team/docs"/*; do
  ln -s "$entry" "$fleet_df/templates/agent-team/docs/$(basename "$entry")"
done
rm "$fleet_df/templates/agent-team/docs/agents"
mkdir "$fleet_df/templates/agent-team/docs/agents"
for entry in "$real_dotfiles/templates/agent-team/docs/agents"/*; do
  ln -s "$entry" "$fleet_df/templates/agent-team/docs/agents/$(basename "$entry")"
done
fleet_tpl="$fleet_df/templates/agent-team/docs/agents/fleet-watch.md"
if [ ! -e "$fleet_tpl" ]; then
  cp "$real_dotfiles/docs/agents/fleet-watch.md" "$fleet_tpl"
fi
fleet_repo="$tmp/fleet-repo"
mkdir -p "$fleet_repo"
git -C "$fleet_repo" init -q
git -C "$fleet_repo" remote add origin "https://github.com/example-org/fleet.git"
fleet_sync=$(DOTFILES="$fleet_df" bash "$SCRIPT" sync "$fleet_repo" --project-name fleet 2>&1)
fleet_sync_rc=$?
if [ "$fleet_sync_rc" -eq 0 ] && cmp -s "$fleet_tpl" "$fleet_repo/docs/agents/fleet-watch.md"; then
  check "sync copies docs/agents/fleet-watch.md into the project" ok
else
  echo "$fleet_sync" >&2
  check "sync copies docs/agents/fleet-watch.md into the project" bad
fi
fleet_before=$(DOTFILES="$fleet_df" bash "$SCRIPT" check "$fleet_repo" 2>&1) || true
echo "drift" >> "$fleet_repo/docs/agents/fleet-watch.md"
fleet_drift=$(DOTFILES="$fleet_df" bash "$SCRIPT" check "$fleet_repo" 2>&1)
fleet_drift_rc=$?
if [ "$fleet_drift_rc" -ne 0 ] \
  && ! grep -Fq "docs/agents/fleet-watch.md" <<<"$fleet_before" \
  && grep -Fq "template-managed file drifted: docs/agents/fleet-watch.md" <<<"$fleet_drift"; then
  check "check flags a drifted docs/agents/fleet-watch.md" ok
else
  check "check flags a drifted docs/agents/fleet-watch.md" bad
fi

# 6f. Tier 3 skill colliding with Tier 1/2 skill fails check
mkdir -p "$empty_repo/.agents/skills/tdd"
printf -- '---\nname: tdd\n---\n' > "$empty_repo/.agents/skills/tdd/SKILL.md"
if ! bash "$SCRIPT" check "$empty_repo" >/dev/null 2>&1; then
  check "check exits 1 when a project skill collides with a central skill" ok
else
  check "check exits 1 when a project skill collides with a central skill" bad
fi
rm -rf "$empty_repo/.agents"


agent_team_cases_done
