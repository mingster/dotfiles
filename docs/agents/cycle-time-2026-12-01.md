# Cycle time review 2026-12-01: size:S under 30 minutes, size:L under 60

Owner request 2026-12-01: a size:S issue merges within 30 minutes of worker start, a size:L within 60. This doc measures where the time goes today, names the causes, proposes a per size budget and lists the issues filed to reach it.

## Method

- Sample: the 30 most recently merged PRs in `mingster/dotfiles` and `<project-a>` whose closing (or title) issue carries `size:S` or `size:L`. 23 are S, 7 are L. All merged between 2026-11-30 14:22 and 2026-12-01 05:52 UTC.
- Worker start: the latest builder dispatch (`#<issue>|fullstack-dev`, `fullstack-dev-small` or `release-manager`) in the Orca task list of the coordinator Run at or before PR open. It matches the `status:進行中` label time within 10 seconds for single PR issues.
- PR open, first Review, Review PASS, Verdict PASS and merge come from the PR comments (`Review:`, `Verdict:` first lines) and `mergedAt`. Review PASS and Verdict PASS are the last ones (the passing head).
- Verifier start: the latest `qa-sdet` dispatch for the issue or PR at or before the final Verdict PASS.
- Causes come from the coordinator mailbox of the Run (fleet-watch digests, escalations) and the Orca task list.
- Stages are consecutive cuts of one timeline, so for each PR they add up to its total: Build (start to PR open), Review (PR open to Review PASS, or to the verifier start when no Review PASS came), Verifier wait (to the verifier start), Verify (to Verdict PASS), Merge (to merge). Negative gaps (work done in parallel) count as 0.

Limits, read before using the numbers:
- One day and a half of work, and one incident dominates it.
- Merged PRs only: the PRs stuck today (2230, 2234, 2238, 2239, 2240) are not in it, so redesign loops are undercounted.
- Builders often open the PR early and keep pushing, so Build is understated and Review absorbs part of the build.
- With 7 L PRs the L p90 is close to the maximum.
- Stage medians do not add up to the total median, because the median of each column comes from a different PR.

## Results

| Size | PRs | Met goal | Build | Review | Verifier wait | Verify | Merge | Total |
|---|---|---|---|---|---|---|---|---|
| S median | 23 | 9 of 23 | 3 | 6 | 4 | 2 | 1 | 52 |
| S p90 | | | 19 | 51 | 416 | 12 | 17 | 441 |
| L median | 7 | 3 of 7 | 19 | 19 | 1 | 5 | 1 | 106 |
| L p90 | | | 114 | 93 | 45 | 28 | 6 | 170 |

Minutes. Worker starts per PR (builder, verifiers, PR owners, rework): median 2 for S (max 7), 4 for L (max 9).

### Top five waits

The 30 PRs took 3702 minutes from worker start to merge. Each stage of each PR is given one cause, so the causes add up to that total. Build (480) and the verifier runs (154) are work, not waits.

| Rank | Wait | Minutes | Share | PRs (minutes) | Cause | Already in flight |
|---|---|---|---|---|---|---|
| 1 | Verifier start after Review PASS | 2229 | 60% | dotfiles 2203 (516); `<project-a>` 11452 (430), 11456 (416), 11470 (394), 11473 (390); dotfiles 2225 (45) | fleet-watch runs as an Orca automation, Orca refuses its starts (#1170), so it prints a one time `handoff verifier ...: start it from the coordinator` line. On 2026-11-30 the coordinator missed the five lines (08:02 to 14:24) while handling 40 "brief may not have been submitted" escalations and 315 rejected watchdog escalations, and the follow up "no live owner worker" line is also once per head. One verifier finally took all four `<project-a>` PRs at 15:07. | No. #1204 fixed the fence with a loop run from the coordinator terminal; #1838 retired the loop. Filed #2242, #2243. #2137 (PR 2239) cuts the brief escalations that kept the coordinator busy. |
| 2 | Review FAIL loop | 288 | 8% | dotfiles 2223 (112), 2222 (51); `<project-a>` 11639 (70), 11637 (55) | A cold Review FAIL, then the fix waited on `pr-review.sh: cross-family reviewer unavailable` (escalations at 16:46 and 16:48 for 2222 and 2223) and on a rework handoff (11639). | Yes: #2224 (merged, Grok 402 cooldown and same family fallback), #2237 / PR 2240 (Copilot as a cross family reviewer), #2231 / PR 2234 (Antigravity pacing). |
| 3 | Cold review wait | 250 | 7% | `<project-a>` 11680 (93), 11645 (21), 11648 (19), others under 20 | Mostly review queued behind head checks. 11680 got no Review until 05:46: two `Checks: FAIL` on the first head, a Verdict FAIL, then a `Checks: FAIL` on a newer main pushed a third head; its verifier passed (05:17) before the Review ran, so its 93 minutes are review waiting on checks, not a missing reviewer. | Partly: the stage budget (#2244) flags it. No issue on unchecked paths. |
| 4 | Verdict FAIL rework | 123 | 3% | dotfiles 2226 (100); `<project-a>` 11668 (13) | 2226 (size:S, a guideline doc plus a new drift report script) needed three verifier rounds. The work was bigger than S. | Partly: #2229 / PR 2230 covers Verdict FAIL after Review PASS on host load. Filed #2246 (split rule). |
| 5 | Checks FAIL before or after the Verdict | 110 | 3% | `<project-a>` 11669 (70), 11672 (34) | Head checks failed on steps unrelated to the PR across three main commits, so a second verifier round or a late merge followed. | The brief named PR 2239 as the main red fix, but PR 2239 is the #2137 brief resend. No open main red issue; none of the 30 PRs failed on a red dotfiles main. |

Two more findings that are not waits but block the goal:
- Oversized issues: a `<project-a>` size:S ops issue took 7 builder starts and 45 Orca tasks over four days before its PR (the timeline row only counts its last start); a size:S schema change needed two PRs. dotfiles size:L PRs 2225 and 2227 took 114 and 85 minutes to build. No pipeline change fits those into 30 or 60 minutes. Filed #2246.
- Cold starts: every start after the builder re-reads the brief, issue and PR, and is a handoff the coordinator types. Filed #2245.

## Budget

| Stage | Starts at | Ends at | S | L |
|---|---|---|---|---|
| Build | builder dispatch | PR open with checks green | 15 | 35 |
| Review | PR open | Review PASS | 5 | 8 |
| Verify | Review PASS | Verdict PASS (verifier start plus run) | 7 | 12 |
| Merge | Verdict PASS | merged | 3 | 5 |
| Total | | | 30 | 60 |

Grounded in the clean runs of this sample: clean S PRs (11624, 2201, 11667, 11670, 11671) took 11 to 30 minutes, with Build 3 to 9, Review 3 to 11, Verify (wait plus run) 0 to 11, Merge 1. The best L (11677) took 20. A rework round restarts the Review and Verify clocks, not the Total.

## When a stage passes its budget

| Stage over | fleet-watch at the budget | Coordinator at twice the budget |
|---|---|---|
| Build | nudge the builder | stop and send the issue back to triage for a split (#2246) |
| Review | nudge the PR owner, name the blocking check | rerun Checks or re-pick the reviewer family (#2224, #2237) |
| Verify | list the open verifier handoff with its age (#2242) | start the verifier now, ahead of new builds |
| Merge | nudge the verifier to `--ship` | run `ship.sh` or fix the head checks |

## Changes

1. **Unstarted handoffs repeat and escalate** (#2242, ready-for-agent). A handoff stays listed with its age until a matching worker appears; after 15 minutes it becomes one escalation, repeated every 30. Estimate, not measured: had the coordinator acted on the first escalation within 15 minutes, wait 1 would have been under 100 minutes; on 2026-11-30 it was handling about 355 other escalations, so this needs change 2 to hold.
2. **Rule based starts without the coordinator** (#2243, owner). Recommended: a small runner started by `elon-startup.sh` from the coordinator terminal that only runs queued worker-startup commands, so fleet-watch stays the one scheduler (#1838) and the fence (#1170) no longer applies.
3. **Stage budgets in fleet-watch** (#2244, owner). The table above: a nudge at the budget, one escalation at twice the budget naming the stage and likely cause, and weekly per stage medians and hit rate in `team-audit-metrics.ts`.
4. **Two starts per PR** (#2245, owner). The builder stays PR owner until merge and fixes Review and Checks failures in place; one verifier ships with `post-verdict.sh --ship` (already there, #1836). No separate PR owner start.
5. **Triage split rule** (#2246, owner). S is one PR of at most 3 files with no new script, deploy or heavy step; L is one PR of about 8 files with no deploy; deploys and two repo changes split one issue per PR; an issue that needed a second PR or a second Verdict FAIL is resized before the next start.

In flight and not refiled: #2137 / PR 2239, #2229 / PR 2230, #2231 / PR 2234, #2232, #2233 (merged), #2224 (merged), #2237 / PR 2240, #2142 / PR 2238.

## Measurement table

Times are UTC (month-day hour:minute), durations in minutes. Starts is the number of Orca worker starts for the issue or PR between worker start and merge.

| Repo | PR | Issue | Size | Worker start | PR open | First Review | Review PASS | Verdict PASS | Merge | Build | Review | Verifier wait | Verify | Merge | Total | Rev FAIL | Verdict FAIL | Checks FAIL | Starts |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `<project-a>` | 11624 | 11622 | S | 11-30 14:05 | 11-30 14:10 | 11-30 14:16 | 11-30 14:16 | 11-30 14:21 | 11-30 14:22 | 5 | 6 | 4 | 1 | 1 | 17 | 0 | 0 | 0 | 2 |
| dotfiles | 2201 | 2195 | S | 11-30 13:55 | 11-30 14:04 | 11-30 14:14 | 11-30 14:14 | 11-30 14:24 | 11-30 14:25 | 9 | 9 | 4 | 7 | 1 | 30 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11473 | 11467 | S | 11-30 08:32 | 11-30 08:34 | 11-30 08:37 | 11-30 08:37 | 11-30 15:09 | 11-30 15:12 | 2 | 3 | 390 | 2 | 3 | 400 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11470 | 11465 | S | 11-30 08:28 | 11-30 08:29 | 11-30 08:33 | 11-30 08:33 | 11-30 15:09 | 11-30 15:12 | 2 | 4 | 394 | 2 | 3 | 404 | 0 | 0 | 0 | 1 |
| `<project-a>` | 11456 | 11447 | S | 11-30 07:51 | 11-30 07:54 | 11-30 08:11 | 11-30 08:11 | 11-30 15:10 | 11-30 15:12 | 3 | 17 | 416 | 2 | 2 | 441 | 0 | 0 | 0 | 1 |
| `<project-a>` | 11452 | 11446 | S | 11-30 07:42 | 11-30 07:44 | 11-30 07:58 | 11-30 07:58 | 11-30 15:10 | 11-30 15:13 | 2 | 13 | 430 | 3 | 2 | 450 | 0 | 0 | 0 | 1 |
| `<project-a>` | 11638 | 11630 | S | 11-30 14:47 | 11-30 15:36 | 11-30 15:42 | 11-30 15:42 | 11-30 16:07 | 11-30 16:08 | 49 | 6 | 7 | 18 | 1 | 80 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11637 | 10467 | S | 11-30 15:13 | 11-30 15:36 | 11-30 15:38 | 11-30 16:31 | 11-30 16:43 | 11-30 16:43 | 23 | 55 | 7 | 5 | 0 | 90 | 1 | 1 | 0 | 4 |
| dotfiles | 2222 | 2218 | S | 11-30 15:46 | 11-30 15:57 | 11-30 16:18 | none | 11-30 16:52 | 11-30 16:54 | 11 | 51 | 0 | 5 | 1 | 67 | 1 | 0 | 0 | 2 |
| `<project-a>` | 11639 | 11207 | L | 11-30 14:45 | 11-30 15:37 | 11-30 16:06 | none | 11-30 17:15 | 11-30 17:15 | 51 | 70 | 0 | 28 | 1 | 150 | 1 | 0 | 3 | 3 |
| dotfiles | 2223 | 2219 | S | 11-30 15:47 | 11-30 16:06 | 11-30 16:32 | none | 11-30 18:02 | 11-30 18:03 | 19 | 112 | 0 | 4 | 1 | 136 | 1 | 0 | 0 | 4 |
| dotfiles | 2225 | 2217 | L | 11-30 15:48 | 11-30 17:42 | none | none | 11-30 18:37 | 11-30 18:38 | 114 | 0 | 45 | 10 | 1 | 170 | 0 | 0 | 0 | 5 |
| dotfiles | 2227 | 2220 | L | 11-30 18:39 | 11-30 20:03 | none | none | 11-30 20:24 | 11-30 20:25 | 85 | 0 | 9 | 11 | 1 | 106 | 0 | 0 | 0 | 2 |
| dotfiles | 2226 | 2221 | S | 11-30 18:39 | 11-30 18:55 | none | none | 11-30 20:48 | 11-30 20:49 | 16 | 0 | 100 | 12 | 1 | 129 | 0 | 1 | 0 | 6 |
| dotfiles | 2203 | 2200 | S | 11-30 14:08 | 11-30 14:11 | 11-30 14:15 | 11-30 14:15 | 11-30 22:53 | 11-30 22:54 | 2 | 5 | 516 | 2 | 1 | 526 | 0 | 0 | 0 | 2 |
| dotfiles | 2228 | 2154 | S | 11-30 23:07 | 11-30 23:19 | none | none | 11-30 23:39 | 11-30 23:40 | 11 | 0 | 8 | 13 | 1 | 33 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11645 | 9290 | L | 11-30 23:13 | 11-30 23:14 | 11-30 23:23 | 11-30 23:36 | 11-30 23:43 | 11-30 23:44 | 2 | 21 | 2 | 5 | 1 | 31 | 0 | 2 | 0 | 9 |
| `<project-a>` | 11648 | 9290 | L | 11-30 23:38 | 11-30 23:47 | 11-30 23:52 | 12-01 00:06 | 12-01 00:10 | 12-01 00:11 | 8 | 19 | 1 | 4 | 1 | 32 | 0 | 1 | 0 | 4 |
| `<project-a>` | 11649 | 10467 | S | 12-01 00:36 | 12-01 00:41 | 12-01 00:43 | 12-01 00:53 | 12-01 00:57 | 12-01 00:58 | 5 | 12 | 0 | 3 | 1 | 21 | 0 | 1 | 0 | 4 |
| `<project-a>` | 11667 | 11657 | S | 12-01 02:26 | 12-01 02:29 | 12-01 02:32 | 12-01 02:32 | 12-01 02:36 | 12-01 02:37 | 3 | 3 | 2 | 3 | 1 | 11 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11670 | 11658 | S | 12-01 02:44 | 12-01 02:47 | 12-01 02:54 | 12-01 02:54 | 12-01 02:54 | 12-01 02:55 | 3 | 6 | 0 | 1 | 1 | 12 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11671 | 11656 | S | 12-01 02:45 | 12-01 02:48 | 12-01 02:51 | 12-01 02:59 | 12-01 02:59 | 12-01 03:00 | 3 | 11 | 0 | 0 | 1 | 15 | 0 | 0 | 0 | 4 |
| `<project-a>` | 11674 | 11673 | S | 12-01 02:59 | 12-01 03:01 | none | none | 12-01 03:05 | 12-01 03:10 | 2 | 0 | 1 | 3 | 5 | 10 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11676 | 11675 | S | 12-01 03:15 | 12-01 03:17 | none | none | 12-01 03:20 | 12-01 03:21 | 2 | 0 | 1 | 2 | 1 | 6 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11668 | 11663 | S | 12-01 02:29 | 12-01 02:32 | 12-01 02:49 | 12-01 02:49 | 12-01 03:04 | 12-01 03:21 | 2 | 17 | 13 | 2 | 18 | 52 | 0 | 2 | 0 | 7 |
| `<project-a>` | 11672 | 11457 | S | 12-01 02:48 | 12-01 02:52 | none | none | 12-01 02:54 | 12-01 03:28 | 4 | 0 | 1 | 1 | 34 | 40 | 0 | 0 | 3 | 2 |
| `<project-a>` | 11669 | 11665 | S | 12-01 02:31 | 12-01 02:39 | none | none | 12-01 03:51 | 12-01 03:53 | 7 | 0 | 70 | 2 | 2 | 82 | 0 | 0 | 3 | 4 |
| `<project-a>` | 11677 | 11659 | L | 12-01 03:33 | 12-01 03:47 | 12-01 03:51 | 12-01 03:51 | 12-01 03:53 | 12-01 03:54 | 13 | 5 | 0 | 1 | 1 | 20 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11683 | 11457 | S | 12-01 04:55 | 12-01 04:58 | none | none | 12-01 05:01 | 12-01 05:18 | 3 | 0 | 1 | 2 | 17 | 23 | 0 | 0 | 0 | 2 |
| `<project-a>` | 11680 | 11660 | L | 12-01 03:55 | 12-01 04:14 | 12-01 05:46 | 12-01 05:46 | 12-01 05:17 | 12-01 05:52 | 19 | 93 | 0 | 0 | 6 | 118 | 0 | 1 | 3 | 8 |
