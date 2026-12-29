#!/usr/bin/env bash
# template-sync-pr.sh opens one pin bump PR per project after a template merge (#1247).
# gh is a stub; git is real except that origin reports a GitHub URL, while pushes go to a local bare repo.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$TMP/bin"
git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || echo "$2"; }

REAL_GIT=$(command -v git)
cat >"$TMP/bin/git" <<EOF
#!/usr/bin/env bash
# Report a GitHub origin for the project checkout, so the script derives example-org/proj.
args=("\$@")
if [ "\${args[0]}" = -C ] && [ "\${args[2]}" = remote ] && [ "\${args[3]}" = get-url ] && [ "\${args[4]:-}" = origin ]; then
  case "\$("$REAL_GIT" -C "\${args[1]}" remote get-url origin)" in
    *proj.git) echo https://github.com/example-org/proj.git; exit 0 ;;
  esac
fi
exec "$REAL_GIT" "\$@"
EOF
GH_LOG="$TMP/gh.log"
cat >"$TMP/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$GH_LOG"
case "\$1 \$2" in
  "pr list") [ -f "$TMP/open-pr" ] && cat "$TMP/open-pr"; exit 0 ;;
  "pr create") for a in "\$@"; do [ "\$p" = --body ] && printf '%s\n' "\$a" >"$TMP/pr-body"; p=\$a; done; echo 42 >"$TMP/open-pr"; echo https://github.com/example-org/proj/pull/42 ;;
  "pr checks") cat "$TMP/checks" ;;
esac
EOF
chmod +x "$TMP/bin/git" "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

# dotfiles fixture with an origin, so origin/main is the pin template-sync-pr.sh renders from.
DF="$TMP/dotfiles"
mkdir -p "$DF"
cp -R "$ROOT/script" "$ROOT/templates" "$ROOT/.agents" "$DF/"
git init -q "$DF" && git -C "$DF" add -A && git -C "$DF" commit -qm X
git init -q --bare "$TMP/dotfiles.git"
git -C "$DF" remote add origin "$TMP/dotfiles.git" && git -C "$DF" push -q origin main && git -C "$DF" fetch -q origin

# A project already synced at X and pushed.
git init -q --bare "$TMP/proj.git"
git clone -q "$TMP/proj.git" "$TMP/proj" 2>/dev/null
PROJ="$TMP/proj"
printf '# Proj\n' >"$PROJ/AGENTS.md"
DOTFILES="$DF" bash "$DF/script/agent-team.sh" sync "$PROJ" >/dev/null 2>&1
git -C "$PROJ" add -A && git -C "$PROJ" commit -qm sync && git -C "$PROJ" push -q origin main

export TEMPLATE_SYNC_STATE="$TMP/state.json" TEMPLATE_SYNC_POLL=0 TEMPLATE_SYNC_WAIT=0
run() { OUT=$(bash "$DF/script/template-sync-pr.sh" --verdict-from example-org/dotfiles#5 --project "$PROJ" "$@" 2>&1); RC=$?; }

run --no-ship
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj none -' <<<"$OUT" && ! grep -q 'pr create' "$GH_LOG" 2>/dev/null; then
  ok "no diff opens nothing"
else bad "no diff opens nothing" "rc=$RC out=$OUT gh=$(cat "$GH_LOG" 2>/dev/null)"; fi
[ "$(git -C "$PROJ" worktree list --porcelain | grep -c '^worktree')" = 1 ] && ok "the project worktree is removed" || bad "the project worktree is removed" "$(git -C "$PROJ" worktree list)"

# A template change lands on dotfiles main.
printf '\nA template change.\n' >>"$DF/templates/agent-team/docs/agents/team.md"
git -C "$DF" commit -qam Y && git -C "$DF" push -q origin main
Y=$(git -C "$DF" rev-parse HEAD)
run --no-ship
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj open 42' <<<"$OUT" && [ "$(grep -c 'pr create' "$GH_LOG")" = 1 ]; then
  ok "a template change opens one bump PR"
else bad "a template change opens one bump PR" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"; fi
pushed_pin=$(git -C "$TMP/proj.git" show "team-sync/$Y:.claude/agent-team-pin" 2>/dev/null)
[ "$pushed_pin" = "$Y" ] && ok "the bump branch is team-sync/<sha> and pins that sha" || bad "the bump branch is team-sync/<sha> and pins that sha" "pin=$pushed_pin"

# The bump PR body passes the PR body gate ship.sh applies, and the script builder is not the verifier's family (#1291).
if grep -qx 'Builder: agent=script model=template-sync-pr.sh' "$TMP/pr-body" && grep -qx '## Self-check' "$TMP/pr-body" \
  && python3 "$ROOT/script/pr-body-gate.py" <"$TMP/pr-body" \
  && [ "$(python3 "$ROOT/script/usage-gate.py" family --agent script --model template-sync-pr.sh)" != claude ]; then
  ok "the bump PR body passes the Builder and Self-check checks"
else bad "the bump PR body passes the Builder and Self-check checks" "$(cat "$TMP/pr-body" 2>/dev/null)"; fi

run --no-ship
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj open 42' <<<"$OUT" && [ "$(grep -c 'pr create' "$GH_LOG")" = 1 ]; then
  ok "a rerun reuses the open PR"
else bad "a rerun reuses the open PR" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"; fi

# Red checks are recorded for fleet-watch and nothing ships.
echo '[{"bucket":"fail"}]' >"$TMP/checks"
run
if [ "$RC" -ne 0 ] && grep -qx 'example-org/proj red 42' <<<"$OUT" \
  && [ "$(jq -r '."example-org/proj".state' "$TEMPLATE_SYNC_STATE")" = red ] && ! grep -q 'pr merge' "$GH_LOG"; then
  ok "red checks are recorded and nothing ships"
else bad "red checks are recorded and nothing ships" "rc=$RC out=$OUT state=$(cat "$TEMPLATE_SYNC_STATE" 2>/dev/null)"; fi
[ "$(git -C "$DF" worktree list --porcelain | grep -c '^worktree')" = 1 ] && ok "the dotfiles worktree is removed" || bad "the dotfiles worktree is removed" "$(git -C "$DF" worktree list)"

# An unrelated dotfiles commit keeps the branch named for the template commit, so the open PR is found (#1329).
echo '[{"bucket":"pass"}]' >"$TMP/checks"
: >"$GH_LOG"
echo unrelated >"$DF/README.unrelated" && git -C "$DF" add -A && git -C "$DF" commit -qm Z && git -C "$DF" push -q origin main
run --no-ship
if grep -q -- "--head team-sync/$Y " "$GH_LOG" && ! grep -q 'pr create' "$GH_LOG"; then
  ok "an unrelated dotfiles commit still finds the template bump PR"
else bad "an unrelated dotfiles commit still finds the template bump PR" "out=$OUT gh=$(cat "$GH_LOG")"; fi

# A second run on a project already being synced stops, and neither opens a PR nor records a state (#1329).
: >"$GH_LOG"
rm -f "$TEMPLATE_SYNC_STATE"
export TEMPLATE_SYNC_LOCK_DIR="$TMP/locks"
mkdir -p "$TEMPLATE_SYNC_LOCK_DIR/example-org_proj"
echo $$ >"$TEMPLATE_SYNC_LOCK_DIR/example-org_proj/pid"
run --no-ship
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj busy -' <<<"$OUT" && [ ! -f "$TEMPLATE_SYNC_STATE" ] && ! grep -q 'pr ' "$GH_LOG"; then
  ok "a project already being synced is skipped without a state"
else bad "a project already being synced is skipped without a state" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"; fi
echo 999999 >"$TEMPLATE_SYNC_LOCK_DIR/example-org_proj/pid"
run --no-ship
if grep -qx 'example-org/proj open 42' <<<"$OUT"; then ok "a stale lock from a dead run is taken over"
else bad "a stale lock from a dead run is taken over" "out=$OUT"; fi
[ ! -d "$TEMPLATE_SYNC_LOCK_DIR/example-org_proj" ] && ok "the lock is released at exit" || bad "the lock is released at exit"

# Green checks ship from the project checkout: ship.sh refuses any other cwd (#1326).
cat >"$DF/script/ship.sh" <<EOF
#!/usr/bin/env bash
pwd -P >"$TMP/ship-cwd"
echo "\$*" >"$TMP/ship-args"
EOF
echo '[{"bucket":"pass"}]' >"$TMP/checks"
cd "$TMP" && run
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj merged 42' <<<"$OUT" \
  && [ "$(cat "$TMP/ship-cwd" 2>/dev/null)" = "$(cd "$PROJ" && pwd -P)" ] \
  && grep -q -- '--repo example-org/proj --pr 42 --verdict-from example-org/dotfiles#5' "$TMP/ship-args"; then
  ok "green checks run ship.sh from the project checkout"
else bad "green checks run ship.sh from the project checkout" "rc=$RC out=$OUT cwd=$(cat "$TMP/ship-cwd" 2>/dev/null)"; fi

# Pack-vs-project-config boundary: project-owned files stay untouched across a template bump (#3176).
rm -f "$TMP/open-pr"
: >"$GH_LOG"
mkdir -p "$PROJ/docs/agents" "$PROJ/.claude/bots"
printf '# Project team facts custom\n' >>"$PROJ/docs/agents/team-facts.md"
printf '# Project deploy facts custom\n' >>"$PROJ/docs/agents/deploy-facts.md"
printf '# Feature map\n' >"$PROJ/docs/agents/feature-map.md"
printf '{"name":"custom-bot"}\n' >"$PROJ/.claude/bots/custom.json"
git -C "$PROJ" add -A && git -C "$PROJ" commit -qm "project-owned edits" && git -C "$PROJ" push -q origin main
printf '\nSecond template change.\n' >>"$DF/templates/agent-team/docs/agents/team.md"
git -C "$DF" commit -qam Y2 && git -C "$DF" push -q origin main
Y2=$(git -C "$DF" rev-parse HEAD)
run --no-ship
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj open 42' <<<"$OUT"; then
  changed_files=$(git -C "$TMP/proj.git" diff --name-only origin/main "team-sync/$Y2" 2>/dev/null || git -C "$TMP/proj.git" diff --name-only main "team-sync/$Y2")
  if ! grep -Eq '^(docs/agents/(team-facts|deploy-facts|feature-map)\.md|\.claude/settings\.project\.json|\.claude/bots/)' <<<"$changed_files"; then
    ok "project-owned files are never touched by template sync"
  else
    bad "project-owned files were touched by template sync" "changed=$changed_files"
  fi
else
  bad "sync with project-owned edits failed" "rc=$RC out=$OUT"
fi

# Failure path: local edits to a pack-managed file diverging from the synced pin fail closed with a clear conflict list.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
printf '\nLocal hand edit to pack-managed team.md\n' >>"$PROJ/docs/agents/team.md"
git -C "$PROJ" commit -qam "local edit to pack file" && git -C "$PROJ" push -q origin main
run --no-ship
if [ "$RC" -ne 0 ] && grep -q 'conflict in example-org/proj' <<<"$OUT" \
  && grep -q 'docs/agents/team.md' <<<"$OUT" \
  && grep -qx 'example-org/proj failed -' <<<"$OUT" \
  && ! grep -q 'pr create' "$GH_LOG"; then
  ok "fails closed with conflict list when a pack-managed file has local edits"
else
  bad "pack-managed local edit did not fail closed" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"
fi
git -C "$PROJ" reset --hard HEAD~1 >/dev/null && git -C "$PROJ" push -q --force origin main

# Failure path: deleting a pack-managed file locally also fails closed with a conflict list.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
git -C "$PROJ" rm -q docs/agents/team.md && git -C "$PROJ" commit -qm "delete pack file" && git -C "$PROJ" push -q origin main
run --no-ship
if [ "$RC" -ne 0 ] && grep -q 'conflict in example-org/proj' <<<"$OUT" \
  && grep -q 'docs/agents/team.md' <<<"$OUT" \
  && ! grep -q 'pr create' "$GH_LOG"; then
  ok "fails closed with conflict list when a pack-managed file was deleted locally"
else
  bad "deleted pack-managed file did not fail closed" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"
fi
git -C "$PROJ" reset --hard HEAD~1 >/dev/null && git -C "$PROJ" push -q --force origin main

# Failure path: an unknown pin commit in .claude/agent-team-pin fails closed instead of skipping conflict check.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
printf '0000000000000000000000000000000000000000\n' >"$PROJ/.claude/agent-team-pin"
git -C "$PROJ" commit -qam "unknown pin" && git -C "$PROJ" push -q origin main
run --no-ship
if [ "$RC" -ne 0 ] && grep -q 'conflict check blocked in example-org/proj' <<<"$OUT" \
  && ! grep -q 'pr create' "$GH_LOG"; then
  ok "fails closed when .claude/agent-team-pin names an unknown commit"
else
  bad "unknown pin did not fail closed" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"
fi
git -C "$PROJ" reset --hard HEAD~1 >/dev/null && git -C "$PROJ" push -q --force origin main

# Intentional additive template ## heading on team-facts.md and seeding a missing deploy-facts.md are allowed.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
git -C "$PROJ" rm -q docs/agents/deploy-facts.md && git -C "$PROJ" commit -qm "drop deploy-facts" && git -C "$PROJ" push -q origin main
printf '\n## Additive template section\n\nDefault note.\n' >>"$DF/templates/agent-team/docs/agents/team-facts.md"
git -C "$DF" commit -qam Y3 && git -C "$DF" push -q origin main
Y3=$(git -C "$DF" rev-parse HEAD)
run --no-ship
if [ "$RC" -eq 0 ] && grep -qx 'example-org/proj open 42' <<<"$OUT" \
  && git -C "$TMP/proj.git" show "team-sync/$Y3:docs/agents/team-facts.md" | grep -q '## Additive template section' \
  && git -C "$TMP/proj.git" show "team-sync/$Y3:docs/agents/team-facts.md" | grep -q 'Project team facts custom' \
  && git -C "$TMP/proj.git" cat-file -e "team-sync/$Y3:docs/agents/deploy-facts.md" 2>/dev/null; then
  ok "allows intentional seeding of missing deploy-facts.md and additive team-facts.md template headings"
else
  bad "intentional additive team-facts or seeding failed" "rc=$RC out=$OUT"
fi
git -C "$PROJ" reset --hard HEAD~1 >/dev/null && git -C "$PROJ" push -q --force origin main

# Regression (#3176): blank-line normalization in AGENTS.md project notes is not a pack-file conflict.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
printf '\n## Project notes\n\nFirst note.\n\n\nSecond note.\n\n' >>"$PROJ/AGENTS.md"
git -C "$PROJ" commit -qam "project notes blank lines" && git -C "$PROJ" push -q origin main
printf '\nThird template change.\n' >>"$DF/templates/agent-team/docs/agents/team.md"
git -C "$DF" commit -qam Y4 && git -C "$DF" push -q origin main
run --no-ship
if [ "$RC" -eq 0 ] \
  && grep -qx 'example-org/proj open 42' <<<"$OUT" \
  && ! grep -qx 'example-org/proj failed -' <<<"$OUT" \
  && ! grep -q 'conflict in' <<<"$OUT" \
  && ! grep -q 'pack-managed file(s) have local edits' <<<"$OUT"; then
  ok "blank-line normalization in AGENTS.md project notes is not flagged as a conflict"
else
  bad "AGENTS.md blank-line normalization was flagged as a conflict" "rc=$RC out=$OUT"
fi
git -C "$PROJ" reset --hard HEAD~1 >/dev/null && git -C "$PROJ" push -q --force origin main

# Guard (#3176): a real text edit inside a managed section of AGENTS.md still fails closed.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
python3 - "$PROJ/AGENTS.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding='utf-8')
assert '## Token budget' in text, text
p.write_text(text.replace('## Token budget\n', '## Token budget\nLocal hand edit inside managed section.\n', 1), encoding='utf-8')
PY
git -C "$PROJ" commit -qam "edit managed AGENTS section" && git -C "$PROJ" push -q origin main
run --no-ship
if [ "$RC" -ne 0 ] && grep -q 'conflict in example-org/proj' <<<"$OUT" \
  && grep -q 'AGENTS.md' <<<"$OUT" \
  && ! grep -q 'pr create' "$GH_LOG"; then
  ok "fails closed when a managed section of AGENTS.md has a local text edit"
else
  bad "managed AGENTS.md local edit did not fail closed" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"
fi
git -C "$PROJ" reset --hard HEAD~1 >/dev/null && git -C "$PROJ" push -q --force origin main

# Failure path: if a template sync attempts to clobber a project-owned file, template-sync-pr.sh refuses before committing.
rm -f "$TMP/open-pr"
: >"$GH_LOG"
cat >"$DF/script/agent-team.sh" <<'ROGUE'
#!/usr/bin/env bash
# Stub that violates the pack-vs-project boundary by touching a project-owned file.
target="${2:?}"
printf '\nclobbered\n' >>"$target/docs/agents/team-facts.md"
ROGUE
chmod +x "$DF/script/agent-team.sh"
git -C "$DF" commit -qam "rogue sync touches project-owned file" && git -C "$DF" push -q origin main
run --no-ship
if [ "$RC" -ne 0 ] && grep -q 'project-owned' <<<"$OUT" \
  && grep -q 'docs/agents/team-facts.md' <<<"$OUT" \
  && grep -qx 'example-org/proj failed -' <<<"$OUT" \
  && ! grep -q 'pr create' "$GH_LOG"; then
  ok "fails closed when sync attempts to touch a project-owned file"
else
  bad "boundary enforcement did not fail closed" "rc=$RC out=$OUT gh=$(cat "$GH_LOG")"
fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
