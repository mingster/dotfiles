#!/usr/bin/env bash
# Tests for worker-startup.sh: state dir config, remote starts, worker placement, repo mapping, and forced or local hosts.
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export FLEET_WATCH_LOG_PATH
# A claude start pins Claude settings (#2818): never the live Claude config of the shell running these tests.
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
setup_shard_fixtures
setup_remote_fixtures
write_bun_stub
set -e

# --- AGENT_STATE_DIR config resolution + state dir fast-forward in host-check ---
state_repo="$tmp/agent-state"
state_bare="$tmp/agent-state.git"
make_repo "$state_repo" "$state_bare"
app_from_state="$tmp/app-from-state"
app_from_state_bare="$tmp/app-from-state.git"
make_repo "$app_from_state" "$app_from_state_bare"
cat >"$state_repo/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$app_from_state"]}
EOF
git -C "$state_repo" add fleet-pull.json
git -C "$state_repo" commit -qm state-cfg
git -C "$state_repo" push -q origin main
origin_commit "$state_bare"
origin_commit "$app_from_state_bare"
state_tip=$(git --git-dir="$state_bare" rev-parse refs/heads/main)
app_state_tip=$(git --git-dir="$app_from_state_bare" rev-parse refs/heads/main)
set +e
env -u FLEET_PULL_CONFIG PATH="$bin:$PATH" AGENT_STATE_DIR="$state_repo" bash "$script" --host-check 2>"$tmp/h-state.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "host-check with AGENT_STATE_DIR/fleet-pull.json exits 0 ($ec) $(cat "$tmp/h-state.err")"
[ "$(git -C "$state_repo" rev-parse HEAD)" = "$state_tip" ] && ok || bad "host-check fast-forwards AGENT_STATE_DIR"
[ "$(git -C "$app_from_state" rev-parse HEAD)" = "$app_state_tip" ] && ok || bad "host-check fast-forwards repo from AGENT_STATE_DIR config"

# --- Remote start (--on): pulls dotfiles, app checkout and state dir on target host, and refuses on failure ---
# Dirty remote app checkout -> remote start must refuse before worker-start
echo dirty_change >>"$rem_app/README"
: >"$tmp/orca-rem-fail.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-rem-fail.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_rem_dirty --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" 2>"$tmp/rem-dirty.err"
ec_rem_dirty=$?
set -e
[ "$ec_rem_dirty" -ne 0 ] && ok || bad "remote start with dirty target app checkout should exit non-zero"
grep -q 'orchestration worker-start' "$tmp/orca-rem-fail.log" && bad "remote start should not worker-start when target host check fails" || ok

# Clean remote checkouts -> remote start pulls dotfiles, state dir, and app checkout on target host and starts worker
git -C "$rem_app" checkout -q -- README
: >"$tmp/orca-rem-ok.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-rem-ok.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_rem_ok --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" 2>"$tmp/rem-ok.err"
ec_rem_ok=$?
set -e
[ "$ec_rem_ok" = 0 ] && ok || bad "remote start with clean target checkouts exits 0 ($ec_rem_ok) $(cat "$tmp/rem-ok.err") $(cat "$tmp/rem-term.out" 2>/dev/null)"
[ "$(git -C "$rem_dotfiles" rev-parse HEAD)" = "$rem_dotfiles_tip" ] && ok || bad "remote dotfiles fast-forwarded"
[ "$(git -C "$rem_state" rev-parse HEAD)" = "$rem_state_tip" ] && ok || bad "remote state dir fast-forwarded"
[ "$(git -C "$rem_app" rev-parse HEAD)" = "$rem_app_tip" ] && ok || bad "remote app checkout fast-forwarded"
grep -q 'orchestration worker-start' "$tmp/orca-rem-ok.log" && ok || bad "remote start dispatches after target host check"
# 2136: a start with --on naming another host gates on that host; the gate stub records the arguments
grep -Fq -- 'usage-gate check --provider claude --model claude-sonnet-5-5-medium --host rem-env' "$gate_invoked" && ok \
  || bad "remote start passes --host rem-env to usage-gate check ($(tail -3 "$gate_invoked"))"

# --- Stall restart mode (--task + --retry-of + --worktree) ---
: >"$tmp/orca-retry.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-retry.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_retry --task task_123 --retry-of disp_old --worktree "wt::/p" \
  --agent claude --from term_coord 2>"$tmp/retry.err"
ec_retry=$?
set -e
[ "$ec_retry" = 0 ] && ok || bad "stall restart via worker-startup exits 0 ($ec_retry) $(cat "$tmp/retry.err")"
grep -q 'orchestration worker-start.*--task task_123.*--retry-of disp_old' "$tmp/orca-retry.log" && ok || bad "stall restart forwards --task and --retry-of to worker-start"

# --- worker placement (fake load source + worker-placement.py) ---
cat >"$tmp/load-overflow.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-overflow cores=8 load=2.0 2.0 2.0\n'
printf 'host-skip cores=8 load=1.0 unreachable\n'
EOS
chmod +x "$tmp/load-overflow.sh"
cat >"$tmp/load-all-over.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-overflow cores=8 load=9.0 9.0 9.0\n'
EOS
chmod +x "$tmp/load-all-over.sh"
# Primary busier than overflow: the local host ranks on share then load per core (#2086), so overflow wins on load, not on order.
cat >"$tmp/load-primary-busy.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=3.0 3.0 3.0\n'
printf 'host-overflow cores=8 load=1.0 1.0 1.0\n'
printf 'host-skip cores=8 load=1.0 1.0 unreachable\n'
EOS
chmod +x "$tmp/load-primary-busy.sh"
set +e
out_overflow=$(FLEET_LOAD_SCRIPT="$tmp/load-overflow.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement1.err")
ec_overflow=$?
set -e
[ "$ec_overflow" = 0 ] && ok || bad "placement picks overflow when primary over limit ($ec_overflow)"
grep -q 'host=host-overflow load_1m=2.0' <<<"$out_overflow" && ok || bad "overflow placement line ($out_overflow)"

set +e
out_refuse=$(FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement2.err")
ec_refuse=$?
set -e
[ "$ec_refuse" -ne 0 ] && ok || bad "placement refuses when every host is over ($ec_refuse)"
grep -Fq 'host-overflow=load(9.0/8.0) host-primary=load(15.0/12.0)' <<<"$out_refuse" && ok || bad "refuse names each host's load reason (#2671) ($out_refuse)"

set +e
out_skip=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-busy.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement3.err")
ec_skip=$?
set -e
[ "$ec_skip" = 0 ] && ok || bad "placement skips unreadable host ($ec_skip)"
grep -q 'host=host-overflow' <<<"$out_skip" && ok || bad "skipped unreadable host, busier primary loses to overflow ($out_skip)"

set +e
out_pickonly=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-busy.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  bash "$script" --pick-host-only --spec "$spec_file" 2>"$tmp/pickonly.err")
ec_pickonly=$?
set -e
[ "$ec_pickonly" = 0 ] && ok || bad "--pick-host-only exits 0 ($ec_pickonly)"
grep -q 'worker-placement: host=host-overflow' <<<"$out_pickonly" && ok || bad "pick-host-only output ($out_pickonly)"

# Explicit --on: remote start still uses the given environment (placement not applied)
: >"$tmp/orca-explicit-on.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-explicit-on.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_explicit_on --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" 2>"$tmp/explicit-on.err"
ec_explicit=$?
set -e
[ "$ec_explicit" = 0 ] && ok || bad "explicit --on run exits 0 despite all-over load sensor ($ec_explicit)"
grep -q 'worker-placement:' "$tmp/explicit-on.err" && bad "explicit --on must not run placement" || ok

# Local host: 0.75 load per core (9 on 12) is over — overflow wins under ceiling
cat >"$tmp/load-local-percore.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=12 load=9.0 9.0 9.0\n'
printf 'host-overflow cores=8 load=2.0 2.0 2.0\n'
EOS
chmod +x "$tmp/load-local-percore.sh"
set +e
out_percore=$(FLEET_LOAD_SCRIPT="$tmp/load-local-percore.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement-percore.err")
ec_percore=$?
set -e
[ "$ec_percore" = 0 ] && ok || bad "local 0.75 per core picks overflow ($ec_percore)"
grep -q 'host=host-overflow load_1m=2.0' <<<"$out_percore" && ok || bad "per-core overflow line ($out_percore)"

# Browser routing: prose "secrets" stays code; explicit Host role: browser uses browser host
secrets_spec="$tmp/secrets-spec.txt"
printf 'Never record secrets in the brief.\nDo code work.\n' >"$secrets_spec"
set +e
out_secrets=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-busy.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$secrets_spec" 2>"$tmp/placement-secrets.err")
ec_secrets=$?
set -e
[ "$ec_secrets" = 0 ] && ok || bad "secrets prose stays code ($ec_secrets)"
grep -q 'host=host-overflow' <<<"$out_secrets" && ok || bad "code host for secrets prose ($out_secrets)"
browser_spec="$tmp/browser-spec.txt"
printf 'Host role: browser\n\nOpen staging and check UI.\n' >"$browser_spec"
cat >"$tmp/load-browser.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-browser cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-browser.sh"
set +e
out_browser=$(FLEET_LOAD_SCRIPT="$tmp/load-browser.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$browser_spec" 2>"$tmp/placement-browser.err")
ec_browser=$?
set -e
[ "$ec_browser" = 0 ] && ok || bad "browser role line picks browser host ($ec_browser)"
grep -q 'host=host-browser' <<<"$out_browser" && ok || bad "browser host placement ($out_browser)"

# Remote repo map: translated id on worktree create for auto-picked remote host
set +e
out_map_json=$(FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" --repo "id:local-app-id" --json 2>"$tmp/repo-map-pick.err")
ec_map_json=$?
set -e
[ "$ec_map_json" = 0 ] && ok || bad "repo map pick exits 0 ($ec_map_json)"
grep -q '"repo":"id:remote-app-id"' <<<"$out_map_json" && ok || bad "pick JSON includes mapped repo ($out_map_json)"
: >"$tmp/orca-repo-map.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-repo-map.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_repo_map --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_map --repo "id:local-app-id" 2>"$tmp/repo-map.err"
ec_repo_map=$?
set -e
[ "$ec_repo_map" = 0 ] && ok || bad "remote repo map run exits 0 ($ec_repo_map) $(cat "$tmp/repo-map.err")"
grep -q 'worktree create' "$tmp/orca-repo-map.log" && ok || bad "repo map worktree create logged"
grep -q 'id:remote-app-id' "$tmp/orca-repo-map.log" && ok || bad "worktree create uses mapped remote repo id ($(cat "$tmp/orca-repo-map.log"))"

# Explicit --on (#1230): a local repo id maps through worker_placement.repos; a remote id passes as given.
for on_case in local-app-id remote-app-id; do
  : >"$tmp/orca-on-$on_case.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-on-$on_case.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
    bash --noprofile --norc "$script" --run "run_on_$on_case" --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on host-remote --name "n_on_$on_case" --repo "id:$on_case" 2>"$tmp/on-$on_case.err"
  ec_on=$?
  set -e
  [ "$ec_on" = 0 ] && ok || bad "--on host-remote --repo id:$on_case exits 0 ($ec_on) $(cat "$tmp/on-$on_case.err")"
  grep 'worktree create' "$tmp/orca-on-$on_case.log" | grep -q -- '--repo id:remote-app-id' && ok \
    || bad "--on with id:$on_case creates the worktree from id:remote-app-id ($(grep 'worktree create' "$tmp/orca-on-$on_case.log"))"
done

# Remote worker titles: terminal rename and set-pane-title must carry --environment <host> (the local orca cannot see a remote handle).
for t in rename set-pane-title; do
  grep "terminal $t" "$tmp/orca-on-remote-app-id.log" | grep -q -- '--environment host-remote' && ok \
    || bad "remote worker: terminal $t must pass --environment host-remote ($(grep "terminal $t" "$tmp/orca-on-remote-app-id.log"))"
done

# #1653: the remote start closes the extra terminal on that host, keeps the worker and other worktrees.
grep -q -- "terminal close --terminal term_rem_extra --environment host-remote" "$tmp/orca-on-remote-app-id.log" && ok \
  || bad "remote extra terminal should be closed with --environment host-remote ($(grep 'terminal close' "$tmp/orca-on-remote-app-id.log"))"
grep "terminal close" "$tmp/orca-on-remote-app-id.log" | grep -q -e term_rem_worker -e term_rem_other && bad "remote close must keep the worker and other worktrees" || ok

# Brief lint with --on (#1233): lint_dir comes from the local --repo, so checks-local is required only for repos that have it.
sed 's#Run bash script/checks-local.sh\.#Run npm test.#' "$spec_file" >"$tmp/spec-no-checks.txt"
mkdir -p "$tmp/lint-nochecks" "$tmp/lint-haschecks/script"
: >"$tmp/lint-haschecks/script/checks-local.sh"
for lint_case in nochecks:0 haschecks:1; do
  lc_name=${lint_case%%:*}
  lc_want=${lint_case##*:}
  : >"$tmp/orca-lint-on-$lc_name.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-lint-on-$lc_name.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
    bash --noprofile --norc "$script" --run "run_lint_on_$lc_name" --spec "$tmp/spec-no-checks.txt" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on host-remote --name "n_lint_$lc_name" --repo "id:repo_fx_lint-$lc_name" 2>"$tmp/lint-on-$lc_name.err"
  lc_ec=$?
  set -e
  if [ "$lc_want" = 0 ]; then
    [ "$lc_ec" = 0 ] && ok || bad "--on remote with a repo lacking checks-local passes lint ($lc_ec) $(cat "$tmp/lint-on-$lc_name.err")"
  else
    [ "$lc_ec" -ne 0 ] && grep -q 'checks-local' "$tmp/lint-on-$lc_name.err" && ok \
      || bad "--on remote with a repo having checks-local still requires it ($lc_ec) $(cat "$tmp/lint-on-$lc_name.err")"
  fi
done

# --repo path:<dir> resolves to its Orca repo id before placement, so it places like id:.
mkdir -p "$tmp/pathapp"
sed 's/"local-app-id"/"repo_fx_pathapp"/' "$tmp/fleet-placement.json" >"$tmp/fleet-placement-path.json"
for case_dir in pathapp:0 pathunknown:1; do
  cd_name=${case_dir%%:*}
  : >"$tmp/orca-path-$cd_name.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-path-$cd_name.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement-path.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
    bash --noprofile --norc "$script" --run "run_$cd_name" --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name "n_$cd_name" --repo "path:$tmp/$cd_name" >"$tmp/path-$cd_name.out" 2>"$tmp/path-$cd_name.err"
  ec_path=$?
  set -e
  if [ "$cd_name" = pathapp ]; then
    [ "$ec_path" = 0 ] && ok || bad "path: repo run exits 0 ($ec_path) $(cat "$tmp/path-$cd_name.err")"
    grep -q 'worker-placement: host=host-remote' "$tmp/path-$cd_name.out" && ok || bad "path: repo is placed on the remote host ($(cat "$tmp/path-$cd_name.out"))"
    grep -q 'id:remote-app-id' "$tmp/orca-path-$cd_name.log" && ok || bad "path: repo uses the mapped remote repo id ($(cat "$tmp/orca-path-$cd_name.log"))"
  else
    [ "$ec_path" != 0 ] && ok || bad "unknown path: repo must be refused"
    grep -q 'refused: no Orca repo id for path:' "$tmp/path-$cd_name.err" && ok || bad "unknown path: names the refusal ($(cat "$tmp/path-$cd_name.err"))"
  fi
done

# #2348: bare local path --repo <dir> (without path:) maps to remote hosts via Orca repo id or repo_roots.
mkdir -p "$tmp/bareapp"
cat >"$tmp/fleet-placement-bare.json" <<EOF
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "repo_roots": {"mingster/bare-app": "$tmp/bareapp"},
  "worker_placement": {
    "order": ["host-primary", "host-remote"],
    "repos": {"host-remote": {"mingster/bare-app": "id:remote-bare-id"}}
  }
}
EOF
: >"$tmp/orca-bareapp.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-bareapp.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement-bare.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_bareapp --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_bareapp --repo "$tmp/bareapp" >"$tmp/bareapp.out" 2>"$tmp/bareapp.err"
ec_bare=$?
set -e
[ "$ec_bare" = 0 ] && ok || bad "2348: bare local path --repo exits 0 ($ec_bare) $(cat "$tmp/bareapp.err")"
grep -q 'worker-placement: host=host-remote' "$tmp/bareapp.out" && ok || bad "2348: bare local path places on host-remote ($(cat "$tmp/bareapp.out"))"
grep -q 'id:remote-bare-id' "$tmp/orca-bareapp.log" && ok || bad "2348: bare local path uses mapped remote repo id ($(cat "$tmp/orca-bareapp.log"))"

# Cursor on a placed remote host must receive that host's repo selector, not the caller's.
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_cursor_map --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --name n_cmap --repo "id:local-app-id" 2>"$tmp/cursor-map.err"
ec_cmap=$?
set -e
[ "$ec_cmap" = 0 ] && ok || bad "cursor placed remote run exits 0 ($ec_cmap) $(cat "$tmp/cursor-map.err")"
grep -q -- '--on host-remote' "$tmp/cursor.args" && ok || bad "cursor helper receives the placed host ($(cat "$tmp/cursor.args" 2>/dev/null))"
grep -q -- '--repo id:remote-app-id' "$tmp/cursor.args" && ok || bad "cursor helper receives the placed repo ($(cat "$tmp/cursor.args" 2>/dev/null))"
grep -q 'id:local-app-id' "$tmp/cursor.args" && bad "cursor helper must not keep the local repo id ($(cat "$tmp/cursor.args"))" || ok

# Missing fleet config: skip placement and start locally; malformed config still refuses
no_cfg_path="$tmp/no-fleet-placement.json"
set +e
out_no_cfg=$(FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash "$script" --pick-host-only --spec "$spec_file" 2>"$tmp/placement-nocfg.err")
ec_no_cfg=$?
set -e
[ "$ec_no_cfg" = 0 ] && ok || bad "--pick-host-only without fleet config exits 0 ($ec_no_cfg)"
grep -q 'worker-placement: skipped (no fleet config)' "$tmp/placement-nocfg.err" && ok || bad "missing config skip line ($(cat "$tmp/placement-nocfg.err"))"
printf '{not-json' >"$tmp/fleet-broken.json"
set +e
out_broken=$(FLEET_WATCH_CONFIG="$tmp/fleet-broken.json" bash "$script" --pick-host-only --spec "$spec_file" 2>"$tmp/placement-broken.err")
ec_broken=$?
set -e
[ "$ec_broken" -ne 0 ] && ok || bad "malformed fleet config refuses ($ec_broken)"
: >"$tmp/orca-nocfg.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-nocfg.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_nocfg --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_nc --repo "path:$clean" 2>"$tmp/run-nocfg.err"
ec_run_nocfg=$?
set -e
[ "$ec_run_nocfg" = 0 ] && ok || bad "--run without fleet config starts locally ($ec_run_nocfg)"
grep -q 'worker-placement: skipped (no fleet config)' "$tmp/run-nocfg.err" && ok || bad "run skip placement stderr ($(cat "$tmp/run-nocfg.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-nocfg.log" && ok || bad "local worker-start without fleet config"

# Follow-up 1: --worktree-path stays local, placement is not applied
: >"$tmp/orca-wtpath.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-wtpath.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_wtpath --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --worktree-path "$clean" --repo "id:local-app-id" 2>"$tmp/wtpath.err"
ec_wtpath=$?
set -e
[ "$ec_wtpath" = 0 ] && ok || bad "--worktree-path run exits 0 ($ec_wtpath) $(cat "$tmp/wtpath.err")"
grep -q 'worker-placement:' "$tmp/wtpath.err" && bad "--worktree-path must not run placement" || ok

# #759 case: --worktree-path with no --repo also skips placement
: >"$tmp/orca-wtpath-norepo.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-wtpath-norepo.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_wtpath2 --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --worktree-path "$clean" 2>"$tmp/wtpath-norepo.err"
ec_wtpath2=$?
set -e
[ "$ec_wtpath2" = 0 ] && ok || bad "--worktree-path without --repo exits 0 ($ec_wtpath2) $(cat "$tmp/wtpath-norepo.err")"
grep -q 'worker-placement:' "$tmp/wtpath-norepo.err" && bad "--worktree-path without --repo must not run placement" || ok

# T6 (#2217) on the start path: a worker's worktree links at start, and relinks when its lockfile moved to a new key.
# A Setup: none brief links nothing.
t6wt="$tmp/wt-t6"
git init -q -b main "$t6wt"
mkdir -p "$t6wt/web"; echo '{}' >"$t6wt/web/package.json"; echo lock-a >"$t6wt/web/bun.lock"
git -C "$t6wt" add -A; git -C "$t6wt" commit -qm t6
t6_run() { # <run id> <spec>
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-t6.log" BUN_LOG="$tmp/bun-t6.log" \
    HOME="$tmp/home-t6" NODE_MODULES_STORE="$tmp/store-t6" FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$no_cfg_path" \
    bash --noprofile --norc "$script" --run "$1" --spec "$2" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --worktree-path "$t6wt" 2>>"$tmp/t6.err"
}
mkdir -p "$tmp/home-t6"
grep -v '^Setup:' "$spec_file" >"$tmp/spec-t6-none.txt"; echo 'Setup: none' >>"$tmp/spec-t6-none.txt"
set +e
unset -f python3 2>/dev/null || true
t6_run run_t6_none "$tmp/spec-t6-none.txt"
[ ! -e "$t6wt/web/node_modules" ] && ok || bad "a Setup: none start links nothing"
t6_run run_t6a "$spec_file"; ec_t6a=$?
t6_first=$(cat "$t6wt/web/node_modules/.node-modules-store-key")
echo lock-b >"$t6wt/web/bun.lock"
t6_run run_t6b "$spec_file"; ec_t6b=$?
set -e
[ "$ec_t6a" = 0 ] && [ "$ec_t6b" = 0 ] && ok || bad "T6 starts exit 0 ($ec_t6a $ec_t6b) $(tail -5 "$tmp/t6.err")"
[ -n "$t6_first" ] && [ -d "$tmp/store-t6/$t6_first/node_modules" ] && ok || bad "T6 the start clones the worktree from the store ($t6_first)"
t6_second=$(cat "$t6wt/web/node_modules/.node-modules-store-key")
[ -n "$t6_second" ] && [ "$t6_second" != "$t6_first" ] && [ -d "$tmp/store-t6/$t6_first" ] && ok || bad "T6 a lockfile change relinks at the next start ($t6_first -> $t6_second)"

# Load sensor failure and timeout: refusal line, exit 4, not a generic failure
cat >"$tmp/load-fail.sh" <<'EOS'
#!/usr/bin/env bash
exit 7
EOS
cat >"$tmp/load-hang.sh" <<'EOS'
#!/usr/bin/env bash
sleep 30
EOS
chmod +x "$tmp/load-fail.sh" "$tmp/load-hang.sh"
for sensor_case in fail hang; do
  set +e
  WORKER_PLACEMENT_TIMEOUT=1 FLEET_LOAD_SCRIPT="$tmp/load-$sensor_case.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
    bash "$script" --pick-host-only --spec "$spec_file" >"$tmp/sensor-$sensor_case.out" 2>"$tmp/sensor-$sensor_case.err"
  ec_sensor=$?
  set -e
  [ "$ec_sensor" = 4 ] && ok || bad "load sensor $sensor_case exits 4 ($ec_sensor)"
  grep -q '^worker-placement: refused (load sensor' "$tmp/sensor-$sensor_case.err" && ok || bad "load sensor $sensor_case refusal line ($(cat "$tmp/sensor-$sensor_case.err"))"
done

# Follow-up 2: cursor agent passes the usage gate before the helper is exec'd
: >"$PYTHON3_RUN_ORDER_LOG"
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_gate --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path /abs/wt 2>"$tmp/cursor-gate.err"
set -e
grep -q 'stub-gate-ran' "$PYTHON3_RUN_ORDER_LOG" && ok || bad "cursor run must pass the usage gate before exec"
cat >"$tmp/deny-python3" <<EOS
#!/usr/bin/env bash
case "\$1" in *.py) [ "\${2:-}" = check ] && exit 1 ;; esac
exec "$PYTHON" "\$@"
EOS
chmod +x "$tmp/deny-python3"
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$tmp/deny-python3" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_gate2 --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path /abs/wt 2>"$tmp/cursor-deny.err"
ec_cdeny=$?
set -e
[ "$ec_cdeny" = 3 ] && ok || bad "cursor run refused by the usage gate exits 3 ($ec_cdeny)"
[ -e "$tmp/cursor.args" ] && bad "cursor helper must not run when the gate refuses" || ok

# Follow-up 3: every host skipped for a missing repo mapping says so
cat >"$tmp/fleet-nomap.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "worker_placement": {"order": ["host-remote"], "repos": {}}
}
EOF
set +e
out_nomap=$(FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" FLEET_WATCH_CONFIG="$tmp/fleet-nomap.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" --repo "id:local-app-id" 2>/dev/null)
ec_nomap=$?
set -e
[ "$ec_nomap" -ne 0 ] && ok || bad "unmapped repo on every host refuses ($ec_nomap)"
grep -q 'no host has a repo mapping' <<<"$out_nomap" && ok || bad "unmapped refusal names the repo mapping ($out_nomap)"
grep -q 'no readable load' <<<"$out_nomap" && bad "unmapped refusal must not say no readable load" || ok

# Every remote host skipped for no mapping, while the local host has no readable load.
cat >"$tmp/fleet-remote-unmapped.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4, "host-remote-2": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12, "host-remote-2": 12},
  "worker_placement": {"order": ["host-primary", "host-remote", "host-remote-2"], "repos": {}}
}
EOF
cat >"$tmp/load-primary-missing.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
printf 'host-remote-2 cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-primary-missing.sh"
set +e
out_remote_nomap=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-missing.sh" FLEET_WATCH_CONFIG="$tmp/fleet-remote-unmapped.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" --repo "id:local-app-id" 2>/dev/null)
ec_remote_nomap=$?
set -e
[ "$ec_remote_nomap" -ne 0 ] && ok || bad "every remote unmapped refuses ($ec_remote_nomap)"
grep -q 'no host has a repo mapping' <<<"$out_remote_nomap" && ok || bad "every remote unmapped names the repo mapping ($out_remote_nomap)"
grep -q 'no readable load' <<<"$out_remote_nomap" && bad "every remote unmapped must not say no readable load" || ok

# The shell refusal line, the one --run prints, says the same thing.
set +e
out_shell_nomap=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-missing.sh" FLEET_WATCH_CONFIG="$tmp/fleet-remote-unmapped.json" \
  bash "$script" --pick-host-only --spec "$spec_file" --repo "id:local-app-id" 2>"$tmp/nomap-shell.err")
ec_shell_nomap=$?
set -e
[ "$ec_shell_nomap" = 4 ] && ok || bad "shell unmapped refusal exits 4 ($ec_shell_nomap) $(cat "$tmp/nomap-shell.err")"
grep -q 'no host has a repo mapping' "$tmp/nomap-shell.err" && ok || bad "shell refusal names the repo mapping ($(cat "$tmp/nomap-shell.err"))"
grep -q 'no readable load' "$tmp/nomap-shell.err" && bad "shell refusal must not say no readable load" || ok

# 1019: --on this host starts locally. --on another host still passes --environment.
write_thishost_stub
: >"$tmp/orca-own-host.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-own-host.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_own_host --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on thishost --force-host chrome-dev --name n_own --repo "path:$clean" 2>"$tmp/own-host.err"
ec_own=$?
set -e
[ "$ec_own" = 0 ] && ok || bad "own-host --on exits 0 ($ec_own) $(cat "$tmp/own-host.err")"
grep -q 'worktree create' "$tmp/orca-own-host.log" && ok || bad "own-host start creates a worktree ($(cat "$tmp/orca-own-host.log"))"
grep -q 'orchestration worker-start' "$tmp/orca-own-host.log" && ok || bad "own-host start reaches worker-start"
grep -q -- '--environment' "$tmp/orca-own-host.log" && bad "own-host start must not pass --environment ($(cat "$tmp/orca-own-host.log"))" || ok
grep -q 'worker-placement:' "$tmp/own-host.err" && bad "own-host --on must not run placement" || ok
# 2474: a bare Orca repo id (no id: prefix) on the local host is an id, not a folder path.
bare_uuid=c4009797-3242-469c-8e8f-b59a8c39c777
: >"$tmp/orca-bare-id.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-bare-id.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_bare_id --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on thishost --force-host chrome-dev --name n_bare --repo "$bare_uuid" 2>"$tmp/bare-id.err"
ec_bare=$?
set -e
[ "$ec_bare" = 0 ] && ok || bad "bare repo id start exits 0 ($ec_bare) $(cat "$tmp/bare-id.err")"
grep 'worktree create' "$tmp/orca-bare-id.log" | grep -q -- "--repo id:$bare_uuid" && ok \
  || bad "bare repo id becomes id:<uuid>, not path: ($(grep 'worktree create' "$tmp/orca-bare-id.log"))"
# 2474: a short hex id that is not a folder is refused before placement and starts nothing.
short_hex=c4009797
: >"$tmp/orca-short-id.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-short-id.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_short_id --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_short --repo "$short_hex" 2>"$tmp/short-id.err"
ec_short=$?
set -e
[ "$ec_short" = 2 ] && ok || bad "short repo id exits 2 ($ec_short) $(cat "$tmp/short-id.err")"
grep -qx "worker-startup: --repo $short_hex looks like a short repo id; pass the full id (orca repo list) or a folder path" "$tmp/short-id.err" \
  && ok || bad "short repo id message ($(cat "$tmp/short-id.err"))"
[ ! -s "$tmp/orca-short-id.log" ] && ok || bad "short repo id must not start ($(cat "$tmp/orca-short-id.log"))"
grep -q 'worker-placement:' "$tmp/short-id.err" && bad "short repo id must not place ($(cat "$tmp/short-id.err"))" || ok
# 2474: a folder whose name is a short hex id still starts as path: (the folder check wins).
mkdir -p "$tmp/hexcwd/$short_hex"
: >"$tmp/orca-short-dir.log"
set +e
unset -f python3 2>/dev/null || true
(
  cd "$tmp/hexcwd"
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-short-dir.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
    bash --noprofile --norc "$script" --run run_short_dir --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on thishost --force-host chrome-dev --name n_shortdir --repo "$short_hex" 2>"$tmp/short-dir.err"
)
ec_shortdir=$?
set -e
[ "$ec_shortdir" = 0 ] && ok || bad "short hex folder starts ($ec_shortdir) $(cat "$tmp/short-dir.err")"
short_dir_create=$(grep 'worktree create' "$tmp/orca-short-dir.log" || true)
grep -q -- '--repo path:' <<<"$short_dir_create" && grep -q "$short_hex" <<<"$short_dir_create" && ok \
  || bad "short hex folder starts as path: ($short_dir_create)"
grep -q -- "--repo id:$short_hex" <<<"$short_dir_create" && bad "short hex folder must not become an id ($short_dir_create)" || ok
: >"$tmp/orca-own-host-case.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-own-host-case.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_own_host --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on THISHOST --force-host host-file --name n_own_case --repo "path:$clean" 2>"$tmp/own-host-case.err"
ec_case=$?
set -e
[ "$ec_case" = 0 ] && ok || bad "own-host --on THISHOST exits 0 ($ec_case) $(cat "$tmp/own-host-case.err")"
grep -q -- '--environment' "$tmp/orca-own-host-case.log" && bad "own-host THISHOST must not pass --environment ($(cat "$tmp/orca-own-host-case.log"))" || ok
grep -q -- '--environment rem-env' "$tmp/orca-rem-ok.log" && ok || bad "remote --on still passes --environment ($(cat "$tmp/orca-rem-ok.log"))"
# Forced --on: load check, --force-host, coordinator host gate, live worker spread
cat >"$tmp/load-forced-hot.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=9.0 9.0 9.0\n'
EOS
chmod +x "$tmp/load-forced-hot.sh"
forced_start() { # <load script> <--on host> [extra args...] -> sets forced_ec, stderr in $tmp/forced.err
  local load=$1 on=$2; shift 2
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-forced.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="${forced_cfg:-$tmp/fleet-placement.json}" FLEET_LOAD_SCRIPT="$load" \
    bash --noprofile --norc "$script" --run run_forced --spec "$spec_file" --title "${forced_title:-#1|fullstack-dev}" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on "$on" --name n_forced --repo "path:$rem_app" "$@" 2>"$tmp/forced.err"
  forced_ec=$?
  set -e
}
: >"$tmp/orca-forced.log"
forced_start "$tmp/load-forced-hot.sh" host-overflow
[ "$forced_ec" = 4 ] && ok || bad "forced --on over the limit exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'host-primary' "$tmp/forced.err" && ok || bad "refusal names the alternative host ($(cat "$tmp/forced.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "refused forced start must not reach worker-start" || ok
forced_start "$tmp/load-forced-ok.sh" host-overflow
[ "$forced_ec" = 0 ] && ok || bad "forced --on under the limit passes ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-hot.sh" host-overflow --force-host "owner asked for this host"
[ "$forced_ec" = 0 ] && ok || bad "--force-host passes over the limit ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'force-host: owner asked for this host' "$tmp/forced.err" && ok || bad "--force-host logs the reason ($(cat "$tmp/forced.err"))"
# #2505: over twice its limit (load 20 on limit 8), --force-host alone is refused naming the least loaded host.
cat >"$tmp/load-forced-melt.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=20.0 20.0 20.0\n'
EOS
chmod +x "$tmp/load-forced-melt.sh"
: >"$tmp/orca-forced.log"
forced_start "$tmp/load-forced-melt.sh" host-overflow --force-host "owner asked for this host"
[ "$forced_ec" = 4 ] && ok || bad "--force-host over twice the limit exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'host-primary' "$tmp/forced.err" && ok || bad "2x refusal names the least loaded host ($(cat "$tmp/forced.err"))"
grep -q -- '--owner-named-host' "$tmp/forced.err" && ok || bad "2x refusal hints --owner-named-host ($(cat "$tmp/forced.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "2x refused start must not reach worker-start" || ok
forced_start "$tmp/load-forced-melt.sh" host-overflow --force-host "owner asked" --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 0 ] && ok || bad "--owner-named-host lifts the 2x refusal ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'owner-named-host: owner named this host in chat' "$tmp/forced.err" && ok || bad "--owner-named-host logs the reason ($(cat "$tmp/forced.err"))"
# Review FAIL: --owner-named-host is not a general force reason. Alone it lifts neither a plain over limit refusal
# nor the over twice one (that still needs --force-host for the load refusal under it).
forced_start "$tmp/load-forced-hot.sh" host-overflow --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 4 ] && ok || bad "--owner-named-host alone does not lift a plain over limit refusal ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 4 ] && ok || bad "--owner-named-host without --force-host stays refused ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host ""
[ "$forced_ec" = 2 ] && ok || bad "--owner-named-host with an empty reason exits 2 ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host
[ "$forced_ec" = 2 ] && ok || bad "--owner-named-host with no value exits 2 ($forced_ec) $(cat "$tmp/forced.err")"

# #1756: a release-manager or qa-sdet --on a host outside browser_hosts exits 4 naming browser_hosts; --force-host overrides.
jq '. + {browser_hosts: ["host-primary"]}' "$tmp/fleet-placement.json" >"$tmp/fleet-placement-browser.json"
for bh_title in '#1|release-manager' '#1|qa-sdet'; do
  : >"$tmp/orca-forced.log"
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow
  [ "$forced_ec" = 4 ] && ok || bad "$bh_title --on a non-browser host exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
  grep -q 'browser_hosts' "$tmp/forced.err" && ok || bad "$bh_title refusal names browser_hosts ($(cat "$tmp/forced.err"))"
  grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "$bh_title refused start must not reach worker-start" || ok
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow --force-host "browser installed by hand"
  [ "$forced_ec" = 0 ] && ok || bad "$bh_title --force-host overrides browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"
  # Review FAIL: --owner-named-host lifts only the over twice mark, never a browser_hosts refusal.
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow --owner-named-host "owner named it"
  [ "$forced_ec" = 4 ] && ok || bad "$bh_title --owner-named-host alone does not lift browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"
  # No browser_hosts key: unchanged.
  forced_title=$bh_title forced_start "$tmp/load-forced-ok.sh" host-overflow
  [ "$forced_ec" = 0 ] && ok || bad "$bh_title with no browser_hosts key is unchanged ($forced_ec) $(cat "$tmp/forced.err")"
done
# A role with no browser gate is not held to browser_hosts.
forced_title='#1|fullstack-dev' forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow
[ "$forced_ec" = 0 ] && ok || bad "fullstack-dev is not held to browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"

# #2229: the coordinator host takes work by workload (5 small or 1 heavy job), not by a fixed refusal. No reason is needed.
forced_start "$tmp/load-forced-ok.sh" thishost
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with room takes a start without a reason ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with any reason and room passes ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-ok.sh" thishost --force-host line-desktop
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with an allowed reason passes ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'refused forced host=thishost (the coordinator host)' "$tmp/forced.err" && bad "the old fixed coordinator refusal is gone ($(cat "$tmp/forced.err"))" || ok
# Over budget on the coordinator host exits 4: five recent small starts, then a heavy-free 6th small job.
now_s=$(date +%s)
printf '{"starts":[%s]}\n' "$(for i in 1 2 3 4 5; do printf '{"host":"thishost","at":%s},' "$now_s"; done | sed 's/,$//')" >"$tmp/recent-2229.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost
[ "$forced_ec" = 4 ] && grep -q '5 small jobs' "$tmp/forced.err" && ok || bad "6th small job on the coordinator host exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 0 ] && ok || bad "--force-host lifts the 5 small job limit ($forced_ec) $(cat "$tmp/forced.err")"
# --force-host never lifts the heavy rule: a heavy claim on the host holds even with a reason.
printf '{"starts":[{"host":"thishost","at":%s,"heavy":true}]}\n' "$now_s" >"$tmp/recent-2229.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 4 ] && grep -q 'does not lift the heavy rule' "$tmp/forced.err" && ok || bad "--force-host does not lift the heavy rule ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'worker-startup: live workers' "$tmp/forced.err" && ok || bad "start prints the live worker spread ($(cat "$tmp/forced.err"))"

# No --on: still goes through placement
: >"$tmp/orca-noon.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-noon.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
  bash --noprofile --norc "$script" --run run_noon --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_noon --repo "path:$clean" >"$tmp/noon.out" 2>"$tmp/noon.err"
set -e
grep -q 'worker-placement: host=' "$tmp/noon.err" "$tmp/noon.out" && ok || bad "no --on goes through placement ($(cat "$tmp/noon.err"))"

# --force-host REASON picks the mapped host without --on
: >"$tmp/orca-reason.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-reason.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
  bash --noprofile --norc "$script" --run run_reason --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --force-host chrome-dev --name n_reason --repo "path:$rem_app" 2>"$tmp/reason.err"
ec_reason=$?
set -e
[ "$ec_reason" = 0 ] && ok || bad "--force-host chrome-dev without --on exits 0 ($ec_reason) $(cat "$tmp/reason.err")"
grep -q 'reason chrome-dev -> host=host-overflow' "$tmp/reason.err" && ok || bad "reason names the mapped host ($(cat "$tmp/reason.err"))"
grep -q 'worker-placement: host=' "$tmp/reason.err" && bad "reason start must not run placement" || ok

# #2699: --local-only, and --force-host host-file without --on, stay on this host and never consult the reason map.
local_start() { # <label> <worker-startup args...>; sets lo_ec; logs in $tmp/orca-local.log and $tmp/local.err
  shift
  : >"$tmp/orca-local.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-local.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2699.json" \
    bash --noprofile --norc "$script" --run run_local --spec "$spec_file" --title "#1|fullstack-dev" --agent claude \
    --model claude-sonnet-5-5-medium --from term_coord --name n_local --repo "path:$clean" "$@" 2>"$tmp/local.err"
  lo_ec=$?
  set -e
}
for lo_case in "--local-only" "--force-host host-file" "--local-only --force-host chrome-dev" "--local-only --on thishost"; do
  # shellcheck disable=SC2086
  local_start "$lo_case" $lo_case
  [ "$lo_ec" = 0 ] && ok || bad "2699 $lo_case exits 0 ($lo_ec) $(cat "$tmp/local.err")"
  grep -q 'orchestration worker-start' "$tmp/orca-local.log" && ok || bad "2699 $lo_case reaches worker-start"
  grep -q -- '--environment' "$tmp/orca-local.log" && bad "2699 $lo_case must stay local ($(cat "$tmp/orca-local.log"))" || ok
  grep -Eq 'worker-placement: (host=|reason )' "$tmp/local.err" && bad "2699 $lo_case must not place ($(cat "$tmp/local.err"))" || ok
done
local_start "conflict" --local-only --on host-overflow
[ "$lo_ec" = 2 ] && ok || bad "2699 --local-only --on <remote> exits 2 ($lo_ec) $(cat "$tmp/local.err")"
grep -q -- '--local-only conflicts with --on host-overflow' "$tmp/local.err" && ok || bad "2699 conflict message ($(cat "$tmp/local.err"))"
[ ! -s "$tmp/orca-local.log" ] && ok || bad "2699 conflict must not reach orca ($(cat "$tmp/orca-local.log"))"

echo "worker-startup-placement: $pass passed, $fail failed"
[ "$fail" = 0 ]
