#!/usr/bin/env bash
# Acceptance cases 1 to 3 for issue script test checks on hosted runners.
set -euo pipefail
unset SELECT_SCRIPT_TESTS_SHARD
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok $*"; }

case1() {
  local fixture=$tmp/case1
  mkdir -p "$fixture/script/tests"
  printf '#!/usr/bin/env bash\necho "case1-touch"\n' >"$fixture/script/touched.sh"
  printf '#!/usr/bin/env bash\necho "FAIL: expected red line"\necho "FAIL: expected red line" >&2\nexit 9\n' >"$fixture/script/tests/touched.test.sh"
  chmod +x "$fixture/script/tests/touched.test.sh"
  local out rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" bash "$root/script/select-changed-script-tests.sh" script/touched.sh 2>&1) || rc=$?
  [ "$rc" -eq 9 ] || fail "case1 exit want 9 got $rc"
  grep -Fq 'Selected: script/tests/touched.test.sh' <<<"$out" || fail "case1 missing selected path"
  grep -Fq 'FAIL: expected red line' <<<"$out" || fail "case1 missing failing line"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" bash "$root/script/select-changed-script-tests.sh" --list-only script/tests/touched.test.sh 2>&1)
  grep -Fq 'Selected: script/tests/touched.test.sh' <<<"$out" || fail "case1 direct test touch"
  ok "case1 touch runs mapped test and surfaces failing line"
}

case2() {
  local wf=$root/.github/workflows/checks.yml
  grep -q 'runs-on: ubuntu-latest' "$wf" || fail "case2 missing ubuntu-latest"
  grep -Eq 'self-hosted|runs-on:.*\[.*self' "$wf" && fail "case2 must not use self-hosted runners"
  grep -q 'script-tests:' "$wf" || fail "case2 missing script-tests job"
  grep -q 'shellcheck:' "$wf" || fail "case2 missing shellcheck job"
  ok "case2 Checks workflow uses github hosted ubuntu runners only"
}

case3() {
  local fixture=$tmp/case3
  mkdir -p "$fixture/script/tests"
  printf '#!/usr/bin/env bash\n' >"$fixture/script/heavy-gate.sh"
  printf '#!/usr/bin/env bash\necho "would lock host"\n' >"$fixture/script/tests/heavy-gate.test.sh"
  chmod +x "$fixture/script/tests/heavy-gate.test.sh"
  printf '%s\n' \
    'script/tests/heavy-gate.test.sh uses heavy-gate host lock; rerun on coordinator host' \
    >"$fixture/script/script-test-skip.list"
  local out rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP="$fixture/script/script-test-skip.list" \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/heavy-gate.sh 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case3 exit want 0 got $rc"
  grep -Fq 'UNCHECKED: script/tests/heavy-gate.test.sh uses heavy-gate host lock; rerun on coordinator host' <<<"$out" \
    || fail "case3 missing UNCHECKED line"
  grep -Fq 'Skipped: script/tests/heavy-gate.test.sh' <<<"$out" || fail "case3 missing Skipped line"
  grep -Fq 'Selected: script/tests/heavy-gate.test.sh' <<<"$out" && fail "case3 must not mark skipped test selected"
  ok "case3 skip list prints UNCHECKED and does not select the test"
}

case3_skip_reasons() {
  local fixture=$tmp/case3b
  mkdir -p "$fixture/script/tests"
  printf '#!/usr/bin/env bash\n' >"$fixture/script/bare.sh"
  printf '#!/usr/bin/env bash\n' >"$fixture/script/tests/bare.test.sh"
  chmod +x "$fixture/script/tests/bare.test.sh"
  printf '%s\n' 'script/tests/bare.test.sh' >"$fixture/script/script-test-skip.list"
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP="$fixture/script/script-test-skip.list" \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/bare.sh 2>&1)
  grep -Fq 'UNCHECKED: script/tests/bare.test.sh skipped on hosted runner' <<<"$out" \
    || fail "case3b bare skip must use default reason without stray brace"
  grep -Fq 'UNCHECKED: script/tests/bare.test.sh }' <<<"$out" && fail "case3b must not append stray brace"
  printf '%s\n' \
    'script/tests/bare.test.sh needs coordinator host' \
    >"$fixture/script/script-test-skip.list"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP="$fixture/script/script-test-skip.list" \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/bare.sh 2>&1)
  grep -Fq 'UNCHECKED: script/tests/bare.test.sh needs coordinator host' <<<"$out" \
    || fail "case3b named skip reason missing or mangled"
  grep -Eq 'needs coordinator host\}' <<<"$out" && fail "case3b reason must not end with stray brace"
  ok "case3b skip reasons default and explicit without stray brace"
}

case4_test_py() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/tests/audit-guards.test.py 2>&1)
  grep -Fq 'Selected: script/tests/audit-guards.test.py' <<<"$out" || fail "case4 must select *.test.py on direct touch"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/start-cursor-worker.sh 2>&1)
  grep -Fq 'Selected: script/start-cursor-worker.test.sh' <<<"$out" || fail "case4 must select co-located script/*.test.sh"
  grep -Fq 'Selected: script/tests/start-cursor-worker.test.sh' <<<"$out" \
    && fail "case4 must not select removed duplicate tests path"
  ok "case4 selects script/tests/*.test.py and co-located script/*.test.sh"
}

case5_py_runner() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/run-scoped-tests.py 2>&1)
  grep -Fq 'Selected: script/tests/run-scoped-tests.test.py' <<<"$out" \
    || fail "case5 script/run-scoped-tests.py must select its *.test.py"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" bash "$root/script/select-changed-script-tests.sh" \
    script/tests/audit-guards.test.py 2>&1) || fail "case5 *.test.py must run and pass: $out"
  grep -Eq 'Ran [1-9][0-9]* tests?' <<<"$out" || fail "case5 *.test.py must run at least one test"
  ok "case5 runs *.test.py files directly and maps script/*.py to them"
}

case6_pr_review() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/pr-review.sh 2>&1)
  grep -Fq 'Selected: script/tests/pr-review.test.sh' <<<"$out" \
    || fail "case6 must select pr-review.test.sh"
  ok "case6 pr-review maps its shell test"
}

case7_ship_maps_its_test() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/ship.sh 2>&1)
  grep -Fq 'Selected: script/tests/ship.test.sh' <<<"$out" \
    || fail "case7 must select ship.test.sh"
  ok "case7 ship maps its test"
}

case9_sync_team_skills_agent_team() {
  local out count want f
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/agent-team.sh 2>&1)
  grep -Fq 'Selected: script/tests/agent-team-cases-drifted.test.sh' <<<"$out" \
    || fail "case9 must select the agent-team-cases parts for agent-team.sh"
  grep -Fq 'Selected: script/tests/release-guard-rules.test.sh' <<<"$out" \
    || fail "case9 must select release-guard-rules.test.sh for agent-team.sh"
  grep -Fq 'Selected: script/tests/agent-team-guard-migration.test.sh' <<<"$out" \
    || fail "case9 must select agent-team-guard-migration.test.sh for agent-team.sh"
  grep -Fq 'Selected: script/tests/agent-team-project-gaps.test.sh' <<<"$out" \
    || fail "case9 must select agent-team-project-gaps.test.sh for agent-team.sh"
  # release-guard-rules.test.sh + the agent-team-*.test.sh prefix family + the always-run no-project-names and script-docs-coverage guards
  want=3
  for f in "$root"/script/tests/agent-team-*.test.sh; do
    [ -e "$f" ] || continue
    grep -Fq "Selected: script/tests/$(basename "$f")" <<<"$out" \
      || fail "case9 must select $(basename "$f") for agent-team.sh"
    want=$((want + 1))
  done
  count=$(grep -E '^Script tests: [0-9]+$' <<<"$out" | awk '{print $3}')
  [ "${count:-0}" -eq "$want" ] || fail "case9 want Script tests: $want got ${count:-0}"
  ok "case9 agent-team maps agent-team, release-guard-rules and the agent-team-* family"
}

case10_script_plus_already_selected_test() {
  local out count want f
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/ship.sh script/tests/ship.test.sh 2>&1)
  grep -Fq 'Fallback:' <<<"$out" && fail "case10 must not fall back when test path is already selected"
  count=$(grep -E '^Script tests: [0-9]+$' <<<"$out" | awk '{print $3}')
  want=3
  for f in "$root"/script/tests/ship-*.test.sh; do
    [ -e "$f" ] || continue
    grep -Fq "Selected: script/tests/$(basename "$f")" <<<"$out" \
      || fail "case10 must select $(basename "$f") for ship.sh"
    want=$((want + 1))
  done
  [ "${count:-0}" -eq "$want" ] || fail "case10 want Script tests: $want got ${count:-0}"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/pr-review.sh script/tests/pr-review.test.sh 2>&1)
  grep -Fq 'Fallback:' <<<"$out" && fail "case10 pr-review mix must not fall back"
  count=$(grep -E '^Script tests: [0-9]+$' <<<"$out" | awk '{print $3}')
  want=3
  for f in "$root"/script/tests/pr-review-*.test.sh; do
    [ -e "$f" ] || continue
    grep -Fq "Selected: script/tests/$(basename "$f")" <<<"$out" \
      || fail "case10 must select $(basename "$f") for pr-review.sh"
    want=$((want + 1))
  done
  [ "${count:-0}" -eq "$want" ] || fail "case10 pr-review want Script tests: $want got ${count:-0}"
  ok "case10 script plus already-selected test avoids full-suite fallback"
}

# The fleet-watch suite grows with every fix, so check what was picked, not how many.
only_fleet_watch_selected() {
  local out=$1 label=$2 extra
  extra=$(grep '^Selected: ' <<<"$out" | grep -Ev \
    '^Selected: script/tests/(fleet-watch[-.][^/]*|test_fleet_watch[_.][^/]*|no-project-names\.test\.sh|script-docs-coverage\.test\.sh)$' || true)
  [ -z "$extra" ] || fail "$label want scoped suite got $extra"
}

case_fleet_watch_config_example() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP="$root/script/script-test-skip.list" \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/fleet-watch.config.example.json 2>&1)
  grep -Fq 'Fallback:' <<<"$out" && fail "fleet-watch config example must not fall back to full suite"
  grep -Fq 'Selected: script/tests/test_fleet_watch_scan.py' <<<"$out" \
    || fail "fleet-watch config must select test_fleet_watch_scan.py"
  only_fleet_watch_selected "$out" "fleet-watch config"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP="$root/script/script-test-skip.list" \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/tests/fixtures/fleet-watch/orca-1.4.258/stall-worker-start-ok.json 2>&1)
  grep -Fq 'Fallback:' <<<"$out" && fail "fleet-watch stall fixture must not fall back to full suite"
  grep -Fq 'Selected: script/tests/test_fleet_watch_own_workers.py' <<<"$out" \
    || fail "fleet-watch stall fixture must select test_fleet_watch_own_workers.py"
  only_fleet_watch_selected "$out" "fleet-watch stall fixture"
  ok "fleet-watch config example maps to fleet-watch tests"
}

case_fleet_watch_recorded_replies() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP="$root/script/script-test-skip.list" \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/tests/fixtures/fleet-watch/orca-1.4.258/run-list.json 2>&1)
  grep -Fq 'Fallback:' <<<"$out" && fail "recorded fleet-watch replies must not fall back to full suite"
  grep -Fq 'Selected: script/tests/test_fleet_watch_scan.py' <<<"$out" \
    || fail "recorded replies must select fleet-watch tests"
  only_fleet_watch_selected "$out" "recorded replies"
  ok "recorded fleet-watch replies map to fleet-watch tests"
}

case8_full_suite_fallback() {
  local out count
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/unmapped-helper.sh 2>&1)
  grep -Fq 'Fallback: script/unmapped-helper.sh -> full suite' <<<"$out" \
    || fail "case8 missing fallback line"
  count=$(grep -E '^Script tests: [0-9]+$' <<<"$out" | awk '{print $3}')
  [ "${count:-0}" -gt 1 ] || fail "case8 want Script tests > 1 got ${count:-0}"
  grep -Fq 'Script tests: 0' <<<"$out" && fail "case8 must never report zero script tests"
  ok "case8 unmapped script falls back to full suite"
}

list_selector_output() {
  SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only "$@" 2>&1
}

script_tests_count_from_output() {
  grep -E '^Script tests: [0-9]+$' | awk '{print $3}'
}

case11_table_driven_mapped_paths() {
  local path rel out alone combo count partner other full_suite want f
  local -a mapped_paths=()
  local -a candidates=()
  partner='script/agent-team.sh'
  other='templates/agent-team/changelog.d/README.md'

  while IFS= read -r rel; do
    candidates+=("$rel")
  done < <(find "$root/script" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.py' \) \
    | sed "s|^$root/||" | LC_ALL=C sort -u)

  candidates+=(
    'templates/agent-team/changelog.d/README.md'
    'templates/agent-team/bin/changelog-compile.sh'
    'script/usage-gate.py'
    'script/usage-gate-hook.py'
  )
  while IFS= read -r rel; do
    candidates+=("$rel")
  done < <(find "$root/.agents/skills/orca-team" -type f 2>/dev/null | sed "s|^$root/||" | LC_ALL=C sort | head -3)

  while IFS= read -r rel; do
    candidates+=("$rel")
  done < <(find "$root/script/tests" -maxdepth 1 -type f \( -name '*.test.sh' -o -name '*.test.py' -o -name 'test_*.py' \) \
    | sed "s|^$root/||" | LC_ALL=C sort | head -5)

  for path in "${candidates[@]}"; do
    [ -e "$root/$path" ] || continue
    out=$(list_selector_output "$path")
    if grep -Fq 'Fallback:' <<<"$out"; then
      continue
    fi
    count=$(script_tests_count_from_output <<<"$out")
    [ "${count:-0}" -gt 0 ] || continue
    mapped_paths+=("$path")
  done
  [ "${#mapped_paths[@]}" -gt 0 ] || fail "case11 discovered zero mapped paths"

  full_suite=$(script_tests_count_from_output <<<"$(list_selector_output script/unmapped-helper.sh)")
  [ "${full_suite:-0}" -gt 0 ] || fail "case11b could not read full suite count"

  for path in "${mapped_paths[@]}"; do
    if [ "$path" = "$partner" ]; then
      combo=$(list_selector_output "$path" "$other")
    else
      combo=$(list_selector_output "$path" "$partner")
    fi
    grep -Fq 'Fallback:' <<<"$combo" \
      && fail "case11b mapped path plus another mapped path must not fallback: $path"
    count=$(script_tests_count_from_output <<<"$combo")
    [ "${count:-0}" -lt "$full_suite" ] || fail "case11b combo looks like full suite ($count of $full_suite): $path"
  done

  out=$(list_selector_output script/usage-gate.py script/usage-gate-hook.py)
  grep -Fq 'Fallback:' <<<"$out" && fail "case11 usage-gate pair must not fallback"
  count=$(script_tests_count_from_output <<<"$out")
  # Two always-run guards plus every usage-gate test on disk, so a new test file does not break this count.
  want=2
  for f in "$root"/script/tests/usage-gate*.test.sh "$root"/script/tests/usage-gate*.test.py "$root"/script/tests/test_usage_gate*.py; do
    [ -e "$f" ] || continue
    grep -Fxq "Selected: script/tests/$(basename "$f")" <<<"$out" || fail "case11 usage-gate pair must select $(basename "$f")"
    want=$((want + 1))
  done
  [ "${count:-0}" -eq "$want" ] || fail "case11 usage-gate pair want Script tests: $want got ${count:-0}"

  out=$(list_selector_output templates/agent-team/changelog.d/README.md templates/agent-team/bin/changelog-compile.sh)
  grep -Fq 'Fallback:' <<<"$out" && fail "case11 agent-team pair must not fallback"
  count=$(script_tests_count_from_output <<<"$out")
  [ "${count:-0}" -eq 10 ] || fail "case11 agent-team pair want Script tests: 10 got ${count:-0}"

  out=$(list_selector_output script/unmapped-helper.sh)
  grep -Fq 'Fallback: script/unmapped-helper.sh -> full suite' <<<"$out" \
    || fail "case11c unmapped must fallback"
  count=$(script_tests_count_from_output <<<"$out")
  [ "${count:-0}" -gt 50 ] || fail "case11c unmapped want full suite size got ${count:-0}"

  out=$(list_selector_output script/head-checks-tsc.sh)
  grep -Fq 'Fallback: script/head-checks-tsc.sh -> full suite' <<<"$out" \
    || fail "case11c head-checks-tsc must fallback when unmapped"

  ok "case11 table-driven mapped paths avoid duplicate-selection fallback"
}

case13_lib_maps_referencing_tests() {
  local out count
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/lib/automation-path.sh 2>&1)
  grep -Fq 'Fallback:' <<<"$out" && fail "lib helper must not fall back to the full suite"
  grep -Fq 'Selected: script/tests/worker-startup.test.sh' <<<"$out" \
    || fail "lib helper must select worker-startup tests"
  grep -Fq 'Selected: script/tests/install-fleet-automations.test.sh' <<<"$out" \
    || fail "lib helper must select installer tests"
  count=$(grep -E '^Script tests: [0-9]+$' <<<"$out" | awk '{print $3}')
  # 22 since #3020: the worker-startup suite is split into more files, all behind the shared stubs lib. The full suite is over 500.
  [ "${count:-0}" -lt 30 ] || fail "lib helper suite too wide (${count:-0})"
  ok "case13 script/lib maps tests that reference the helper"
}

case12_no_project_names_always_selected() {
  local out path
  for path in script/tests/select-changed-script-tests.test.sh README.md; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Fxq 'Selected: script/tests/no-project-names.test.sh' <<<"$out" \
      || fail "case12 no-project-names must be selected for $path"
  done
  ok "case12 no-project-names is selected for unrelated changes"
}

case1
case2
case3
case3_skip_reasons
case4_test_py
case5_py_runner
case6_pr_review
case7_ship_maps_its_test
case_fleet_watch_config_example
case_fleet_watch_recorded_replies
case8_full_suite_fallback
case9_sync_team_skills_agent_team
case10_script_plus_already_selected_test
case11_table_driven_mapped_paths
case12_no_project_names_always_selected
case13_lib_maps_referencing_tests

case14_worker_start_check() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    .agents/skills/orca-team/worker-start-check.sh 2>&1)
  grep -Fq 'Selected: .agents/skills/orca-team/worker-start-check.test.sh' <<<"$out" \
    || fail "case14 must select worker-start-check.test.sh"
  grep -Fq 'Fallback:' <<<"$out" && fail "case14 must not fall back to the full suite"
  ok "case14 worker-start-check maps its test"
}

case14_worker_start_check

# #1037: a template role file change must select role-word-budget, which checks its guard sentences.
case16_template_role_file_selects_role_word_budget() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    templates/agent-team/.claude/agents/release-manager.md 2>&1)
  grep -Fxq 'Selected: script/tests/role-word-budget.test.sh' <<<"$out" \
    || fail "case16 release-manager.md must select role-word-budget.test.sh"
  grep -Fq 'Fallback:' <<<"$out" && fail "case16 must not fall back to the full suite"
  ok "case16 template role file selects role-word-budget"
}

case16_template_role_file_selects_role_word_budget

case17_new_routing_scripts_stay_scoped() {
  local path out count
  for path in script/pr-body-gate.py script/worker-preamble.py script/setup-agent-skills.sh; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Fq 'Fallback:' <<<"$out" && fail "case17 $path must not fall back to the full suite"
    count=$(script_tests_count_from_output <<<"$out")
    [ "${count:-0}" -gt 0 ] || fail "case17 $path selected nothing"
    [ "${count:-0}" -lt 20 ] || fail "case17 $path suite too wide (${count:-0})"
  done
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/pr-body-gate.py 2>&1)
  grep -Fxq 'Selected: script/tests/ship.test.sh' <<<"$out" \
    || fail "case17 pr-body-gate must select ship.test.sh"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/setup-agent-skills.sh 2>&1)
  grep -Fxq 'Selected: script/tests/setup-user-level-team.test.sh' <<<"$out" \
    || fail "case17 setup-agent-skills must select setup-user-level-team.test.sh"
  ok "case17 routing scripts map to their tests"
}

case17_new_routing_scripts_stay_scoped

case15_parallel_jobs() {
  local fixture=$tmp/case15 out rc
  mkdir -p "$fixture/script/tests"
  printf '#!/usr/bin/env bash\necho pass-a\n' >"$fixture/script/tests/a.test.sh"
  printf '#!/usr/bin/env bash\necho pass-b\n' >"$fixture/script/tests/b.test.sh"
  printf '#!/usr/bin/env bash\necho fail-c >&2\nexit 7\n' >"$fixture/script/tests/c.test.sh"
  chmod +x "$fixture/script/tests/"*.test.sh
  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=2 \
    bash "$root/script/select-changed-script-tests.sh" script/tests/a.test.sh script/tests/b.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case15 passing pair exit $rc: $out"
  grep -Fq 'pass-a' <<<"$out" && grep -Fq 'pass-b' <<<"$out" || fail "case15 missing pass lines: $out"
  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=2 \
    bash "$root/script/select-changed-script-tests.sh" script/tests/a.test.sh script/tests/c.test.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "case15 a failing test must fail the run: $out"
  grep -Fq 'fail-c' <<<"$out" || fail "case15 missing the failing line: $out"
  ok "case15 overlapping tests keep a failing exit"
}

case15_parallel_jobs

case18_first_tests_start_first() {
  local fixture=$tmp/case18 out
  mkdir -p "$fixture/script/tests"
  for n in a b z; do printf '#!/usr/bin/env bash\necho pass-%s\n' "$n" >"$fixture/script/tests/$n.test.sh"; done
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=2 \
    SELECT_SCRIPT_TESTS_FIRST='script/tests/z.* script/tests/nothing.test.sh' \
    bash "$root/script/select-changed-script-tests.sh" script/tests/a.test.sh script/tests/b.test.sh script/tests/z.test.sh 2>&1) \
    || fail "case18 run failed: $out"
  grep -Fxq 'Pool order (2 jobs): script/tests/z.test.sh script/tests/a.test.sh script/tests/b.test.sh' <<<"$out" \
    || fail "case18 z must start first: $out"
  grep -Fq 'pass-a' <<<"$out" && grep -Fq 'pass-b' <<<"$out" && grep -Fq 'pass-z' <<<"$out" || fail "case18 every test must run: $out"
  grep -Eq '^Timed script/tests/z.test.sh: [0-9]+s, exit 0$' <<<"$out" || fail "case18 each pooled test reports its time: $out"
  ok "case18 SELECT_SCRIPT_TESTS_FIRST starts its tests first"
}

case22_model_routing_runs_usage_gate() {
  local out t
  out=$(bash "$root/script/select-changed-script-tests.sh" --list-only templates/agent-team/.claude/model-routing.md 2>&1) \
    || fail "case22 run failed: $out"
  for t in script/tests/test_usage_gate.py script/tests/agent-team-cases-drifted.test.sh script/tests/release-guard-rules.test.sh script/tests/role-word-budget.test.sh; do
    grep -Fq "$t" <<<"$out" || fail "case22 missing $t: $out"
  done
  ok "case22 model-routing.md selects test_usage_gate.py and the template tests"
}

case18_first_tests_start_first
case22_model_routing_runs_usage_gate
# #1442: ide/cursor/hooks scripts and their tests run in CI and checks-local.
case23_ide_hooks_select_their_tests() {
  local out hook
  for hook in ensure-changelog-before-pr usage-gate; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "ide/cursor/hooks/$hook.sh" 2>&1)
    grep -Fxq "Selected: ide/cursor/hooks/$hook.test.sh" <<<"$out" \
      || fail "case23 $hook.sh must select its test: $out"
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "ide/cursor/hooks/$hook.test.sh" 2>&1)
    grep -Fxq "Selected: ide/cursor/hooks/$hook.test.sh" <<<"$out" \
      || fail "case23 $hook.test.sh must select itself: $out"
    grep -Fq 'Fallback:' <<<"$out" && fail "case23 $hook must not fall back to the full suite"
  done
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" ide/cursor/hooks/usage-gate.test.sh 2>&1) \
    || fail "case23 the selected ide hook test must pass through the selector: $out"
  ok "case23 ide hook scripts and tests map to their *.test.sh"
}

case23_ide_hooks_select_their_tests
# #1456: bin/ wrappers and their tests run in CI and checks-local.
case24_bin_wrappers_select_their_tests() {
  local out name
  for name in with-keychain agy changelog-compile; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "bin/$name" "bin/$name.sh" 2>&1)
    grep -Fxq "Selected: bin/$name.test.sh" <<<"$out" \
      || fail "case24 bin/$name must select its test: $out"
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "bin/$name.test.sh" 2>&1)
    grep -Fxq "Selected: bin/$name.test.sh" <<<"$out" \
      || fail "case24 bin/$name.test.sh must select itself: $out"
  done
  ok "case24 bin wrappers and tests map to their *.test.sh"
}

case24_bin_wrappers_select_their_tests
echo 'PASS: 24 acceptance cases'

case15_statusline() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    .agents/claude/statusline.sh 2>&1)
  grep -Fq 'Selected: script/tests/statusline.test.sh' <<<"$out" \
    || fail "case15 must select statusline.test.sh"
  ok "case15 statusline maps its test"
}

case15_statusline

# #1516: mac/ scripts and secrets-pack.sh select their own tests.
case25_mac_scripts_select_their_tests() {
  local out pair path test
  for pair in mac/bin/emptyTrash.sh:script/tests/empty-trash.test.sh \
    mac/stowall:script/stowall.test.sh \
    script/secrets-pack.sh:script/tests/secrets-pack-unpack.test.sh; do
    path=${pair%%:*}; test=${pair#*:}
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Fxq "Selected: $test" <<<"$out" || fail "case25 $path must select $test: $out"
  done
  # Every skip list entry must name a test file that exists.
  local entry
  while read -r entry _; do
    case "$entry" in ''|'#'*) continue ;; esac
    [ -f "$root/$entry" ] || fail "case25 skip list names a missing test: $entry"
  done <"$root/script/script-test-skip.list"
  ok "case25 mac scripts and secrets-pack map their tests"
}

case25_mac_scripts_select_their_tests

# #1635: agent-team hooks and .claude/bin scripts select the tests written for them, not only the generic cases.
case26_agent_team_units_select_their_tests() {
  local out pair path test
  for pair in templates/agent-team/.claude/hooks/strikes.py:script/tests/strikes.test.sh \
    templates/agent-team/.claude/hooks/strikes.py:templates/agent-team/.claude/hooks/tests/test_strikes.py \
    templates/agent-team/.claude/hooks/worker-budget.py:script/tests/worker-budget.test.sh \
    templates/agent-team/.claude/hooks/worker-budget.py:templates/agent-team/.claude/hooks/tests/test_worker_budget.py \
    templates/agent-team/.claude/hooks/guard-bash.py:script/tests/guard-bash-config.test.sh \
    templates/agent-team/.claude/hooks/guard-bash.py:templates/agent-team/.claude/hooks/tests/test_guard_bash.py \
    templates/agent-team/.claude/bin/env-peek.py:script/tests/env-peek.test.sh; do
    path=${pair%%:*}; test=${pair#*:}
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Fxq "Selected: $test" <<<"$out" || fail "case26 $path must select $test: $out"
  done
  # A touched hook test is a runnable test type, and a change to the hook still keeps the generic cases.
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only templates/agent-team/.claude/hooks/strikes.py 2>&1)
  grep -Fxq 'Selected: script/tests/agent-team-cases-safety.test.sh' <<<"$out" || fail "case26 generic cases dropped: $out"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" templates/agent-team/.claude/hooks/tests/test_strikes.py 2>&1) \
    || fail "case26 running a touched hook test failed: $out"
  grep -Fq 'unsupported test type' <<<"$out" && fail "case26 hook test type not runnable"
  grep -Fxq 'Selected: templates/agent-team/.claude/hooks/tests/test_strikes.py' <<<"$out" || fail "case26 touched hook test must select itself: $out"
  ok "case26 agent-team hooks and bin select their own tests"
}

case26_agent_team_units_select_their_tests

# #1636: start-remote-worker.sh selects test_remote_worker.py and never falls back to the full suite.
case27_start_remote_worker_selects_its_test() {
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/start-remote-worker.sh 2>&1)
  grep -Fxq 'Selected: script/tests/test_remote_worker.py' <<<"$out" || fail "case27 must select test_remote_worker.py: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case27 must not fall back to the full suite: $out"
  ok "case27 start-remote-worker.sh maps its test"
}

case27_start_remote_worker_selects_its_test

# #1652 follow-up: template docs and the Claude settings they describe select the doc-claims test, with no fallback.
case28_template_doc_claims_selected() {
  local out path
  for path in templates/agent-team/docs/agents/engineering-integration.md templates/agent-team/.claude/model-routing.md .agents/claude/settings.json; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Fxq 'Selected: script/tests/template-doc-claims.test.sh' <<<"$out" \
      || fail "case28 $path must select template-doc-claims.test.sh: $out"
    grep -Fq 'Fallback:' <<<"$out" && fail "case28 $path must not fall back to the full suite: $out"
  done
  ok "case28 template docs and agent-team settings select template-doc-claims"
}

case28_template_doc_claims_selected

# #1958: release-worker.sh and the agy sign-in fixtures feed only fleet-watch tests, so they must not pull the full suite.
case29_release_worker_and_agy_fixtures_stay_scoped() {
  local out path
  for path in script/release-worker.sh script/tests/fixtures/agy-signin-stopped-remote.json script/tests/fixtures/agy-signin-stopped-local.json; do
    out=$(list_selector_output "$path")
    grep -Fxq 'Selected: script/tests/test_fleet_watch_release.py' <<<"$out" \
      || fail "case29 $path must select test_fleet_watch_release.py: $out"
    grep -Fq 'Fallback:' <<<"$out" && fail "case29 $path must not fall back to the full suite: $out"
  done
  ok "case29 release-worker.sh and agy sign-in fixtures select fleet-watch tests"
}

case29_release_worker_and_agy_fixtures_stay_scoped

# #2136: script/sim-stall-list.sh must reach its own case, not the generic script/*.sh base map.
case30_sim_stall_list_selects_stall_test() {
  local out
  out=$(list_selector_output script/sim-stall-list.sh)
  grep -Fxq 'Selected: script/tests/test_fleet_watch_stall.py' <<<"$out" \
    || fail "case30 sim-stall-list.sh must select test_fleet_watch_stall.py: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case30 sim-stall-list.sh must not fall back to the full suite: $out"
  ok "case30 sim-stall-list.sh selects the stall test"
}

case30_sim_stall_list_selects_stall_test

# #2361: two selected tests overlap when the pool has two slots. Each waits up to 10 s for the other, so a serial run fails.
case31_pool_overlaps_tests() {
  local fixture=$tmp/case31 out rc=0
  mkdir -p "$fixture/script/tests"
  : >"$fixture/script/pool.sh"
  for n in a b; do
    other=a; [ "$n" = a ] && other=b
    printf '#!/usr/bin/env bash\ntouch "%s/started-%s"\nfor _ in $(seq 1 100); do [ -f "%s/started-%s" ] && exit 0; sleep 0.1; done\necho "FAIL: %s never saw %s" >&2\nexit 7\n' \
      "$fixture" "$n" "$fixture" "$other" "$n" "$other" >"$fixture/script/tests/pool-$n.test.sh"
  done
  : >"$fixture/script/tests/pool.test.sh"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=2 \
    bash "$root/script/select-changed-script-tests.sh" script/tests/pool-a.test.sh script/tests/pool-b.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case31 two tests must run at the same time with JOBS=2: $out"
  grep -Fq 'Pool order (2 jobs)' <<<"$out" || fail "case31 missing pool order line: $out"
  rm -f "$fixture"/started-*
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=1 \
    bash "$root/script/select-changed-script-tests.sh" script/tests/pool-a.test.sh script/tests/pool-b.test.sh 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "case31 without JOBS the same two tests must run one by one and fail the rendezvous"
  ok "case31 the job pool overlaps selected tests"
}

case31_pool_overlaps_tests

# #2361: the Checks workflow uses the job pool and runs the hook suite only when a hook or its inputs changed.
case32_workflow_pool_and_hook_gate() {
  local wf=$root/.github/workflows/checks.yml local_first local_serial wf_first entry t
  grep -Eq '^ +SELECT_SCRIPT_TESTS_JOBS: [2-9]' "$wf" || fail "case32 workflow must set SELECT_SCRIPT_TESTS_JOBS to 2 or more"
  local_first=$(sed -n "s/^export SELECT_SCRIPT_TESTS_FIRST=\${SELECT_SCRIPT_TESTS_FIRST:-'\(.*\)'}$/\1/p" "$root/script/checks-local.sh")
  local_serial=$(sed -n "s/^export SELECT_SCRIPT_TESTS_SERIAL=\${SELECT_SCRIPT_TESTS_SERIAL:-'\(.*\)'}$/\1/p" "$root/script/checks-local.sh")
  [ -n "$local_first" ] && [ -n "$local_serial" ] || fail "case32 cannot read the pool settings from checks-local.sh"
  wf_first=$(sed -n "s/^ *SELECT_SCRIPT_TESTS_FIRST: '\(.*\)'$/\1/p" "$wf" | head -n 1)
  [ -n "$wf_first" ] || fail "case32 cannot read SELECT_SCRIPT_TESTS_FIRST from checks.yml"
  for entry in $local_first; do
    if [ "$entry" = 'script/tests/worker-startup-route-*.test.sh' ]; then
      for t in "$root"/script/tests/worker-startup-route-*.test.sh; do
        case " $wf_first " in
          *" script/tests/${t##*/} "*) ;;
          *) fail "case32 workflow FIRST missing ${t##*/}, which checks-local.sh lists" ;;
        esac
      done
    else
      case " $wf_first " in
        *" $entry "*) ;;
        *) fail "case32 workflow FIRST missing $entry from checks-local.sh" ;;
      esac
    fi
  done
  grep -Fq "SELECT_SCRIPT_TESTS_SERIAL: '$local_serial'" "$wf" || fail "case32 workflow SERIAL must match checks-local.sh"
  grep -Fq 'script/lib/worker-role.sh|templates/agent-team/*' "$wf" || fail "case32 workflow must also run the hook suite for template and shared lib changes"
  grep -Fq 'hooks_changed' "$wf" || fail "case32 workflow must gate the hook suite on hooks_changed"
  # #2370: the hook tests join the pool through SELECT_SCRIPT_TESTS_EXTRA, set before the selector runs.
  local extra_line select_line
  extra_line=$(grep -n "export SELECT_SCRIPT_TESTS_EXTRA='templates/agent-team/.claude/hooks/tests/test_\*.py'" "$wf" | head -n 1 | cut -d: -f1)
  select_line=$(grep -n 'bash script/select-changed-script-tests.sh' "$wf" | head -n 1 | cut -d: -f1)
  [ -n "$extra_line" ] && [ -n "$select_line" ] && [ "$extra_line" -lt "$select_line" ] \
    || fail "case32 workflow must set the hook tests before it runs the selector"
  grep -Fq 'unittest discover' "$wf" && fail "case32 workflow must not run the hook suite outside the pool"
  # shellcheck source=../lib/hooks-changed.sh
  . "$root/script/lib/hooks-changed.sh"
  hooks_changed script/ship.sh script/tests/ship.test.sh docs/x.md && fail "case32 a script-only change must skip the hook suite"
  hooks_changed script/ship.sh templates/agent-team/.claude/hooks/guard.py || fail "case32 a hook change must run the hook suite"
  hooks_changed script/brief-lint.sh || fail "case32 brief-lint.sh must run the hook suite"
  ok "case32 workflow uses the job pool and gates the hook suite"
}

case32_workflow_pool_and_hook_gate

# #2370: SELECT_SCRIPT_TESTS_EXTRA adds tests to the pool without counting them as changed paths.
case33_extra_tests_join_the_selection() {
  local glob='templates/agent-team/.claude/hooks/tests/test_*.py' out want got f
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_EXTRA="$glob" \
    bash "$root/script/select-changed-script-tests.sh" --list-only 2>&1)
  want=0
  for f in "$root"/templates/agent-team/.claude/hooks/tests/test_*.py; do
    want=$((want + 1))
    grep -Fxq "Selected: ${f#"$root/"}" <<<"$out" || fail "case33 extra missing ${f#"$root/"}: $out"
  done
  got=$(grep -c '^Selected: templates/agent-team/.claude/hooks/tests/' <<<"$out")
  [ "$got" -eq "$want" ] || fail "case33 want $want hook tests got $got: $out"
  grep -Fq 'template-doc-claims' <<<"$out" && fail "case33 extra must not select template-doc-claims: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case33 extra must not fall back to the full suite: $out"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_EXTRA="$glob" \
    bash "$root/script/select-changed-script-tests.sh" --list-only templates/agent-team/.claude/hooks/strikes.py 2>&1)
  got=$(grep -c '^Selected: templates/agent-team/.claude/hooks/tests/test_strikes.py$' <<<"$out")
  [ "$got" -eq 1 ] || fail "case33 a mapped and extra test must be listed once, got $got"
  ok "case33 extra tests are selected once and are not changed paths"
}

case33_extra_tests_join_the_selection

# #2370: extra tests run inside the pool, their failure fails the run, and a nested selector does not inherit them.
case34_extra_tests_run_in_the_pool() {
  local fixture=$tmp/case34 out rc=0 hooks=templates/agent-team/.claude/hooks/tests
  mkdir -p "$fixture/script/tests" "$fixture/$hooks"
  printf '#!/usr/bin/env bash\n[ -z "${SELECT_SCRIPT_TESTS_EXTRA:-}" ] || exit 6\n' >"$fixture/script/tests/plain.test.sh"
  printf 'import unittest\nclass T(unittest.TestCase):\n    def test_red(self):\n        self.fail("red hook")\n' >"$fixture/$hooks/test_red.py"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=2 \
    SELECT_SCRIPT_TESTS_EXTRA="$hooks/test_*.py" \
    bash "$root/script/select-changed-script-tests.sh" script/tests/plain.test.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "case34 a failing extra test must fail the run: $out"
  grep -Eq "^Timed $hooks/test_red.py: [0-9]+s, exit 1$" <<<"$out" || fail "case34 extra test did not run in the pool: $out"
  grep -Eq '^Timed script/tests/plain.test.sh: [0-9]+s, exit 0$' <<<"$out" || fail "case34 tests must not inherit the extra list: $out"
  ok "case34 extra tests run in the pool"
}

case34_extra_tests_run_in_the_pool

# #2375: a module split out of fleet-watch.py must run the fleet-watch suite, not only a test named after itself.
case35_fleet_watch_modules_select_fleet_watch_set() {
  local out
  out=$(list_selector_output script/fleet-watch-foo.py)
  grep -Fq 'Fallback:' <<<"$out" && fail "case35 fleet-watch module must not fall back to the full suite: $out"
  grep -Fxq 'Selected: script/tests/test_fleet_watch_scan.py' <<<"$out" \
    || fail "case35 fleet-watch module must select test_fleet_watch_scan.py: $out"
  only_fleet_watch_selected "$out" "case35 fleet-watch module"
  out=$(list_selector_output script/fleet-watch-record.py)
  grep -Fq 'Fallback:' <<<"$out" && fail "case35 fleet-watch-record.py must not fall back to the full suite: $out"
  for t in test_fleet_watch_scan.py test_fleet_watch_record.py; do
    grep -Fxq "Selected: script/tests/$t" <<<"$out" || fail "case35 fleet-watch-record.py must select $t: $out"
  done
  ok "case35 fleet-watch modules select the fleet-watch tests"
}

case35_fleet_watch_modules_select_fleet_watch_set

# #2373: a shared lib under script/tests/lib must select the tests that source it, although script/*.sh also matches it.
case36_test_lib_selects_sourcing_tests() {
  local out t
  out=$(list_selector_output script/tests/lib/worker-startup-stubs.sh)
  for t in worker-startup.test.sh worker-startup-route-{1,2,3,4,5,6}.test.sh; do
    grep -Fxq "Selected: script/tests/$t" <<<"$out" || fail "case36 test lib must select $t: $out"
  done
  # #3020: a change to worker-startup.sh runs every route shard.
  out=$(list_selector_output script/worker-startup.sh)
  for t in worker-startup-route-{1,2,3,4,5,6}.test.sh; do
    grep -Fxq "Selected: script/tests/$t" <<<"$out" || fail "case36 worker-startup.sh must select $t: $out"
  done
  # A helper that only a test lib names (copied or sourced there) still selects the tests behind that lib.
  for t in script/lib/automation-path.sh script/tests/lib/git-identity.sh; do
    out=$(list_selector_output "$t")
    grep -Fxq 'Selected: script/tests/worker-startup-route-1.test.sh' <<<"$out" || fail "case36 $t must reach the route shards: $out"
  done
  ok "case36 a script/tests/lib shell helper selects the tests that source it"
}

case36_test_lib_selects_sourcing_tests

# #2416: SELECT_SCRIPT_TESTS_SERIAL accepts space-separated globs and runs every match alone before the pool.
case37_serial_list_runs_before_pool() {
  local fixture=$tmp/case37 out
  mkdir -p "$fixture/script/tests"
  for n in a b c; do printf '#!/usr/bin/env bash\necho pass-%s\n' "$n" >"$fixture/script/tests/$n.test.sh"; done
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_JOBS=2 \
    SELECT_SCRIPT_TESTS_SERIAL='*a.test.sh *c.test.sh' \
    bash "$root/script/select-changed-script-tests.sh" \
      script/tests/a.test.sh script/tests/b.test.sh script/tests/c.test.sh 2>&1) \
    || fail "case37 run failed: $out"
  grep -Fxq 'Pool order (2 jobs): script/tests/b.test.sh' <<<"$out" \
    || fail "case37 only non-serial test b should enter the pool: $out"
  grep -Fq 'pass-a' <<<"$out" && grep -Fq 'pass-b' <<<"$out" && grep -Fq 'pass-c' <<<"$out" \
    || fail "case37 every test must run: $out"
  local serial_line
  serial_line=$(sed -n "s/^export SELECT_SCRIPT_TESTS_SERIAL=\${SELECT_SCRIPT_TESTS_SERIAL:-'\(.*\)'}$/\1/p" "$root/script/checks-local.sh")
  case " $serial_line " in
    *' *test_rule_checks.py '*) ;;
    *) fail "case37 checks-local.sh must list *test_rule_checks.py in SELECT_SCRIPT_TESTS_SERIAL: $serial_line" ;;
  esac
  ok "case37 SELECT_SCRIPT_TESTS_SERIAL runs space-separated globs before the pool"
}

case37_serial_list_runs_before_pool

# #2757: script/review-prompt.txt and .agents/head-checks.conf map explicitly instead of falling back to the full suite.
case38_explicit_mappings_no_fallback() {
  local out count
  out=$(list_selector_output script/review-prompt.txt)
  grep -Fq 'Fallback:' <<<"$out" && fail "case38 review-prompt.txt must not fall back to the full suite: $out"
  grep -Fxq 'Selected: script/tests/pr-review.test.sh' <<<"$out" \
    || fail "case38 review-prompt.txt must select pr-review.test.sh: $out"
  count=$(script_tests_count_from_output <<<"$out")
  [ "${count:-0}" -lt 20 ] || fail "case38 review-prompt.txt suite too wide (${count:-0})"

  out=$(list_selector_output .agents/head-checks.conf)
  grep -Fq 'Fallback:' <<<"$out" && fail "case38 head-checks.conf must not fall back to the full suite: $out"
  grep -Fxq 'Selected: script/tests/head-checks.test.sh' <<<"$out" \
    || fail "case38 head-checks.conf must select head-checks.test.sh: $out"
  count=$(script_tests_count_from_output <<<"$out")
  [ "${count:-0}" -lt 30 ] || fail "case38 head-checks.conf suite too wide (${count:-0})"
  ok "case38 review-prompt.txt and .agents/head-checks.conf use explicit mappings"
}

case38_explicit_mappings_no_fallback

# #2757: SELECT_SCRIPT_TESTS_SHARD=i/N orders heaviest first then round-robins, and skips shards 2..N when total <= 8.
case39_sharding_round_robin_and_small_suite() {
  local fixture=$tmp/case39 s out total=0 seen="" t rc
  mkdir -p "$fixture/script/tests"
  # Small suite (8 tests): shard 1 runs all 8, shards 2..4 run 0 and exit 0.
  local -a args=()
  for n in 01 02 03 04 05 06 07 08; do
    printf '#!/usr/bin/env bash\necho ok-%s\n' "$n" >"$fixture/script/tests/t$n.test.sh"
    args+=("script/tests/t$n.test.sh")
  done
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_SHARD=1/4 \
    bash "$root/script/select-changed-script-tests.sh" --list-only "${args[@]}" 2>&1)
  [ "$(script_tests_count_from_output <<<"$out")" -eq 8 ] || fail "case39 small suite shard 1 must run all 8: $out"
  for s in 2 3 4; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_SHARD="$s/4" \
      bash "$root/script/select-changed-script-tests.sh" "${args[@]}" 2>&1)
    [ "$(script_tests_count_from_output <<<"$out")" -eq 0 ] || fail "case39 small suite shard $s must run 0: $out"
  done

  # Larger suite (12 tests) with 4 heavy tests: each shard gets exactly 1 heavy test and 3 tests total, disjoint union.
  for n in 09 10 11 12; do
    printf '#!/usr/bin/env bash\necho ok-%s\n' "$n" >"$fixture/script/tests/t$n.test.sh"
    args+=("script/tests/t$n.test.sh")
  done
  local first='script/tests/t12.test.sh script/tests/t11.test.sh script/tests/t10.test.sh script/tests/t09.test.sh'
  for s in 1 2 3 4; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      SELECT_SCRIPT_TESTS_FIRST="$first" SELECT_SCRIPT_TESTS_SHARD="$s/4" \
      bash "$root/script/select-changed-script-tests.sh" --list-only "${args[@]}" 2>&1)
    local heavy=$((13 - s))
    printf -v heavy_pad '%02d' "$heavy"
    grep -Fxq "Selected: script/tests/t${heavy_pad}.test.sh" <<<"$out" \
      || fail "case39 shard $s must receive heavy test t${heavy_pad}.test.sh: $out"
    local c
    c=$(script_tests_count_from_output <<<"$out")
    [ "$c" -eq 3 ] || fail "case39 shard $s want 3 tests got $c: $out"
    total=$((total + c))
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      seen+="$t"$'\n'
    done < <(sed -n 's/^Selected: //p' <<<"$out")
  done
  [ "$total" -eq 12 ] || fail "case39 shards must cover 12 tests total got $total"
  [ "$(printf '%s' "$seen" | sort -u | grep -c .)" -eq 12 ] || fail "case39 shards must be pairwise disjoint: $seen"

  # Invalid shard format exits 2.
  rc=0
  SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null SELECT_SCRIPT_TESTS_SHARD=5/4 \
    bash "$root/script/select-changed-script-tests.sh" --list-only "${args[@]}" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "case39 invalid shard 5/4 want exit 2 got $rc"
  ok "case39 sharding round-robins heaviest first and skips shards 2..N for <= 8 tests"
}

case39_sharding_round_robin_and_small_suite

# A guide file change runs the broken reference check on the shipped guide (#2910).
case40_guide_docs_select_check_agent_guide() {
  local path out
  for path in templates/agent-team/docs/agents/team.md templates/agent-team/docs/agents/quality-gates.md; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Fxq 'Selected: script/tests/check-agent-guide.test.sh' <<<"$out" \
      || fail "case40 $path must select check-agent-guide.test.sh: $out"
    grep -Fxq 'Selected: script/tests/template-doc-claims.test.sh' <<<"$out" \
      || fail "case40 $path must still select template-doc-claims.test.sh: $out"
    grep -Fq 'Fallback:' <<<"$out" && fail "case40 $path must not fall back to the full suite: $out"
  done
  for path in README.md docs/agents/ci-performance.md; do
    out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
      bash "$root/script/select-changed-script-tests.sh" --list-only "$path" 2>&1)
    grep -Eq '^Script tests: [0-9]+$' <<<"$out" || fail "case40 $path selector did not finish: $out"
    grep -Fq 'check-agent-guide.test.sh' <<<"$out" \
      && fail "case40 $path must not select check-agent-guide.test.sh: $out"
  done
  ok "case40 guide docs select check-agent-guide and unrelated docs do not"
}

case40_guide_docs_select_check_agent_guide

# A deleted or renamed test file passed in {files} (for example by head-checks.sh) must not fall back to the full suite.
case41_deleted_test_path_does_not_fallback() {
  local fixture out
  fixture=$(mktemp -d)
  trap 'rm -rf "$fixture"' RETURN
  mkdir -p "$fixture/script/tests"
  printf '#!/usr/bin/env bash\necho ok\n' >"$fixture/script/tests/renamed-new.test.sh"
  printf '#!/usr/bin/env bash\necho unrelated\n' >"$fixture/script/tests/unrelated.test.sh"

  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/tests/deleted-old.test.sh script/tests/renamed-new.test.sh 2>&1)
  grep -Fxq 'Selected: script/tests/renamed-new.test.sh' <<<"$out" \
    || fail "case41 renamed test must be selected: $out"
  grep -Fq 'deleted-old.test.sh' <<<"$out" \
    && fail "case41 deleted test must not be selected: $out"
  grep -Fq 'unrelated.test.sh' <<<"$out" \
    && fail "case41 deleted test must not select unrelated tests via full-suite fallback: $out"
  grep -Fq 'Fallback:' <<<"$out" \
    && fail "case41 deleted test must not fall back to the full suite: $out"

  # A deleted non-test script without a mapped test still falls back to the full suite.
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    script/deleted-unmapped.sh 2>&1)
  grep -Fq 'Fallback: script/deleted-unmapped.sh -> full suite' <<<"$out" \
    || fail "case41 deleted non-test script must still fall back to full suite: $out"
  ok "case41 deleted or renamed test path does not fall back to the full suite"
}

case41_deleted_test_path_does_not_fallback

# #3008: script/lib/*.py maps by name and by reference. No match still runs the full suite.
case42_lib_py_maps_or_falls_back() {
  local out count rc full_suite fixture stem missing
  out=$(list_selector_output script/lib/check-stdin-scripts.py)
  grep -Fq 'Fallback:' <<<"$out" \
    && fail "case42 referenced lib py must not fall back to the full suite: $out"
  grep -Fxq 'Selected: script/tests/team-audit-regressions.test.sh' <<<"$out" \
    || fail "case42 check-stdin-scripts.py must select team-audit-regressions.test.sh: $out"
  count=$(script_tests_count_from_output <<<"$out")
  full_suite=$(script_tests_count_from_output <<<"$(list_selector_output script/unmapped-helper.sh)")
  [ "${count:-0}" -gt 0 ] || fail "case42 referenced lib py selected nothing"
  [ "${count:-0}" -lt "${full_suite:-0}" ] \
    || fail "case42 referenced lib py looks like the full suite ($count of $full_suite)"

  # The path is built here so this file does not itself name the helper.
  stem='zz-unreferenced-helper'
  missing="script/lib/${stem}.py"
  rc=0
  out=$(list_selector_output "$missing") || rc=$?
  [ "$rc" -eq 0 ] || fail "case42 missing unreferenced lib py must exit 0, got $rc: $out"
  grep -Fq "Fallback: ${missing} -> full suite" <<<"$out" \
    || fail "case42 unreferenced lib py must fall back to the full suite: $out"
  count=$(script_tests_count_from_output <<<"$out")
  [ "${count:-0}" -eq "${full_suite:-0}" ] \
    || fail "case42 unreferenced want full suite $full_suite got ${count:-0}"

  fixture=$(mktemp -d)
  trap 'rm -rf "$fixture"' RETURN
  mkdir -p "$fixture/script/tests/lib"
  printf '#!/usr/bin/env bash\necho ok\n' >"$fixture/script/tests/widget.test.sh"
  printf '#!/usr/bin/env bash\necho other\n' >"$fixture/script/tests/other.test.sh"
  printf '#!/usr/bin/env bash\n. "$here/lib/relay.sh"\n' >"$fixture/script/tests/relay-user.test.sh"
  printf '%s\n' 'cp "$root/script/lib/relay-helper.py" "$work/lib/"' >"$fixture/script/tests/lib/relay.sh"
  printf '#!/usr/bin/env bash\necho direct\n# lib/direct-helper.py\n' >"$fixture/script/tests/direct-user.test.sh"

  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/lib/widget.py 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case42 missing name-matched lib py must exit 0, got $rc: $out"
  grep -Fxq 'Selected: script/tests/widget.test.sh' <<<"$out" \
    || fail "case42 missing lib py must select its name-matched test: $out"
  grep -Fq 'other.test.sh' <<<"$out" \
    && fail "case42 name-matched lib py must not pull unrelated tests: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case42 name-matched lib py must not fall back: $out"

  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/lib/relay-helper.py 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case42 missing relay lib py must exit 0, got $rc: $out"
  grep -Fxq 'Selected: script/tests/relay-user.test.sh' <<<"$out" \
    || fail "case42 lib py named only by a test lib must select that lib's tests: $out"
  grep -Fq 'other.test.sh' <<<"$out" \
    && fail "case42 test-lib path must not pull unrelated tests: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case42 test-lib path must not fall back: $out"

  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/lib/direct-helper.py 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case42 missing direct lib py must exit 0, got $rc: $out"
  grep -Fxq 'Selected: script/tests/direct-user.test.sh' <<<"$out" \
    || fail "case42 lib py named by a test must select that test: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case42 directly referenced lib py must not fall back: $out"
  ok "case42 script/lib python helpers map by name and reference, else the full suite"
}

case42_lib_py_maps_or_falls_back

# #3484: .claude/bin/*.test.py is selected on source touch, test touch, and full suite, and runs cleanly.
case43_agent_team_bin_test_py() {
  local out fixture rc

  out=$(list_selector_output templates/agent-team/.claude/bin/env-peek.py)
  grep -Fxq 'Selected: templates/agent-team/.claude/bin/env-peek.test.py' <<<"$out" \
    || fail "case43 env-peek.py must select env-peek.test.py: $out"
  grep -Fxq 'Selected: script/tests/env-peek.test.sh' <<<"$out" \
    || fail "case43 env-peek.py must still select env-peek.test.sh: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case43 env-peek.py must not fall back: $out"

  out=$(list_selector_output templates/agent-team/.claude/bin/env-peek.test.py)
  grep -Fxq 'Selected: templates/agent-team/.claude/bin/env-peek.test.py' <<<"$out" \
    || fail "case43 env-peek.test.py must select itself: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case43 env-peek.test.py must not fall back: $out"

  out=$(list_selector_output script/unmapped-helper.sh)
  grep -Fxq 'Selected: templates/agent-team/.claude/bin/env-peek.test.py' <<<"$out" \
    || fail "case43 full suite must include env-peek.test.py: $out"

  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" templates/agent-team/.claude/bin/env-peek.test.py 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case43 running env-peek.test.py through selector failed (exit $rc): $out"
  grep -Fq 'unsupported test type' <<<"$out" && fail "case43 env-peek.test.py reported unsupported test type: $out"
  grep -Eq 'Ran [1-9][0-9]* tests?' <<<"$out" || fail "case43 env-peek.test.py did not execute unittest cases: $out"

  # Negative path: a .claude/bin file with no .test.py beside it selects what it selects today with no error.
  rc=0
  out=$(list_selector_output templates/agent-team/.claude/bin/state-of-play.sh) || rc=$?
  [ "$rc" -eq 0 ] || fail "case43 state-of-play.sh failed (exit $rc): $out"
  grep -Fxq 'Selected: script/tests/state-of-play.test.sh' <<<"$out" \
    || fail "case43 state-of-play.sh must still select state-of-play.test.sh: $out"
  grep -Fq 'state-of-play.test.py' <<<"$out" \
    && fail "case43 state-of-play.sh must not select nonexistent test.py: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case43 state-of-play.sh must not fall back: $out"

  fixture=$(mktemp -d)
  trap 'rm -rf "$fixture"' RETURN
  mkdir -p "$fixture/templates/agent-team/.claude/bin" "$fixture/script/tests"
  printf '#!/usr/bin/env python3\n' >"$fixture/templates/agent-team/.claude/bin/other-helper.py"
  printf '#!/usr/bin/env bash\necho ok\n' >"$fixture/script/tests/other-helper.test.sh"
  rc=0
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only \
    templates/agent-team/.claude/bin/other-helper.py 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "case43 bin helper without .test.py failed (exit $rc): $out"
  grep -Fxq 'Selected: script/tests/other-helper.test.sh' <<<"$out" \
    || fail "case43 bin helper without .test.py must select its .test.sh: $out"
  grep -Fq 'other-helper.test.py' <<<"$out" \
    && fail "case43 bin helper without .test.py must not select missing .test.py: $out"
  grep -Fq 'Fallback:' <<<"$out" && fail "case43 bin helper without .test.py must not fall back: $out"
  ok "case43 .claude/bin/*.test.py maps, runs, joins full suite, and skips missing siblings"
}

case43_agent_team_bin_test_py

# #3492: pm-skill-wiring.test.sh caps the size of four role files and support-bot-core.md, so a change to one must run it.
case44_capped_files_select_size_test() {
  local out role t
  for role in elon support-csm sales-marketing muggle; do
    out=$(list_selector_output "templates/agent-team/.claude/agents/$role.md")
    for t in pm-skill-wiring role-word-budget release-guard-rules template-doc-claims; do
      grep -Fxq "Selected: script/tests/$t.test.sh" <<<"$out" || fail "case44 $role.md must select $t.test.sh: $out"
    done
    grep -Fq 'Fallback:' <<<"$out" && fail "case44 $role.md must not fall back: $out"
  done
  out=$(list_selector_output docs/agents/support-bot-core.md)
  for t in pm-skill-wiring role-word-budget; do
    grep -Fxq "Selected: script/tests/$t.test.sh" <<<"$out" || fail "case44 support-bot-core.md must select $t.test.sh: $out"
  done
  grep -Fq 'Fallback:' <<<"$out" && fail "case44 support-bot-core.md must not fall back: $out"

  out=$(list_selector_output docs/agents/labels.md)
  t=$(grep '^Selected: ' <<<"$out" | grep -Ev '/(no-project-names|script-docs-coverage)\.test\.sh$' || true)
  [ -z "$t" ] || fail "case44 a doc with no test must select only the always-run guards, got $t"
  ok "case44 capped role files and support-bot-core.md select the size test"
}

case44_capped_files_select_size_test

# #3492: script/foo.py also runs its script/tests/foo-*.test.py files.
case45_script_py_selects_suffixed_test_py() {
  local out f fixture seen=0
  out=$(list_selector_output script/fleet-watch.py)
  for f in "$root"/script/tests/fleet-watch-*.test.py; do
    [ -e "$f" ] || continue
    seen=$((seen + 1))
    grep -Fxq "Selected: script/tests/$(basename "$f")" <<<"$out" \
      || fail "case45 fleet-watch.py must select $(basename "$f"): $out"
  done
  [ "$seen" -gt 0 ] || fail "case45 found no fleet-watch-*.test.py file"
  only_fleet_watch_selected "$out" "case45 fleet-watch.py"

  fixture=$tmp/case45
  mkdir -p "$fixture/script/tests"
  printf 'print("ok")\n' | tee "$fixture/script/tests/foo.test.py" "$fixture/script/tests/foo-part.test.py" \
    >"$fixture/script/tests/foobar-part.test.py"
  out=$(SELECT_SCRIPT_TESTS_ROOT="$fixture" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$root/script/select-changed-script-tests.sh" --list-only script/foo.py 2>&1)
  grep -Fxq 'Selected: script/tests/foo-part.test.py' <<<"$out" || fail "case45 foo.py must select foo-part.test.py: $out"
  grep -Fq 'foobar-part.test.py' <<<"$out" && fail "case45 foo.py must not select foobar-part.test.py: $out"
  ok "case45 a script selects its suffixed .test.py files and no other script's"
}

case45_script_py_selects_suffixed_test_py

# #3558: owner-decisions-rules.test.sh reads architect-pm.md and elon.md, so a change to either must run it.
case46_owner_decisions_roles_select_rules_test() {
  local out role t f
  for role in architect-pm elon; do
    out=$(list_selector_output "templates/agent-team/.claude/agents/$role.md")
    for t in owner-decisions-rules role-word-budget release-guard-rules template-doc-claims no-project-names script-docs-coverage; do
      grep -Fxq "Selected: script/tests/$t.test.sh" <<<"$out" || fail "case46 $role.md must select $t.test.sh: $out"
    done
    for f in "$root"/script/tests/agent-team-cases-*.test.sh; do
      [ -e "$f" ] || continue
      grep -Fxq "Selected: script/tests/$(basename "$f")" <<<"$out" || fail "case46 $role.md must still select $(basename "$f"): $out"
    done
    grep -Fq 'Fallback:' <<<"$out" && fail "case46 $role.md must not fall back: $out"
  done
  out=$(list_selector_output templates/agent-team/.claude/agents/elon.md)
  grep -Fxq 'Selected: script/tests/pm-skill-wiring.test.sh' <<<"$out" \
    || fail "case46 elon.md must still select pm-skill-wiring.test.sh: $out"

  # Negative paths: another role file and a doc with no test of its own select nothing new.
  out=$(list_selector_output templates/agent-team/.claude/agents/release-manager.md)
  grep -Fq 'owner-decisions-rules.test.sh' <<<"$out" \
    && fail "case46 release-manager.md must not select owner-decisions-rules.test.sh: $out"
  out=$(list_selector_output docs/agents/labels.md)
  t=$(grep '^Selected: ' <<<"$out" | grep -Ev '/(no-project-names|script-docs-coverage)\.test\.sh$' || true)
  [ -z "$t" ] || fail "case46 a doc with no test must select only the always-run guards, got $t"
  ok "case46 architect-pm.md and elon.md select owner-decisions-rules.test.sh and keep existing tests"
}

case46_owner_decisions_roles_select_rules_test

# #3603: pm-skill-wiring.test.sh checks rules in five more team files, so changes to any of them must run it.
case47_pm_skill_wiring_files_select_wiring_test() {
  local out path t f
  out=$(list_selector_output templates/agent-team/.claude/agents/architect-pm.md)
  for t in pm-skill-wiring owner-decisions-rules role-word-budget release-guard-rules template-doc-claims no-project-names script-docs-coverage; do
    grep -Fxq "Selected: script/tests/$t.test.sh" <<<"$out" \
      || fail "case47 architect-pm.md must select $t.test.sh: $out"
  done
  for f in "$root"/script/tests/agent-team-cases-*.test.sh; do
    [ -e "$f" ] || continue
    grep -Fxq "Selected: script/tests/$(basename "$f")" <<<"$out" \
      || fail "case47 architect-pm.md must still select $(basename "$f"): $out"
  done
  grep -Fq 'Fallback:' <<<"$out" && fail "case47 architect-pm.md must not fall back: $out"

  for path in \
    templates/agent-team/docs/agents/architect-pm-work.md \
    templates/agent-team/docs/agents/elon-dispatch.md \
    templates/agent-team/docs/agents/triage-worker-brief.md \
    templates/agent-team/docs/agents/fail-to-pm-brief.md; do
    out=$(list_selector_output "$path")
    for t in pm-skill-wiring check-agent-guide role-word-budget release-guard-rules template-doc-claims no-project-names script-docs-coverage; do
      grep -Fxq "Selected: script/tests/$t.test.sh" <<<"$out" \
        || fail "case47 $path must select $t.test.sh: $out"
    done
    for f in "$root"/script/tests/agent-team-cases-*.test.sh; do
      [ -e "$f" ] || continue
      grep -Fxq "Selected: script/tests/$(basename "$f")" <<<"$out" \
        || fail "case47 $path must still select $(basename "$f"): $out"
    done
    grep -Fq 'Fallback:' <<<"$out" && fail "case47 $path must not fall back: $out"
  done

  # Negative paths: team files that pm-skill-wiring.test.sh does not read must not select it.
  for path in \
    templates/agent-team/.claude/agents/release-manager.md \
    templates/agent-team/docs/agents/team.md; do
    out=$(list_selector_output "$path")
    grep -Fq 'pm-skill-wiring.test.sh' <<<"$out" \
      && fail "case47 $path must not select pm-skill-wiring.test.sh: $out"
    grep -Fq 'Fallback:' <<<"$out" && fail "case47 $path must not fall back: $out"
  done
  ok "case47 all five team files select pm-skill-wiring.test.sh and unrelated team files do not"
}

case47_pm_skill_wiring_files_select_wiring_test
