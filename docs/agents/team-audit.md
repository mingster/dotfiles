# Team Audit Usage

`script/team-audit.sh` runs deterministic checks across team files, records observations, prints the audit report, and safely auto-files repeated regressions under owner approved policy caps.

## Commands

```bash
# Run the six base checks on project roots (default: script/team-audit.local.conf)
~/dotfiles/script/team-audit.sh [<project-root> ...]

# Unified checks using fleet-watch repo_roots (falling back to team-audit.local.conf, always including mingster/dotfiles)
~/dotfiles/script/team-audit.sh --check [--config <path>] [--now <ISO>] [<project-root> ...]

# Unified checks plus metrics: problems, proposals, stage times, budget hit rate, worker starts per PR, durations, tier 0 audit
~/dotfiles/script/team-audit.sh --report [--config <path>] [--now <ISO>] [<project-root> ...]

# Auto-file eligible regressions under rate caps, cooldown, dedup, and 2-strike circuit breaker
~/dotfiles/script/team-audit.sh --auto-file [--dry-run] [--config <path>] [--now <ISO>] [--state-file <path>] [--issue-repo <owner/name>] [<project-root> ...]

# Record an observation in ${TEAM_AUDIT_LOG:-$HOME/agent-state/team-observations.tsv}
~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"
```

Exit 0 when clean, 1 on any finding (also for `--check` and `--report`), 2 on a usage error.

## Checks

Base mode runs `sync`, `budget`, `wording`, `skills` (frontmatter, skill lock, orca-team helpers, and every role `skills:` name), `labels` (an open `ready-for-agent` issue that also carries one of `CONFLICT_LABELS`), and `receipt` (role file commits after the `ROLE_RECEIPT_BASE` sha carry `Owner-approved:`). No base check polls upstream repositories. A failed gh call prints a `WARN` line, which the report lists as a gap.

`--check` (also run by `--report` and `--auto-file`) discovers repos from `repo_roots` in `FLEET_WATCH_CONFIG` (or `~/.claude/state/fleet-watch-elon.json`, then `~/.config/fleet-watch/config.json`), falls back to `script/team-audit.local.conf`, and always includes `mingster/dotfiles` (#2403). It adds nine checks:

1. `pipeline-regression`: runs `script/check-pipeline-regression.sh --root "$DOTFILES"`.
2. `agent-guide`: runs `script/check-agent-guide.sh` against `DOTFILES`, plus `--project` on projects that have `.claude/skills`.
3. `pipeline-sla`: runs `script/check-pipeline-sla.py --check --json` (or `--snapshot "$TEAM_AUDIT_SLA_SNAPSHOT"`), passing `--config` when discovered or provided and `--root <repo>=<path>` for each project root so the `backlog_floor` SLO stays active.
4. `ci-perf`: runs `script/check-ci-perf.py --check --json` (or `--snapshot "$TEAM_AUDIT_CI_PERF_SNAPSHOT"`), preserving each finding's severity (for example `P2` for `single_test_file_outlier`).
5. `runner-capability`: runs `script/lib/audit_runner_capability.py`, which reads the PR comments of each repo for the last 24 hours. When 2 or more `Checks: FAIL` receipts name the same missing capability (Playwright browser, tool, database host or Xcode), it reports one finding with the count, the linux and mac host split and the PRs. The receipt names what the runner lacks, not always what failed. A `gh` or API failure is a `WARN` (#2849).
6. `wrap-up`: runs `script/lib/audit_wrap_up.py`, which reads `~/.orca/logs/wrap-up-daily.log` and the free disk space of every host in `host_caps` of the fleet-watch config (or `TEAM_AUDIT_WRAP_UP_HOSTS`, space separated), over ssh for other hosts. It is P1 when the newest round failed, is over 16 hours old or missing, or the disk is under 100 GB (`TEAM_AUDIT_LOW_DISK_GB`) or the round reported `LOW_DISK`. A host that cannot be read is a `WARN`. Tests replace the read with `TEAM_AUDIT_WRAP_UP_PROBE` (#2898).
7. `fleet-health`: reads `~/.local/state/agent-team/fleet-health-daily.json`, which the `fleet-health-daily` automation writes at 04:00 (`TEAM_AUDIT_FLEET_HEALTH_JSON` names another file). Each P0 or P1 check of a host is one finding with the check, the level and the host. The detail stays in `fleet-health-daily.md` beside the JSON. A missing file, a file without the expected fields, or a report over 26 hours old is one P1 finding. P2 notes are not findings. With no `host_caps` in the fleet-watch config it is a `WARN`. The report exists only on the host that runs the automation, so run the audit on the coordinator (#2906).
8. `fleet-watch`: P1 when workers are live and the newest `pass ok` in the fleet-watch log is over 30 minutes old or missing. See [Live workers that nothing watches](fleet-operations.md#live-workers-that-nothing-watches) (#2999).
9. `stdin-scripts`: runs `script/lib/check-stdin-scripts.py` on every audited repository. See [Scripts that wait on stdin](fleet-operations.md#scripts-that-wait-on-stdin) (#2999).

Set `TEAM_AUDIT_SKIP_LIVE_CHECKS=1` to skip live `pipeline-sla`, `ci-perf`, `runner-capability`, `wrap-up`, `fleet-health`, `fleet-watch`, and `--auto-file` `tier0-audit` calls when no offline snapshot env var is given.

## Auto-file policy

`--auto-file` applies the owner approved defaults (Decisions 1 and 4, 2026.12.20):

1. Rate caps: at most 2 new `ready-for-agent` issues per 24h and 5 per 7d across all domains, applied to P2 and P3 findings. A P0 or P1 finding is always filed, even past a cap, and its log line says so. It still counts toward the caps, and rules 2 to 4 still apply to it (#2873).
2. Cooldown: 24h post close cooldown per regression fingerprint (checked against both local state and closed GitHub issues for regular and escalation titles).
3. Deduplication: skips filing when an open issue already exists for the fingerprint. Observation fingerprints use only the stable finding text (never date, count, or evidence).
4. Circuit breaker: 2-strike policy. The 3rd breach in 14 days stops `ready-for-agent` auto-filing for that fingerprint and escalates with `owner`. Strikes older than 14 days are pruned, and `circuit_broken` resets once active strikes drop below the threshold. Escalations do not consume the `ready-for-agent` rate caps. `sync` findings are exempt: drift is expected each time a template merges before a project syncs, so they keep filing `ready-for-agent` issues (one open at a time) and never go to the owner (#2951).
5. Auto-file domains: CI speed (`ci-perf`), PR and review velocity and backlog floor (`pipeline-sla`), static checks (`pipeline-regression`, `agent-guide`, `sync`, `budget`, `wording`, `skills`, `labels`), `tier0-audit` FAIL rate over the 5 percent bar, `runner-capability` (one issue per repo and missing capability), `fleet-health` (at most two open issues: one for unhealthy hosts, one for a missing, malformed or stale report; the text counts hosts per check and never names one, because this issue repo is public), and open observation log entries with count at least 2.
6. Digest only and `needs-elon` domains (never auto-filed with `ready-for-agent`): `receipt` findings, model-family verdict drops, architecture hot spots, `wrap-up` findings (they name hosts and this issue repo is public; `wrap-up.sh` opens its own issue in the private repo), `fleet-watch` findings (a person has to start the coordinator again), and `stdin-scripts` findings (they name files of the audited repositories).
7. Body validation and state safety: every generated issue body is checked with `script/brief-lint.sh --issue-body --labels ...` before `gh issue create` runs. State is stored atomically in `${TEAM_AUDIT_AUTO_FILE_STATE:-$HOME/.claude/state/team-audit-auto-file.json}`. Corrupt or unreadable state fails closed (exits non-zero without overwriting state). Pass `--dry-run` to preview actions without creating issues or modifying state.

## Receipt baseline

The `receipt` check reads only commits after `ROLE_RECEIPT_BASE`. When it is unset or empty, `script/team-audit.sh` uses `eabe2342 990a0bd26e dc9cfb01c`, the HEADs the owner reviewed on 2026.12.19 (#2697). Each repo uses the first sha it contains, and a repo with none reads commits since 2026.11.03. A value set in the environment replaces the default.

To bump it after an audit:

1. Have the owner review the receipt findings.
2. Take the `ROLE_RECEIPT_BASE="..."` line printed last by `team-audit.sh --report`.
3. In a PR, put those shas in the default in `script/team-audit.sh`, update this section, and update the tag name in `script/tests/team-audit.test.sh`.

## Observation TSV format

`--log` writes six tab separated columns (`date`, `finding`, `evidence`, `count`, `fix_ticket`, `status`). Logging an existing finding increments `count` and prints `promote: open a fix ticket for <finding>` once `count` reaches 2.

## Stage times and budget hit rate

`--report` runs `script/team-audit-metrics.ts --repo <owner/name>` per project with two gh calls (one GraphQL search for merged PRs, one `gh issue list`). It reads dispatch times from `${TEAM_AUDIT_DISPATCHES:-$HOME/agent-state/team-dispatches.tsv}` (columns `issue` and `dispatched_at`, header first, the earliest row per issue counts). Queue runs from `ready-for-agent` to spawn, build from dispatch to the first Checks result on the PR's first commit, merge from that result to merge. A PR with all four timestamps counts as fully verified.

The same report prints `Budget hit rate:` with `budget_hit_rate_S`, `budget_hit_rate_M`, and `budget_hit_rate_L`, followed by `Worker starts per PR:` with `worker_starts_per_pr_<s|m|l>_<median|p90|max|n>`. Missing values print `unknown`, never zero.

## Worker starts per PR

The same run prints `worker_starts_per_pr_<s|m|l>_<median|p90|max|n>`: worker starts per merged PR, grouped by the PR's `size:` label, else its closing issue's (no size label counts as M). A start is one row in the dispatch log keyed by the PR's closing issue or by the PR number (verifier rows often use the PR number), so builder, verifier, PR owner and rework starts all count. A PR with no log row under either number is left out of the sample, never counted as zero. The goal is two starts per PR (#2245).

Per host fleet metrics are out of scope for `script/team-audit-metrics.ts`.

## Start and fleet-pull durations

`--report` then prints the median, maximum and sample count of `duration_s` from the worker-startup durations log and the fleet pull after ship log (#1330). Off the coordinator host the local worker-startup log is empty, so it reads the coordinator's copy over ssh (`TEAM_AUDIT_COORDINATOR_HOST`, else `coordinator_host` in the ship config) and prints one line when that host is unreachable (#1641).

## Tier 0 audit

Last, `--report` runs `script/tier0-audit.py report --repo <owner/name>` per project: the tier 0 PRs picked for audit in the past two weeks, each Audit result, and the FAIL rate against the 5 percent bar (#1730). Pass `--enforce` to exit non-zero when at least 5 finished audits exist and the FAIL rate exceeds 5 percent (fewer than 5 finished audits exits 0 with an insufficient-samples notice).

## Quality SLOs

`script/check-quality-slo.py` (stdlib Python 3 only) reads an offline JSON snapshot via `--snapshot <file>` and prints human output or `--json`. Rates are fractions in `[0.0, 1.0]` matching `script/team-audit-metrics.ts`. It evaluates four `auto_file` SLOs (minimum sample size 5): `first_pass_checks_fail_rate` > 30 percent, `reopened_or_hotfix_rate` > 15 percent, `worker_starts_per_pr` > 3.0, and `tier0_audit_fail_rate` > 5 percent. It also evaluates `model_family_verdict_drop` as `digest_only` (per-model-family `first_pass_verdict_rate` drop of at least 20 percentage points vs 28-day baseline with n >= 6). Exit 0 when all `auto_file` SLOs pass or lack samples (even when `digest_only` breaches), 1 when any `auto_file` SLO breaches, and 2 on input errors.

## CI performance SLOs

`script/check-ci-perf.py` collects recent GitHub Actions workflow runs via `gh api` (default `mingster/dotfiles`, last 50 runs) or reads an offline JSON snapshot via `--snapshot`. It evaluates five SLOs with two window confirmation (7 day rolling median plus recent 5 runs) to suppress single run flakes: `shellcheck` p95 at or below 15s, scoped `script-tests` p95 at or below 180s, full suite `script-tests` p95 at or below 300s, PR full suite fallback rate at or below 25 percent (when sample is at least 5), and single test file outliers at or below 90s (when `Timed` lines are present). Run `--check` (exit 0 clean, 1 breach, 2 error) and `--json` for structured `FINDING` output consumable by `team-audit.sh`.

## Monotonic ratchets

`.agents/ratchets.json` stores numeric high water mark ceilings enforced by `script/check-ratchets.py` (Python 3 standard library only, no network or third party imports). Per owner decision 2026.12.31 (`#3405`), `monotonic_guard` was removed from `script/lib/protected-paths.sh`: edits to `.agents/ratchets.json`, `script/team-audit.sh`, `script/check-pipeline-regression.sh`, `script/check-pipeline-sla.py`, and guard tests merge through standard green Checks plus cross family `Review: PASS` and `Verdict: PASS` without an `Owner-approved:` trailer, while `owner_only_path` continues protecting security critical hooks, settings, `bin/owner-approve.sh`, `*.rules`, `script/lib/protected-paths.sh`, and `script/agent-hooks/guard.sh`. Keep `.agents/ratchets.json` free of volatile metadata such as timestamps so automated tightening PRs stay clean and diffable.

Initial baselines measured on 2026.12.20 after `#2758` (17 completed successful `checks.yml` runs and main run `50628712299`):

1. `ci_shellcheck_p95_seconds`: 30 (measured p95 27.0s, max 27.0s).
2. `ci_script_tests_p95_seconds`: 440 (measured shard wall clock span p95 396.0s).
3. `ci_checks_p95_seconds`: 460 (measured total workflow p95 414.0s).
4. `ci_slowest_test_file_seconds`: 250 (measured slowest test `script/tests/worker-startup.test.sh` at 223.0s).
5. `max_role_words`: 800 (measured max 762 words in `templates/agent-team/.claude/agents/sales-marketing.md`, matching the existing `team-audit.sh` budget).
6. `max_agent_guide_bytes`: 27500 (measured max 24752 bytes in `templates/agent-team/docs/agents/elon-dispatch.md`).
7. Giant script line count ceilings (rounded up with about 10 percent headroom): `script/fleet-watch.py` 17300 (measured 15694), `script/wrap-up.sh` 3850 (measured 3492), `script/worker-startup.sh` 3150 (measured 2854), `script/agent-team.sh` 2950 (measured 2667), and `script/usage-gate.py` 2350 (measured 2124).

```bash
# Check local metrics offline (CI metrics are skipped when no fixture is passed)
python3 script/check-ratchets.py --check

# Check against an offline metrics fixture JSON ({"metrics": {"name": value}})
python3 script/check-ratchets.py --check --metrics-json <path>

# Preview downward tightening proposals from a 14 day continuous history JSON
python3 script/check-ratchets.py --propose-tighten --history-json <path>

# Apply proposed tightenings atomically without ever loosening a ceiling
python3 script/check-ratchets.py --propose-tighten --history-json <path> --write
```

`--propose-tighten` requires at least 14 consecutive calendar days ending at the newest sample date in `--history-json` (`{"metrics": {"name": [{"date": "YYYY-MM-DD", "value": N}]}}`, or ISO `timestamp` instead of `date`). When every sample in that 14 day window is at or below 80 percent of the current ceiling (at least a 20 percent improvement), the script proposes a new ceiling set to the 14 day maximum plus 10 percent headroom rounded safely upward (integer ceil for integer ceilings, 0.01 ceil for fractional ceilings). Exit 0 when clean, 1 on any breach (printing exact metric name, measured value, and ceiling), and 2 on invalid usage, missing or malformed JSON, or invalid measurements.
