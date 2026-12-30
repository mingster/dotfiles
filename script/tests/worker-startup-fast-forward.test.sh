#!/usr/bin/env bash
# Tests for mandatory strict fast-forward of ~/dotfiles and target project repo on every worker startup (#3097).
# Uses local bare git remotes only (no network).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
setup_shard_fixtures

secondary="$tmp/secondary"
make_repo "$secondary" "$tmp/secondary.git"
target="$tmp/target"
make_repo "$target" "$tmp/target.git"
printf '{"hosts":[],"repos":["%s","%s"]}\n' "$target" "$secondary" >"$tmp/fleet-ff.json"

dotfiles_dir="$HOME/dotfiles"
dotfiles_bare="$tmp/dotfiles.git"
ff_state="$tmp/ff-state"
mkdir -p "$ff_state"

run_start() { # [extra args...]
  : >"$tmp/orca-ff.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-ff.log" \
    FLEET_PULL_CONFIG="$tmp/fleet-ff.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$ff_state" DOTFILES_DIR="$dotfiles_dir" \
    bash --noprofile --norc "$script" --run run_ff --spec "$spec_file" --title "#1|fullstack-dev" \
    --agent claude --model claude-sonnet-5-5-medium --from term_coord --name nff \
    --repo "path:$target" "$@" >"$tmp/ff.out" 2>"$tmp/ff.err"
  ff_ec=$?
  set -e
}

expect_refused() { # <label> <expected_path> <expected_reason>
  local label=$1 path=$2 reason=$3
  if [ "$ff_ec" != 0 ] \
    && grep -Fq -- "$path" "$tmp/ff.err" \
    && grep -Fq -- "$reason" "$tmp/ff.err" \
    && ! grep -q 'worktree create' "$tmp/orca-ff.log" \
    && ! grep -q 'orchestration worker-start' "$tmp/orca-ff.log"; then
    ok
  else
    bad "$label: want non-zero with '$path' and '$reason' and no worktree/start (ec=$ff_ec) err=$(cat "$tmp/ff.err") orca=$(cat "$tmp/orca-ff.log")"
  fi
}

# 1. Clean start fast-forwards both ~/dotfiles and target repo to new origin/main commits.
origin_commit "$dotfiles_bare"
origin_commit "$tmp/target.git"
run_start
dt_tip=$(git --git-dir="$dotfiles_bare" rev-parse refs/heads/main)
tg_tip=$(git --git-dir="$tmp/target.git" rev-parse refs/heads/main)
if [ "$ff_ec" = 0 ] \
  && [ "$(git -C "$dotfiles_dir" rev-parse HEAD)" = "$dt_tip" ] \
  && [ "$(git -C "$target" rev-parse HEAD)" = "$tg_tip" ] \
  && grep -q 'orchestration worker-start' "$tmp/orca-ff.log"; then
  ok
else
  bad "clean start fast-forwards dotfiles and target (ec=$ff_ec) err=$(cat "$tmp/ff.err")"
fi

# 2. Fresh fleet-pull.stamp (< 180s) MUST NOT bypass fast-forwarding dotfiles or target repo,
#    while secondary repo still honors the TTL.
[ -f "$ff_state/fleet-pull.stamp" ] && ok || bad "clean start wrote fleet-pull.stamp"
origin_commit "$dotfiles_bare"
origin_commit "$tmp/target.git"
origin_commit "$tmp/secondary.git"
dt_tip=$(git --git-dir="$dotfiles_bare" rev-parse refs/heads/main)
tg_tip=$(git --git-dir="$tmp/target.git" rev-parse refs/heads/main)
sec_before=$(git -C "$secondary" rev-parse HEAD)
run_start
if [ "$ff_ec" = 0 ] \
  && [ "$(git -C "$dotfiles_dir" rev-parse HEAD)" = "$dt_tip" ] \
  && [ "$(git -C "$target" rev-parse HEAD)" = "$tg_tip" ] \
  && [ "$(git -C "$secondary" rev-parse HEAD)" = "$sec_before" ] \
  && grep -q 'fleet-pull: skipped secondary repos' "$tmp/ff.err"; then
  ok
else
  bad "fresh stamp still fast-forwards dotfiles and target while skipping secondary (ec=$ff_ec) err=$(cat "$tmp/ff.err")"
fi

# 3. Dirty ~/dotfiles refuses start loudly with path and reason.
echo dirty >>"$dotfiles_dir/README"
run_start
expect_refused "dirty dotfiles" "$dotfiles_dir" "dirty"
git -C "$dotfiles_dir" checkout -q -- README

# 4. Off-main ~/dotfiles refuses start loudly with path and reason.
git -C "$dotfiles_dir" checkout -q -b topic
run_start
expect_refused "off-main dotfiles" "$dotfiles_dir" "not on main"
git -C "$dotfiles_dir" checkout -q main
git -C "$dotfiles_dir" branch -q -D topic

# 5. Diverged ~/dotfiles refuses start loudly with path and reason.
git -C "$dotfiles_dir" commit -q --allow-empty -m local-diverge
origin_commit "$dotfiles_bare"
run_start
expect_refused "diverged dotfiles" "$dotfiles_dir" "not fast-forward"
git -C "$dotfiles_dir" reset -q --hard origin/main

# 6. Missing ~/dotfiles refuses start loudly with path and reason.
missing_dt="$tmp/missing-dotfiles"
run_start_missing() {
  : >"$tmp/orca-ff.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-ff.log" \
    FLEET_PULL_CONFIG="$tmp/fleet-ff.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$ff_state" DOTFILES_DIR="$missing_dt" \
    bash --noprofile --norc "$script" --run run_ff --spec "$spec_file" --title "#1|fullstack-dev" \
    --agent claude --model claude-sonnet-5-5-medium --from term_coord --name nff \
    --repo "path:$target" >"$tmp/ff.out" 2>"$tmp/ff.err"
  ff_ec=$?
  set -e
}
run_start_missing
expect_refused "missing dotfiles" "$missing_dt" "missing"

# 7. Dirty target project repo refuses start loudly.
echo dirty >>"$target/README"
run_start
expect_refused "dirty target" "$target" "dirty"
git -C "$target" checkout -q -- README

# 8. Off-main target project repo refuses start loudly.
git -C "$target" checkout -q -b topic
run_start
expect_refused "off-main target" "$target" "not on main"
git -C "$target" checkout -q main
git -C "$target" branch -q -D topic

# 9. Diverged target project repo refuses start loudly.
git -C "$target" commit -q --allow-empty -m local-diverge
origin_commit "$tmp/target.git"
run_start
expect_refused "diverged target" "$target" "not fast-forward"
git -C "$target" reset -q --hard origin/main

# 10. Missing target project repo refuses start loudly.
missing_tg="$tmp/missing-target"
: >"$tmp/orca-ff.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-ff.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-ff.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$ff_state" DOTFILES_DIR="$dotfiles_dir" \
  bash --noprofile --norc "$script" --run run_ff --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name nff \
  --repo "path:$missing_tg" >"$tmp/ff.out" 2>"$tmp/ff.err"
ff_ec=$?
set -e
expect_refused "missing target" "$missing_tg" "missing"

# 11. --host-check MUST NOT write fleet-pull.stamp when a secondary repo is skipped (dirty).
rm -f "$ff_state/fleet-pull.stamp"
echo dirty >>"$secondary/README"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-ff.json" WORKER_STARTUP_STATE="$ff_state" \
  bash "$script" --host-check >"$tmp/hc.out" 2>"$tmp/hc.err"
hc_ec=$?
set -e
if [ "$hc_ec" = 0 ] && grep -q "skip $secondary (dirty)" "$tmp/hc.err" && [ ! -e "$ff_state/fleet-pull.stamp" ]; then
  ok
else
  bad "host-check with dirty secondary must skip without writing stamp (ec=$hc_ec) err=$(cat "$tmp/hc.err")"
fi
git -C "$secondary" checkout -q -- README

# 12. --pr N still fast-forwards ~/dotfiles and fetches the PR head branch before checkout.
pr_co="$tmp/pr-ff-co"
pr_bare="$tmp/pr-ff.git"
make_repo "$pr_co" "$pr_bare"
git -C "$pr_co" checkout -q -b feat/pr-ff
echo pr-change >>"$pr_co/README"
git -C "$pr_co" commit -qam pr-change
git -C "$pr_co" push -q origin feat/pr-ff
git -C "$pr_co" checkout -q main
git -C "$pr_co" update-ref -d refs/remotes/origin/feat/pr-ff
git -C "$pr_co" remote set-url origin git@github.com:acme/prff.git
git -C "$pr_co" config url."$pr_bare".insteadOf git@github.com:acme/prff.git
origin_commit "$dotfiles_bare"
dt_tip=$(git --git-dir="$dotfiles_bare" rev-parse refs/heads/main)
mkdir -p "$tmp/gh-prff"
cat >"$tmp/gh-prff/gh-rest" <<'EOS'
#!/bin/sh
case "$*" in
  *"get-pull"*"--number 42"*) printf '%s\n' '{"state":"open","merged":false,"merged_at":null,"head":{"ref":"feat/pr-ff","repo":{"full_name":"acme/prff"}},"base":{"repo":{"full_name":"acme/prff"}}}' ;;
  get-issue*) printf '{"labels":[],"title":""}\n' ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$tmp/gh-prff/gh-rest"
cat >"$tmp/orca-prff" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" worktree list "*) printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'; exit 0 ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-prff"
: >"$tmp/orca-prff.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" GH_REST_CLI="$tmp/gh-prff/gh-rest" ORCA_CLI_COMMAND="$tmp/orca-prff" ORCA_STUB_LOG="$tmp/orca-prff.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-ff.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$ff_state" DOTFILES_DIR="$dotfiles_dir" \
  bash --noprofile --norc "$script" --run run_prff --spec "$spec_file" --title "#42|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name nprff \
  --repo "path:$pr_co" --pr 42 >"$tmp/prff.out" 2>"$tmp/prff.err"
prff_ec=$?
set -e
if [ "$prff_ec" = 0 ] \
  && [ "$(git -C "$dotfiles_dir" rev-parse HEAD)" = "$dt_tip" ] \
  && git -C "$pr_co" rev-parse --verify -q refs/remotes/origin/feat/pr-ff >/dev/null \
  && grep -q -- '--branch feat/pr-ff' "$tmp/orca-prff.log"; then
  ok
else
  bad "--pr fast-forwards dotfiles and fetches PR branch (ec=$prff_ec) err=$(cat "$tmp/prff.err") orca=$(cat "$tmp/orca-prff.log")"
fi

# 13. DOTFILES_FRESH_STRICT=1 in lib/dotfiles-fresh.sh returns non-zero instead of swallowing failures.
echo dirty >>"$dotfiles_dir/README"
set +e
out=$(DOTFILES_FRESH_STRICT=1 DOTFILES_DIR="$dotfiles_dir" DOTFILES_FRESH_DONE="" bash -c ". '$here/../lib/dotfiles-fresh.sh'" 2>&1)
df_ec=$?
set -e
if [ "$df_ec" != 0 ] && grep -Fq -- "$dotfiles_dir" <<<"$out" && grep -Fq 'dirty' <<<"$out"; then
  ok
else
  bad "DOTFILES_FRESH_STRICT=1 should fail non-zero naming path and dirty (ec=$df_ec out=$out)"
fi
git -C "$dotfiles_dir" checkout -q -- README

# 14. Unresolvable --repo owner/name refuses start inside run_mode (not swallowed by command substitution).
: >"$tmp/orca-ff.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-ff.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-ff.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$ff_state" DOTFILES_DIR="$dotfiles_dir" \
  bash --noprofile --norc "$script" --run run_ff --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name nff \
  --repo "acme/no-such-repo" >"$tmp/ff.out" 2>"$tmp/ff.err"
ff_ec=$?
set -e
expect_refused "unresolvable owner/name target" "acme/no-such-repo" "missing repo for --repo acme/no-such-repo"

echo "worker-startup-fast-forward: $pass passed, $fail failed"
[ "$fail" = 0 ]
