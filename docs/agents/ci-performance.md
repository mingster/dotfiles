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

1. **Explicit selector mappings (`script/select-changed-script-tests.sh`)**: `script/review-prompt.txt` maps to `script/tests/pr-review*.test.sh`, and `.agents/head-checks.conf` maps to `script/tests/head-checks*.test.sh` plus `script/tests/check-pipeline-regression*.test.sh`. A helper under `script/lib/*.py` maps the same way as `script/lib/*.sh`: tests named after the helper, tests that name the file (`lib/<name>.py` or `<name>.py`), and tests reached through `script/tests/lib`. When none of those match, the selector still falls back to the full suite. Unknown scripts under `script/*` still fall back safely to the full suite.
2. **Balanced 8 shard execution and slow test ordering**: `SELECT_SCRIPT_TESTS_FIRST` lists the slowest tests in groups of 8, one test per shard. The first group is the 8 heaviest, and later groups give the lightest tests to the busiest shard (#2894, average times of 4 full runs on 2026-12-23). Two full runs with 8 shards took 249s and 268s, down from 404s to 526s in recent runs with 4. `worker-startup.test.sh` alone takes about 232s, so more shards will not go much lower until that file is split. `script/select-changed-script-tests.sh` orders matched globs in that exact sequence before applying round robin sharding (`SELECT_SCRIPT_TESTS_SHARD=i/N`). When total selected tests are 8 or fewer, only shard 1 executes them while shards 2 through 8 exit 0 immediately without setting up Python or Bun. A lightweight `script-tests` summary job (`needs: [script-tests-shard]`, `if: always()`) preserves the exact required status check name for branch protection and `ship.sh`.
3. **Fast parallel ShellCheck (`script/shellcheck-dotfiles.sh` and `checks.yml`)**: The workflow checks `command -v shellcheck` before calling `apt-get`, and `script/shellcheck-dotfiles.sh` runs `xargs -0 -P 4` over the exact same file list. Failure markers in a temporary file preserve non zero exit codes on both macOS BSD `xargs` and Linux GNU `xargs`. It passes `--extended-analysis=false` when the installed ShellCheck has that flag (0.10.0 and later), which cuts the scan time by about half (#3017). The cost is one error level check: SC2218 (function called before it is defined) no longer fails the run. To look for it by hand, run `shellcheck -x --severity=error <file>`.
4. **Lower cold start overhead**: `oven-sh/setup-bun@v2` runs only when a changed file or selected test uses `bun`, `team-audit`, `prepend-recent-change`, or `.ts`. `actions/checkout@v7` intentionally keeps `fetch-depth: 0` because `script/tests/ship.test.sh` requires `origin/main`, `script/tests/agent-team-project-gaps.test.sh` walks `git log` history for `templates/agent-team/.claude/model-routing.md`, and `script/tests/no-project-names.test.sh` needs `origin/main` and full PR commit history for commit message leak scanning (shallow depth 2 silently skips that check).

## Split outlier test files (#2900)

A shard can never finish before its longest test file. These three suites are now 9 files. Each file runs alone, and the shared setup of a suite is in `script/tests/lib/<suite>-fixture.sh`.

| Suite | Files | Cases before | Cases after |
|-------|-------|--------------|-------------|
| `fleet-toolchain-check` | `fleet-toolchain-check.test.sh`, `fleet-toolchain-check-probe.test.sh`, `fleet-toolchain-check-orca-daemon.test.sh`, `fleet-toolchain-check-verdict.test.sh` | 395 | 395 (99, 104, 166, 26) |
| `ship` | `ship.test.sh`, `ship-verdicts.test.sh`, `ship-generated-copies.test.sh` | 270 | 270 (144, 79, 47) |
| `team-audit` | `team-audit.test.sh`, `team-audit-regressions.test.sh` | 146 | 146 (109, 37) |

The counts are from a Mac. The fleet suite has 4 cases that do not run on the Linux runner, so CI shows 391 before and after.

Times in CI, one run each: 51515822151 (full run on main, before) and 51522063630 (pull request, after).

| Suite | Before | After, each file |
|-------|--------|------------------|
| `fleet-toolchain-check` | 166s | 54s, 27s, 63s, 55s |
| `ship` | 127s | 73s, 57s, 45s |
| `team-audit` | 160s | 76s, 71s |

The split alone does not bring a full run under 150s. In run 51515822151 three other files took longer than that: `test_guard_bash.py` (217s), `worker-startup.test.sh` (189s) and `worker-startup-route-2.test.sh` (176s). The new files are not in `SELECT_SCRIPT_TESTS_FIRST`, so the selector shares them out with the rest.

### `worker-startup-route-1` (#3020)

`worker-startup-route-1.test.sh` took 204s, 220s and 275s in three full runs on main (51838059547, 51854831366, 51848077614). Its 242 checks are now in 5 files. The cases moved unchanged, and each file sets up its own stubs.

| File | Covers | Checks |
|------|--------|--------|
| `worker-startup-route-1.test.sh` | Effort forwarding, builder refusals and overrides, merged, delivered and overlapping issues | 55 |
| `worker-startup-route-3.test.sh` | Issue claims, Strong and medium picks | 40 |
| `worker-startup-route-4.test.sh` | Builder order, `size:L` and unreadable labels, a start without `--from` | 34 |
| `worker-startup-route-5.test.sh` | Grok starts, antigravity sign-in and empty prompt screens | 79 |
| `worker-startup-route-6.test.sh` | Symlinked repo, fleet pull TTL, signed-in admin briefs | 34 |

All 5 are in `SELECT_SCRIPT_TESTS_FIRST`, each on its own shard. An entry's position picks its shard, so adding one in the middle moves every later entry. Check the time of each shard before you add one. `script/tests/select-changed-script-tests.test.sh` fails when a `worker-startup-route-*.test.sh` file is missing from the list.

Rules for a new part:

1. Name it `script/tests/<suite>-<part>.test.sh`. The selector then runs it for every change to `script/<suite>.sh`.
2. The selector also picks tests by the file names they contain. When a case moves, check that a change to each file it covers still selects its new home. `script/pr-body-gate.py` selects only `ship.test.sh`, and `script/team-audit-metrics.ts` selects only `team-audit.test.sh`, so their cases stay there.
3. A file that sets `HOME` must source `script/tests/lib/asdf-pin.sh` itself. `script/tests/asdf-pin-coverage.test.sh` does not look inside the shared setup.

## Pipeline speed and churn checks (#3012)

`script/check-pipeline-sla.py --check` reports three checks over all configured repos. It looks at open PRs that are not drafts and at PRs merged in the last 24 hours. All three are P1.

| Check | Alerts when |
|-------|-------------|
| `size_s_review` | More than 1 in 5 (20%) of checked `size:S` PRs take more than 30 minutes from creation to merge (or to now, when still open). Exactly 1 in 5 passes. Late PRs still appear in the JSON and text reports when the check passes |
| `checks_latency` | The time from a push to `Checks: PASS` has a median over 6 minutes or a p95 over 12 minutes |
| `ci_churn` | Merged PRs average more than 2.0 Checks runs, or more than 25% of finished Checks runs were cancelled, or pushes after a head already had both `Checks: PASS` and `Review: PASS` exceed 2% of merged PRs. Exactly 2% passes. Those pushes still appear in the JSON and text reports when the check passes |

How the numbers are read:

1. Checks results come from GitHub Actions runs and from `Checks:` comments. When a PR has both, the larger count is used, so one run is not counted twice.
2. A median, p95, average or share (late `size:S` share, cancelled share, or pushes after a pass share) needs at least 5 samples before it can alert. The number and the individual late PRs or pushes are always reported.
3. A push after a `Review: FAIL` or `Verdict: FAIL` on the same head is a needed fix, not churn.
4. When a `size:S` PR waits only for the owner to merge it, the clock stops at its last receipt.
5. When GitHub does not return runs or commits for a repo, those values stay unknown and the other checks still run.
6. Latency is measured only when the push time and the first PASS are known. A run that was started again is left out, because GitHub keeps only the time of its last attempt.

### Review of a `size:S` PR over 30 minutes

`size_s_review` breaches when more than 1 in 5 (20%) of at least 5 checked `size:S` PRs take more than 30 minutes. At or below 1 in 5, or with fewer than 5 checked `size:S` PRs, the check passes, late PRs still appear in the report (first five in text output), and `--file-regressions` files nothing. On a breach, `--file-regressions` files one review issue on the first breach. Later slow PRs are added to the open issue as a comment, and a PR is reported once while it stays over the limit. Each entry has the minutes, commits, `Checks` comments, `Review` comments and Checks runs. The review answers three questions:

1. Performance: which stage took the time, and what makes it faster?
2. Guide tune-up: which guide, brief or role file was missing, wrong or too long?
3. Error check: which failed checks, failed reviews or repeated errors happened, and what stops them next time?

The issue repo is public, so the names of the other configured repos are replaced with `(another repository)` in issues and comments.

## Post-PASS push churn and slow `size:S` work

1. Once a PR head has both `Checks: PASS` and `Review: PASS`, do not push optional or non-blocking follow-ups. A new head voids both and queues CI again. Put the notes in the PR summary or handoff comment. Push only on `Review: FAIL`, failing checks or a merge conflict.
2. A `size:S` task or PR that takes more than 30 minutes gets a review on three axes: performance (CI queue, selector fallback, slow build or test), guide tune-up (stale doc paths, missing brief allowlist items, post-PASS churn) and error check (repeated tool errors, hook denials, flaky retries). The rule is in `templates/agent-team/docs/agents/team.md`, Worker time limits.

## Skip a head check before it waits (#3024)

End a line in a project's `.agents/head-checks.conf` with `# when:` and globs, and `script/head-checks.sh` runs it only when a changed file matches. Before this, a docs only PR could wait minutes for a slot, the browser port or the database host, and the step then found nothing to do.

```text
bun run build # when: web/*,package.json
bash bin/browser-tests.sh playwright # self-port # when: web/*
bash bin/head-checks-db.sh # db # when: web/prisma/*,web/src/*
```

1. With no match, the receipt shows `Skipped: no matching files changed`, `Result: exit 0` and `Duration: 0s`. The line takes no heavy-gate slot, browser port lock, database preflight or database host lock.
2. With a match, or with no filter, the line runs as before with the same locks and weight.
3. Globs are paths from the repo root, separated by commas. `*` also matches `/`, so `web/*` covers every file below `web/`. Letters, digits and `. _ / @ + - ( ) * ?` are allowed. For a folder such as `[id]`, write `?id?`.
4. The filter goes at the end of the line, before or after `# self-port` and `# db`.
5. An empty or malformed filter (`# when:`, `web/`, `/web/*`, an empty item between commas) fails the run before any line in the file starts. A valid glob with a misspelled folder name cannot be detected, so check the receipt after you add one.
6. List every path that can break the check, including the lockfile, shared packages and the check's own script.

## One worktree per head checks run (#3038)

`script/head-checks.sh` used to share a few fixed worktrees (`_checks`, `_checks-2`) behind `_checks*.lock` files, so a small PR could wait for a slow one before its first step. Each run now makes its own worktree and starts at once.

1. The worktree is `~/orca/workspaces/<repo>/_checks-run-<pid>-<rand>`. The run removes it when it ends, whether it passed, failed or was cancelled.
2. A killed run cannot clean up. The next run for the same repo removes every `_checks-run-*` folder whose process is gone. It never touches the folder of a live process, a symlink, or any other name.
3. Heavy steps still take turns through `heavy-gate.py`, and the browser port lock and the database host lock work as before. `HEAD_CHECKS_SLOTS` no longer has any effect.
4. Nothing in the worktree survives a run. A build cache such as `.next` starts empty each time.
5. Old `_checks` and `_checks-N` folders are not used any more, and this script does not delete them.

### Shared `node_modules` cache

A fresh worktree has no `node_modules`, so a passing run saves its copy for the next one. This applies when `.agents/head-checks.conf` has an `# app-dir: <dir>` line, or when the repo has a `bun.lock` at its root.

1. An entry is `~/orca/workspaces/<repo>/_checks-nm-cache/<app-dir>-<sha256 of bun.lock>`. It is written once, after a run that passed, and only when that run left `bun.lock` unchanged.
2. The next run with the same `bun.lock` clones the entry into its worktree with `cp -Rc` on macOS or `cp -a --reflink=auto` on Linux. Changes to the clone do not reach the entry. On a Linux file system without reflink support this is a full copy.
3. The two most recently used lockfiles are kept for each repo. Older entries are removed.
4. The log says `node_modules cache: hit`, `miss` or `clone failed`. After a miss or a failed clone the project's own install step does the work, so keep that step in the config.
5. Files a tool generates inside `node_modules`, such as a Prisma client, come from the run that saved the entry. Generate them again in a step when their source can change without `bun.lock`.
6. Set `HEAD_CHECKS_NM_CACHE=0` to neither read nor write the cache. If you suspect a bad entry, run once with this set and compare.

## Two database checkouts on the database host (#3039)

`HEAD_CHECKS_DB_SLOTS` (default `2`, a positive whole number) sets how many database steps can run on the database host at the same time. Slot 1 is the configured `head_checks_remote` `dir`, and the others are `<dir>-2`, `<dir>-3` and so on, created on first use. A run takes the first free slot and waits only when every slot is busy. The other slots go along as fallbacks, so two calling hosts that both pick slot 1 still run at the same time. Each slot has its own lock: `_db-<host>_<slot dir>.lock` on the calling host and `<slot dir>.lock` on the database host. When every slot stays busy past the wait limit, the run posts `Checks: INFRA` with `host busy`. A value such as `0` or `abc` stops the run before its first step. Set it to `1` when a project's database step uses a fixed database name or port, because two such steps cannot run together.

## Self regression guard

`script/tests/check-ci-perf-guards.test.sh` enforces the invariants above (conditional `setup-bun`, explicit mappings, 8 shard matrix with `SELECT_SCRIPT_TESTS_FIRST`, conditional `apt-get`, and parallel `xargs -P 4`), verifies that required check names (`script-tests` and `shellcheck`) stay intact, and runs 8 negative mutation tests to prove every guard catches regressions. It runs automatically in CI whenever `.github/workflows/checks.yml`, `script/shellcheck-dotfiles.sh`, or `script/select-changed-script-tests.sh` changes.

## Verification commands

```bash
bash script/tests/select-changed-script-tests.test.sh
bash script/tests/check-ci-perf-guards.test.sh
bash script/shellcheck-dotfiles.sh
python3 -m unittest script/tests/test_check_pipeline_sla.py
python3 script/check-pipeline-sla.py --check
```
