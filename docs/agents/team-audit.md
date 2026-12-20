# Team Audit Usage

`script/team-audit.sh` runs six deterministic checks across team files, records observations, and prints the audit report.

## Commands

```bash
# Run the six checks on project roots (default: script/team-audit.local.conf)
~/dotfiles/script/team-audit.sh [<project-root> ...]

# Checks plus metrics: problems, proposals, stage times, start and fleet-pull durations, tier 0 audit
~/dotfiles/script/team-audit.sh --report [<project-root> ...]

# Record an observation in ${TEAM_AUDIT_LOG:-$HOME/agent-state/team-observations.tsv}
~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"
```

Exit 0 when clean, 1 on any finding (also for `--report`), 2 on a usage error.

## Checks

`sync`, `budget`, `wording`, `skills` (frontmatter, skill lock, orca-team helpers, and every role `skills:` name), `labels` (an open `ready-for-agent` issue that also carries one of `CONFLICT_LABELS`), and `receipt` (role file commits after the `ROLE_RECEIPT_BASE` sha carry `Owner-approved:`). No check polls upstream repositories. A failed gh call prints a `WARN` line, which the report lists as a gap.

## Receipt baseline

The `receipt` check reads only commits after `ROLE_RECEIPT_BASE`. When it is unset or empty, `script/team-audit.sh` uses `eabe2342 990a0bd26e dc9cfb01c`, the HEADs the owner reviewed on 2026.12.19 (#2697). Each repo uses the first sha it contains, and a repo with none reads commits since 2026.11.03. A value set in the environment replaces the default.

To bump it after an audit:

1. Have the owner review the receipt findings.
2. Take the `ROLE_RECEIPT_BASE="..."` line printed last by `team-audit.sh --report`.
3. In a PR, put those shas in the default in `script/team-audit.sh`, update this section, and update the tag name in `script/tests/team-audit.test.sh`.

## Observation TSV format

`--log` writes six tab separated columns (`date`, `finding`, `evidence`, `count`, `fix_ticket`, `status`). Logging an existing finding increments `count` and prints `promote: open a fix ticket for <finding>` once `count` reaches 2.

## Stage times

`--report` runs `script/team-audit-metrics.ts --repo <owner/name>` per project with two gh calls (one GraphQL search for merged PRs, one `gh issue list`). It reads dispatch times from `${TEAM_AUDIT_DISPATCHES:-$HOME/agent-state/team-dispatches.tsv}` (columns `issue` and `dispatched_at`, header first, the earliest row per issue counts). Queue runs from `ready-for-agent` to spawn, build from dispatch to the first Checks result on the PR's first commit, merge from that result to merge. A PR with all four timestamps counts as fully verified.

## Worker starts per PR

The same run prints `worker_starts_per_pr_<s|m|l>_<median|p90|max|n>`: worker starts per merged PR, grouped by the PR's `size:` label, else its closing issue's (no size label counts as M). A start is one row in the dispatch log keyed by the PR's closing issue or by the PR number (verifier rows often use the PR number), so builder, verifier, PR owner and rework starts all count. A PR with no log row under either number is left out of the sample, never counted as zero. The goal is two starts per PR (#2245).

Per host fleet metrics are out of scope for `script/team-audit-metrics.ts`.

## Start and fleet-pull durations

`--report` then prints the median, maximum and sample count of `duration_s` from the worker-startup durations log and the fleet pull after ship log (#1330). Off the coordinator host the local worker-startup log is empty, so it reads the coordinator's copy over ssh (`TEAM_AUDIT_COORDINATOR_HOST`, else `coordinator_host` in the ship config) and prints one line when that host is unreachable (#1641).

## Tier 0 audit

Last, `--report` runs `script/tier0-audit.py report --repo <owner/name>` per project: the tier 0 PRs picked for audit in the past two weeks, each Audit result, and the FAIL rate against the 5 percent bar (#1730).

## CI performance SLOs

`script/check-ci-perf.py` collects recent GitHub Actions workflow runs via `gh api` (default `mingster/dotfiles`, last 50 runs) or reads an offline JSON snapshot via `--snapshot`. It evaluates five SLOs with two window confirmation (7 day rolling median plus recent 5 runs) to suppress single run flakes: `shellcheck` p95 at or below 15s, scoped `script-tests` p95 at or below 180s, full suite `script-tests` p95 at or below 300s, PR full suite fallback rate at or below 25 percent (when sample is at least 5), and single test file outliers at or below 90s (when `Timed` lines are present). Run `--check` (exit 0 clean, 1 breach, 2 error) and `--json` for structured `FINDING` output consumable by `team-audit.sh`.
