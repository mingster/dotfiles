# Pipeline SLA and Self-Regression

This guide describes how the agent team pipeline guards itself against regressions and monitors live velocity across configured repos (`#2751`). Read it before changing `.agents/head-checks.conf`, `script/check-pipeline-regression.sh`, or `script/check-pipeline-sla.py`.

## Self-Regression Suite

`script/check-pipeline-regression.sh` is a fast, deterministic, offline synthetic suite that runs inside `.agents/head-checks.conf` on every dotfiles PR. It uses temporary git repos and stubbed `gh` commands so it never hits the network or modifies live state.

It verifies eight invariants together:

1. `pr-body-gate`: rejects malformed PR bodies (missing `## Self-check`, missing `Builder:` line, unchecked Acceptance box, missing issue link, missing `Readers:` on changed definitions) and accepts valid bodies. Also confirms `script/pr-review.sh` still calls `pr-body-gate.py`.
2. `checks-pass-triggers-review`: confirms `script/head-checks.sh` launches detached `script/pr-review.sh <pr> <head>` after `Checks: PASS` posts on an open PR, and skips launching a duplicate when a cold `Review: PASS` receipt already exists at that head.
3. `cross-family-strong-review`: confirms `script/usage-gate.py` `VERIFIERS` has no self-family mappings, `script/fleet-watch.py` `strong_cross_family_review` accepts only Strong reviews from another model family than the builder, `script/receipt-state.py` `cold_review_passed` rejects `model=none`, and `script/pr-review.sh` keeps its `head already reviewed` short-circuit.
4. `fleet-watch-wake-and-unpark`: confirms `classify_open_pr` routes `Checks: FAIL` and `Review: FAIL` to `needs_fix`, `pr_has_live_fix_worker` deduplicates active fix workers while ignoring verifiers, `overlap_hold` auto-clears when open PR heads change or `OVERLAP_HOLD_PASSES` is reached, `builder_dispatch_for_pr` locates the existing builder dispatch, and `transient_overlap_refusal` identifies transient overlap and live-worker contention refusals (`#2742`).
5. `backlog-supply-floor`: confirms `script/check-backlog-floor.sh` exits 1 with `UNDER FLOOR` when unassigned `ready-for-agent` supply is below `work_order.ready_floor` (default 12), and exits 0 with `STATUS: OK` at or above it. The fixture runs at the default `ready_floor` with supply 11 and supply 12.
6. `issue-scan-no-budget-death-spiral`: confirms a pass that is already 130 seconds old, with 16 ready issues and free remote hosts, still starts workers and asks each host for admission once. At 211 seconds it asks no host, because no start can fit the pass (`#3272`).
7. `backlog-sweep-pending-self-heal`: confirms `issue_scan_backlog_sweep_pending` clears and the refill starts when the flag is 10 minutes old and no refill worker is live. A younger flag, or one with a live worker, stays (`#3273`).
8. `auto-scale-and-starvation-alarm`: confirms `target_workers` and `max_workers` set to `"auto"` rise and fall with host load, and that the second starved pass in a row sends one `URGENT` line with the cause while a single one sends none (`#3273`).

Run locally:

```bash
bash script/check-pipeline-regression.sh
bash script/tests/check-pipeline-regression.test.sh
```

The test suite mutates isolated copies of the scripts and verifies that breaking any invariant causes a non-zero exit naming the failing invariant.

## Live SLA Watchdog

`script/check-pipeline-sla.py` reads live PRs, comments, and fleet worker state (`$FLEET_WATCH_STATE`, else `~/.local/state/agent-team/fleet-watch.state.json`, matching `script/install-fleet-automations.sh`) across configured repos discovered from `repo_roots` (`top-level`, `issue_scan.repo_roots`, and `babysit.repo_roots`, supporting dict, list, and string forms matching `script/fleet-watch.py` and `script/check-backlog-floor.sh`). PR size labels resolve from closing GitHub issues first (largest wins, unlabeled defaults to `M`, matching `pr_budget_size` in `script/fleet-watch.py`).

### Four Hard SLOs

| SLO id | Target | Severity | What breaches |
| --- | --- | --- | --- |
| `pr_cycle_time` | `size:S` <= 25m, `size:M` <= 45m without progress | `P0` | Open non-draft PR whose latest activity (`createdAt`, `updatedAt`, or head receipt) exceeds the size budget, unless it waits only on the owner's merge (see below) |
| `cold_review` | <= 10m and cross-family single run | `P0` | Missing or slow cold `Review:` after the first `Checks: PASS`, two or more same-family `Review:` runs at one head, or same-family reviewer vs builder without a fallback tag |
| `body_gate_and_parked` | 0% bounce rate, 0 parked rework | `P0` | Any open non-draft PR carrying a `PR body gate: FAIL` comment not cleared by a newer counted cold `Review:` receipt at the current head, or any active non-expired parked rework entry in fleet-watch state whose PR is still open (see below) |
| `backlog_floor` | Supply >= `ready_floor` (default 12) when merged `tickets.md` exist | `P1` | Unassigned `ready-for-agent` supply below `work_order.ready_floor` (default 12, `0` turns it off, the same setting `script/fleet-watch.py` uses for `backlog_floor_low`; legacy `work_order.backlog_floor` and `issue_scan.backlog_refill_target` warn once naming `ready_floor` and are ignored) while merged `docs/intent/*/tickets.md` files exist. Live Orca workers decide which `status:進行中` claims count as active file-overlap locks (matching `script/fleet-watch.py` and `script/elon-tick.py`). A claim with no live worker and no open PR does not lower supply, an unreadable worker list fails closed so every claim counts and the check still finishes, and `--snapshot` runs never query Orca |

Three states are not breaches:

* A PR that waits only on the owner's merge (`#2890`). `Checks: PASS`, a cold `Review: PASS` and `Verdict: PASS` (or `PASS+NOTES`) all sit at the current head, or the PR carries the `owner` label. A newest `FAIL` receipt at the head cancels both. `pr_cycle_time` counts these PRs in the `awaiting_owner_merge` metric.
* A parked rework entry whose PR is closed or merged (`#2891`). The check compares `repo` and `pr` in the entry with the open PRs it just read. An entry stays counted when it names no PR, when its repo was not read, or when the open PR list reached the 200 row limit, because none of those prove the PR is closed.
* A body-gate bounce cleared at the current head (`#3267`). An open PR with a `PR body gate: FAIL` comment is cleared in `--check` once a counted cold `Review:` receipt (`PASS` or `FAIL`, with a real `model=`) exists at the current `headRefOid` with a timestamp strictly newer than the latest `PR body gate: FAIL` comment. Missing timestamps, missing `headRefOid`, flagged `Review: PASS` comments, `model=none`, and reviews on earlier heads do not clear it. `--weekly` still counts every merged PR that ever bounced.

### Modes

* `--check`: evaluates all four SLOs, prints a human summary plus JSON payload, and exits `0` when all pass, `1` on any breach, or `2` on usage/config/`gh` error. Add `--json` for machine-only JSON stdout.
* `--weekly`: computes a 7-day rolling median report across merged PRs (cycle time for all, `size:S`, and `size:M`; cold review duration; duplicate same-family review count; body-gate bounce rate; parked rework count; current backlog supply).
* `--file-regressions`: enables idempotent regression filing against `mingster/dotfiles` (override with `--issue-repo`).

Examples:

```bash
python3 script/check-pipeline-sla.py --check
python3 script/check-pipeline-sla.py --check --json
python3 script/check-pipeline-sla.py --weekly
python3 script/check-pipeline-sla.py --check --file-regressions --dry-run
```

## Noise-Free Escalation Policy

The watchdog avoids alerting the owner on transient blips or spamming duplicate issues:

1. Consecutive streak gate: each SLO tracks its consecutive breach count in `~/.claude/state/pipeline-sla-state.json` (override with `--sla-state-file`). A single breach only increments the streak; any passing check resets the streak to `0`. Only after `--repeat-threshold` (default `2`) consecutive breaches does escalation trigger.
2. Strict deduplication: before creating an issue, `--file-regressions` queries open issues in `mingster/dotfiles` for the exact canonical title (`pipeline-sla: <slo_id> breach`). If an open issue already exists, it logs `deduplicated` and creates nothing.
3. Priority routing: velocity and review integrity breaches (`pr_cycle_time`, `cold_review`, `body_gate_and_parked`) file as `P0`; supply depletion (`backlog_floor`) files as `P1`. Every filed issue carries `ready-for-agent`, `role:ops`, `size:S`, and the brief sections required by `brief-lint.sh`.
