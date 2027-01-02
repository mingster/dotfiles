#!/usr/bin/env bash
# Map changed dotfiles script paths to co-located tests and run them on hosted runners.
# Usage: select-changed-script-tests.sh [--list-only] <changed-path>...
# SELECT_SCRIPT_TESTS_EXTRA is a space separated list of test paths or globs to run as well. They are not changed paths.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
ROOT="${SELECT_SCRIPT_TESTS_ROOT:-$(cd "$here/.." && pwd)}"
SKIP_FILE="${SELECT_SCRIPT_TESTS_SKIP:-$ROOT/script/script-test-skip.list}"
list_only=false
files=()
while [ $# -gt 0 ]; do
  case "$1" in
    --list-only) list_only=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--list-only] <changed-path>..." >&2
      exit 0
      ;;
    *) files+=("$1"); shift ;;
  esac
done

selected=()
MAPPING_ACTIVE=0
PATH_MAP_HITS=0
add_test() {
  local candidate=$1 existing
  [ -f "$ROOT/$candidate" ] || return 0
  if [ "$MAPPING_ACTIVE" -eq 1 ]; then
    PATH_MAP_HITS=$((PATH_MAP_HITS + 1))
  fi
  for existing in "${selected[@]+"${selected[@]}"}"; do
    [ "$existing" = "$candidate" ] && return 0
  done
  selected+=("$candidate")
}

add_if_exists() {
  local candidate=$1
  if [ -f "$ROOT/$candidate" ]; then
    add_test "$candidate"
  fi
}

add_glob_under_root() {
  local pattern=$1 f rel
  shopt -s nullglob
  # shellcheck disable=SC2086
  for f in $ROOT/$pattern; do
    [ -f "$f" ] || continue
    rel=${f#"$ROOT/"}
    add_test "$rel"
  done
  shopt -u nullglob
}

map_script_sh_base() {
  local base=$1 py
  py=${base//-/_}
  add_if_exists "script/tests/${base}.test.sh"
  add_glob_under_root "script/tests/${base}-*.test.sh"
  add_if_exists "script/${base}.test.sh"
  add_glob_under_root "script/${base}-*.test.sh"
  add_if_exists "script/tests/${base}.test.py"
  add_if_exists "script/tests/test_${py}.py"
  add_glob_under_root "script/tests/test_${py}_*.py"
}

map_script_py_base() {
  local base=$1 py
  py=${base//-/_}
  add_if_exists "script/tests/${base}.test.sh"
  add_glob_under_root "script/tests/${base}-*.test.sh"
  add_if_exists "script/tests/${base}.test.py"
  add_glob_under_root "script/tests/${base}-*.test.py"
  add_if_exists "script/tests/test_${py}.py"
  add_glob_under_root "script/tests/test_${py}_*.py"
}

# A hook or .claude/bin script under templates/agent-team/ has its own tests beside the generic cases (#1635).
map_agent_team_unit() {
  local path=$1 name hyphen under
  case "$path" in
    templates/agent-team/.claude/hooks/*.py|templates/agent-team/.claude/bin/*) ;;
    *) return 0 ;;
  esac
  name=$(basename "$path")
  name=${name%.*}
  hyphen=${name//_/-}
  under=${name//-/_}
  add_if_exists "script/tests/${hyphen}.test.sh"
  add_glob_under_root "script/tests/${hyphen}-*.test.sh"
  case "$path" in
    templates/agent-team/.claude/hooks/*.py)
      add_if_exists "templates/agent-team/.claude/hooks/tests/test_${under}.py"
      ;;
    templates/agent-team/.claude/bin/*)
      add_if_exists "templates/agent-team/.claude/bin/${name}.test.py"
      ;;
  esac
}

add_full_suite() {
  add_glob_under_root "script/*.test.sh"
  add_glob_under_root "script/tests/*.test.sh"
  add_glob_under_root "script/tests/*.test.py"
  add_glob_under_root "script/tests/test_*.py"
  add_if_exists ".agents/skills/orca-team/worker-state.test.sh"
  add_glob_under_root "templates/agent-team/.claude/bin/*.test.py"
}

map_tests_referencing() {
  local needle=$1 f rel
  [ -n "$needle" ] || return 0
  shopt -s nullglob
  for f in "$ROOT"/script/tests/*.test.sh "$ROOT"/script/tests/*.test.py "$ROOT"/script/*.test.sh; do
    [ -f "$f" ] || continue
    grep -qF "$needle" "$f" || continue
    rel=${f#"$ROOT/"}
    add_test "$rel"
  done
  shopt -u nullglob
}

# A shared test lib that names a script/lib helper or another test lib (sources or copies it) stands for
# every test that sources that lib (#2373).
map_through_test_libs() {
  local needle=$1 f
  for f in "$ROOT"/script/tests/lib/*.sh; do
    [ -f "$f" ] && [ "${f##*/}" != "$needle" ] || continue
    grep -qF "lib/$needle" "$f" || continue
    map_tests_referencing "lib/${f##*/}"
  done
}

map_test_lib_file() {
  local path=$1 rel base
  rel=${path#script/tests/lib/}
  base=$(basename "$rel")
  map_tests_referencing "lib/$rel"
  map_tests_referencing "tests/lib/$base"
  map_through_test_libs "$base"
}

map_script_example() {
  local path=$1 name
  name=$(basename "$path")
  map_tests_referencing "$name"
  case "$path" in
    *automations*)
      add_if_exists "script/tests/install-fleet-automations.test.sh"
      ;;
  esac
}

fallback_eligible() {
  local path=$1
  case "$path" in
    script/README*|script/*.md|script/script-test-skip.list) return 1 ;;
    script/tests/lib/*|script/*example|script/*.example.json) return 1 ;;
    script/*) return 0 ;;
    .agents/head-checks.conf) return 0 ;;
    templates/agent-team/*) return 0 ;;
    *) return 1 ;;
  esac
}

map_file() {
  local path=$1 base py
  MAPPING_ACTIVE=1
  PATH_MAP_HITS=0
  # Runs beside the path cases below, so a template doc or settings change is checked whatever else it touches.
  case "$path" in
    templates/agent-team/docs/*)
      add_if_exists "script/tests/check-agent-guide.test.sh"
      add_if_exists "script/tests/template-doc-claims.test.sh"
      ;;
    templates/agent-team/*|.agents/claude/settings.json)
      add_if_exists "script/tests/template-doc-claims.test.sh"
      ;;
    .github/workflows/checks.yml|script/shellcheck-dotfiles.sh|script/select-changed-script-tests.sh)
      add_if_exists "script/tests/check-ci-perf-guards.test.sh"
      add_if_exists "script/tests/checks-sharding.test.sh"
      ;;
  esac
  # pm-skill-wiring.test.sh checks rules and size limits in these files (#3492, #3603). Its own case, so they keep their tests below.
  case "$path" in
    templates/agent-team/.claude/agents/architect-pm.md|templates/agent-team/.claude/agents/elon.md|templates/agent-team/.claude/agents/support-csm.md|templates/agent-team/.claude/agents/sales-marketing.md|templates/agent-team/.claude/agents/muggle.md)
      add_if_exists "script/tests/pm-skill-wiring.test.sh"
      ;;
    templates/agent-team/docs/agents/architect-pm-work.md|templates/agent-team/docs/agents/elon-dispatch.md|templates/agent-team/docs/agents/triage-worker-brief.md|templates/agent-team/docs/agents/fail-to-pm-brief.md)
      add_if_exists "script/tests/pm-skill-wiring.test.sh"
      ;;
    docs/agents/support-bot-core.md)
      add_if_exists "script/tests/pm-skill-wiring.test.sh"
      add_if_exists "script/tests/role-word-budget.test.sh"
      ;;
  esac
  # owner-decisions-rules.test.sh checks the owner decisions rule in both role files (#3558).
  case "$path" in
    templates/agent-team/.claude/agents/architect-pm.md|templates/agent-team/.claude/agents/elon.md)
      add_if_exists "script/tests/owner-decisions-rules.test.sh"
      ;;
  esac
  case "$path" in
    script/script-test-skip.list)
      ;;
    script/.pstack-template-upstream)
      add_if_exists "script/tests/sync-pstack-template-skills.test.sh"
      add_if_exists "script/tests/skill-name-clash.test.sh"
      add_if_exists "script/tests/check-skill-collisions.test.sh"
      add_if_exists "script/tests/check-skill-refs.test.sh"
      add_if_exists "script/tests/weekly-skill-impact.test.sh"
      ;;
    script/review-prompt.txt)
      add_glob_under_root "script/tests/pr-review*.test.sh"
      ;;
    .agents/head-checks.conf)
      add_glob_under_root "script/tests/head-checks*.test.sh"
      add_glob_under_root "script/tests/check-pipeline-regression*.test.sh"
      ;;
    script/tests/*.test.sh|script/tests/*.test.py|script/tests/test_*.py|script/*.test.sh)
      if [ -f "$ROOT/$path" ]; then
        add_test "$path"
      else
        # A deleted or renamed test file no longer exists on disk and should not trigger a full-suite fallback.
        PATH_MAP_HITS=$((PATH_MAP_HITS + 1))
      fi
      ;;
    script/prepend-recent-change.ts)
      add_if_exists "script/tests/prepend-recent-change.test.sh"
      ;;
    script/team-audit-metrics.ts|script/tests/team-audit-metrics.test.ts)
      add_if_exists "script/tests/team-audit.test.sh"
      ;;
    script/agent-team.sh)
      map_script_sh_base "agent-team"
      add_if_exists "script/tests/release-guard-rules.test.sh"
      ;;
    bin/*.test.sh)
      add_test "$path"
      ;;
    bin/*)
      base=${path#bin/}
      add_test "bin/${base%.sh}.test.sh"
      ;;
    ide/cursor/hooks/*.test.sh)
      add_test "$path"
      ;;
    ide/cursor/hooks/*.sh)
      add_test "${path%.sh}.test.sh"
      ;;
    script/automation-precheck-*.sh)
      add_if_exists "script/tests/install-fleet-automations.test.sh"
      add_if_exists "script/tests/automation-precheck-args.test.sh"
      ;;
    script/lib/*.sh)
      map_tests_referencing "lib/$(basename "$path")"
      map_tests_referencing "$(basename "$path")"
      map_through_test_libs "$(basename "$path")"
      ;;
    script/lib/*.py)
      base=$(basename "$path")
      base=${base%.py}
      map_script_py_base "$base"
      map_tests_referencing "lib/$(basename "$path")"
      map_tests_referencing "$(basename "$path")"
      map_through_test_libs "$(basename "$path")"
      ;;
    script/agent-hooks/*.sh)
      add_if_exists "script/tests/non-claude-commit-guard.test.sh"
      add_if_exists "script/tests/protected-paths.test.sh"
      add_if_exists "script/tests/worker-startup.test.sh"
      ;;
    script/pr-body-gate.py)
      add_if_exists "script/tests/test_fleet_watch_routing.py"
      add_if_exists "script/tests/ship.test.sh"
      ;;
    script/worker-preamble.py)
      add_if_exists "script/tests/test_fleet_watch_routing.py"
      add_if_exists "script/tests/test_fleet_watch_scan.py"
      add_if_exists "script/tests/worker-startup.test.sh"
      ;;
    script/setup-agent-skills.sh)
      add_if_exists "script/tests/setup-user-level-team.test.sh"
      ;;
    script/release-worker.sh)
      add_if_exists "script/tests/test_fleet_watch_release.py"
      ;;
    script/start-remote-worker.sh)
      map_script_sh_base "start-remote-worker"
      add_if_exists "script/tests/test_remote_worker.py"
      ;;
    script/sim-stall-list.sh)
      add_if_exists "script/tests/test_fleet_watch_stall.py"
      PATH_MAP_HITS=$((PATH_MAP_HITS + 1))
      ;;
    script/tests/lib/*)
      map_test_lib_file "$path"
      ;;
    script/agy-signin-host.sh|script/tests/fixtures/agy/*)
      add_if_exists "script/tests/agy-signin.test.sh"
      ;;
    script/check-intent-roots.sh|script/check-ux-scar.sh|script/check-muggle-report.py|script/check-store-release-walk.sh|script/check-approval-preflight.sh)
      add_if_exists "script/tests/no-prose-gates-r19-r24.test.sh"
      ;;
    script/*.sh)
      base=${path#script/}
      base=${base%.sh}
      map_script_sh_base "$base"
      ;;
    script/fleet-watch-*.py)
      base=${path#script/}
      base=${base%.py}
      map_script_py_base "$base"
      map_script_py_base "fleet-watch"
      ;;
    script/*.py)
      base=${path#script/}
      base=${base%.py}
      map_script_py_base "$base"
      ;;
    script/fleet-watch.config*|script/fleet-watch*.json)
      map_script_py_base "fleet-watch"
      ;;
    script/usage-gate*.json)
      map_script_py_base "usage-gate"
      map_script_py_base "fleet-watch"
      ;;
    script/tests/fixtures/orca-worker-list.json)
      add_if_exists "script/tests/test_usage_gate.py"
      ;;
    script/tests/fixtures/agy-signin-*.json)
      map_script_py_base "fleet-watch"
      ;;
    script/tests/fixtures/fleet-watch/*)
      map_script_py_base "fleet-watch"
      ;;
    script/*example|script/*.example.json)
      map_script_example "$path"
      ;;
    mac/bin/emptyTrash.sh)
      add_if_exists "script/tests/empty-trash.test.sh"
      ;;
    mac/stowall)
      add_if_exists "script/stowall.test.sh"
      ;;
    .agents/claude/statusline.sh)
      add_if_exists "script/tests/statusline.test.sh"
      ;;
    .agents/skills/orca-team/worker-start-check.sh|.agents/skills/orca-team/worker-start-check.test.sh)
      add_if_exists ".agents/skills/orca-team/worker-start-check.test.sh"
      ;;
    .agents/skills/orca-team/*)
      add_if_exists ".agents/skills/orca-team/worker-state.test.sh"
      ;;
    templates/agent-team/.claude/model-routing.md)
      add_if_exists "script/tests/test_usage_gate.py"
      add_glob_under_root "script/tests/agent-team-cases-*.test.sh"
      add_if_exists "script/tests/release-guard-rules.test.sh"
      add_if_exists "script/tests/role-word-budget.test.sh"
      ;;
    templates/agent-team/.claude/bin/state-of-play.sh)
      add_if_exists "script/tests/state-of-play.test.sh"
      ;;
    templates/agent-team/.claude/bin/*.test.py)
      if [ -f "$ROOT/$path" ]; then
        add_test "$path"
      else
        PATH_MAP_HITS=$((PATH_MAP_HITS + 1))
      fi
      ;;
    templates/agent-team/.claude/hooks/tests/test_*.py)
      add_test "$path"
      ;;
    templates/agent-team/bin/pre-pr-check.sh|templates/agent-team/bin/pre-pr-check.test.sh)
      add_if_exists "templates/agent-team/bin/pre-pr-check.test.sh"
      ;;
    templates/agent-team/*)
      map_agent_team_unit "$path"
      add_glob_under_root "script/tests/agent-team-cases-*.test.sh"
      add_if_exists "script/tests/release-guard-rules.test.sh"
      add_if_exists "script/tests/role-word-budget.test.sh"
      ;;
  esac
  MAPPING_ACTIVE=0
  if fallback_eligible "$path" && [ "$PATH_MAP_HITS" -eq 0 ]; then
    printf 'Fallback: %s -> full suite\n' "$path"
    add_full_suite
  fi
}

skip_reason() {
  local target=$1 line path reason
  [ "$SKIP_FILE" = /dev/null ] && return 1
  [ -f "$SKIP_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    [ -n "$line" ] || continue
    path=${line%%[[:space:]]*}
    reason=${line#"$path"}
    reason=${reason#"${reason%%[![:space:]]*}"}
    [ "$path" = "$target" ] || continue
    [ -n "$reason" ] || reason="skipped on hosted runner"
    printf '%s' "$reason"
    return 0
  done < "$SKIP_FILE"
  return 1
}

for path in "${files[@]+"${files[@]}"}"; do
  map_file "$path"
done

# Always-run guards: fast checks that must see every PR, whatever it touches.
add_if_exists "script/tests/no-project-names.test.sh"
# A new script with its own test never hits the full suite, so this runs on every PR (#1600).
add_if_exists "script/tests/script-docs-coverage.test.sh"

read -r -a extra_globs <<<"${SELECT_SCRIPT_TESTS_EXTRA:-}"
# A test that runs this selector must not pick up the caller's list.
unset SELECT_SCRIPT_TESTS_EXTRA
for extra_glob in ${extra_globs[@]+"${extra_globs[@]}"}; do
  add_glob_under_root "$extra_glob"
done

IFS=$'\n'
sorted=$(printf '%s\n' ${selected+"${selected[@]}"} | LC_ALL=C sort -u)
unset IFS

# Order a test list by SELECT_SCRIPT_TESTS_FIRST globs (in glob order, heaviest first), then remaining tests.
order_first_tests() {
  local -a input=("$@") first=() rest=() first_globs=()
  if [ -z "${SELECT_SCRIPT_TESTS_FIRST:-}" ]; then
    ordered_tests=("${input[@]+"${input[@]}"}")
    return 0
  fi
  read -r -a first_globs <<<"$SELECT_SCRIPT_TESTS_FIRST"
  local -a matched=()
  local i=0 test_path first_glob hit
  for ((i = 0; i < ${#input[@]}; i++)); do
    matched[i]=0
  done
  for first_glob in "${first_globs[@]}"; do
    for ((i = 0; i < ${#input[@]}; i++)); do
      [ "${matched[i]}" -eq 1 ] && continue
      test_path=${input[i]}
      # shellcheck disable=SC2053 # $first_glob is meant to be a glob, so it stays unquoted.
      if [[ "$test_path" == $first_glob ]]; then
        first+=("$test_path")
        matched[i]=1
      fi
    done
  done
  for ((i = 0; i < ${#input[@]}; i++)); do
    [ "${matched[i]}" -eq 1 ] && continue
    rest+=("${input[i]}")
  done
  ordered_tests=(${first[@]+"${first[@]}"} ${rest[@]+"${rest[@]}"})
}

# Validate and apply SELECT_SCRIPT_TESTS_SHARD=i/N (1-based) after ordering heaviest tests first.
# When total selected tests <= 8, only shard 1 runs them while shards 2..N exit immediately.
shard_idx=0
shard_total=0
if [ -n "${SELECT_SCRIPT_TESTS_SHARD:-}" ]; then
  # No leading zero (bash reads it as octal) and at most 4 digits (longer ones overflow the range check).
  if [[ "$SELECT_SCRIPT_TESTS_SHARD" =~ ^(0|[1-9][0-9]{0,3})/(0|[1-9][0-9]{0,3})$ ]]; then
    shard_idx=${BASH_REMATCH[1]}
    shard_total=${BASH_REMATCH[2]}
  else
    echo "select-changed-script-tests: invalid SELECT_SCRIPT_TESTS_SHARD=$SELECT_SCRIPT_TESTS_SHARD (want i/N)" >&2
    exit 2
  fi
  if [ "$shard_total" -lt 1 ] || [ "$shard_idx" -lt 1 ] || [ "$shard_idx" -gt "$shard_total" ]; then
    echo "select-changed-script-tests: invalid SELECT_SCRIPT_TESTS_SHARD=$SELECT_SCRIPT_TESTS_SHARD (need 1 <= i <= N)" >&2
    exit 2
  fi
fi
# A test that runs this selector must not inherit the caller's shard filter.
unset SELECT_SCRIPT_TESTS_SHARD

run_list=()
while IFS= read -r test_path || [ -n "$test_path" ]; do
  [ -n "$test_path" ] || continue
  if reason=$(skip_reason "$test_path"); then
    printf 'UNCHECKED: %s %s\n' "$test_path" "$reason"
    printf 'Skipped: %s\n' "$test_path"
  else
    run_list+=("$test_path")
  fi
done <<<"$sorted"

if [ "$shard_total" -gt 0 ]; then
  total_count=${#run_list[@]}
  if [ "$total_count" -le 8 ]; then
    if [ "$shard_idx" -ne 1 ]; then
      printf 'Shard: %d/%d (0 of %d; small suite <= 8 runs on shard 1)\n' "$shard_idx" "$shard_total" "$total_count"
      run_list=()
    else
      printf 'Shard: %d/%d (%d of %d; small suite <= 8 runs on shard 1)\n' "$shard_idx" "$shard_total" "$total_count" "$total_count"
    fi
  else
    ordered_tests=()
    order_first_tests ${run_list[@]+"${run_list[@]}"}
    sharded=()
    for ((i = 0; i < ${#ordered_tests[@]}; i++)); do
      if [ $((i % shard_total + 1)) -eq "$shard_idx" ]; then
        sharded+=("${ordered_tests[i]}")
      fi
    done
    run_list=(${sharded[@]+"${sharded[@]}"})
    printf 'Shard: %d/%d (%d of %d)\n' "$shard_idx" "$shard_total" "${#run_list[@]}" "$total_count"
  fi
fi

for test_path in "${run_list[@]+"${run_list[@]}"}"; do
  printf 'Selected: %s\n' "$test_path"
done

printf 'Script tests: %d\n' "${#run_list[@]}"
[ "$list_only" = true ] && exit 0
[ "${#run_list[@]}" -eq 0 ] && exit 0

run_one() {
  local test_path=$1 pattern
  case "$test_path" in
    *.test.sh) bash "$ROOT/$test_path" ;;
    script/tests/*.test.py|templates/agent-team/.claude/bin/*.test.py) python3 "$ROOT/$test_path" ;;
    templates/agent-team/.claude/hooks/tests/test_*.py)
      pattern=$(basename "$test_path")
      python3 -m unittest "discover" -s "$ROOT/templates/agent-team/.claude/hooks/tests" -p "$pattern"
      ;;
    script/tests/test_*.py)
      pattern=$(basename "$test_path")
      python3 -m unittest "discover" -s "$ROOT/script/tests" -p "$pattern"
      ;;
    *) echo "unsupported test type: $test_path" >&2; return 2 ;;
  esac
}

# SELECT_SCRIPT_TESTS_JOBS overlaps independent tests. Unset, tests run one at a time,
# which is what CI does. checks-local.sh raises it so ship.test.sh can overlap the wrap-up suite.
jobs=${SELECT_SCRIPT_TESTS_JOBS:-1}
case "$jobs" in
  ''|*[!0-9]*) jobs=1 ;;
esac
if [ "$jobs" -le 1 ]; then
  for test_path in "${run_list[@]}"; do
    run_one "$test_path"
  done
else
  # SELECT_SCRIPT_TESTS_SERIAL is a space separated list of globs. Those tests run first,
  # alone. A suite with a tight timing budget (wrap-up-scheduled-cleanup, test_rule_checks)
  # fails if it shares the machine with parallel pool jobs.
  pool_list=()
  serial_globs=()
  if [ -n "${SELECT_SCRIPT_TESTS_SERIAL:-}" ]; then
    read -r -a serial_globs <<<"$SELECT_SCRIPT_TESTS_SERIAL"
  fi
  for test_path in "${run_list[@]}"; do
    is_serial=0
    for serial_glob in ${serial_globs[@]+"${serial_globs[@]}"}; do
      # shellcheck disable=SC2053 # $serial_glob is meant to be a glob, so it stays unquoted.
      if [[ "$test_path" == $serial_glob ]]; then
        is_serial=1
        break
      fi
    done
    if [ "$is_serial" -eq 1 ]; then
      run_one "$test_path"
    else
      pool_list+=("$test_path")
    fi
  done
  [ "${#pool_list[@]}" -gt 0 ] || exit 0
  # SELECT_SCRIPT_TESTS_FIRST is a space separated list of globs. Those tests start first, in
  # the order listed (heaviest first), so the longest ones are not left running alone at the end.
  if [ -n "${SELECT_SCRIPT_TESTS_FIRST:-}" ]; then
    ordered_tests=()
    order_first_tests "${pool_list[@]}"
    pool_list=(${ordered_tests[@]+"${ordered_tests[@]}"})
  fi
  printf 'Pool order (%s jobs): %s\n' "$jobs" "${pool_list[*]}"
  # A finished slot starts the next test. Waiting on the oldest pid would hold the
  # rest of the queue behind one long test. Bash 3.2 has no wait -n, so a fifo
  # token stands in for a free slot. macOS xargs -P also hides a failing child.
  status_dir=$(mktemp -d)
  mkfifo "$status_dir/slot"
  exec 3<>"$status_dir/slot"
  rm -f "$status_dir/slot"
  slot_n=0
  while [ "$slot_n" -lt "$jobs" ]; do
    printf 'x\n' >&3
    slot_n=$((slot_n + 1))
  done
  set +e
  pids=()
  n=0
  for test_path in "${pool_list[@]}"; do
    IFS= read -r _ <&3
    n=$((n + 1))
    slot=$n
    (
      rc=0 began=$SECONDS
      run_one "$test_path" 3>&- || rc=$?
      printf 'Timed %s: %ss, exit %s\n' "$test_path" "$((SECONDS - began))" "$rc"
      printf '%s\n' "$rc" >"$status_dir/$slot.rc"
      printf 'x\n' >&3
    ) &
    pids+=("$!")
  done
  for pid in "${pids[@]+"${pids[@]}"}"; do
    wait "$pid" || true
  done
  set -e
  exec 3>&-
  fails=0
  got=0
  only=0
  for rcfile in "$status_dir"/*.rc; do
    [ -f "$rcfile" ] || continue
    got=$((got + 1))
    rc=$(cat "$rcfile")
    if [ "$rc" -ne 0 ]; then
      fails=$((fails + 1))
      only=$rc
    fi
  done
  rm -rf "$status_dir"
  [ "$got" -eq "${#pool_list[@]}" ] || exit 1
  # One failing test keeps its own status so a caller can tell exit 9 from a pool error.
  if [ "$fails" -eq 1 ]; then
    exit "$only"
  fi
  [ "$fails" -eq 0 ]
fi
