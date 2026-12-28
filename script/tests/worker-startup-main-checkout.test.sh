#!/usr/bin/env bash
# Tests for worker-startup.sh main-checkout worktree refusal (#3156).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export FLEET_WATCH_LOG_PATH
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
setup_shard_fixtures
setup_remote_fixtures

mkdir -p "$clean/sub"
linked_wt="$tmp/clean-linked-wt"
git -C "$clean" worktree add -q -b feat/linked-wt "$linked_wt" main
orca_log="$tmp/orca-mc.log"
no_cfg_path="$tmp/no-fleet-watch.json"

# 1. Non-muggle --worktree-path pointing to a main checkout is refused (exit 2)
: >"$orca_log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$orca_log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_mc1 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$clean" >"$tmp/mc1.out" 2>"$tmp/mc1.err"
ec=$?
set -e
[ "$ec" = 2 ] && grep -q 'main checkout' "$tmp/mc1.err" && ! grep -q 'worker-start' "$orca_log" && ok \
  || bad "1: main checkout --worktree-path should exit 2 (got $ec): $(cat "$tmp/mc1.err")"

# 2. Non-muggle --worktree-path pointing to a subdirectory of a main checkout is refused (exit 2)
: >"$orca_log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$orca_log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_mc2 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$clean/sub" >"$tmp/mc2.out" 2>"$tmp/mc2.err"
ec=$?
set -e
[ "$ec" = 2 ] && grep -q 'main checkout' "$tmp/mc2.err" && ! grep -q 'worker-start' "$orca_log" && ok \
  || bad "2: main checkout subdir --worktree-path should exit 2 (got $ec): $(cat "$tmp/mc2.err")"

# 3. --retry-of with --worktree path:<main> is refused (exit 2)
: >"$orca_log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$orca_log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_mc3 --task task_1 --retry-of disp_1 \
  --worktree "path:$clean" --agent claude --from term_coord >"$tmp/mc3.out" 2>"$tmp/mc3.err"
ec=$?
set -e
[ "$ec" = 2 ] && grep -q 'main checkout' "$tmp/mc3.err" && ! grep -q 'worker-start' "$orca_log" && ok \
  || bad "3: retry-of main checkout should exit 2 (got $ec): $(cat "$tmp/mc3.err")"

# 4. Remote --on start matching a configured fleet main checkout path is refused (exit 2)
cat >"$tmp/fleet-remote-mc.json" <<'EOF'
{"hosts":["remote-box"],"repos":["/remote/main-app"]}
EOF
: >"$orca_log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$orca_log" \
  FLEET_PULL_CONFIG="$tmp/fleet-remote-mc.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_mc4 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --on remote-box --worktree-path "/remote/main-app" >"$tmp/mc4.out" 2>"$tmp/mc4.err"
ec=$?
set -e
[ "$ec" = 2 ] && grep -q 'main checkout' "$tmp/mc4.err" && ! grep -q 'worker-start' "$orca_log" && ok \
  || bad "4: remote configured main checkout should exit 2 (got $ec): $(cat "$tmp/mc4.err")"

# 5. Linked worktree path is allowed (exit 0)
: >"$orca_log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$orca_log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_mc5 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$linked_wt" >"$tmp/mc5.out" 2>"$tmp/mc5.err"
ec=$?
set -e
[ "$ec" = 0 ] && grep -q 'worker-start' "$orca_log" && ok \
  || bad "5: linked worktree --worktree-path should exit 0 (got $ec): $(cat "$tmp/mc5.err")"

echo "worker-startup-main-checkout: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
