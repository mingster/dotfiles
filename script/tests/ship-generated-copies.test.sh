#!/usr/bin/env bash
# ship.sh on red main, on PRs that carry generated team copies (deletions, guard-config.json, settings.json, hooks), on
# private names and large diffs, and the jobs it starts after a merge.
# Split from ship.test.sh so the parts run on different CI shards (#2900).
# The fixture copies ship.config.example.json: a change to it selects the tests that name it, so keep the name here.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/ship-fixture.sh disable=SC1091
. "$here/tests/lib/ship-fixture.sh"

# Red main: refuses and names the run, unless the PR body says it fixes that run and the PR touches what failed.
# red_main_case <pr> <branch> <body-line or empty> <expect: refuse|ship> <pr file> <label> [conclusion] [expect text]
red_main_case() {
  local n=$1 b=$2 line=$3 expect=$4 file=$5 label=$6 conclusion=${7:-failure} text=${8:-https://example.test/runs/777} h
  mf_pr_add "$n" "$b" "Body" "$file"
  if [ -n "$line" ]; then
    jq --arg l "$line" '.body += "\n" + $l' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  fi
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$h"
  jq -n --arg c "$conclusion" --arg s "$main_sha" '{databaseId:777,conclusion:$c,url:"https://example.test/runs/777",headSha:$s}' > "$MF_GH_DIR/main-run.json"
  printf 'script/post-verdict.sh\n' > "$MF_GH_DIR/commit-$main_sha.txt"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  rm -f "$MF_GH_DIR/main-run.json" "$MF_GH_DIR/main-run-fails"
  if [ "$expect" = refuse ]; then
    if [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
      ok "$label"
    else
      bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"
    fi
  elif [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then
    ok "$label"
  else
    bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
}
main_sha=$(printf 'a%.0s' {1..40})
red_main_case 16 feat-red-main "" refuse script/post-verdict.sh "red main refuses and names the run"
red_main_case 17 feat-red-wrong-run "Fixes main: 778" refuse script/post-verdict.sh "Fixes main for another run refuses"
red_main_case 18 feat-fix-main "Fixes main: 777" ship script/post-verdict.sh "PR that touches a file of the red main commit ships"
red_main_case 19 feat-fix-main-test "Fixes main: 777" ship script/tests/post-verdict.test.sh "PR that touches a test of the red main commit ships"
red_main_case 20 feat-fix-unrelated "Fixes main: 777" refuse notes/unrelated.txt "Fixes main with unrelated files refuses" failure "touches neither the files nor the tests"
red_main_case 21 feat-cancelled-main "" refuse script/post-verdict.sh "cancelled main says rerun or fix main first" cancelled "rerun or fix main first"

# Several commits landed on main since the last green push run: the fix may touch any of them (#1670).
range_case() { # <pr> <branch> <pr file> <expect> <label> [text]
  local n=$1 b=$2 file=$3 expect=$4 label=$5 text=${6:-touches neither}
  local base_sha mid_sha
  base_sha=$(printf 'b%.0s' {1..40}); mid_sha=$(printf 'c%.0s' {1..40})
  mf_pr_add "$n" "$b" "Body" "$file"
  jq '.body += "\nFixes main: 777"' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"; set_checks "$n" "$green_checks"; post_verdict "$n" PASS "$h"
  jq -n --arg s "$main_sha" '{databaseId:777,conclusion:"failure",url:"https://example.test/runs/777",headSha:$s}' > "$MF_GH_DIR/main-run.json"
  jq -n --arg s "$base_sha" '{databaseId:700,conclusion:"success",url:"https://example.test/runs/700",headSha:$s}' > "$MF_GH_DIR/main-base.json"
  printf 'notes/head-only.txt\n' > "$MF_GH_DIR/commit-$main_sha.txt"
  printf 'script/range-earlier.sh\nnotes/head-only.txt\n' > "$MF_GH_DIR/commit-compare-$base_sha...$main_sha.txt"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  rm -f "$MF_GH_DIR/main-run.json" "$MF_GH_DIR/main-base.json"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
range_case 24 feat-range-fix script/range-earlier.sh ship "fix touching an earlier commit of the red range ships"
range_case 25 feat-range-unrelated notes/unrelated.txt refuse "fix touching nothing in the red range refuses"

# A second always-run guard in the selector (as #1601 adds) must not make an unrelated PR overlap main's tests (#1620).
cat > "$MF_DIR/fake-selector" <<'SEL'
#!/usr/bin/env bash
shift # --list-only
for p in "$@"; do [ "$p" = script/post-verdict.sh ] && echo "Selected: script/tests/post-verdict.test.sh"; done
echo "Selected: script/tests/no-project-names.test.sh"
echo "Selected: script/tests/script-docs-coverage.test.sh"
SEL
chmod +x "$MF_DIR/fake-selector"
SHIP_SELECT_TESTS="$MF_DIR/fake-selector" red_main_case 23 feat-fix-unrelated-2 "Fixes main: 777" refuse notes/unrelated.txt "Fixes main with unrelated files refuses with two always-run guards" failure "touches neither the files nor the tests"

# gh failing while reading main's Checks run refuses and merges nothing.
mf_pr_add 22 feat-main-gh-fails "Body"
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-22.json")
mf_self_review 22 "$h"
set_checks 22 "$green_checks"
post_verdict 22 PASS "$h"
: > "$MF_GH_DIR/main-run-fails"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 22
rm -f "$MF_GH_DIR/main-run-fails"
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read the latest Checks run on main" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "gh failing on main's Checks run refuses"
else
  bad "gh failing on main's Checks run refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Only push runs count: a pull_request run from a fork's main branch must not.
if grep -q "run list .*--event push" "$MF_GH_LOG" || { : > "$MF_GH_LOG"; run_ship --repo example/repo --pr 22 >/dev/null; grep -q "run list .*--event push" "$MF_GH_LOG"; }; then
  ok "main run lookup is limited to push events"
else
  bad "main run lookup is limited to push events" "$(cat "$MF_GH_LOG")"
fi

{
  ship_generated_copies_setup
  printf '{"verdict_from_repos":["example/repo","acme/project-beta"]}\n' > "$fx/script/ship.local.json"

  # A generated-copy PR may also delete the paths check flags: a canonical role file, or a shared
  # hook nothing kept loads. An add, an edit, a kept hook, or an unrelated deletion still refuses.
  src MERGED "$(one "$GOOD")"
  seed_base=$base_sha
  role_rel=.claude/agents/elon.md
  hook_rel=.claude/hooks/strikes.py
  g checkout -q -B main "$seed_base"
  mkdir -p "$MF_REPO/.claude/agents" "$MF_REPO/.claude/hooks"
  printf 'canonical role\n' > "$MF_REPO/$role_rel"
  printf 'shared hook\n' > "$MF_REPO/$hook_rel"
  g add -A && g commit -qm legacy-copies && g push -q origin main
  legacy_base=$(g rev-parse HEAD)
  name_status=$(g diff --name-status "$legacy_base" "$gen_head")
  del_files=$(g diff --name-only "$legacy_base" "$gen_head" | jq -Rsc 'split("\n")[:-1]')
  if grep -q $'^D\t'"$role_rel" <<<"$name_status" && grep -q $'^D\t'"$hook_rel" <<<"$name_status"; then
    base_sha=$legacy_base
    mkpr 200 "$gen_head" "$del_files" "Body"; set_checks 200 "$green_checks"
    vf "verdict-from accepts generated copies plus deletion of a canonical role file and an unkept shared hook" 0 "generated team copies"
  else
    bad "verdict-from accepts generated copies plus deletion of a canonical role file and an unkept shared hook" "fixture diff missing demanded deletions: $name_status"
  fi
  g checkout -q -B feat-gen "$legacy_base"
  printf 'edited role\n' >> "$MF_REPO/$role_rel"
  printf '\n# edited\n' >> "$MF_REPO/docs/agents/team.md"
  g add -A && g commit -qm edit-role && g push -q -f origin feat-gen
  edit_head=$(g rev-parse HEAD)
  edit_files=$(g diff --name-only "$legacy_base" "$edit_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$legacy_base
  mkpr 200 "$edit_head" "$edit_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses an edit of a canonical role file" 1 "is not"
  g checkout -q -B feat-gen "$seed_base"
  mkdir -p "$MF_REPO/.claude/agents"
  printf 'added role\n' > "$MF_REPO/$role_rel"
  printf '\n# edited\n' >> "$MF_REPO/docs/agents/team.md"
  g add -A && g commit -qm add-role && g push -q -f origin feat-gen
  add_head=$(g rev-parse HEAD)
  add_files=$(g diff --name-only "$seed_base" "$add_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$seed_base
  mkpr 200 "$add_head" "$add_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses an added canonical role file" 1 "is not"
  g checkout -q -B main "$seed_base"
  printf 'notes\n' > "$MF_REPO/notes.txt"
  g add notes.txt && g commit -qm notes && g push -q -f origin main
  notes_base=$(g rev-parse HEAD)
  g checkout -q -B feat-gen
  rm "$MF_REPO/notes.txt"
  printf '\n# edited\n' >> "$MF_REPO/docs/agents/team.md"
  g add -A && g commit -qm del-notes && g push -q -f origin feat-gen
  notes_head=$(g rev-parse HEAD)
  notes_files=$(g diff --name-only "$notes_base" "$notes_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$notes_base
  mkpr 200 "$notes_head" "$notes_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses deletion of an unrelated file" 1 "is not"
  g checkout -q -B main "$seed_base"
  mkdir -p "$MF_REPO/.claude/hooks"
  printf 'shared hook\n' > "$MF_REPO/$hook_rel"
  printf 'loads strikes.py\n' > "$MF_REPO/.claude/hooks/local-keep.py"
  g add -A && g commit -qm kept-hook && g push -q -f origin main
  kept_base=$(g rev-parse HEAD)
  g checkout -q -B feat-gen
  rm "$MF_REPO/$hook_rel"
  printf '\n# edited\n' >> "$MF_REPO/docs/agents/team.md"
  g add -A && g commit -qm del-kept && g push -q -f origin feat-gen
  kept_head=$(g rev-parse HEAD)
  kept_files=$(g diff --name-only "$kept_base" "$kept_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$kept_base
  mkpr 200 "$kept_head" "$kept_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses deletion of a shared hook check keeps" 1 "is not"

  # guard-config.json is project owned and the template only fills in missing defaults (#1366). A sync PR that
  # only adds those defaults lands with the other generated copies. A changed or dropped project key is refused.
  g checkout -q -B main "$seed_base"
  printf '{\n  "project_key": ["keep-me"]\n}\n' > "$MF_REPO/.claude/hooks/guard-config.json"
  g add -A && g commit -qm guard-base && g push -q -f origin main
  guard_base=$(g rev-parse HEAD)
  g checkout -q -B feat-gen
  DOTFILES="$repo_root" bash "$here/agent-team.sh" sync "$MF_REPO" --project-name acme >/dev/null 2>&1
  g add -A && g commit -qm guard-fill && g push -q -f origin feat-gen
  guard_head=$(g rev-parse HEAD)
  guard_files=$(g diff --name-only "$guard_base" "$guard_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$guard_base
  mkpr 200 "$guard_head" "$guard_files" "Body"; set_checks 200 "$green_checks"
  if jq -e 'index(".claude/hooks/guard-config.json") != null' <<<"$guard_files" >/dev/null \
    && jq -e '.project_key == ["keep-me"] and has("worktree_env_allow")' <(g show "$guard_head:.claude/hooks/guard-config.json") >/dev/null; then
    vf "verdict-from accepts guard-config.json that only gains template defaults" 0 "generated team copies"
  else
    bad "verdict-from accepts guard-config.json that only gains template defaults" "fixture sync did not fill guard-config.json: $guard_files"
  fi
  g checkout -q -B feat-gen "$guard_head"
  printf '{"project_key":["changed"],"worktree_env_allow":[".env.example"]}\n' > "$MF_REPO/.claude/hooks/guard-config.json"
  g add -A && g commit -qm guard-edit && g push -q -f origin feat-gen
  guard_edit=$(g rev-parse HEAD)
  guard_edit_files=$(g diff --name-only "$guard_base" "$guard_edit" | jq -Rsc 'split("\n")[:-1]')
  mkpr 200 "$guard_edit" "$guard_edit_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses guard-config.json with a changed project key" 1 "guard-config.json is not"
  g checkout -q -B feat-gen "$guard_head"
  printf '{"project_key":["keep-me"],"extra":["new"],"worktree_env_allow":[".env.example",".env.sample",".env.template"]}\n' > "$MF_REPO/.claude/hooks/guard-config.json"
  g add -A && g commit -qm guard-extra && g push -q -f origin feat-gen
  guard_extra=$(g rev-parse HEAD)
  guard_extra_files=$(g diff --name-only "$guard_base" "$guard_extra" | jq -Rsc 'split("\n")[:-1]')
  mkpr 200 "$guard_extra" "$guard_extra_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses guard-config.json with a new project key" 1 "guard-config.json is not"

  # .claude/settings.json is compiled from the template and the project's settings.project.json (#1374). The same
  # sync path as guard-config.json decides: a sync result lands, a hand edit of a project permission is refused.
  g checkout -q -B main "$seed_base"
  mkdir -p "$MF_REPO/.claude"
  printf '{"permissions":{"allow":["Bash(acme-tool:*)"],"deny":[]},"hooks":{}}\n' > "$MF_REPO/.claude/settings.project.json"
  g add -A && g commit -qm settings-base && g push -q -f origin main
  settings_base=$(g rev-parse HEAD)
  g checkout -q -B feat-gen
  DOTFILES="$repo_root" bash "$here/agent-team.sh" sync "$MF_REPO" --project-name acme >/dev/null 2>&1
  g add -A && g commit -qm settings-fill && g push -q -f origin feat-gen
  settings_head=$(g rev-parse HEAD)
  settings_files=$(g diff --name-only "$settings_base" "$settings_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$settings_base
  mkpr 200 "$settings_head" "$settings_files" "Body"; set_checks 200 "$green_checks"
  if jq -e 'index(".claude/settings.json") != null' <<<"$settings_files" >/dev/null \
    && jq -e '.permissions.allow | index("Bash(acme-tool:*)") != null' <(g show "$settings_head:.claude/settings.json") >/dev/null; then
    vf "verdict-from accepts a settings.json that is the sync merge" 0 "generated team copies"
  else
    bad "verdict-from accepts a settings.json that is the sync merge" "fixture sync did not write settings.json: $settings_files"
  fi
  g checkout -q -B feat-gen "$settings_head"
  jq '.permissions.allow += ["Bash(rm:*)"]' "$MF_REPO/.claude/settings.json" > "$MF_REPO/.claude/settings.edit" \
    && mv "$MF_REPO/.claude/settings.edit" "$MF_REPO/.claude/settings.json"
  g add -A && g commit -qm settings-edit && g push -q -f origin feat-gen
  settings_edit=$(g rev-parse HEAD)
  settings_edit_files=$(g diff --name-only "$settings_base" "$settings_edit" | jq -Rsc 'split("\n")[:-1]')
  mkpr 200 "$settings_edit" "$settings_edit_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses a settings.json with a changed project key" 1 "settings.json is not"

  # Verdict lane: a generated copy whose bytes equal the origin/main render (same project name
  # substitution as agent-team.sh) may ride with project edits and a deletion check demands.
  # A hand edit, a render of a template that is not on origin/main, or a deletion check does
  # not demand still uses the hand-edit refusal.
  render_acme_from() { # <blob spec in the fixture dotfiles repo>
    python3 - "$fx" "$1" "$MF_REPO/docs/agents/team.md" <<'PY'
import subprocess, sys
fx, spec, dest = sys.argv[1:]
raw = subprocess.check_output(["git", "-C", fx, "cat-file", "blob", spec])
with open(dest, "wb") as fh:
    fh.write(raw.replace(b"{{PROJECT_NAME}}", b"acme"))
PY
  }
  open_lane() { # <pr> <base> <head>
    local files
    files=$(g diff --name-only "$2" "$3" | jq -Rsc 'split("\n")[:-1]')
    base_sha=$2
    mkpr "$1" "$3" "$files" "Body"
    set_checks "$1" "$green_checks"
    mf_self_review "$1" "$3"
    post_verdict "$1" PASS "$3"
    : > "$MF_GH_LOG"
    SHIP_OUT=$(bash "$fx/script/ship.sh" --repo example/repo --pr "$1" --dry-run 2>&1)
    SHIP_RC=$?
  }
  g checkout -q -B main "$seed_base"
  mkdir -p "$MF_REPO/.agents/skills/tdd"
  printf 'stale skill copy\n' > "$MF_REPO/.agents/skills/tdd/SKILL.md"
  g add -A && g commit -qm 'skill copy on base'
  skill_base=$(g rev-parse HEAD)
  g checkout -q -B feat-lane "$skill_base"
  render_acme_from "origin/main:templates/agent-team/docs/agents/team.md"
  printf 'project edit\n' > "$MF_REPO/notes-adoption.txt"
  rm -f "$MF_REPO/.agents/skills/tdd/SKILL.md"
  g add -A && g commit -q -m "adopt" -m "Owner-approved: owner 2026-11-11 (chat)"
  lane_head=$(g rev-parse HEAD)
  open_lane 210 "$skill_base" "$lane_head"
  if [ "$SHIP_RC" -eq 0 ] && grep -Fq "[dry-run] would ship PR 210" <<<"$SHIP_OUT"; then
    ok "verdict lane accepts a mixed PR whose generated copies equal the origin/main render"
  else
    bad "verdict lane accepts a mixed PR whose generated copies equal the origin/main render" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
  g checkout -q -B feat-lane "$skill_base"
  render_acme_from "origin/main:templates/agent-team/docs/agents/team.md"
  printf '\nhand edit\n' >> "$MF_REPO/docs/agents/team.md"
  printf 'project edit\n' > "$MF_REPO/notes-adoption.txt"
  g add -A && g commit -q -m "hand edit" -m "Owner-approved: owner 2026-11-11 (chat)"
  lane_head=$(g rev-parse HEAD)
  open_lane 211 "$skill_base" "$lane_head"
  if [ "$SHIP_RC" -ne 0 ] && grep -Fq "edits generated team copy docs/agents/team.md" <<<"$SHIP_OUT"; then
    ok "verdict lane refuses a hand edited generated copy"
  else
    bad "verdict lane refuses a hand edited generated copy" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
  printf '\nunmerged template line\n' >> "$fx/templates/agent-team/docs/agents/team.md"
  "$MF_REAL_GIT" -C "$fx" add templates/agent-team/docs/agents/team.md
  "$MF_REAL_GIT" -C "$fx" commit -qm 'unmerged template'
  g checkout -q -B feat-lane "$skill_base"
  render_acme_from "HEAD:templates/agent-team/docs/agents/team.md"
  printf 'project edit\n' > "$MF_REPO/notes-adoption.txt"
  g add -A && g commit -q -m "unmerged render" -m "Owner-approved: owner 2026-11-11 (chat)"
  lane_head=$(g rev-parse HEAD)
  open_lane 212 "$skill_base" "$lane_head"
  if [ "$SHIP_RC" -ne 0 ] && grep -Fq "edits generated team copy docs/agents/team.md" <<<"$SHIP_OUT"; then
    ok "verdict lane refuses a generated copy rendered from an unmerged template"
  else
    bad "verdict lane refuses a generated copy rendered from an unmerged template" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
  "$MF_REAL_GIT" -C "$fx" checkout -q origin/main -- templates/agent-team/docs/agents/team.md
  g checkout -q -B feat-lane "$skill_base"
  rm -f "$MF_REPO/docs/agents/team.md"
  printf 'project edit\n' > "$MF_REPO/notes-adoption.txt"
  g add -A && g commit -q -m "delete template file" -m "Owner-approved: owner 2026-11-11 (chat)"
  lane_head=$(g rev-parse HEAD)
  open_lane 213 "$skill_base" "$lane_head"
  if [ "$SHIP_RC" -ne 0 ] && grep -Fq "edits generated team copy docs/agents/team.md" <<<"$SHIP_OUT"; then
    ok "verdict lane refuses deletion of a generated copy check does not demand"
  else
    bad "verdict lane refuses deletion of a generated copy check does not demand" "rc=$SHIP_RC out=$SHIP_OUT"
  fi

  # A kept guard-bash.py and its test that equal an older template release follow the template (#1392).
  # Release 2 of the fixture template adds a line to both; the project base still holds release 1.
  "$MF_REAL_GIT" -C "$fx" checkout -q origin/main -- templates/agent-team
  hk_guard=.claude/hooks/guard-bash.py hk_test=.claude/hooks/tests/test_guard_bash.py
  for f in "$hk_guard" "$hk_test"; do printf '\n# release 2\n' >> "$fx/templates/agent-team/$f"; done
  "$MF_REAL_GIT" -C "$fx" add templates/agent-team && "$MF_REAL_GIT" -C "$fx" commit -qm 'template release 2'
  "$MF_REAL_GIT" -C "$fx" update-ref refs/remotes/origin/main HEAD
  g checkout -q -B main "$seed_base"
  mkdir -p "$MF_REPO/.claude/hooks/tests"
  printf 'import runpy\nfrom pathlib import Path\n\nrunpy.run_path(str(Path(__file__).with_name("guard-bash.py")))\n' > "$MF_REPO/.claude/hooks/project-guard.py"
  for f in "$hk_guard" "$hk_test"; do "$MF_REAL_GIT" -C "$fx" show "HEAD~1:templates/agent-team/$f" > "$MF_REPO/$f"; done
  g add -A && g commit -qm stale-hooks-base && g push -q -f origin main
  stale_base=$(g rev-parse HEAD)
  g checkout -q -B feat-gen
  DOTFILES="$fx" bash "$fx/script/agent-team.sh" sync "$MF_REPO" --project-name acme >/dev/null 2>&1
  g add -A && g commit -qm stale-hooks-sync && g push -q -f origin feat-gen
  stale_head=$(g rev-parse HEAD)
  stale_files=$(g diff --name-only "$stale_base" "$stale_head" | jq -Rsc 'split("\n")[:-1]')
  base_sha=$stale_base
  mkpr 200 "$stale_head" "$stale_files" "Body"; set_checks 200 "$green_checks"
  if jq -e --arg a "$hk_guard" --arg b "$hk_test" 'index($a) != null and index($b) != null' <<<"$stale_files" >/dev/null; then
    vf "verdict-from accepts a stale guard-bash.py and test refreshed to the template" 0 "generated team copies"
  else
    bad "verdict-from accepts a stale guard-bash.py and test refreshed to the template" "fixture sync did not refresh them: $stale_files"
  fi
  g checkout -q -B feat-gen "$stale_head"
  printf '\n# project rule\n' >> "$MF_REPO/$hk_guard"
  g add -A && g commit -qm stale-hooks-edit && g push -q -f origin feat-gen
  stale_edit=$(g rev-parse HEAD)
  stale_edit_files=$(g diff --name-only "$stale_base" "$stale_edit" | jq -Rsc 'split("\n")[:-1]')
  mkpr 200 "$stale_edit" "$stale_edit_files" "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses a guard-bash.py edited beyond the template" 1 "guard-bash.py is not"
  # A project PR that customizes a kept guard-bash.py is not a hand edit of a generated copy (#1179).
  g checkout -q -B feat-custom "$stale_base"
  printf '\n# project rule\n' >> "$MF_REPO/$hk_guard"
  g add -A && g commit -q -m "customize guard" -m "Owner-approved: owner 2026-11-11 (chat)"
  custom_head=$(g rev-parse HEAD)
  open_lane 214 "$stale_base" "$custom_head"
  if grep -Fq "edits generated team copy" <<<"$SHIP_OUT"; then
    bad "verdict lane does not treat a customized guard-bash.py as a generated copy" "rc=$SHIP_RC out=$SHIP_OUT"
  else
    ok "verdict lane does not treat a customized guard-bash.py as a generated copy"
  fi
} </dev/null

# Private name check runs only on a public repo (visibility read from GitHub).
name_scope_case() { # <pr> <repo> <visibility|fails> <expect ship|refuse> <label>
  local n=$1 r=$2 vis=$3 expect=$4 label=$5 h
  rm -f "$MF_GH_DIR/visibility-fails"
  mf_pr_add "$n" "feat-name-$n" "Fix zzprivproj placement"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$h"
  if [ "$vis" = fails ]; then : > "$MF_GH_DIR/visibility-fails"; else printf '%s\n' "$vis" >"$MF_GH_DIR/visibility-${r//\//__}"; fi
  run_ship --repo "$r" --pr "$n" --dry-run
  rm -f "$MF_GH_DIR/visibility-fails" "$MF_GH_DIR/visibility-${r//\//__}"
  if [ "$expect" = ship ] && [ "$SHIP_RC" -eq 0 ] && grep -q "would ship" <<<"$SHIP_OUT"; then ok "$label"
  elif [ "$expect" = refuse ] && [ "$SHIP_RC" -ne 0 ]; then ok "$label"
  else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
name_scope_case 1201 example/repo PRIVATE ship "private repo PR naming a private project ships"
name_scope_case 1202 example/repo INTERNAL ship "internal repo PR naming a private project ships"
name_scope_case 1203 example/repo PUBLIC refuse "public repo PR naming a private project is refused"
name_scope_case 1204 example/repo fails refuse "unreadable visibility refuses"

# gh pr diff refuses a very large diff (PullRequest.diff too_large): ship.sh builds the diff locally instead (#1162).
big_case() { # <pr> <gh error text> <expect local|refuse> <label>
  local n=$1 err=$2 expect=$3 label=$4
  mf_pr_add "$n" "feat-big-$n" "Body" "script/big-$n.sh"
  set_checks "$n" "$green_checks"
  mkdir -p "$MF_DIR/big-$n"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "pr diff" ]; then echo "$BIG_ERR" >&2; exit 1; fi\nexec "%s/gh" "$@"\n' "$MF_BIN" > "$MF_DIR/big-$n/gh"; chmod +x "$MF_DIR/big-$n/gh"
  : > "$MF_GH_LOG"
  SHIP_OUT=$(BIG_ERR="$err" PATH="$MF_DIR/big-$n:$PATH" bash "$here/ship.sh" --repo example/repo --pr "$n" --mechanical 2>&1); SHIP_RC=$?
  # The branch adds a new file, so a --mechanical run that read the local diff refuses with "new file".
  if [ "$expect" = local ] && [ "$SHIP_RC" -ne 0 ] && grep -Fq "new file" <<<"$SHIP_OUT" && ! grep -Fq "cannot read diff" <<<"$SHIP_OUT"; then ok "$label"
  elif [ "$expect" = refuse ] && [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read diff of PR $n" <<<"$SHIP_OUT"; then ok "$label"
  else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
big_case 1301 "could not find pull request diff: HTTP 406: Sorry, the diff exceeded the maximum number of lines (PullRequest.diff too_large)" local "too_large diff falls back to a local git diff"
big_case 1302 "HTTP 500: server error" refuse "another gh pr diff failure still refuses"

# After a dotfiles merge, ship.sh pulls the fleet in the background and logs the result (#1173). Other repos do not.
fp_dir="$MF_DIR/fleet-pull"; mkdir -p "$fp_dir"
cat > "$fp_dir/fake-fleet-pull" <<EOF
#!/usr/bin/env bash
echo called >> "$fp_dir/calls"
if [ -f "$fp_dir/fail" ]; then echo "ok   hostA ~/dotfiles abc1234"; echo "fail hostB ~/dotfiles (unreachable host)"; exit 1; fi
if [ -f "$fp_dir/hang" ]; then sleep 30; fi
echo "ok   hostA ~/dotfiles abc1234"
EOF
chmod +x "$fp_dir/fake-fleet-pull"
export SHIP_FLEET_PULL="$fp_dir/fake-fleet-pull" SHIP_FLEET_PULL_LOG="$fp_dir/log"
fleet_case() { # <pr> <repo> <expect called|silent> [fail|hang]
  local n=$1 r=$2 expect=$3 mode=${4:-} h i
  rm -f "$fp_dir/calls" "$fp_dir/log" "$fp_dir/fail" "$fp_dir/hang"
  [ -z "$mode" ] || : > "$fp_dir/$mode"
  mf_pr_add "$n" "feat-fleet-$n" "Body"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"; set_checks "$n" "$green_checks"; post_verdict "$n" PASS "$h"
  SHIP_FLEET_PULL_TIMEOUT=2 run_ship --repo "$r" --pr "$n"
  for i in $(seq 1 100); do
    grep -q '^fleet-pull ' "$fp_dir/log" 2>/dev/null && break
    [ "$expect" = silent ] && [ "$i" -ge 10 ] && break
    sleep 0.1
  done
  FP_LOG=$(cat "$fp_dir/log" 2>/dev/null || true)
}
fleet_case 1401 mingster/dotfiles called
if [ "$SHIP_RC" -eq 0 ] && [ -f "$fp_dir/calls" ] && grep -q 'pr=1401 .*exit=0' <<<"$FP_LOG" && grep -q '^ok   hostA' <<<"$FP_LOG"; then ok "dotfiles merge triggers fleet-pull and logs ok"
else bad "dotfiles merge triggers fleet-pull and logs ok" "rc=$SHIP_RC log=$FP_LOG out=$SHIP_OUT"; fi
if grep -qE '^fleet-pull .* pr=1401 .*exit=0 duration_s=[0-9]+$' <<<"$FP_LOG"; then ok "the fleet-pull log header carries duration_s"
else bad "the fleet-pull log header carries duration_s" "log=$FP_LOG"; fi
fleet_case 1402 example/repo silent
if [ "$SHIP_RC" -eq 0 ] && [ ! -f "$fp_dir/calls" ] && [ -z "$FP_LOG" ]; then ok "a non dotfiles merge does not trigger fleet-pull"
else bad "a non dotfiles merge does not trigger fleet-pull" "rc=$SHIP_RC log=$FP_LOG"; fi
fleet_case 1403 mingster/dotfiles called fail
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ shipped\ PR\ 1403 ]] && grep -q 'pr=1403 .*exit=1' <<<"$FP_LOG" && grep -q '^fail hostB' <<<"$FP_LOG"; then ok "a failing host does not fail ship and is logged"
else bad "a failing host does not fail ship and is logged" "rc=$SHIP_RC out=$SHIP_OUT log=$FP_LOG"; fi
fp_start=$SECONDS
fleet_case 1404 mingster/dotfiles called hang
if [ "$SHIP_RC" -eq 0 ] && [ $((SECONDS - fp_start)) -lt 20 ] && grep -q 'pr=1404 .*exit=124' <<<"$FP_LOG"; then ok "a hanging fleet-pull is cut off by the timeout"
else bad "a hanging fleet-pull is cut off by the timeout" "rc=$SHIP_RC log=$FP_LOG"; fi

# Guard test 2c (#3279): after a pull is cut off by the timeout, the lock is freed and the next merge still pulls.
fleet_case 1409 mingster/dotfiles called
if [ "$SHIP_RC" -eq 0 ] && grep -q 'pr=1409 .*exit=0' <<<"$FP_LOG"; then ok "after a timed-out fleet-pull the next merge still pulls"
else bad "after a timed-out fleet-pull the next merge still pulls" "rc=$SHIP_RC log=$FP_LOG"; fi

# Fail-first test 2a (#3279): two dotfiles merges while fleet-pull sleeps never overlap, and one run starts after merge 2.
rm -f "$fp_dir/calls" "$fp_dir/log" "$fp_dir/fail" "$fp_dir/hang" "$fp_dir/spans" "$fp_dir/log.lock.pending"
rm -rf "$fp_dir/log.lock"
cat > "$fp_dir/fake-fleet-pull-span" <<EOF
#!/usr/bin/env bash
s=\$(python3 -c 'import time; print(int(time.time()*1000))')
sleep 2.5
e=\$(python3 -c 'import time; print(int(time.time()*1000))')
printf '%s %s\n' "\$s" "\$e" >> "$fp_dir/spans"
echo "ok   hostA ~/dotfiles abc1234"
EOF
chmod +x "$fp_dir/fake-fleet-pull-span"
mf_pr_add 1405 "feat-fleet-1405" "Body"
h5=$(jq -r .headRefOid "$MF_GH_DIR/pr-1405.json")
mf_self_review 1405 "$h5"; set_checks 1405 "$green_checks"; post_verdict 1405 PASS "$h5"
mf_pr_add 1406 "feat-fleet-1406" "Body"
h6=$(jq -r .headRefOid "$MF_GH_DIR/pr-1406.json")
mf_self_review 1406 "$h6"; set_checks 1406 "$green_checks"; post_verdict 1406 PASS "$h6"
SHIP_FLEET_PULL="$fp_dir/fake-fleet-pull-span" SHIP_FLEET_PULL_TIMEOUT=15 run_ship --repo mingster/dotfiles --pr 1405
rc5=$SHIP_RC
SHIP_FLEET_PULL="$fp_dir/fake-fleet-pull-span" SHIP_FLEET_PULL_TIMEOUT=15 run_ship --repo mingster/dotfiles --pr 1406
rc6=$SHIP_RC
m2_ms=$(python3 -c 'import time; print(int(time.time()*1000))')
for _ in $(seq 1 150); do
  [ -f "$fp_dir/spans" ] && [ "$(wc -l < "$fp_dir/spans" | tr -d ' ')" -ge 2 ] && [ ! -d "$fp_dir/log.lock" ] && break
  sleep 0.1
done
if [ "$rc5" -eq 0 ] && [ "$rc6" -eq 0 ] && python3 - "$fp_dir/spans" "$m2_ms" <<'PY'
import sys
rows = [tuple(map(int, line.split())) for line in open(sys.argv[1]) if line.strip()]
m2 = int(sys.argv[2])
assert len(rows) >= 2, f"expected >=2 sequential runs, got {rows}"
for i in range(1, len(rows)):
    assert rows[i][0] >= rows[i - 1][1], f"overlapping fleet-pull runs: {rows}"
assert any(s >= m2 - 150 for s, _e in rows[1:]), f"no pull started after merge 2 ({m2}): {rows}"
PY
then ok "two concurrent dotfiles merges serialize fleet-pull with a follow-up run after merge 2"
else bad "two concurrent dotfiles merges serialize fleet-pull with a follow-up run after merge 2" "rc5=$rc5 rc6=$rc6 spans=$(cat "$fp_dir/spans" 2>/dev/null || true)"; fi

# Guard test 2b (#3279): a lock left by a dead PID is taken over and does not stop the next pull.
rm -rf "$fp_dir/log.lock"
mkdir -p "$fp_dir/log.lock"
echo 999999 > "$fp_dir/log.lock/pid"
fleet_case 1407 mingster/dotfiles called
if [ "$SHIP_RC" -eq 0 ] && grep -q 'pr=1407 .*exit=0' <<<"$FP_LOG" && [ ! -d "$fp_dir/log.lock" ]; then ok "a stale fleet-pull lock from a dead PID is taken over"
else bad "a stale fleet-pull lock from a dead PID is taken over" "rc=$SHIP_RC log=$FP_LOG"; fi
# A dotfiles merge that touched the team template also starts template-sync-pr.sh in the background (#1247).
cat > "$fp_dir/fake-template-sync" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$fp_dir/sync-calls"
echo "example/repo open 7"
EOF
export SHIP_TEMPLATE_SYNC="$fp_dir/fake-template-sync" SHIP_TEMPLATE_SYNC_LOG="$fp_dir/sync-log"
sync_case() { # <pr> <path> <expect called|silent>
  local n=$1 h i
  rm -f "$fp_dir/sync-calls" "$fp_dir/sync-log"
  mf_pr_add "$n" "feat-sync-$n" "Body" "$2"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"; set_checks "$n" "$green_checks"; post_verdict "$n" PASS "$h"
  SHIP_FLEET_PULL_TIMEOUT=2 run_ship --repo mingster/dotfiles --pr "$n"
  for i in $(seq 1 100); do
    grep -q '^template-sync ' "$fp_dir/sync-log" 2>/dev/null && break
    [ "$3" = silent ] && [ "$i" -ge 10 ] && break
    sleep 0.1
  done
  SYNC_LOG=$(cat "$fp_dir/sync-log" 2>/dev/null || true)
}
sync_case 1405 templates/agent-team/docs/agents/x.md called
if [ "$SHIP_RC" -eq 0 ] && grep -q -- '--verdict-from mingster/dotfiles#1405' "$fp_dir/sync-calls" 2>/dev/null && grep -q 'pr=1405 .*exit=0' <<<"$SYNC_LOG"; then
  ok "a template merge starts template-sync-pr.sh and logs it"
else bad "a template merge starts template-sync-pr.sh and logs it" "rc=$SHIP_RC log=$SYNC_LOG out=$SHIP_OUT"; fi
sync_case 1406 docs/notes-1406.md silent
if [ "$SHIP_RC" -eq 0 ] && [ ! -f "$fp_dir/sync-calls" ] && [ -z "$SYNC_LOG" ]; then ok "a dotfiles merge without template changes does not start template sync"
else bad "a dotfiles merge without template changes does not start template sync" "rc=$SHIP_RC log=$SYNC_LOG"; fi
unset SHIP_FLEET_PULL SHIP_FLEET_PULL_LOG SHIP_TEMPLATE_SYNC SHIP_TEMPLATE_SYNC_LOG

# #1745: after a merge that touches a watched schema path, ship.sh runs the project's post-merge hook and prints one line.
pm_dir="$MF_DIR/post-merge"; mkdir -p "$pm_dir"
cat > "$pm_dir/hook.sh" <<EOF
#!/usr/bin/env bash
echo "\$SHIP_PR \$SHIP_MERGE_SHA" >> "$pm_dir/hook-calls"
if [ -f "$pm_dir/hook-silent" ]; then exit "\$(cat "$pm_dir/hook-silent")"; fi
if [ -f "$pm_dir/hook-fails" ]; then echo "shard unreachable" >&2; exit 4; fi
echo "applied 3 migrations"
EOF
real_gh=$(command -v gh); mkdir -p "$pm_dir/bin"
cat > "$pm_dir/bin/gh" <<EOF
#!/usr/bin/env bash
[ "\$1" = issue ] || exec "$real_gh" "\$@"
case "\$1 \$2" in
  'issue list') cat "$pm_dir/issues.json" ;;
  'issue create') echo "\$*" >> "$pm_dir/created"; echo '[{"number":91,"title":"red gate: test-database"}]' > "$pm_dir/issues.json"; echo https://github.com/example/repo/issues/91 ;;
  'issue comment') echo "\$*" >> "$pm_dir/commented" ;;
esac
EOF
chmod +x "$pm_dir/hook.sh" "$pm_dir/bin/gh"
export SHIP_TEST_HOOK="$pm_dir/hook.sh" PATH="$pm_dir/bin:$PATH"
"$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
mkdir -p "$MF_REPO/.agents"
printf '# post-merge-schema: bash "$SHIP_TEST_HOOK"\n# schema-paths: db/schema/* prisma/schema.prisma\ntrue\n' > "$MF_REPO/.agents/head-checks.conf"
"$MF_REAL_GIT" -C "$MF_REPO" add .agents/head-checks.conf
"$MF_REAL_GIT" -C "$MF_REPO" commit -q -m "post-merge hook config"
"$MF_REAL_GIT" -C "$MF_REPO" push -q origin main
"$MF_REAL_GIT" -C "$MF_REPO" fetch -q origin
pm_case() { # <pr> <changed path> [fails]
  local n=$1 h
  rm -f "$pm_dir/hook-calls" "$pm_dir/hook-fails" "$pm_dir/created" "$pm_dir/commented"
  echo '[]' > "$pm_dir/issues.json"
  [ -z "${3:-}" ] || : > "$pm_dir/hook-fails"
  mf_pr_add "$n" "feat-pm-$n" "Body" "$2"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"; set_checks "$n" "$green_checks"; post_verdict "$n" PASS "$h"
  run_ship --repo example/repo --pr "$n"
}
# A file already on this disk that matches the glob must not hide the merged path.
mkdir -p "$MF_REPO/db/schema"; echo local > "$MF_REPO/db/schema/local.sql"
pm_case 1501 db/schema/001_init.sql
rm -rf "$MF_REPO/db"
if [ "$SHIP_RC" -eq 0 ] && grep -q "^1501 [0-9a-f]\{40\}$" "$pm_dir/hook-calls" 2>/dev/null \
  && grep -qx 'post-merge schema: ok (applied 3 migrations)' <<<"$SHIP_OUT"; then
  ok "a merge touching a watched schema path runs the hook and prints one result line"
else bad "a merge touching a watched schema path runs the hook and prints one result line" "rc=$SHIP_RC out=$SHIP_OUT"; fi
pm_case 1502 docs/unrelated-1502.md
if [ "$SHIP_RC" -eq 0 ] && [ ! -f "$pm_dir/hook-calls" ] && ! grep -q 'post-merge' <<<"$SHIP_OUT"; then
  ok "a merge touching no watched path does not run the hook"
else bad "a merge touching no watched path does not run the hook" "rc=$SHIP_RC out=$SHIP_OUT"; fi
"$MF_REAL_GIT" -C "$MF_REPO" remote set-url origin https://github.com/example/repo.git
"$MF_REAL_GIT" -C "$MF_REPO" config url."$MF_ORIGIN".insteadOf https://github.com/example/repo.git
pm_case 1503 prisma/schema.prisma fails
if [ "$SHIP_RC" -eq 0 ] && [ "$(jq -r .state "$MF_GH_DIR/pr-1503.json")" = MERGED ] \
  && grep -q 'post-merge schema: FAILED exit 4, the merge stands, red gate #91' <<<"$SHIP_OUT" \
  && grep -q -- '--title red gate: test-database' "$pm_dir/created" && grep -q -- '--label P1' "$pm_dir/created"; then
  ok "a failing hook keeps the merge, exits 0 and files one red gate issue"
else bad "a failing hook keeps the merge, exits 0 and files one red gate issue" "rc=$SHIP_RC out=$SHIP_OUT"; fi
# The open issue is reused, not filed twice.
rm -f "$pm_dir/created" "$pm_dir/commented"
mf_pr_add 1504 feat-pm-1504 "Body" db/schema/002.sql
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-1504.json"); mf_self_review 1504 "$h"; set_checks 1504 "$green_checks"; post_verdict 1504 PASS "$h"
run_ship --repo example/repo --pr 1504
if [ "$SHIP_RC" -eq 0 ] && [ ! -f "$pm_dir/created" ] && grep -q '^issue comment 91' "$pm_dir/commented" && grep -q 'red gate #91' <<<"$SHIP_OUT"; then
  ok "a second hook failure comments on the open issue"
else bad "a second hook failure comments on the open issue" "rc=$SHIP_RC out=$SHIP_OUT"; fi
# A hook that prints nothing must not abort ship under set -e (grep -v finds no line).
echo 0 > "$pm_dir/hook-silent"
pm_case 1505 db/schema/003.sql
if [ "$SHIP_RC" -eq 0 ] && grep -qx 'post-merge schema: ok (no output)' <<<"$SHIP_OUT"; then
  ok "a silent successful hook still prints its result line"
else bad "a silent successful hook still prints its result line" "rc=$SHIP_RC out=$SHIP_OUT"; fi
echo 7 > "$pm_dir/hook-silent"
pm_case 1506 db/schema/004.sql
if [ "$SHIP_RC" -eq 0 ] && grep -q 'post-merge schema: FAILED exit 7, the merge stands, red gate #91' <<<"$SHIP_OUT"; then
  ok "a silent failing hook files the red gate instead of aborting ship"
else bad "a silent failing hook files the red gate instead of aborting ship" "rc=$SHIP_RC out=$SHIP_OUT"; fi
rm -f "$pm_dir/hook-silent"
"$MF_REAL_GIT" -C "$MF_REPO" config --unset url."$MF_ORIGIN".insteadOf
"$MF_REAL_GIT" -C "$MF_REPO" remote set-url origin "$MF_ORIGIN"
unset SHIP_TEST_HOOK; PATH=${PATH#"$pm_dir/bin:"}

rm -rf "$so_dir"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
