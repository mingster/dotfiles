#!/usr/bin/env bash
# Fail-first tests for /no-prose rules R10, R11, R12 and deferred startup fixes (PR branch ancestry, web postinstall) in worker-startup.sh (#3181).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
# Keep briefs in the canonical ~/agent-state/briefs/ path for happy-path cases.
briefs_dir="$HOME/agent-state/briefs"
mkdir -p "$briefs_dir"
good_spec="$briefs_dir/good-brief.md"
cp "$spec_file" "$good_spec"

# Helper to invoke worker-startup.sh with isolated stubs and capture exit code + stdout/stderr.
np_run() { # <label> <orca_bin> <extra_path> <args...>
  local label=$1 orca_bin=$2 extra_path=$3
  shift 3
  local full_path="$run_path"
  local rest_cli="${GH_REST_CLI:-}"
  [ -z "$extra_path" ] || full_path="$extra_path:$full_path"
  [ -z "$extra_path" ] || [ ! -x "$extra_path/gh-rest" ] || rest_cli="$extra_path/gh-rest"
  : >"$tmp/np-orca.log"
  set +e
  env -u BASH_ENV -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CLAUDE_SESSION_ID -u ANTIGRAVITY_AGENT \
    -u COORDINATOR_FAMILY -u COORDINATOR_AGENT -u COORDINATOR_MODEL \
    PATH="$full_path" ${rest_cli:+GH_REST_CLI="$rest_cli"} ORCA_CLI_COMMAND="$orca_bin" ORCA_STUB_LOG="$tmp/np-orca.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$launch_state" WORKER_STARTUP_AGY_WAIT=0 \
    ${NP_ENV_COORDINATOR_FAMILY:+COORDINATOR_FAMILY="$NP_ENV_COORDINATOR_FAMILY"} \
    ${NP_ENV_CLAUDECODE:+CLAUDECODE="$NP_ENV_CLAUDECODE"} \
    ${NP_ENV_MIN_FREE_MB:+WORKER_STARTUP_MIN_FREE_MB="$NP_ENV_MIN_FREE_MB"} \
    ${NP_ENV_FLEET_WATCH:+FLEET_WATCH="$NP_ENV_FLEET_WATCH"} \
    ${NP_ENV_PRESETS:+USAGE_GATE_PRESETS="$NP_ENV_PRESETS"} \
    ${NP_ENV_GIT_ONLY_TRIES:+WORKER_STARTUP_GIT_ONLY_TRIES="$NP_ENV_GIT_ONLY_TRIES"} \
    ${NP_ENV_DISK_MODE:+NP_DISK_MODE="$NP_ENV_DISK_MODE"} \
    ${NP_ENV_LOAD_SCRIPT:+FLEET_LOAD_SCRIPT="$NP_ENV_LOAD_SCRIPT"} \
    ${NP_ENV_WATCH_CONFIG:+FLEET_WATCH_CONFIG="$NP_ENV_WATCH_CONFIG"} \
    bash --noprofile --norc "$script" "$@" >"$tmp/np.out" 2>"$tmp/np.err"
  np_ec=$?
  set -e
  np_label=$label
}

expect_refused() { # <pattern>
  local pat=$1
  if [ "$np_ec" -ne 0 ] && grep -Eq -- "$pat" "$tmp/np.err" && ! grep -q 'orchestration worker-start' "$tmp/np-orca.log"; then
    ok
  else
    bad "$np_label: expected refusal matching '$pat' (ec=$np_ec, err=$(cat "$tmp/np.err"), orca=$(cat "$tmp/np-orca.log"))"
  fi
}

expect_started() {
  if [ "$np_ec" = 0 ] && grep -q 'orchestration worker-start' "$tmp/np-orca.log"; then
    ok
  else
    bad "$np_label: expected start exit 0 (ec=$np_ec, err=$(cat "$tmp/np.err"), orca=$(cat "$tmp/np-orca.log"))"
  fi
}

# ==============================================================================
# R10: refuse retired sales-marketing role (--role and --title forms)
# ==============================================================================
np_run "R10: --role sales-marketing refused" "$orca_stub" "" \
  --run run_r10 --spec "$good_spec" --role sales-marketing --title "#10|sales-marketing" \
  --agent claude --model opus --from term_coord --name n_r10 --repo "path:$clean"
expect_refused 'bot:sales-agent.*orca orchestration send --to bot:sales-agent --type handoff|orca orchestration send --to bot:sales-agent --type handoff'

np_run "R10: --role sales-marketing without --title refused with handoff hint" "$orca_stub" "" \
  --run run_r10b --spec "$good_spec" --role sales-marketing \
  --agent claude --model opus --from term_coord --name n_r10b --repo "path:$clean"
expect_refused 'orca orchestration send --to bot:sales-agent --type handoff'

np_run "R10: --title #10|sales-marketing refused" "$orca_stub" "" \
  --run run_r10c --spec "$good_spec" --title "#10|sales-marketing" \
  --agent claude --model opus --from term_coord --name n_r10c --repo "path:$clean"
expect_refused 'bot:sales-agent'

# ==============================================================================
# R11: enforce cross-family model selection for architect-pm
# ==============================================================================
NP_ENV_COORDINATOR_FAMILY=claude np_run "R11: architect-pm same family (claude/claude) refused" "$orca_stub" "" \
  --run run_r11a --spec "$good_spec" --role architect-pm --title "#0|architect-pm" \
  --agent claude --model opus --from term_coord --name n_r11a --repo "path:$clean"
expect_refused 'same family.*claude.*--avoid-family claude|architect-pm.*same family'

NP_ENV_COORDINATOR_FAMILY=claude np_run "R11: architect-pm antigravity claude-opus-5-5-high still claude family refused" "$orca_stub" "" \
  --run run_r11b --spec "$good_spec" --title "#0|architect-pm" \
  --agent antigravity --model claude-opus-5-5-high --from term_coord --name n_r11b --repo "path:$clean"
expect_refused 'same family.*claude'

NP_ENV_COORDINATOR_FAMILY=gemini np_run "R11: architect-pm same family (gemini/gemini) refused" "$orca_stub" "" \
  --run run_r11c --spec "$good_spec" --title "#0|architect-pm" \
  --agent antigravity --model gemini-4-neon-high --from term_coord --name n_r11c --repo "path:$clean"
expect_refused 'same family.*gemini'

NP_ENV_CLAUDECODE=1 np_run "R11: CLAUDECODE=1 detects claude coordinator family and refuses claude architect-pm" "$orca_stub" "" \
  --run run_r11d --spec "$good_spec" --title "#0|architect-pm" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r11d --repo "path:$clean"
expect_refused 'same family.*claude'

NP_ENV_COORDINATOR_FAMILY=gemini np_run "R11: architect-pm cross-family (claude vs gemini coordinator) succeeds" "$orca_stub" "" \
  --run run_r11e --spec "$good_spec" --role architect-pm --title "#0|architect-pm" \
  --agent claude --model claude-opus-5-5 --from term_coord --name n_r11e --repo "path:$clean"
expect_started

NP_ENV_COORDINATOR_FAMILY=claude np_run "R11: architect-pm cross-family (gemini vs claude coordinator) succeeds" "$orca_stub" "" \
  --run run_r11f --spec "$good_spec" --title "#0|architect-pm" \
  --agent antigravity --model gemini-4-neon-high --from term_coord --name n_r11f --repo "path:$clean"
expect_started

# Fix round 1 (Defect 1): fleet-watch starts skip R11; hand starts never guess coordinator family from presets.
r11_presets="$tmp/r11-presets.json"
cat >"$r11_presets" <<'EOF'
{
  "roles": {
    "elon": {
      "chain": [
        { "provider": "antigravity", "model": "gemini-4-neon-high" }
      ]
    }
  }
}
EOF
fw_spec="$tmp/fleet-watch-spec-3181.md"
cp "$good_spec" "$fw_spec"

NP_ENV_FLEET_WATCH=1 NP_ENV_PRESETS="$r11_presets" np_run "R11: FLEET_WATCH=1 skips check with gemini elon preset and no markers" "$orca_stub" "" \
  --run run_r11_fw1 --spec "$fw_spec" --role architect-pm --title "#0|architect-pm" \
  --agent antigravity --model gemini-4-neon-high --from term_coord --name n_r11_fw1 --repo "path:$clean"
expect_started

NP_ENV_FLEET_WATCH=1 NP_ENV_COORDINATOR_FAMILY=gemini NP_ENV_PRESETS="$r11_presets" np_run "R11: FLEET_WATCH=1 with COORDINATOR_FAMILY=gemini exits 0 and logs skip" "$orca_stub" "" \
  --run run_r11_fw2 --spec "$fw_spec" --role architect-pm --title "#0|architect-pm" \
  --agent antigravity --model gemini-4-neon-high --from term_coord --name n_r11_fw2 --repo "path:$clean"
if [ "$np_ec" = 0 ] && grep -q 'orchestration worker-start' "$tmp/np-orca.log" \
  && grep -Eq 'antigravity/gemini-4-neon-high.*skip|skip.*antigravity/gemini-4-neon-high' "$tmp/np.err"; then
  ok
else
  bad "$np_label: expected exit 0 and skip line naming antigravity/gemini-4-neon-high (ec=$np_ec, err=$(cat "$tmp/np.err"), orca=$(cat "$tmp/np-orca.log"))"
fi

NP_ENV_PRESETS="$r11_presets" np_run "R11: hand start with no markers and no COORDINATOR_* does not guess from presets" "$orca_stub" "" \
  --run run_r11_no_guess --spec "$good_spec" --role architect-pm --title "#0|architect-pm" \
  --agent antigravity --model gemini-4-neon-high --from term_coord --name n_r11_ng --repo "path:$clean"
expect_started

NP_ENV_COORDINATOR_FAMILY=gemini NP_ENV_PRESETS="$r11_presets" np_run "R11: guard: hand start with COORDINATOR_FAMILY=gemini still refuses gemini" "$orca_stub" "" \
  --run run_r11_guard --spec "$good_spec" --role architect-pm --title "#0|architect-pm" \
  --agent antigravity --model gemini-4-neon-high --from term_coord --name n_r11_g --repo "path:$clean"
expect_refused 'same family.*gemini'

# ==============================================================================
# R12(1) & R12(2): --pr live verifier conflict & Review: PASS gate
# ==============================================================================
pr_co="$tmp/pr-np-co"
pr_bare="$tmp/pr-np.git"
make_repo "$pr_co" "$pr_bare"
git -C "$pr_co" checkout -q -b mingster/feat-3181
echo "feature" >>"$pr_co/README"
git -C "$pr_co" commit -qam "feat commit"
git -C "$pr_co" push -q origin mingster/feat-3181
pr_head_sha=$(git -C "$pr_co" rev-parse HEAD)
git -C "$pr_co" checkout -q main
git -C "$pr_co" remote set-url origin git@github.com:acme/demo.git
git -C "$pr_co" config url."$pr_bare".insteadOf git@github.com:acme/demo.git
ln -sfn "$(command -v git)" "$bin/git"

gh_pr="$tmp/gh-np-pr"
mkdir -p "$gh_pr"
cat >"$gh_pr/gh-rest" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  get-pull)
    printf '{"state":"open","merged":false,"merged_at":null,"head":{"ref":"mingster/feat-3181","sha":"%s","repo":{"full_name":"acme/demo"}},"base":{"repo":{"full_name":"acme/demo"}}}\n' "${NP_PR_HEAD:?}" ;;
  list-comments)
    printf '%s\n' "${NP_PR_COMMENTS_JSON:-[]}" | jq -c 'if type == "object" then (.comments // []) else . end' ;;
  get-issue)
    printf '{"labels":[],"title":""}\n' ;;
  *)
    printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$gh_pr/gh-rest"

orca_pr="$tmp/orca-np-pr"
cat >"$orca_pr" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" worktree list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    exit 0 ;;
  *" orchestration worker-list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    if [ -n "\${NP_WORKERS_JSON:-}" ]; then printf '%s\n' "\$NP_WORKERS_JSON"; else printf '%s\n' '{"ok":true,"result":{"workers":[]}}'; fi
    exit 0 ;;
  *" orchestration task-list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    if [ -n "\${NP_TASKS_JSON:-}" ]; then printf '%s\n' "\$NP_TASKS_JSON"; else printf '%s\n' '{"ok":true,"result":{"tasks":[]}}'; fi
    exit 0 ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$orca_pr"

export NP_PR_HEAD="$pr_head_sha"

# R12(1): live qa-sdet verifier holds PR #420 -> builder --pr 420 refused pointing to release-worker.sh
NP_WORKERS_JSON='{"ok":true,"result":{"workers":[{"dispatchId":"ctx_qa420","taskId":"task_qa420","state":"running","liveness":"live","terminalState":"active","workspace":"repo::/abs/verify-420"}]}}'
NP_TASKS_JSON='{"ok":true,"result":{"tasks":[{"id":"task_qa420","title":"#420|qa-sdet","spec":"Refs acme/demo#420\nType: verify"}]}}'
export NP_WORKERS_JSON NP_TASKS_JSON
np_run "R12(1): builder --pr refused when live qa-sdet holds PR" "$orca_pr" "$gh_pr" \
  --run run_r12_1a --spec "$good_spec" --title "#420|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_1a --repo "path:$pr_co" --pr 420
expect_refused 'ctx_qa420.*release-worker\.sh|release-worker\.sh.*ctx_qa420'
unset NP_WORKERS_JSON NP_TASKS_JSON

# R12(1) happy path: no live qa-sdet verifier -> builder --pr 420 succeeds
np_run "R12(1): builder --pr succeeds when no live verifier holds PR" "$orca_pr" "$gh_pr" \
  --run run_r12_1b --spec "$good_spec" --title "#420|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_1b --repo "path:$pr_co" --pr 420
expect_started

# R12(2): manual verifier (--role qa-sdet --pr 420) refused when no Review: PASS at current head
NP_PR_COMMENTS_JSON=$(printf '{"headRefOid":"%s","comments":[]}' "$pr_head_sha")
export NP_PR_COMMENTS_JSON
np_run "R12(2): manual qa-sdet --pr refused with no Review: PASS" "$orca_pr" "$gh_pr" \
  --run run_r12_2a --spec "$good_spec" --role qa-sdet --title "#420|qa-sdet" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_2a --repo "path:$pr_co" --pr 420
expect_refused 'Review: PASS'

# R12(2): stale Review: PASS at an older head is also refused
NP_PR_COMMENTS_JSON=$(printf '{"headRefOid":"%s","comments":[{"body":"Review: PASS head=0000000000000000000000000000000000000000 model=opus"}]}' "$pr_head_sha")
export NP_PR_COMMENTS_JSON
np_run "R12(2): manual qa-sdet --pr refused with stale head Review: PASS" "$orca_pr" "$gh_pr" \
  --run run_r12_2b --spec "$good_spec" --title "#420|qa-sdet" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_2b --repo "path:$pr_co" --pr 420
expect_refused 'Review: PASS'

# R12(2): Review: PASS followed by Review: FAIL at same head is refused
NP_PR_COMMENTS_JSON=$(printf '{"headRefOid":"%s","comments":[{"body":"Review: PASS head=%s model=opus"},{"body":"Review: FAIL head=%s model=opus"}]}' "$pr_head_sha" "$pr_head_sha" "$pr_head_sha")
export NP_PR_COMMENTS_JSON
np_run "R12(2): manual qa-sdet --pr refused when newest Review at head is FAIL" "$orca_pr" "$gh_pr" \
  --run run_r12_2c --spec "$good_spec" --title "#420|qa-sdet" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_2c --repo "path:$pr_co" --pr 420
expect_refused 'Review: PASS'

# R12(2): explicit override --allow-unreviewed allows walk/repro without Review: PASS
NP_PR_COMMENTS_JSON=$(printf '{"headRefOid":"%s","comments":[]}' "$pr_head_sha")
export NP_PR_COMMENTS_JSON
np_run "R12(2): manual qa-sdet --pr with --allow-unreviewed succeeds" "$orca_pr" "$gh_pr" \
  --run run_r12_2d --spec "$good_spec" --role qa-sdet --title "#420|qa-sdet" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_2d --repo "path:$pr_co" --pr 420 \
  --allow-unreviewed "repro walk on draft PR"
expect_started

# R12(2) happy path: Review: PASS at exact PR head succeeds without override
NP_PR_COMMENTS_JSON=$(printf '{"headRefOid":"%s","comments":[{"body":"Review: PASS head=%s model=opus"}]}' "$pr_head_sha" "$pr_head_sha")
export NP_PR_COMMENTS_JSON
np_run "R12(2): manual qa-sdet --pr succeeds with Review: PASS at current head" "$orca_pr" "$gh_pr" \
  --run run_r12_2e --spec "$good_spec" --role qa-sdet --title "#420|qa-sdet" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_2e --repo "path:$pr_co" --pr 420
expect_started

# ==============================================================================
# R12(3): refuse --spec paths under /tmp/ (require ~/agent-state/briefs/)
# ==============================================================================
bad_tmp_spec="/tmp/ws-r12-bad-spec-$$.md"
cp "$good_spec" "$bad_tmp_spec"
trap 'rm -f "$bad_tmp_spec"; rm -rf "${r16_tmp_home:-}"; chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

np_run "R12(3): --spec under /tmp/ refused" "$orca_stub" "" \
  --run run_r12_3a --spec "$bad_tmp_spec" --title "#12|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_3a --repo "path:$clean"
expect_refused 'agent-state/briefs'

# Symlink inside ~/agent-state/briefs/ pointing into /tmp/ is also refused
ln -sf "$bad_tmp_spec" "$briefs_dir/symlink-to-tmp.md"
np_run "R12(3): symlink --spec resolving into /tmp/ refused" "$orca_stub" "" \
  --run run_r12_3b --spec "$briefs_dir/symlink-to-tmp.md" --title "#12|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_3b --repo "path:$clean"
expect_refused 'agent-state/briefs'

# Happy path: --spec under ~/agent-state/briefs/ succeeds
np_run "R12(3): --spec under ~/agent-state/briefs/ succeeds" "$orca_stub" "" \
  --run run_r12_3c --spec "$good_spec" --title "#12|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_3c --repo "path:$clean"
expect_started

# ==============================================================================
# R12(4): df disk-space preflight check fails closed below threshold
# ==============================================================================
df_low_bin="$tmp/df-low-bin"
mkdir -p "$df_low_bin"
cat >"$df_low_bin/df" <<'EOS'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk1 10000000 9500000 524288 95% /"
EOS
chmod +x "$df_low_bin/df"

np_run "R12(4): low disk space (512MB < 2048MB default) refused" "$orca_stub" "$df_low_bin" \
  --run run_r12_4a --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_4a --repo "path:$clean"
expect_refused 'low disk space|free'

df_fail_bin="$tmp/df-fail-bin"
mkdir -p "$df_fail_bin"
cat >"$df_fail_bin/df" <<'EOS'
#!/bin/sh
exit 1
EOS
chmod +x "$df_fail_bin/df"

np_run "R12(4): unreadable df output fails closed" "$orca_stub" "$df_fail_bin" \
  --run run_r12_4b --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_4b --repo "path:$clean"
expect_refused 'disk-space preflight'

df_ok_bin="$tmp/df-ok-bin"
mkdir -p "$df_ok_bin"
cat >"$df_ok_bin/df" <<'EOS'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk1 100000000 10000000 52428800 10% /"
EOS
chmod +x "$df_ok_bin/df"

np_run "R12(4): healthy disk space (50GB) succeeds" "$orca_stub" "$df_ok_bin" \
  --run run_r12_4c --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_r12_4c --repo "path:$clean"
expect_started

# ==============================================================================
# Deferred fix (1): stale / diverged PR branch ancestry check
# ==============================================================================
# Advance origin/mingster/feat-3181 on a separate clone while leaving local mingster/feat-3181 behind, then diverge it.
adv_clone="$tmp/pr-adv-clone"
git clone -q "$pr_bare" "$adv_clone"
git -C "$adv_clone" checkout -q mingster/feat-3181
echo "remote advance" >>"$adv_clone/README"
git -C "$adv_clone" commit -qam "remote advance"
git -C "$adv_clone" push -q origin mingster/feat-3181
new_pr_head=$(git -C "$adv_clone" rev-parse HEAD)
export NP_PR_HEAD="$new_pr_head"

# Now local refs/heads/mingster/feat-3181 in $pr_co is strictly behind origin/mingster/feat-3181 (stale).
np_run "Ancestry: stale local PR branch behind origin refused" "$orca_pr" "$gh_pr" \
  --run run_anc_stale --spec "$good_spec" --title "#420|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_anc_stale --repo "path:$pr_co" --pr 420
expect_refused 'stale|behind origin/mingster/feat-3181'

# Diverge local refs/heads/mingster/feat-3181 so neither is an ancestor of the other.
git -C "$pr_co" checkout -q mingster/feat-3181
echo "local diverge" >>"$pr_co/README"
git -C "$pr_co" commit -qam "local diverge"
git -C "$pr_co" checkout -q main
np_run "Ancestry: diverged local PR branch refused" "$orca_pr" "$gh_pr" \
  --run run_anc_div --spec "$good_spec" --title "#420|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_anc_div --repo "path:$pr_co" --pr 420
expect_refused 'diverged.*origin/mingster/feat-3181'

# Deleting the stale local branch lets --pr 420 succeed cleanly from origin/mingster/feat-3181.
git -C "$pr_co" branch -q -D mingster/feat-3181
np_run "Ancestry: clean PR branch without stale local ref succeeds" "$orca_pr" "$gh_pr" \
  --run run_anc_ok --spec "$good_spec" --title "#420|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_anc_ok --repo "path:$pr_co" --pr 420
expect_started

# ==============================================================================
# Deferred fix (2): web/package.json postinstall runs when generated files absent
# ==============================================================================
post_repo="$tmp/post-repo"
post_bare="$tmp/post-repo.git"
make_repo "$post_repo" "$post_bare"
mkdir -p "$post_repo/web/prisma"
cat >"$post_repo/web/package.json" <<'EOF'
{
  "name": "web-app",
  "scripts": {
    "postinstall": "prisma generate"
  }
}
EOF
cat >"$post_repo/web/prisma/schema.prisma" <<'EOF'
generator client {
  provider = "prisma-client-js"
  output   = "../src/generated/prisma"
}
EOF
git -C "$post_repo" add web/package.json web/prisma/schema.prisma
git -C "$post_repo" commit -qm "add web prisma schema"
git -C "$post_repo" push -q origin main
printf '{"hosts":[],"repos":["%s"]}\n' "$post_repo" >"$tmp/fleet-post.json"

post_wt="$tmp/post-wt"
git -C "$post_repo" worktree add -q -b feat/postinstall "$post_wt" main

post_bun_bin="$tmp/post-bun-bin"
mkdir -p "$post_bun_bin"
post_log="$tmp/postinstall.log"
cat >"$post_bun_bin/bun" <<EOS
#!/usr/bin/env bash
if [ "\$1" = --version ] || [ "\$1" = -v ]; then echo 1.0.0; exit 0; fi
printf '%s %s\n' "\$(pwd)" "\$*" >>"$post_log"
if [ "\$1" = run ] && [ "\$2" = postinstall ]; then
  mkdir -p src/generated/prisma
  printf 'export const client = true;\n' >src/generated/prisma/index.ts
fi
exit 0
EOS
chmod +x "$post_bun_bin/bun"

: >"$post_log"
: >"$tmp/np-orca.log"
set +e
env -u BASH_ENV -u CLAUDECODE -u ANTIGRAVITY_AGENT \
  PATH="$post_bun_bin:$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/np-orca.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-post.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_post1 --spec "$good_spec" --title "#15|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$post_wt" >"$tmp/np.out" 2>"$tmp/np.err"
post_ec=$?
set -e
if [ "$post_ec" = 0 ] && grep -q "run postinstall" "$post_log" && [ -f "$post_wt/web/src/generated/prisma/index.ts" ]; then
  ok
else
  bad "Postinstall: should run bun run postinstall when generated client absent (ec=$post_ec, log=$(cat "$post_log"), err=$(cat "$tmp/np.err"))"
fi

# Idempotency: second run when generated client already exists skips bun run postinstall.
: >"$post_log"
set +e
env -u BASH_ENV -u CLAUDECODE -u ANTIGRAVITY_AGENT \
  PATH="$post_bun_bin:$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/np-orca.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-post.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_post2 --spec "$good_spec" --title "#16|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$post_wt" >"$tmp/np.out" 2>"$tmp/np.err"
post_ec2=$?
set -e
if [ "$post_ec2" = 0 ] && [ ! -s "$post_log" ]; then
  ok
else
  bad "Postinstall: should skip bun run postinstall when generated client already exists (ec=$post_ec2, log=$(cat "$post_log"), err=$(cat "$tmp/np.err"))"
fi

# ==============================================================================
# Fix round 1 (Defect 2): remote disk-space preflight fails closed via remote_marker_rc
# ==============================================================================
setup_remote_fixtures
cat >"$tmp/load-np-disk.sh" <<'EOS'
#!/usr/bin/env bash
printf 'rem-env cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-np-disk.sh"
printf '{"hosts":["rem-env"]}\n' >"$tmp/fleet-np-disk.json"

orca_disk_stub="$tmp/orca-np-disk"
cat >"$orca_disk_stub" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" terminal create "*)
    if [[ "\$*" == *disk_preflight_probe* ]]; then
      printf '%s\n' "\$0 \$*" >>"\$log"
      case "\${NP_DISK_MODE:-}" in
        create_fail)
          exit 1 ;;
        no_marker)
          printf '0' >"$tmp/np-disk.rc"
          : >"$tmp/np-disk.tail"
          printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk_1"}}}'
          exit 0 ;;
        low_space)
          printf '4' >"$tmp/np-disk.rc"
          printf 'DISK_PREFLIGHT_RC=4\n' >"$tmp/np-disk.tail"
          printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk_1"}}}'
          exit 0 ;;
        ok)
          printf '0' >"$tmp/np-disk.rc"
          printf 'DISK_PREFLIGHT_RC=0\n' >"$tmp/np-disk.tail"
          printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk_1"}}}'
          exit 0 ;;
      esac
    fi ;;
  *" terminal wait "*term_disk_1*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    rc=\$(cat "$tmp/np-disk.rc" 2>/dev/null || echo 0)
    printf '%s\n' "{\"ok\":true,\"result\":{\"wait\":{\"satisfied\":true,\"status\":\"exited\",\"exitCode\":\$rc}}}"
    exit 0 ;;
  *" terminal read "*term_disk_1*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    jq -Rsc '{ok:true,result:{terminal:{tail:split("\n")}}}' "$tmp/np-disk.tail"
    exit 0 ;;
  *" terminal close "*term_disk_1*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    printf '%s\n' '{"ok":true,"result":{}}'
    exit 0 ;;
esac
exec "$orca_remote_stub" "\$@"
EOS
chmod +x "$orca_disk_stub"

expect_remote_disk_refused() { # <expected_ec> <pattern>
  local want_ec=$1 pat=$2
  if [ "$np_ec" = "$want_ec" ] && grep -Eq -- "$pat" "$tmp/np.err" && ! grep -q 'orchestration worker-start' "$tmp/np-orca.log"; then
    ok
  else
    bad "$np_label: expected exit $want_ec matching '$pat' without worker-start (ec=$np_ec, err=$(cat "$tmp/np.err"), orca=$(cat "$tmp/np-orca.log"))"
  fi
}

NP_ENV_DISK_MODE=create_fail NP_ENV_GIT_ONLY_TRIES=1 NP_ENV_LOAD_SCRIPT="$tmp/load-np-disk.sh" NP_ENV_WATCH_CONFIG="$tmp/fleet-np-disk.json" \
  np_run "R12(4) remote: terminal create failure exits 4" "$orca_disk_stub" "" \
  --run run_r12_r1 --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --on rem-env --name n_r12_r1 --repo "path:$rem_app"
expect_remote_disk_refused 4 'could not read free space'

NP_ENV_DISK_MODE=no_marker NP_ENV_GIT_ONLY_TRIES=1 NP_ENV_LOAD_SCRIPT="$tmp/load-np-disk.sh" NP_ENV_WATCH_CONFIG="$tmp/fleet-np-disk.json" \
  np_run "R12(4) remote: missing DISK_PREFLIGHT_RC marker exits 4 even when wait reports 0" "$orca_disk_stub" "" \
  --run run_r12_r2 --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --on rem-env --name n_r12_r2 --repo "path:$rem_app"
expect_remote_disk_refused 4 'could not read free space'

NP_ENV_DISK_MODE=low_space NP_ENV_GIT_ONLY_TRIES=1 NP_ENV_LOAD_SCRIPT="$tmp/load-np-disk.sh" NP_ENV_WATCH_CONFIG="$tmp/fleet-np-disk.json" \
  np_run "R12(4) remote: DISK_PREFLIGHT_RC=4 exits 4" "$orca_disk_stub" "" \
  --run run_r12_r3 --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --on rem-env --name n_r12_r3 --repo "path:$rem_app"
expect_remote_disk_refused 4 'disk-space preflight failed'

NP_ENV_DISK_MODE=ok NP_ENV_GIT_ONLY_TRIES=1 NP_ENV_LOAD_SCRIPT="$tmp/load-np-disk.sh" NP_ENV_WATCH_CONFIG="$tmp/fleet-np-disk.json" \
  np_run "R12(4) remote: DISK_PREFLIGHT_RC=0 proceeds to worker-start" "$orca_disk_stub" "" \
  --run run_r12_r4 --spec "$good_spec" --title "#14|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --on rem-env --name n_r12_r4 --repo "path:$rem_app"
expect_started

# ==============================================================================
# R16(4) #3203 / main 52455210200: real worker-preamble.py kickoff lines under /tmp/ HOME pass brief-lint.sh
# ==============================================================================
r16_tmp_home=$(mktemp -d /tmp/ws-r16-home.XXXXXX)
mkdir -p "$r16_tmp_home/.agents/skills/poteto-mode" "$r16_tmp_home/.agents/skills/orca-adapter" "$r16_tmp_home/.claude/agents"
printf 'worker\n' >"$r16_tmp_home/.agents/skills/poteto-mode/worker.md"
printf 'skill\n' >"$r16_tmp_home/.agents/skills/poteto-mode/SKILL.md"
printf 'adapter\n' >"$r16_tmp_home/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
printf 'role\n' >"$r16_tmp_home/.claude/agents/release-manager.md"
r16_brief="$tmp/r16-real-preamble.md"
{
  "$PYTHON" "$root/script/worker-preamble.py" --role release-manager --home "$r16_tmp_home"
  printf '\n'
  cat "$good_spec"
} >"$r16_brief"
set +e
r16_out=$(HOME="$r16_tmp_home" bash "$root/script/brief-lint.sh" "$r16_brief" 2>"$tmp/r16.err")
r16_ec=$?
set -e
if [ "$r16_ec" = 0 ] && [ -z "$r16_out" ] \
  && grep -qF "$r16_tmp_home/.agents/skills/poteto-mode/worker.md" "$r16_brief" \
  && grep -qF "$r16_tmp_home/.claude/agents/release-manager.md" "$r16_brief"; then
  ok
else
  bad "R16(4) #3203: real worker-preamble.py kickoff under /tmp/ HOME should pass brief-lint.sh (ec=$r16_ec, out=$r16_out, err=$(cat "$tmp/r16.err"))"
fi
rm -rf "$r16_tmp_home"
r16_tmp_home=""

echo "worker-startup-no-prose: $pass passed, $fail failed"
[ "$fail" = 0 ]
