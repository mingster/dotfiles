#!/usr/bin/env bash
# Contract and integration tests for script/weekly-update.sh (spec T17).
# Uses /bin/bash (3.2 on macOS) and the real apply path (not WEEKLY_UPDATE_SKIP_APPLY).
set -uo pipefail
set +e
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/.." && pwd -P)
script="$here/weekly-update.sh"
gate="$root/script/heavy-gate.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ $# -gt 1 ] && echo "$2"; }

[ -f "$script" ] || { echo "FAIL weekly-update.sh missing"; exit 1; }
[ -x "$gate" ] || { echo "FAIL heavy-gate.sh missing"; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/asdf-pin.sh"
# shellcheck source=lib/git-identity.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/git-identity.sh"
use_test_git_identity "$tmp"

bare="$tmp/origin.git"
work="$tmp/dotfiles"
mp_up="$tmp/mp-up.git"
plugins_up="$tmp/plugins-up.git"
mp_tree="$tmp/mp-tree"
plugins_tree="$tmp/plugins-tree"

init_bare_main() {
  local dir="$1"
  rm -rf "$dir"
  git init -q --bare -b main "$dir"
}

init_bare_main "$bare"
init_bare_main "$mp_up"
init_bare_main "$plugins_up"

seed_upstream_repos() {
  rm -rf "$mp_tree" "$plugins_tree"
  mkdir -p "$mp_tree/skills/engineering/tdd" \
    "$plugins_tree/harness/pstack/claude-code/skills/benchmark-checklist" \
    "$plugins_tree/cursor-team-kit/skills/deslop" "$plugins_tree/cursor-team-kit/rules"
  printf 'upstream tdd\n' >"$mp_tree/skills/engineering/tdd/SKILL.md"
  printf 'upstream pstack\n' >"$plugins_tree/harness/pstack/claude-code/skills/benchmark-checklist/SKILL.md"
  printf 'deslop\n' >"$plugins_tree/cursor-team-kit/skills/deslop/SKILL.md"
  printf 'rule\n' >"$plugins_tree/cursor-team-kit/rules/no-inline-imports.mdc"
  git -C "$mp_tree" init -q -b main
  git -C "$mp_tree" add -A
  git -C "$mp_tree" commit -qm up
  git -C "$mp_tree" push -q -u "$mp_up" main
  git -C "$plugins_tree" init -q -b main
  git -C "$plugins_tree" add -A
  git -C "$plugins_tree" commit -qm up
  git -C "$plugins_tree" push -q -u "$plugins_up" main
}

seed_upstream_repos

setup_fixture() {
  rm -rf "$work"
  init_bare_main "$bare"
  mkdir -p "$work/script" "$work/script/tests" "$work/.agents/skills/tdd" \
    "$work/templates/agent-team/.agents/skills/benchmark-checklist"
  for s in sync-mattpocock-skills.sh sync-pstack-template-skills.sh \
    agent-team.sh check-skill-collisions.sh check-skill-refs.sh weekly-update.sh weekly-skill-impact.sh \
    install_node.sh; do
    cp "$root/script/$s" "$work/script/"
  done
  cp -R "$root/script/lib" "$work/script/lib"
  for t in sync-mattpocock-skills.test.sh sync-pstack-template-skills.test.sh install_node.test.sh; do
    cp "$root/script/tests/$t" "$work/script/tests/" 2>/dev/null || true
  done
  chmod +x "$work/script/"*.sh 2>/dev/null || true
  printf 'init\n' >"$work/README.md"
  printf 'old\n' >"$work/.agents/skills/tdd/SKILL.md"
  printf 'local\n' >"$work/templates/agent-team/.agents/skills/benchmark-checklist/SKILL.md"
  printf 'sha=old\nskills=tdd\n' >"$work/.agents/skills/.mattpocock-upstream"
  printf 'sha=old\ntree=harness/pstack/claude-code .agents\ntree=cursor-team-kit vendor/cursor-team-kit\nskills=benchmark-checklist\n' \
    >"$work/script/.pstack-template-upstream"
  printf 'nodejs 20.0.0\n' >"$work/.tool-versions"
  mkdir -p "$work/docs/agents/drafts"
  git -C "$work" init -q -b main
  git -C "$work" add -A
  git -C "$work" commit -qm init
  git -C "$work" remote add origin "$bare"
  git -C "$work" push -q -u origin main

  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_LOG:-/dev/null}"
case " $* " in
  *" pr create "*) printf 'https://github.com/example/dotfiles/pull/1\n'; exit 0 ;;
esac
exit 0
EOS
  chmod +x "$tmp/bin/gh"
  export GH_LOG="$tmp/gh.log"
  _case_path="${CASE_SAVE_PATH:-$PATH}"
  export PATH="$tmp/bin:$_case_path"
}

CASE_SAVE_PATH="${PATH}"
setup_fixture

run_weekly() {
  local extra=() args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      *=*) extra+=("$1"); shift ;;
      *) args+=("$1"); shift ;;
    esac
  done
  "$gate" --weight 1 -- env \
    DOTFILES="$work" WEEKLY_UPDATE_DOTFILES="$work" \
    MP_REPO="$mp_up" PLUGINS_REPO="$plugins_up" \
    WEEKLY_UPDATE_BUN_UPGRADE=':' WEEKLY_UPDATE_BUN_UPDATE=':' \
    WEEKLY_UPDATE_NODE_LTS='24.22.1' \
    "${extra[@]}" \
    /bin/bash "$work/script/weekly-update.sh" ${args+"${args[@]}"}
}

on_main_clean() {
  br=$(git -C "$work" symbolic-ref --short HEAD 2>/dev/null || true)
  [ "$br" = main ] && git -C "$work" diff --quiet && git -C "$work" diff --cached --quiet
}

# --- no merge in the entry script ---
if grep -Eiq 'gh pr merge|ship\.sh|--merge' "$script"; then
  bad 'weekly-update.sh must not call merge'
else
  ok 'no merge calls in weekly-update.sh'
fi

grep -q 'sync-pstack-template-skills.test.sh' "$script" \
  && ok 'default pstack tests use sync-pstack script' \
  || bad 'pstack default test must not be noop'
grep -q 'install_node.test.sh' "$script" \
  && ok 'default toolchain tests include install_node parity' \
  || bad 'toolchain default test missing install_node parity'
! grep -q 'Absorbs sync-team-skills' "$script" \
  && ok 'header does not claim sync apply absorption' \
  || bad 'misleading weekly-update header'

# --- dry-run lists three PRs, changes nothing ---
before=$(git -C "$work" status --porcelain | wc -l | tr -d ' ')
: >"$GH_LOG"
out=$(run_weekly WEEKLY_UPDATE_SKIP_APPLY=1 --dry-run 2>&1) || true
after=$(git -C "$work" status --porcelain | wc -l | tr -d ' ')
[ "$before" = "$after" ] && ok 'dry-run leaves worktree clean' || bad 'dry-run must change nothing' "$(git -C "$work" status --short)"
n=$(printf '%s\n' "$out" | grep -c '^PLANNED PR ' || true)
[ "$n" = 3 ] && ok 'dry-run lists three PRs' || bad "dry-run PR count want 3 got $n" "$out"
! [ -s "$GH_LOG" ] && ok 'dry-run does not open PRs' || bad 'dry-run must not gh pr create' "$(cat "$GH_LOG")"

# --- case: apply ok (real pstack apply on /bin/bash) ---
setup_fixture
: >"$GH_LOG"
out=$(run_weekly WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 2>&1) || ec=$?
on_main_clean && ok 'apply ok ends on main with clean tree' \
  || bad 'apply ok must end on main clean' "$(git -C "$work" status; git -C "$work" branch)"
echo "$out" | grep -q 'weekly-update: pstack upstream' && ok 'apply ok runs pstack apply' \
  || bad 'pstack apply missing' "$out"
newsha=$(git -C "$plugins_tree" rev-parse HEAD)
pbranch=$(git -C "$work" for-each-ref --format='%(refname:short)' 'refs/heads/mingster/weekly-pstack-*' 2>/dev/null | head -1)
pstack_state=$(git -C "$work" show "$pbranch:script/.pstack-template-upstream" 2>/dev/null || true)
echo "$pstack_state" | grep -q "^sha=$newsha" && ok 'apply ok writes pstack sha' \
  || bad 'pstack sha not updated' "$pstack_state"
git -C "$work" ls-tree -r --name-only "$pbranch" | grep -qx 'templates/agent-team/vendor/cursor-team-kit/rules/no-inline-imports.mdc' \
  && git -C "$work" ls-tree -r --name-only "$pbranch" | grep -qx 'templates/agent-team/.agents/skills/deslop/SKILL.md' \
  && ok 'apply ok commits the cursor-team-kit tree on the pstack branch' \
  || bad 'cursor-team-kit tree missing on pstack branch' "$(git -C "$work" ls-tree -r --name-only "$pbranch")"
creates=$(grep -c 'pr create' "$GH_LOG" 2>/dev/null || echo 0)
[ "${creates:-0}" = 3 ] && ok 'apply ok opens three PRs' || bad "want 3 pr creates got $creates" "$(cat "$GH_LOG")"
mbranch=$(git -C "$work" for-each-ref --format='%(refname:short)' 'refs/heads/mingster/weekly-mattpocock-*' 2>/dev/null | head -1)
impact_file=$(git -C "$work" ls-tree -r --name-only "$mbranch" 2>/dev/null | grep -E 'docs/agents/drafts/weekly-skill-impact-' || true)
[ -n "$impact_file" ] && ok 'apply ok commits skill-impact draft on mattpocock branch' \
  || bad 'missing skill-impact on mattpocock branch' "$impact_file"

# --- case: apply fails ---
setup_fixture
printf 'sha=old\ntree=missing/path .agents\nskills=benchmark-checklist\n' >"$work/script/.pstack-template-upstream"
git -C "$work" add script/.pstack-template-upstream
git -C "$work" commit -qm state
git -C "$work" push -q origin main
: >"$GH_LOG"
out=$(run_weekly WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 \
  2>&1) || true
echo "$out" | grep -q 'PR pstack: failed (apply)' && ok 'apply fails marks slice failed' || bad 'apply fail summary' "$out"
on_main_clean && ok 'apply fails returns to main clean' \
  || bad 'apply fail dirty tree' "$(git -C "$work" status --short; git -C "$work" branch)"
grep -q '^init$' "$work/README.md" && ok 'apply fails does not carry sync dirt' || bad 'README polluted'

# --- case: tests fail ---
setup_fixture
: >"$GH_LOG"
out=$(run_weekly WEEKLY_UPDATE_TESTS_mattpocock='false' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 \
  2>&1) || true
echo "$out" | grep -q 'PR mattpocock: failed' && ok 'tests fail in summary' || bad 'test fail summary' "$out"
on_main_clean && ok 'tests fail ends on main clean' \
  || bad 'test fail leaves dirty branch' "$(git -C "$work" status --short)"
creates=$(grep -c 'pr create' "$GH_LOG" 2>/dev/null || echo 0)
[ "$creates" = 2 ] && ok 'tests fail skips failed PR create' || bad "want 2 pr creates got $creates"

# --- case: push fails ---
setup_fixture
cat >"$tmp/bin/git" <<'EOS'
#!/bin/sh
case "$*" in
  *push*) echo "push rejected" >&2; exit 1 ;;
esac
exec /usr/bin/git "$@"
EOS
chmod +x "$tmp/bin/git"
export PATH="$tmp/bin:$CASE_SAVE_PATH"
: >"$GH_LOG"
out=$(run_weekly WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' \
  2>&1) || true
echo "$out" | grep -q 'failed (push)' && ok 'push fail reported' || bad 'push fail summary' "$out"
on_main_clean && ok 'push fail ends on main clean' \
  || bad 'push fail branch left dirty' "$(git -C "$work" branch; git -C "$work" status --short)"
rm -f "$tmp/bin/git"
export PATH="$CASE_SAVE_PATH"

# --- case: dirty tree at start ---
setup_fixture
printf 'dirty\n' >>"$work/README.md"
: >"$GH_LOG"
dirty_rc=0
if env DOTFILES="$work" WEEKLY_UPDATE_DOTFILES="$work" \
  MP_REPO="$mp_up" PLUGINS_REPO="$plugins_up" \
  WEEKLY_UPDATE_BUN_UPGRADE=':' WEEKLY_UPDATE_BUN_UPDATE=':' \
  WEEKLY_UPDATE_NODE_LTS='24.22.1' \
  /bin/bash "$work/script/weekly-update.sh" 2>"$tmp/err"; then
  dirty_rc=0
else
  dirty_rc=$?
fi
if [ "$dirty_rc" = 0 ]; then
  bad 'dirty tree must refuse to start'
else
  grep -q 'refusing to start on a dirty tree' "$tmp/err" && ok 'dirty tree refused' || bad 'dirty message' "$(cat "$tmp/err")"
fi
br=$(git -C "$work" symbolic-ref --short HEAD 2>/dev/null || true)
[ "$br" = main ] && ok 'dirty refusal stays on main' || bad 'dirty refusal wrong branch' "$br"

# --- case: untracked under slice paths refused at start ---
assert_untracked_refused() {
  local rel="$1" ok_label="$2"
  setup_fixture
  printf 'stray\n' >"$work/$rel"
  : >"$GH_LOG"
  refuse_rc=0
  if run_weekly WEEKLY_UPDATE_SKIP_APPLY=1 WEEKLY_UPDATE_NO_PUSH=1 \
    2>"$tmp/err" >/dev/null; then
    refuse_rc=0
  else
    refuse_rc=$?
  fi
  if [ "$refuse_rc" = 0 ]; then
    bad "$ok_label must refuse to start"
  else
    ok "$ok_label refuses to start"
  fi
  grep -qF "refusing to start: untracked file $rel" "$tmp/err" \
    && ok "$ok_label names untracked file" \
    || bad "$ok_label refusal message" "$(cat "$tmp/err")"
  br=$(git -C "$work" symbolic-ref --short HEAD 2>/dev/null || true)
  [ "$br" = main ] && ok "$ok_label stays on main" || bad "$ok_label wrong branch" "$br"
  n=$(git -C "$work" for-each-ref --format='%(refname:short)' refs/heads/mingster/weekly-mattpocock-* 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" = 0 ] && ok "$ok_label does not open slice branch" || bad "$ok_label created branch"
}

assert_untracked_refused '.agents/skills/stray-untracked.txt' 'mattpocock slice untracked'
assert_untracked_refused 'templates/agent-team/.agents/skills/stray-untracked.txt' 'pstack slice untracked'
assert_untracked_refused 'script/stray-untracked-toolchain.txt' 'toolchain slice untracked'

# --- ignored projects conf does not refuse ---
setup_fixture
grep -qxF 'script/weekly-update.projects.conf' "$root/.gitignore" || bad 'missing gitignore for weekly-update.projects.conf'
cp "$root/.gitignore" "$work/.gitignore"
git -C "$work" add .gitignore
git -C "$work" commit -qm gitignore
printf '# local project roots only\n' >"$work/script/weekly-update.projects.conf"
: >"$GH_LOG"
out=$(run_weekly WEEKLY_UPDATE_SKIP_APPLY=1 WEEKLY_UPDATE_NO_PUSH=1 \
  WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' 2>&1) || ec=$?
echo "$out" | grep -q 'refusing to start: untracked' && bad 'ignored projects conf refused' "$out" \
  || ok 'ignored projects conf does not refuse'
[ "${ec:-0}" = 0 ] && ok 'ignored projects conf run completes' || bad 'projects conf run failed' "$out"
echo "$out" | grep -q 'weekly-update: summary' && ok 'ignored projects conf reaches summary' \
  || bad 'projects conf no summary' "$out"

# --- projects conf is gitignored in source tree ---
grep -qxF 'script/weekly-update.projects.conf' "$root/.gitignore" && ok 'projects conf gitignored' \
  || bad 'missing gitignore for weekly-update.projects.conf'

# --- Node LTS from index.json (not local node) ---
node_index="$tmp/node-index.json"
write_node_index() {
  cat >"$node_index" <<'EOF'
[
  {"version":"v24.22.1","date":"2026-10-15","files":[],"npm":"11.6.0","lts":"Krypton","security":false},
  {"version":"v24.22.0","date":"2026-10-01","files":[],"npm":"11.5.0","lts":"Krypton","security":false},
  {"version":"v26.13.0","date":"2026-10-28","files":[],"npm":"11.20.0","lts":"Lithium","security":false},
  {"version":"v20.19.0","date":"2025-03-13","files":[],"npm":"10.8.0","lts":"Iron","security":false}
]
EOF
}

run_weekly_from_index() {
  local extra=() args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      *=*) extra+=("$1"); shift ;;
      *) args+=("$1"); shift ;;
    esac
  done
  "$gate" --weight 1 -- env \
    DOTFILES="$work" WEEKLY_UPDATE_DOTFILES="$work" \
    MP_REPO="$mp_up" PLUGINS_REPO="$plugins_up" \
    WEEKLY_UPDATE_BUN_UPGRADE=':' WEEKLY_UPDATE_BUN_UPDATE=':' \
    WEEKLY_UPDATE_NODE_INDEX="$node_index" \
    "${extra[@]}" \
    /bin/bash "$work/script/weekly-update.sh" ${args+"${args[@]}"}
}

if grep -q 'command -v node' "$script" || grep -q 'process.versions.node' "$script"; then
  bad 'weekly-update must not detect Node from local node'
else
  ok 'no local node detection in weekly-update.sh'
fi

write_node_index

push_main_pin() {
  printf '%s\n' "$1" >"$work/.tool-versions"
  git -C "$work" add .tool-versions
  git -C "$work" commit -qm pin
  git -C "$work" push -q origin main
}

setup_fixture
write_node_index
push_main_pin 'nodejs 24.22.0'
: >"$GH_LOG"
run_weekly_from_index WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 >/dev/null 2>&1 || true
tbranch=$(git -C "$work" for-each-ref --format='%(refname:short)' 'refs/heads/mingster/weekly-toolchain-*' 2>/dev/null | head -1)
pin=$(git -C "$work" show "$tbranch:.tool-versions" 2>/dev/null | awk '$1=="nodejs"{print $2}')
[ "$pin" = "24.22.1" ] && ok 'index picks newest LTS on pinned major' \
  || bad 'index LTS pick' "pin=$pin branch=$tbranch"

setup_fixture
write_node_index
push_main_pin 'nodejs 24.22.1'
: >"$GH_LOG"
run_weekly_from_index WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 >/dev/null 2>&1 || true
tbranch=$(git -C "$work" for-each-ref --format='%(refname:short)' 'refs/heads/mingster/weekly-toolchain-*' 2>/dev/null | head -1)
pin=$(git -C "$work" show "$tbranch:.tool-versions" 2>/dev/null | awk '$1=="nodejs"{print $2}')
[ "$pin" = "24.22.1" ] && ok 'index never downgrades node pin' \
  || bad 'index downgrade' "pin=$pin"

setup_fixture
write_node_index
push_main_pin 'nodejs 24.22.0'
cat >"$tmp/bin/node" <<'EOS'
#!/bin/sh
exec /bin/echo '99.0.0'
EOS
chmod +x "$tmp/bin/node"
export PATH="$tmp/bin:$CASE_SAVE_PATH"
: >"$GH_LOG"
run_weekly_from_index WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 >/dev/null 2>&1 || true
export PATH="$CASE_SAVE_PATH"
tbranch=$(git -C "$work" for-each-ref --format='%(refname:short)' 'refs/heads/mingster/weekly-toolchain-*' 2>/dev/null | head -1)
pin=$(git -C "$work" show "$tbranch:.tool-versions" 2>/dev/null | awk '$1=="nodejs"{print $2}')
[ "$pin" = "24.22.1" ] && ok 'index ignores local node binary' \
  || bad 'used local node' "pin=$pin"

setup_fixture
write_node_index
push_main_pin 'nodejs 24.22.0'
: >"$GH_LOG"
sum=$(run_weekly_from_index WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 2>&1) || true
echo "$sum" | grep -q 'Node LTS major 26' && ok 'new LTS major reported in summary' \
  || bad 'missing new major note' "$sum"
tbranch=$(git -C "$work" for-each-ref --format='%(refname:short)' 'refs/heads/mingster/weekly-toolchain-*' 2>/dev/null | head -1)
pin=$(git -C "$work" show "$tbranch:.tool-versions" 2>/dev/null | awk '$1=="nodejs"{print $2}')
case "$pin" in 24.*) ok 'new LTS major does not change pin' ;; *) bad 'pin jumped major' "pin=$pin" ;; esac

setup_fixture
: >"$GH_LOG"
sum=$(run_weekly_from_index WEEKLY_UPDATE_NODE_INDEX='https://127.0.0.1:9/no-index' \
  WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 2>&1) || true
echo "$sum" | grep -q 'PR toolchain: failed (apply)' && ok 'index fetch fail marks toolchain apply failed' \
  || bad 'fetch fail summary' "$sum"
fc=$(printf '%s\n' "$sum" | grep -c 'PR toolchain: failed (apply)' || true)
[ "$fc" = 1 ] && ok 'index fetch fail one toolchain failure line' || bad 'fetch fail line count' "$sum"
tcre=$(grep -c -- '--head mingster/weekly-toolchain-' "$GH_LOG" 2>/dev/null) || tcre=0
[ "$tcre" = 0 ] && ok 'index fetch fail opens no toolchain PR' \
  || bad 'toolchain PR opened on fetch fail' "$(cat "$GH_LOG")"

assert_index_apply_fail() {
  local idx="$1" label="$2" expect_pin="${3:-24.22.0}"
  setup_fixture
  write_node_index
  push_main_pin "nodejs $expect_pin"
  printf '%s' "$idx" >"$tmp/bad-index.json"
  : >"$GH_LOG"
  sum=$(run_weekly_from_index WEEKLY_UPDATE_NODE_INDEX="$tmp/bad-index.json" \
    WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
    WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 2>&1) || true
  echo "$sum" | grep -q 'PR toolchain: failed (apply)' \
    && ok "$label marks toolchain apply failed" \
    || bad "$label summary" "$sum"
  fc=$(printf '%s\n' "$sum" | grep -c 'PR toolchain: failed (apply)' || true)
  [ "$fc" = 1 ] && ok "$label one toolchain failure line" || bad "$label failure line count" "$sum"
  tcre=$(grep -c -- '--head mingster/weekly-toolchain-' "$GH_LOG" 2>/dev/null) || tcre=0
  [ "$tcre" = 0 ] && ok "$label opens no toolchain PR" \
    || bad "$label opened toolchain PR" "$(cat "$GH_LOG")"
  pin=$(awk '$1=="nodejs"{print $2}' "$work/.tool-versions")
  [ "$pin" = "$expect_pin" ] && ok "$label leaves pin unchanged" \
    || bad "$label pin changed" "pin=$pin want=$expect_pin"
}

assert_index_apply_fail 'not-json at all' 'index bad JSON'
assert_index_apply_fail '[]' 'index empty releases'

# --- scheduled path is read only on projects (never full adoption) ---
setup_fixture
rm -rf "$work/templates/agent-team" && cp -R "$root/templates/agent-team" "$work/templates/agent-team"
mkdir -p "$work/.agents/skills/setup-matt-pocock-skills"
cp -R "$root/.agents/skills/setup-matt-pocock-skills/." "$work/.agents/skills/setup-matt-pocock-skills/"
git -C "$work" add -A && git -C "$work" commit -qm fixtures && git -C "$work" push -q origin main
proj="$tmp/proj"
rm -rf "$proj"
mkdir -p "$proj/.claude" "$proj/docs/agents"
git -C "$proj" init -q
git -C "$proj" remote add origin "https://github.com/example-org/proj.git"
printf '# proj\n' >"$proj/AGENTS.md"
printf 'local claude\n' >"$proj/CLAUDE.md"
printf '{}\n' >"$proj/.claude/settings.json"
printf 'local\n' >"$proj/docs/agents/issue-tracker.md"
snap_before=$(cd "$proj" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | xargs shasum | shasum)
proj_out=$(run_weekly WEEKLY_UPDATE_PROJECTS="$proj" WEEKLY_UPDATE_SYNC_PROJECTS=1 \
  WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 2>&1) || true
snap_after=$(cd "$proj" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | xargs shasum | shasum)
[ "$snap_before" = "$snap_after" ] \
  && ok 'scheduled run writes nothing into a project (AGENTS.md, CLAUDE.md, settings, docs/agents)' \
  || bad 'scheduled run changed project files' "$proj_out"
echo "$proj_out" | grep -q 'DRIFT' \
  && ok 'scheduled run reports drift for the project' \
  || bad 'no agent-team check output in scheduled run' "$proj_out"
grep -Eq 'agent-team\.sh" +(sync|project|all)' "$script" \
  && bad 'weekly-update.sh must call only agent-team.sh check' \
  || ok 'weekly-update.sh calls only agent-team.sh check'

# --- #3156: weekly-update.sh commits succeed under the installed main-checkout pre-commit guard while ordinary commits fail ---
setup_fixture
guard_home="$tmp/guard-home"
mkdir -p "$guard_home"
cat >"$tmp/guard-fleet.json" <<EOF
{"hosts":[],"repos":["$work"]}
EOF
HOME="$guard_home" DOTFILES="$root" FLEET_PULL_CONFIG="$tmp/guard-fleet.json" \
  bash "$root/script/agent-team.sh" machine >/dev/null 2>&1
[ -x "$work/.git/hooks/pre-commit" ] \
  && grep -q '# agent-team-main-checkout-pre-commit-guard' "$work/.git/hooks/pre-commit" \
  && ok '3156: pre-commit guard installed in weekly-update test repo' \
  || bad '3156: pre-commit guard missing in weekly-update test repo'
printf 'blocked\n' >>"$work/README.md"
git -C "$work" add README.md
if env -u ALLOW_MAIN_COMMIT -u ORCA_DISPATCH_ID -u WORKER_ROLE git -C "$work" commit -qm blocked >/dev/null 2>&1; then
  bad '3156: ordinary main-checkout commit must fail without ALLOW_MAIN_COMMIT=1'
else
  ok '3156: ordinary main-checkout commit fails without ALLOW_MAIN_COMMIT=1'
fi
git -C "$work" reset -q --hard HEAD
: >"$GH_LOG"
guard_ec=0
guard_out=$(run_weekly WEEKLY_UPDATE_TESTS_mattpocock='true' WEEKLY_UPDATE_TESTS_pstack='true' \
  WEEKLY_UPDATE_TESTS_toolchain='true' WEEKLY_UPDATE_NO_PUSH=1 2>&1) || guard_ec=$?
creates=$(grep -c 'pr create' "$GH_LOG" 2>/dev/null || echo 0)
[ "$guard_ec" = 0 ] && [ "$creates" = 3 ] \
  && ! grep -q 'failed (commit)' <<<"$guard_out" \
  && ok '3156: weekly-update.sh opens all 3 mingster/weekly-* PRs with main pre-commit guard installed' \
  || bad "3156: weekly-update.sh failed under main pre-commit guard (ec=$guard_ec, creates=$creates)" "$guard_out"
on_main_clean && ok '3156: weekly-update.sh leaves main checkout clean after guarded run' \
  || bad '3156: main checkout not clean after guarded weekly-update run'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
