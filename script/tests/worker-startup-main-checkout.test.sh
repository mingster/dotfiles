#!/usr/bin/env bash
# Non-muggle worker-startup.sh refuses main checkouts passed via --worktree-path or --retry-of (#3156).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
no_cfg_path="$tmp/no-placement.json"

linked_wt="$tmp/linked-wt"
git -C "$clean" worktree add -q -b feat-linked "$linked_wt" main
mkdir -p "$clean/subdir"

run_ws() {
  local err_file=$1
  shift
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$no_cfg_path" \
    bash --noprofile --norc "$script" "$@" >"$tmp/out" 2>"$err_file"
  ws_ec=$?
  set -e
}

# 1. Main checkout root passed to --worktree-path for fullstack-dev is refused (exit 2).
: >"$tmp/orca.log"
run_ws "$tmp/e1.err" --run r1 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$clean"
[ "$ws_ec" = 2 ] && grep -Fq 'is a main checkout' "$tmp/e1.err" && ! grep -q 'worker-start' "$tmp/orca.log" \
  && ok || bad "main checkout root refused (ec=$ws_ec, err=$(cat "$tmp/e1.err"))"

# 2. Subdirectory of main checkout passed to --worktree-path is refused (exit 2).
: >"$tmp/orca.log"
run_ws "$tmp/e2.err" --run r2 --spec "$spec_file" --title "#1|qa-sdet" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$clean/subdir"
[ "$ws_ec" = 2 ] && grep -Fq 'is inside a main checkout' "$tmp/e2.err" && ! grep -q 'worker-start' "$tmp/orca.log" \
  && ok || bad "main checkout subdir refused (ec=$ws_ec, err=$(cat "$tmp/e2.err"))"

# 3. --retry-of with --worktree path:<main> is refused (exit 2).
: >"$tmp/orca.log"
run_ws "$tmp/e3.err" --run r3 --task t3 --retry-of d3 --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree "path:$clean"
[ "$ws_ec" = 2 ] && grep -Fq 'is a main checkout' "$tmp/e3.err" && ! grep -q 'worker-start' "$tmp/orca.log" \
  && ok || bad "retry-of main checkout refused (ec=$ws_ec, err=$(cat "$tmp/e3.err"))"

# 4. Remote --on host with --worktree-path matching a configured fleet repo main checkout is refused (exit 2).
: >"$tmp/orca.log"
run_ws "$tmp/e4.err" --run r4 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --on remote-box --worktree-path "$clean"
[ "$ws_ec" = 2 ] && grep -Fq 'is a fleet repo main checkout' "$tmp/e4.err" && ! grep -q 'worker-start' "$tmp/orca.log" \
  && ok || bad "remote main checkout refused (ec=$ws_ec, err=$(cat "$tmp/e4.err"))"

# 5. Linked worktree passed to --worktree-path is allowed (exit 0).
: >"$tmp/orca.log"
run_ws "$tmp/e5.err" --run r5 --spec "$spec_file" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --worktree-path "$linked_wt"
[ "$ws_ec" = 0 ] && grep -q 'worker-start' "$tmp/orca.log" \
  && ok || bad "linked worktree allowed (ec=$ws_ec, err=$(cat "$tmp/e5.err"))"

echo "worker-startup-main-checkout: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
