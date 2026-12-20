#!/usr/bin/env bash
# Self-regression guard for CI performance optimizations (#2757).
# Checks all 4 CI speed invariants and runs negative mutation tests to prove every guard catches regressions.
set -euo pipefail
unset SELECT_SCRIPT_TESTS_SHARD

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok $*"; }

# Verify all 4 CI performance invariants against the given workflow, selector, and shellcheck files.
verify_ci_perf() {
  local wf=$1 selector=$2 sc=$3

  # 1. Explicit mappings for review-prompt.txt and .agents/head-checks.conf, preserving global fallback.
  local out
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$selector" --list-only script/review-prompt.txt 2>&1) || { echo "selector failed for review-prompt.txt"; return 1; }
  if grep -Fq 'Fallback:' <<<"$out"; then
    echo "review-prompt.txt fell back to full suite"
    return 1
  fi
  grep -Fxq 'Selected: script/tests/pr-review.test.sh' <<<"$out" || {
    echo "review-prompt.txt did not select pr-review.test.sh"
    return 1
  }

  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$selector" --list-only .agents/head-checks.conf 2>&1) || { echo "selector failed for head-checks.conf"; return 1; }
  if grep -Fq 'Fallback:' <<<"$out"; then
    echo ".agents/head-checks.conf fell back to full suite"
    return 1
  fi
  grep -Fxq 'Selected: script/tests/head-checks.test.sh' <<<"$out" || {
    echo ".agents/head-checks.conf did not select head-checks.test.sh"
    return 1
  }
  grep -Fq 'check-pipeline-regression*.test.sh' "$selector" || {
    echo ".agents/head-checks.conf missing check-pipeline-regression*.test.sh mapping"
    return 1
  }
  out=$(SELECT_SCRIPT_TESTS_ROOT="$root" SELECT_SCRIPT_TESTS_SKIP=/dev/null \
    bash "$selector" --list-only script/unmapped-helper.sh 2>&1) || { echo "selector failed for unmapped-helper.sh"; return 1; }
  grep -Fq 'Fallback: script/unmapped-helper.sh -> full suite' <<<"$out" || {
    echo "global fallback broken for unmapped scripts"
    return 1
  }

  # 2. Slowest tests listed in SELECT_SCRIPT_TESTS_FIRST, 4-shard matrix, and preserved 'script-tests' summary job.
  local wf_first t
  wf_first=$(sed -n "s/^ *SELECT_SCRIPT_TESTS_FIRST: '\(.*\)'$/\1/p" "$wf" | head -n 1)
  [ -n "$wf_first" ] || { echo "missing SELECT_SCRIPT_TESTS_FIRST in workflow"; return 1; }
  for t in \
    worker-startup.test.sh \
    worker-startup-route-1.test.sh \
    fleet-toolchain-check.test.sh \
    ship.test.sh \
    elon-startup-coordinator.test.sh \
    worker-startup-route-2.test.sh \
    wrap-up-guards.test.sh \
    wrap-up-fleet-release.test.sh \
    wrap-up.test.sh \
    elon-startup-jobs.test.sh; do
    if ! grep -Fq "$t" <<<"$wf_first"; then
      echo "SELECT_SCRIPT_TESTS_FIRST missing slow test: $t"
      return 1
    fi
  done
  grep -Eq 'shard: \[1, 2, 3, 4\]' "$wf" || { echo "missing 4-shard matrix in workflow"; return 1; }
  grep -Fq 'SELECT_SCRIPT_TESTS_SHARD: ${{ matrix.shard }}/4' "$wf" || { echo "missing SELECT_SCRIPT_TESTS_SHARD in workflow"; return 1; }
  grep -Eq '^  script-tests:$' "$wf" || { echo "missing required script-tests summary job"; return 1; }
  awk '
    /^  script-tests:$/ { in_job=1; next }
    in_job && /^  [a-zA-Z0-9_-]+:$/ { exit }
    in_job { print }
  ' "$wf" >"$tmp/summary-job.yml"
  grep -Fq 'needs: [script-tests-shard]' "$tmp/summary-job.yml" || { echo "script-tests summary job must need script-tests-shard"; return 1; }
  grep -Fq 'if: always()' "$tmp/summary-job.yml" || { echo "script-tests summary job must run with if: always()"; return 1; }

  # 3. ShellCheck skips apt-get when preinstalled, keeps 'shellcheck' job name, and runs parallel xargs -P 4.
  grep -Eq '^  shellcheck:$' "$wf" || { echo "missing required shellcheck job"; return 1; }
  awk '
    /^  shellcheck:$/ { in_job=1; next }
    in_job && /^  [a-zA-Z0-9_-]+:$/ { exit }
    in_job { print }
  ' "$wf" >"$tmp/shellcheck-job.yml"
  if grep -Fq 'apt-get' "$tmp/shellcheck-job.yml"; then
    grep -Fq 'command -v shellcheck' "$tmp/shellcheck-job.yml" || {
      echo "shellcheck job runs apt-get without checking command -v shellcheck first"
      return 1
    }
    local cmd_line apt_line
    cmd_line=$(grep -n 'command -v shellcheck' "$tmp/shellcheck-job.yml" | head -n 1 | cut -d: -f1)
    apt_line=$(grep -n 'apt-get' "$tmp/shellcheck-job.yml" | head -n 1 | cut -d: -f1)
    [ "$cmd_line" -lt "$apt_line" ] || {
      echo "shellcheck job checks command -v shellcheck after apt-get"
      return 1
    }
  fi
  grep -Eq 'xargs .*-P[[:space:]]*4' "$sc" || { echo "shellcheck-dotfiles.sh must run parallel xargs -P 4"; return 1; }

  # 4. Cold-start waste: fetch-depth: 2 on pull_request and conditional setup-bun.
  grep -Eq "fetch-depth:.*pull_request.*2" "$wf" || { echo "workflow must use fetch-depth 2 on pull_request"; return 1; }
  if grep -Eq 'uses: oven-sh/setup-bun' "$wf"; then
    awk '
      /uses: oven-sh\/setup-bun/ {
        if (prev !~ /^[[:space:]]+if:/) { bad=1 }
      }
      { prev=$0 }
      END { exit bad ? 1 : 0 }
    ' "$wf" || { echo "oven-sh/setup-bun must be gated with an if: condition"; return 1; }
  fi
  return 0
}

expect_mutation_fails() {
  local label=$1 expected=$2 wf=$3 selector=$4 sc=$5 msg
  if msg=$(verify_ci_perf "$wf" "$selector" "$sc" 2>&1); then
    fail "negative mutation did NOT fail: $label"
  fi
  grep -Fq "$expected" <<<"$msg" || fail "negative mutation ($label) failed for unexpected reason: $msg"
  ok "mutation caught ($label): $msg"
}

real_wf="$root/.github/workflows/checks.yml"
real_sel="$root/script/select-changed-script-tests.sh"
real_sc="$root/script/shellcheck-dotfiles.sh"

# Baseline: real repo must pass all 4 invariants.
verify_ci_perf "$real_wf" "$real_sel" "$real_sc" || fail "baseline repo failed CI perf guards"
ok "baseline repository satisfies all 4 CI performance invariants"

# Negative mutation 1a: drop review-prompt.txt mapping.
cp "$real_sel" "$tmp/sel-no-review.sh"
sed -i.bak '/add_glob_under_root "script\/tests\/pr-review\*\.test\.sh"/d' "$tmp/sel-no-review.sh"
expect_mutation_fails "drop review-prompt.txt mapping" "review-prompt.txt fell back" "$real_wf" "$tmp/sel-no-review.sh" "$real_sc"

# Negative mutation 1b: drop .agents/head-checks.conf mapping.
cp "$real_sel" "$tmp/sel-no-head.sh"
sed -i.bak '/add_glob_under_root "script\/tests\/head-checks\*\.test\.sh"/d; /add_glob_under_root "script\/tests\/check-pipeline-regression\*\.test\.sh"/d' "$tmp/sel-no-head.sh"
expect_mutation_fails "drop head-checks.conf mapping" ".agents/head-checks.conf fell back" "$real_wf" "$tmp/sel-no-head.sh" "$real_sc"

# Negative mutation 2a: drop slowest test from SELECT_SCRIPT_TESTS_FIRST.
cp "$real_wf" "$tmp/wf-no-slow.yml"
sed -i.bak 's|script/tests/fleet-toolchain-check\.test\.sh ||' "$tmp/wf-no-slow.yml"
expect_mutation_fails "drop slow test from SELECT_SCRIPT_TESTS_FIRST" "fleet-toolchain-check.test.sh" "$tmp/wf-no-slow.yml" "$real_sel" "$real_sc"

# Negative mutation 2b: drop if: always() from script-tests summary job.
cp "$real_wf" "$tmp/wf-no-always.yml"
sed -i.bak '/^    if: always()$/d' "$tmp/wf-no-always.yml"
expect_mutation_fails "drop if: always() from script-tests summary job" "if: always()" "$tmp/wf-no-always.yml" "$real_sel" "$real_sc"

# Negative mutation 2c: drop SELECT_SCRIPT_TESTS_SHARD.
cp "$real_wf" "$tmp/wf-no-shard.yml"
sed -i.bak '/SELECT_SCRIPT_TESTS_SHARD:/d' "$tmp/wf-no-shard.yml"
expect_mutation_fails "drop SELECT_SCRIPT_TESTS_SHARD" "SELECT_SCRIPT_TESTS_SHARD" "$tmp/wf-no-shard.yml" "$real_sel" "$real_sc"

# Negative mutation 3a: reintroduce unconditional apt-get install shellcheck.
cp "$real_wf" "$tmp/wf-uncond-apt.yml"
python3 - "$tmp/wf-uncond-apt.yml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """        run: |
          if command -v shellcheck >/dev/null 2>&1; then
            shellcheck --version | head -n 2
          else
            sudo apt-get update -qq && sudo apt-get install -y -qq shellcheck
          fi"""
new = "        run: sudo apt-get update -qq && sudo apt-get install -y -qq shellcheck"
assert old in s, "expected conditional shellcheck block"
open(p, "w").write(s.replace(old, new, 1))
PY
expect_mutation_fails "unconditional apt-get install shellcheck" "command -v shellcheck" "$tmp/wf-uncond-apt.yml" "$real_sel" "$real_sc"

# Negative mutation 3b: drop parallel xargs -P 4 from shellcheck-dotfiles.sh.
cp "$real_sc" "$tmp/sc-serial.sh"
sed -i.bak 's/ -P 4//' "$tmp/sc-serial.sh"
expect_mutation_fails "serial shellcheck without -P 4" "xargs -P 4" "$real_wf" "$real_sel" "$tmp/sc-serial.sh"

# Negative mutation 4a: revert fetch-depth to unconditional 0.
cp "$real_wf" "$tmp/wf-depth-0.yml"
sed -i.bak 's/fetch-depth: .*/fetch-depth: 0/' "$tmp/wf-depth-0.yml"
expect_mutation_fails "unconditional fetch-depth 0" "fetch-depth 2" "$tmp/wf-depth-0.yml" "$real_sel" "$real_sc"

# Negative mutation 4b: remove if: condition from oven-sh/setup-bun.
cp "$real_wf" "$tmp/wf-uncond-bun.yml"
sed -i.bak "/steps.detect.outputs.needs_bun == 'true'/d" "$tmp/wf-uncond-bun.yml"
expect_mutation_fails "unconditional setup-bun" "oven-sh/setup-bun must be gated" "$tmp/wf-uncond-bun.yml" "$real_sel" "$real_sc"

echo "PASS: all CI performance guards and 9 negative mutation tests passed"
