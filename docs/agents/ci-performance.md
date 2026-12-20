# CI Performance Targets and Guards

This document records the measured baseline, duration SLO targets, optimizations, and self regression guards for `.github/workflows/checks.yml`.

## Measured baseline (2026-12-20)

From GitHub Actions runs 50614412865 and 50616365969:

| Job | Baseline duration | Primary waste |
|-----|-------------------|---------------|
| `shellcheck` | 28s to 38s | Unconditional `sudo apt-get update && install shellcheck` (20s to 25s) and single threaded scan |
| `script-tests` (scoped) | 1m0s | Unconditional `fetch-depth: 0` and `oven-sh/setup-bun` on every run |
| `script-tests` (full suite fallback) | 15m8s | Unnecessary full suite triggers, missing slow tests in `SELECT_SCRIPT_TESTS_FIRST`, single runner execution (228 tests, 1,681 test seconds; top 6 files took 989s or 59%) |

Slowest 6 test files in the baseline:

1. `script/tests/worker-startup.test.sh` (214s)
2. `script/tests/worker-startup-route-1.test.sh` (196s)
3. `script/tests/fleet-toolchain-check.test.sh` (171s)
4. `script/tests/ship.test.sh` (155s)
5. `script/tests/elon-startup-coordinator.test.sh` (151s)
6. `script/tests/worker-startup-route-2.test.sh` (102s)

## Duration SLO targets

| Check | Target duration |
|-------|-----------------|
| `shellcheck` | `<= 15s` |
| `script-tests` (scoped PR) | `<= 180s` |
| `script-tests` (full suite) | `<= 300s` |

## Implemented optimizations (#2757)

1. **Explicit selector mappings (`script/select-changed-script-tests.sh`)**: `script/review-prompt.txt` maps to `script/tests/pr-review*.test.sh`, and `.agents/head-checks.conf` maps to `script/tests/head-checks*.test.sh` plus `script/tests/check-pipeline-regression*.test.sh`. Unknown scripts under `script/*` still fall back safely to the full suite.
2. **Balanced 4 shard execution and slow test ordering**: `SELECT_SCRIPT_TESTS_FIRST` lists the 10 slowest tests in heaviest first order (plus existing `checks-local.sh` entries). `script/select-changed-script-tests.sh` orders matched globs in that exact sequence before applying round robin sharding (`SELECT_SCRIPT_TESTS_SHARD=i/N`). When total selected tests are 8 or fewer, only shard 1 executes them while shards 2 through 4 exit 0 immediately without setting up Python or Bun. A lightweight `script-tests` summary job (`needs: [script-tests-shard]`, `if: always()`) preserves the exact required status check name for branch protection and `ship.sh`.
3. **Fast parallel ShellCheck (`script/shellcheck-dotfiles.sh` and `checks.yml`)**: The workflow checks `command -v shellcheck` before calling `apt-get`, and `script/shellcheck-dotfiles.sh` runs `xargs -0 -P 4` over the exact same file list. Failure markers in a temporary file preserve non zero exit codes on both macOS BSD `xargs` and Linux GNU `xargs`.
4. **Lower cold start overhead**: `actions/checkout@v7` uses `fetch-depth: 2` on `pull_request` events and keeps `fetch-depth: 0` on `push`. `oven-sh/setup-bun@v2` runs only when a changed file or selected test uses `bun`, `team-audit`, `prepend-recent-change`, or `.ts`.

## Self regression guard

`script/tests/check-ci-perf-guards.test.sh` enforces all four invariants above, verifies that required check names (`script-tests` and `shellcheck`) stay intact, and runs 9 negative mutation tests to prove every guard catches regressions. It runs automatically in CI whenever `.github/workflows/checks.yml`, `script/shellcheck-dotfiles.sh`, or `script/select-changed-script-tests.sh` changes.

## Verification commands

```bash
bash script/tests/select-changed-script-tests.test.sh
bash script/tests/check-ci-perf-guards.test.sh
bash script/shellcheck-dotfiles.sh
```
