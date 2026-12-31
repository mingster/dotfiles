# Dispatch decision tree redesign

Status: Accepted (2026-12-30)  
Owner-approved: mingster 2026-12-30 (chat: 1:a 2:a 3:a 4:a 5:a)  
Issue: #3329. The five decisions are in section 5. No script changes ship with this document. The build issues are in section 4.

**Goal.** Every label means one thing. Twelve runnable issues are always ready, from one config key. The coordinator (Elon) is asked only when nothing else can resolve it.

**The change in one paragraph.** An open issue carries exactly one of six state labels. One script writes those labels, from one transition table. A short `reconcile` phase runs near the start of every `fleet-watch` pass and does all mechanical moves. `architect-pm` owns everything that needs reading but not an owner decision, and may now change hold labels. Elon gets a closed list of five cases.

**How to read the evidence.** Line numbers are at commit `71e17df3`. Bare `.py` and `.sh` names are under `script/`. `labels.md` is in `docs/agents/`, and the other bare `.md` names are in `templates/agent-team/docs/agents/`. "Log" is the coordinator's `fleet-watch.log` for 2026-12-30, local time, read at about 23:30. Issue and PR numbers above 10000 are in the project repo. Expected gains are inferred, not measured.

## 1. Current failure audit

### 1.1 What limits throughput today

The pass runs out of time, so its last phases do not run. This is the largest finding, and it is not in the issue.

| Measure (log, 2026-12-30) | Value |
| --- | --- |
| Passes ended | 289, average 233 s |
| Passes of 250 s or more (`PASS_HARD_END`, `fleet-watch.py:13403`) | 169 |
| Passes killed near 280 s (`PASS_KILL_LIMIT`, `:13404`) | 46 |
| Finished passes that skipped the `stall` phase at the deadline | 102 |
| Average time in `issue_scan` and `babysit` | 113 s and 44 s |
| One worker start, which the pass waits for | median 43 s, 90th percentile 136 s (678 starts) |
| `issue_start_budget` holds (a ready issue not started for lack of pass time) | 992 |

Phases run in a fixed order (`:23364` to `:23639`). `issue_scan` is at `:23423` and `stall` is at `:23576`, so slow starts push stall recovery off the end. **Any new step added after `issue_scan` would often not run.**

### 1.2 The eight reported failures

Four of the eight have a different cause from the one the issue gives.

| # | Reported | What the code and log show | Root cause to fix |
| --- | --- | --- | --- |
| 1 | Cron never unblocks | **Not so.** `unblock_issues` (`fleet-watch.py:18161`) runs each pass and unblocked 34 times in the log. | It only understands `Blocked by: #N`. A date, a deployed SHA or free text can never clear (`unblock_refusal`, `:18117`). A refusal becomes a notice to Elon (`:18147`), not a move. |
| 2 | PM may not change hold labels | Confirmed at `:10750`. The same ban is repeated in the brief's Acceptance (`:10762`), Out of scope (`:10765`) and Finish (`:10775`), and in `triage-worker-brief.md:16`. | All five places must change together, or the PM still obeys the ones left. |
| 3 | Tracking parents and spec drift | Confirmed. Job 1a skips `tracking` (`:10722`) and Job 2 only closes finished parents. **54 specs are Proposed or Draft under an Accepted intent**, not one. | See 1.3, row A. The merge gate refuses the inheritance that the team rule grants. |
| 4 | Ambiguous labels | Confirmed by a live census (section 2.4). | Six scripts write labels with raw `gh` calls, and the gate itself has two holes (1.3, rows B and C). |
| 5 | `Redesign due` PRs hold locks for 100 to 200 minutes | **Rare, but real.** For 14 PRs opened that day (UTC) and closed with `needs-redesign`, label to close was 3.4 minutes at the median. Three took over 15 minutes: #18710 (17), #18721 (32), #18663 (130). | Closing waits for Elon each time. `pr-review.sh:2000` says so in the comment it posts. |
| 6 | False `PASS+NOTES` refusals | Confirmed, and **still broken after #3320**. Replaying both Verdicts through today's parser gives 7 for #18719 (3 real notes) and 6 for #18723 (1 real note). | `ship.sh:712`. A notes section ends only at a Markdown heading, so an `Unchecked paths` paragraph and its bullets are counted. With no plural `Notes` header, every body line is counted. |
| 7 | Stuck workers hold slots | Confirmed. No script recognises the `agy` feedback survey. `agy-signin.py:57` knows only the sign in screen. | The survey is left on. `agy` has a setting to turn it off (`showFeedbackSurvey`), and our tracked settings file does not set it. The skipped `stall` phase in 1.1 then leaves the worker in place. |
| 8 | Floor counts raw ready issues | **Not so.** `ready_supply_by_repo` (`:12143`) already counts only issues that can run side by side. | The count is right and mostly far under the floor: the median was 3 in the 192 passes logged below it. The refill cannot keep up (1.3, rows E and F). |

### 1.3 Other failures found

| Row | Failure | Evidence | Effect |
| --- | --- | --- | --- |
| A | **A spec cannot inherit acceptance.** `team.md:83` says one approval at intent covers the spec. `intent_acceptance_receipt` matches `Status: Accepted` in any file under `docs/intent/` (`lib/protected-paths.sh:177`) and ignores the `intent <repo>#<PR> accepted` trailer in that mode (`:112`). | #18654: the intent merged Accepted with its spec Proposed. | Authors leave the spec Proposed, and Job 1b then skips it (`fleet-watch.py:10729`). |
| B | **A redesign can lose its issue.** `close_after_fails` adds `needs-triage` but leaves `status:進行中` on (`worker-startup.sh:5270`). The gate then sees both and removes `needs-triage` (`issue-label-gate.sh:237`). | Read from code. | The issue looks in progress, with no worker and no PR. |
| C | **The gate does not remove `ready-for-agent` when a hold is added** (`issue-label-gate.sh:86`), though `labels.md` says it does. | Dry run on a ready issue with `--add-label blocked` printed only `+blocked -needs-triage`. | Contradictory pairs. |
| D | **A `qa-sdet` start leaves no state label.** `claim_issue` returns early for that role (`worker-startup.sh:3823`), then fleet-watch removes `ready-for-agent` (`fleet-watch.py:19596`). | #16034 carries only `status:接下來`. | The issue is invisible to every queue. |
| E | **One refill timer for the whole fleet.** At most one refill per 1800 s (`:10777`), across all repos, and only when no start is pending (`:11334`). | 14 starts and 14 budget refusals in the log. | Refill is slower than the builders. |
| F | **"Nothing left" ignores unsliced parents.** After `Refill: nothing left` a repo waits for an issue or spec to change (`:11088`, `:11351`). | 30 open `tracking` issues in the project repo. | Refill sleeps while work sits in parents. |
| G | **`tracking` is used for real work.** #18566 is one copy task for one role, but is labeled `tracking`. That is a hold, so it gets neither a worker nor the sales bot handoff (`:8175`). | Six issues say `Blocked by: #18566`. | Six product issues wait on something no worker will start. |
| H | **Stale claims lock files.** `cross_pass_overlap_blocker` (`:10480`) treats each `status:進行中` issue as live. The shell check already has `--live-issues` for this (`check-issue-overlap.sh:107`). | 1805 `overlap_held` deferrals in the log. How many came from stale claims was not measured. | False overlap holds. |
| I | **Three overlap rules.** Python understands globs and braces (`:10424`). Both shell copies compare literal paths and folders (`check-issue-overlap.sh:66`, `issue-label-gate.sh:154`). | #3327 fixed only the Python copy. | The label gate and the scan can disagree. |
| J | **Normal waiting is escalated.** `defer_issue` (`:17428`) tells Elon after 3 passes, for `overlap_held` too. | That notice appears 93 times in the log. | Noise hides real faults. |
| K | **Orphan claims are reported, not fixed.** `stale_in_progress_notices` (`:17503`) only prints. Only issues that fleet-watch itself started are requeued (`:19252`). | 34 notices. The worst, #13908, had no live worker and no open PR for 5431 minutes (almost 4 days). | `status:進行中` drift. |
| L | **`size:L` has two meanings.** `labels.md` calls it a Strong tier start and the queue sorts it (`:8432`), but `brief-lint.sh:1071` refuses it with `ready-for-agent`. | Read from code. | Dead routing code and bounced briefs. |
| M | **Placement takes the first host with room, not the freest** (`:18372`). | Log shows the first host refused on `load_ceiling`, then the next taken, within one pass. | Load swings between hosts. |
| N | **Finished work is filed again.** The refill brief asks for a check of main in Job 1a, but not when splitting a parent. | #18748 was filed, started, then closed as already fixed by #18476. | A wasted worker seat. |
| O | **Three numbers for one goal.** `min_active` is 12 (live workers), `backlog_floor` is 15, refill target is 24 (`:11845`, `:12126`, `:10779`). The brief hardcodes 15 (`:10713`). | The live floor moved from 12 to 15 on 2026-12-30. | "The goal in config" has no single answer. |

## 2. Label state machine

### 2.1 Rules

1. An open issue has **exactly one** state label. A closed issue has none.
2. An open issue has exactly one `P0` to `P3`, at most one `size:`, and at most one `role:`.
3. Only the new `issue_state.py` writes state labels. Every other script calls it. It holds the table in 2.3 as data and refuses any move not in it.
4. File overlap is never a state. An overlapping issue stays `ready-for-agent` and simply does not count as runnable.
5. A PR label never goes on an issue.

### 2.2 Every label, decided

**State (exactly one):**

| Label | The one meaning | Who acts next |
| --- | --- | --- |
| `needs-triage` | The brief is not ready to build. | PM |
| `ready-for-agent` | A worker can start from this brief, with no question left. | Cron |
| `status:進行中` | A live worker or an open PR holds this issue. | Worker |
| `blocked` | Waits for a fact a script can check. | Cron |
| `owner` | Waits for an answer only the owner or an outside party can give. | Owner |
| `tracking` | A parent with child issues. Never built directly. | PM |

`blocked` must carry one or more of these lines, and nothing else counts: `Blocked by: #N`, `Blocked until: YYYY-MM-DD`, `Blocked by deploy: <repo>@<sha>`.

`owner` keeps its current name. Renaming it to `needs-owner` would touch every script and add no meaning.

**Orthogonal labels that stay:**

| Label | The one meaning |
| --- | --- |
| `P0`, `P1`, `P2`, `P3` | Start order. |
| `size:S`, `size:M` | Budget and review lane. No size counts as `size:M`. |
| `size:L` | Too big for one worker. Legal only with `needs-triage` or `tracking`. |
| `role:pm`, `role:qa`, `role:ops`, `role:secops`, `role:ux`, `role:support` | Which role starts. No role means `fullstack-dev`. |
| `role:growth` | Handed to the sales bot, not to a new worker. |
| `role:muggle` | Started by hand in a clean folder. Not counted as supply. |
| `needs-redesign` | **PR only.** This PR is finished as a failure, and cron will close it. |
| `status:ideas` | **Closed issues only.** Kept for later demand. |

**Retired:**

| Label | Replaced by | Why |
| --- | --- | --- |
| `status:接下來` | `ready-for-agent` | A copy of the same fact that drifts: #18754 and #18755 carry it with `status:進行中`. |
| `status:等你決定` | `owner` | Same. |
| `deferred` | `blocked` with `Blocked until:`, or closed with `status:ideas` | A park with no date never ends. |
| `ready-for-human` | `owner` | Already listed as retired in `issue-labels-migrate.py`, but still read by `fleet-watch.py:11481` and the triage brief. |
| `needs-elon` | A notice to Elon (section 3.4) | No script adds it (`labels.md`). An escalation is a message, not a place to park work. |
| `needs-redesign` on issues | `needs-triage` | The issue needs a new brief. |
| `role:dev` | No role label | Same meaning as the default. |
| `needs-info` | `owner`, or `needs-triage` if the PM can find out | It named no next actor. |
| `bug`, `hotfix`, `incident` | A `P` label | `labels.md` already says so, yet a stray `bug` still sorts as `P0`. |
| `wontfix` | Closed as not planned | GitHub already records it as the close reason. |
| `design:*`, `review-strong` | `size:` and the review rules | Old routing. |

Labels outside dispatch (`author-family-*`, `source:external`, `area:*`, `mrr:*`, the `review` runner label) are ignored by every rule here.

### 2.3 Transition table

"Lint" is `brief-lint.sh`. Any move not listed is refused.

| From | To | Trigger | Actor | Guard |
| --- | --- | --- | --- | --- |
| none | `needs-triage` | Issue filed, reopened, or seen without a state | Cron | Adds `P2` if no priority |
| `needs-triage` | `ready-for-agent` | Brief is complete | PM | Lint passes, not `size:L`, not already on main, same file issues folded |
| `needs-triage` | `blocked` | A true dependency | PM | At least one typed blocker line, and no blocker is a parent of this issue |
| `needs-triage` | `owner` | An owner decision is missing | PM | No recorded answer covers it, and lettered questions with a recommendation are posted |
| `needs-triage` | `tracking` | Needs more than one PR | PM | At least one child filed |
| `ready-for-agent` | `status:進行中` | Worker start | Worker (`worker-startup.sh`) | **Every role**, usage gate, free seat, no live duplicate, no live overlap |
| `ready-for-agent` | `needs-triage` | Lint fails, work already delivered, or the brief is withdrawn | Cron or PM | Reason in a comment |
| `status:進行中` | `ready-for-agent` | Start failed, or the worker is gone | Cron | No live worker on two good inventories, no open PR, no unpushed work, returned fewer than 2 times on this body |
| `status:進行中` | `ready-for-agent` | Fix round planned after a FAIL | PM | PR still open, has an unanswered FAIL, body has `## Fix round` |
| `status:進行中` | `needs-triage` | PR closed as a redesign, or returned a second time | Cron | Findings linked on the issue |
| `status:進行中` | `blocked` or `owner` | The worker finds a true dependency or a missing decision | PM | Same guards as from `needs-triage` |
| `status:進行中` | closed | PR merged | Ship | PR closes the issue |
| `status:進行中` | closed | Work with no PR is done | PM | Acceptance evidence is on the issue |
| `blocked` | `ready-for-agent` | Every typed line is satisfied | Cron | Lint passes, no line asks for a person (`_HUMAN_GATE_RE`, `fleet-watch.py:8079`) |
| `blocked` | `needs-triage` | Lines satisfied but lint fails or the body asks for a person, or no typed line exists | Cron | Reason in a comment |
| `blocked` | `ready-for-agent`, `needs-triage` or `owner` | A person was asked for in the body, or the block is wrong or outdated | PM | PM checked each reason and wrote it on the issue. A missing owner answer goes to `owner`, never to ready |
| `owner` | `needs-triage` | The answer is recorded elsewhere, or no owner decision is really needed | PM | Link to the answer, or to the accepted document that settles it |
| `owner` | `needs-triage` | The answer is recorded | Cron | An owner decision **on this issue**, dated after the `owner` label. `owner-decisions.sh` needs a `--since` option for this, because today it also accepts old answers and answers on linked issues |
| `tracking` | closed | All children closed | PM | The parent's own Acceptance is met |
| `tracking` | `needs-triage` | It is really one unit of work | PM | No open child |
| any open | closed | Duplicate, already fixed, or not planned | PM | Link to the evidence. "Not planned" on an owner request needs the owner |

**No dead states.** Each state has an exit and a named actor. `owner` is the only one that can wait without limit.

**Healing.** If cron finds two or more state labels it keeps one, in this order: `status:進行中` with a live worker or open PR, then `owner`, `tracking`, `blocked`, `needs-triage`, `ready-for-agent`. The order never starts work by mistake.

### 2.4 Migration of what is on the board now

Census of open issues, 2026-12-30: project repo 80, second project 33, this repo 1.

| Found | Count | Becomes |
| --- | --- | --- |
| `tracking` + `status:進行中` | 7 | `tracking` |
| `blocked` + `tracking` | 3 | `tracking`; the blocker line moves to the child it affects |
| `deferred` + `tracking` | 2 | `tracking`, or closed with `status:ideas` |
| `deferred` | 2 | `blocked` with a date, or closed with `status:ideas` |
| `blocked` + `owner` + `status:等你決定` | 2 | #15904 is `owner`; #15905 is `blocked` by #15904 |
| `status:接下來` + `status:進行中` | 2 | `status:進行中` |
| `status:接下來` alone | 1 (#16034) | `needs-triage` |
| `needs-triage` + `ready-for-human` | 9 | `owner` if a question is posted, else `needs-triage` |
| `blocked` + `ready-for-human` | 4 | `owner` |
| `blocked` with no typed line | Most of the second project's 15 | `needs-triage` |

## 3. Dispatch and queue floor

### 3.1 Decision tree

```mermaid
flowchart TD
  start(["Pass starts"]) --> inv{"Worker and GitHub lists readable?"}
  inv -- "No" --> hold["Change no labels, retry next pass"]
  inv -- "Yes" --> rec["RECONCILE, budget 30 s, before babysit and issue scan"]

  rec --> heal["Heal: exactly one state label per open issue"]
  heal --> dead{"In progress, no live worker, no open PR?"}
  dead -- "First return" --> ready["ready-for-agent"]
  dead -- "Second return" --> triage["needs-triage"]
  dead -- "No" --> stuck{"Worker silent past its limit or terminal gone?"}
  stuck -- "Yes" --> reap["Stop and release, unless it holds unpushed work"]
  reap --> ready
  stuck -- "No" --> redo{"PR has needs-redesign and guards pass?"}
  redo -- "Yes" --> closepr["Close PR, link findings on issue"]
  closepr --> triage
  redo -- "No" --> blk{"Blocked: all typed lines satisfied?"}
  blk -- "Yes, lint passes" --> ready
  blk -- "Yes, lint fails" --> triage
  blk -- "No typed line" --> triage
  blk -- "Not yet" --> count
  ready --> count
  triage --> count

  count["Count runnable: ready, unblocked, no overlap with live work"] --> seat{"Free seat and a runnable issue?"}
  seat -- "Yes" --> launch["Start workers on the freest host, do not wait"]
  seat -- "No" --> floor
  launch --> floor{"Runnable under ready_floor, 12?"}
  floor -- "No" --> done(["Pass ends"])
  floor -- "Yes" --> pm["Start architect-pm refill for the repo with most unread work"]

  pm --> j1a["1a Promote clear needs-triage issues"]
  j1a --> j1b["1b File tickets of accepted specs"]
  j1b --> j1c["1c Slice decision free items out of tracking parents"]
  j1c --> j2["2 Clear finished holds, fold same file issues"]
  j2 --> enough{"Runnable at refill target?"}
  enough -- "Yes" --> done
  enough -- "No" --> reason{"Reason recorded for every issue left?"}
  reason -- "No" --> j1a
  reason -- "Yes" --> elon["One exhausted notice to Elon"]
  elon --> done
```

### 3.2 Layer 1: cron, no model tokens

**Where it runs.** A new `reconcile` phase goes right after `sweep`, before `babysit`. `stall` and `open_handoffs` move up beside it. Together they get 30 s. It uses the cached REST reads that the scan already needs. Unreadable input means no change.

This fits inside today's single pass. It does not replace the monitor and dispatcher split in [ADR 0002](../adr/0002-fleet-watch-monitor-and-dispatcher.md), and `reconcile` moves into the dispatcher if that split ships.

| Step | Rule |
| --- | --- |
| **Unblock** | Clear `Blocked by: #N` when closed, `Blocked until:` when the date has come, and `Blocked by deploy:` when the live build SHA equals or descends from the named SHA. The build URL comes from private config. An unreachable URL means not yet. |
| **Close redesigns** | Close a PR with `needs-redesign` when all hold: labeled 10 minutes ago or more, no commit since the label, no Countersign at the head, no live worker on it, no unanswered owner question on the PR or its issue. Post the FAIL links on the issue and move it to `needs-triage`. The branch stays, so a close can be undone. The guards matter, because two PRs labeled that day were merged later. #18697 got a Countersign 2 minutes after the label, so it would be kept. #18545 waited over 2 hours for owner approval of its screenshots with nothing new pushed, so only the owner question guard keeps it, and only if the question was posted. |
| **Count notes** | `post-verdict.sh` refuses `PASS+NOTES` without a `## Notes` heading and at least one bullet. `ship.sh` counts only top level bullets in that section. For older Verdicts the section also ends at a plain label line such as `Unchecked paths ...:`, and `Note (...):` counts as one note. A Verdict it cannot read is still refused. |
| **Recycle workers** | The `agy` survey is turned off in its settings, so there is no screen to read. A silent worker goes through the stall phase. Terminal gone on two good inventories: release. Never stop a worker that holds unpushed work. Restart it in the same worktree. |
| **Requeue orphans** | Move `status:進行中` back per the table in 2.3, for every issue, not only those fleet-watch started. |
| **Count supply** | Keep `ready_supply_by_repo`. Pass it live claims only, and use one overlap function everywhere. |
| **Place** | Choose the mapped host with the most free seats after this pass's own starts. |
| **Start** | Launch detached and read the result next pass. The claim label and the startup lock already prevent a second start. |

**One config key.**

```json
{ "work_order": { "ready_floor": 12 } }
```

| Value | Definition |
| --- | --- |
| `ready_floor` | Fewest runnable issues waiting. Refill starts below it. |
| `min_active` | Fewest live workers. Defaults to `ready_floor`. Set it only to differ. |
| Refill target | `ready_floor + min_active`, so 24. Computed, not configured. |

`backlog_floor` and `backlog_refill_target` are removed, along with every hardcoded 15 and 24 in briefs and docs. Refilling to exactly 12 would fall under the floor at the next start. Refilling to 24 lets one full wave of 12 start and still leaves 12.

### 3.3 Layer 2: architect-pm, no Elon

**Trigger.** Runnable supply under `ready_floor`, or any `needs-triage` issue created by Layer 1. The timer is per repo, 10 minutes apart at least, and one refill per repo may be live.

**Authority.** The PM makes any move the table in 2.3 gives it. This replaces the ban in all five places listed in 1.2, row 2. The ban came from an owner decision (#2943), and the owner lifted it on 2026-12-30 (decision 5). Two limits stay: the PM never answers an owner question, and never marks an intent Accepted.

| Job | Rule |
| --- | --- |
| **1a. Promote** | As today. |
| **1b. File from specs** | A spec counts as accepted when its intent is Accepted and the spec has no open owner question. See the parity rule below. |
| **1c. Slice parents (new)** | For each `tracking` parent, take items that name a concrete change and need no decision. For each: (1) search `git log origin/main`, the code and closed issues, and tick the item with the commit if it is done; (2) check overlap; (3) file it, and write the new number beside the item. An item that needs a decision goes into one `owner` child, not one each. |
| **2. Clear holds** | Fix typed lines, move answered issues, close finished parents, and turn mislabeled parents like #18566 back into work. |
| **Fold** | Before promoting, group candidates by shared file. Fold unstarted `size:S` or copy only issues on one file into one issue. Never fold `P0`, and never fold across repos or risk tiers. |

**Spec parity rule.** When a PR merges an Accepted intent, its `spec.md` must say either `Status: Accepted (inherits intent)` or `Status: Proposed (open: <question>)`. The intent root check (`check-intent-roots.sh`, which `head-checks.sh` already runs on project repos) enforces it, and `lib/protected-paths.sh` accepts the `intent <repo>#<PR> accepted` trailer for a `spec.md`. It applies to folders dated 2026-12-31 or later. The 54 old specs must not be filed in bulk, because some may be built or out of date. See decision 3.

**What "always 12" can promise.** The loop refills until 24 are runnable or every remaining open issue has a recorded reason. It never invents work. If approved work runs out, 12 is impossible, and that is the one supply case that reaches Elon.

### 3.4 Layer 3: when Elon is asked

This list is complete. A new escalation needs a change here.

1. **Owner decision.** Product scope, money, legal or privacy. The PM posts the question first. Elon only batches it to the owner.
2. **Irreversible or safety gate.** Live production deploy, data deletion, force push, outside message, loosening a safety limit, or a Countersign.
3. **Three strikes.** The same issue has had two PRs closed as redesigns and fails again.
4. **Real conflict.** Two accepted decisions contradict each other, or supply is exhausted with every reason recorded. Sent once, then only when the inputs change.
5. **A fault only a person can clear.** Provider sign in, a host that stays offline, a spent quota, Orca refusing starts for 15 minutes, or a coordinator terminal that is gone.

What happens to today's requests to Elon:

| Notice today | Goes to |
| --- | --- |
| Deferred 3 passes in a row (`fleet-watch.py:17452`) | Dropped for overlap. Lint and placement reasons go to the PM or the log. |
| PR has no live owner worker (`:17495`) | Cron starts a rework worker. |
| Needs redesign (`:18888`) | Cron closes it. |
| Unblock refused (`:18147`) | Cron moves it to `needs-triage`. |
| Stale `status:進行中` (`:17503`) | Cron requeues it. |
| Fill gap, "elon tops up by hand" (`:17923`, `:13503`) | Log metric only. |
| Fleet starved (`:18089`) | PM refill. Elon only under case 4 or 5. |
| Hold looks finished (`:10775`) | PM moves it. |
| Failed label write (`:5090`), dead dispatch (`:3544`), stalled worker of another run (`:4296`) | Cron retries or releases it. |
| Checks cancelled twice (`:20108`) | Cron starts a rework worker. |
| Sync PR refused (`:18757`) | PM reads the refusal and files the fix. |
| Coordinator terminal gone (`:13111`), Orca refuses starts (`:15267`) | **Still Elon**, case 5. |
| `role:muggle` hand start (`:19046`) | **Still Elon.** The one leftover outside the five cases, because the walker must start in a clean folder. Moving it to `qa-sdet` is a later change. |

## 4. P0 implementation plan

Six of the ten slices edit `fleet-watch.py`, so by our own overlap rule they run one after another. The other lanes run beside them.

| Slice | Change | Files | Test | Expected effect |
| --- | --- | --- | --- | --- |
| **A1** | Move `stall` and `open_handoffs` before `babysit`, with a 30 s cap | `fleet-watch.py` | New `test_fleet_watch_phase_order.py`: a slow scan still runs `stall` | Stall recovery runs on every pass with a good inventory |
| **B1** | Notes parser, and `post-verdict.sh` format check | `ship.sh`, `post-verdict.sh` | `ship-verdicts.test.sh`, with the #18719 and #18723 Verdicts as fixtures, expecting 3 and 1 | Removes false refusals between Verdict and merge |
| **C1** | `issue_state.py` with the table as data. The gate, `claim_issue` (every role), `release_claim` and `close_after_fails` call it | New `issue_state.py`, `issue-label-gate.sh`, `worker-startup.sh` | New table test covering each allowed move and each refused pair; `issue-label-gate.test.sh` | Ends rows B, C and D of 1.3 |
| **D1** | Move the refill brief out of Python, then add Job 1c, the new authority, folding and the main check | New `backlog-refill-brief.md` in the template docs, `triage-worker-brief.md`, `architect-pm-work.md`, and the loader in `fleet-watch.py` | Brief lint, and a test that no "only reports" ban remains | Main source of new supply |
| **A2** | Label writes go through `issue_state.py`. Add `reconcile`: heal, requeue orphans, typed blockers | `fleet-watch.py` | New reconcile test: each healing pair, date, deploy, unreadable list | Orphans clear in minutes. The worst seen was 5431 |
| **A3** | Close redesigns automatically | `fleet-watch.py`, wording in `pr-review.sh` | Each guard blocks a close; the issue ends with only `needs-triage` | Label to close about 10 to 15 minutes at most. The worst seen was 130 |
| **A4** | `ready_floor`, live claims only, one overlap function, timer per repo | `fleet-watch.py`, new `lib/overlap_paths.py`, `check-issue-overlap.sh`, `issue-label-gate.sh`, `check-backlog-floor.sh`, `check-pipeline-sla.py`, example config | `test_check_issue_overlap.py`, `test_check_backlog_floor.py`: the same glob case through all callers | One goal, and refills overlap across repos |
| **A5** | Detached starts and freest host placement | `fleet-watch.py`, new `record-start.py` | Slow start stub: the pass ends under 120 s, with no double start after a killed pass | Largest cut in `issue_start_budget` holds, since the pass stops waiting 43 to 136 s per start |
| **C2** | Turn off the `agy` feedback survey | `.gemini/antigravity-cli/settings.json` | `setup-antigravity-hooks.test.sh`: the written settings have the survey off | Frees seats held by the survey |
| **E1** | Spec parity rule | `lib/protected-paths.sh`, `check-intent-roots.sh` | Intent trailer accepted for `spec.md`, still refused for `intent.md` | New specs reach Job 1b at once |

**Issues.** `blocked` is used only where a slice needs the result of another. Slices that only share a file stay in the queue and wait on the overlap hold.

| Slice | Issue | State when filed | Waits for |
| --- | --- | --- | --- |
| A1 | #3332 | `ready-for-agent` | Nothing |
| B1 | #3333 | `ready-for-agent` | Nothing |
| C1 | #3334 | `ready-for-agent` | Nothing |
| C2 | #3335 | `ready-for-agent` | Nothing |
| E1 | #3336 | `ready-for-agent` | Nothing |
| D1 | #3337 | `blocked` | C1 |
| A2 | #3338 | `blocked` | A1, C1 |
| A3 | #3339 | `blocked` | A2 |
| A4 | #3340 | `blocked` | D1, C1 |
| A5 | #3341 | `blocked` | A2 |

**Not filed yet: the board migration.** After A2 lands, one last change applies section 2.4 to open issues, deletes the retired labels from each repo, moves the label write in `ship.sh` to `issue_state.py`, and updates `team.md`, `elon-dispatch.md` and `issue-labels-migrate.py`. Decision 2 is complete only when it ships.

**Gates.** B1 edits `ship.sh`, so it needs a Countersign. E1 edits the approval check, so it needs an `Owner-approved:` trailer.

**Riskiest slice.** A5. A detached start loses its exit code, so the result must be read back from a record. Ship it alone, after A2 can requeue a lost start.

**Done means**, over 7 days, from the same log:

| Measure | 2026-12-30 | Target |
| --- | --- | --- |
| Passes that reach `stall` | 102 finished passes skipped it, plus the killed ones | At least 99% |
| Passes with runnable supply of 12 or more, or an exhausted notice | 192 of 289 passes were logged under the floor (12, later 15) | At least 90% |
| `issue_start_budget` holds per day | 992 | Under 100 |
| Open issues with no state label or a conflicting pair | 30 (section 2.4) | 0 |
| Notices to Elon outside section 3.4 | Not counted today | 0 |

## 5. Owner decisions

All five were approved as recommended on 2026-12-30 (chat: 1:a 2:a 3:a 4:a 5:a). They are locked. A change needs a new owner decision.

1. **Floor.** `work_order.ready_floor` is 12, and the refill target is 24.
2. **Board labels.** `status:接下來` and `status:等你決定` are deleted. `ready-for-agent` and `owner` carry those meanings. `status:進行中` stays, because it is the in progress state and not a copy of another label.
3. **The 54 old specs under an accepted intent.** The PM sorts them into one list, and the owner approves or archives them in one batch. None is filed before that answer. The list is project issue #18776.
4. **Redesign PRs.** Cron closes them after 10 minutes, under the guards in section 3.2.
5. **PM authority.** The PM may move `blocked` issues and answered `owner` issues. This lifts the #2943 limit. The PM still never answers an owner question.

## 6. Low-risk fast-ship and head-checks deduplication (#3331)

Owner approved (2026-12-30) two cycle time reductions built on top of slices B1 (#3333) and A2 (#3338):

1. **Shared fail-closed `low_risk_fast_ship` predicate (`script/fleet-watch.py` and `script/ship.sh`).** A PR skips spawning a separate `qa-sdet` worker and ships through `ship.sh` on this lane only when all three hold: (a) an unflagged `Checks: PASS` receipt exists at the current head with green required status checks, (b) a cold cross-family `Review: PASS` exists at the current head (different model family from the `Builder:` line) with zero uncovered `Review: FAIL`, `Verdict: FAIL`, or unresolved review threads (checked by `fleet-watch.py` when present in PR data), and (c) every changed path (including rename old names, with fewer than 100 files) matches the strict allowlist (`docs/**` non-code files, `*.md`/`*.mdx`, `changelog.d/**`, `**/locales/**/*.json` and sibling i18n JSON directories, or `size:S` non-code copy files) and matches zero high-risk paths. `low_risk_high_risk_path` in `script/fleet-watch.py` (shared with `script/ship.sh` in fail-closed mode) marks a path high risk when it hits `money-paths.sh`, `pr-tier.py`, `_DOTFILES_M_PROTECTED`, folder/file-type patterns (`api/`, `routes/`, `ios/`, `.sql`, deploy/config trees), or the single word check: each path segment is lowercased with non-alphanumeric characters stripped so `sign-in`, `signIn`, and `sign_in` all match the stem list (`auth`, `login`, `logon`, `signin`, `signup`, `signout`, `session`, `security`, `permission`, `tenan`, `csrf`, `token`, `webhook`, `money`, `payment`, `stripe`, `wallet`, `ledger`, `billing`, `subscri`, `payout`, `refund`, `invoice`, `pricing`, `deploy`, `production`, `rollback`, `dockerfile`, `dockercompose`, `prisma`, `migration`, `schema`, `secret`, `credential`, `password`, `passkey`, `passcode`) as substrings, while short acronyms (`prod`, `acl`, `rls`, `cors`, `rbac`, `jwt`, `otp`, `mfa`, `totp`) match as whole words after separator and camelCase splitting so `products` and `urls` do not match. High-risk paths and `size:M`/`size:L` behavior changes are rejected from both `low_risk_fast_ship` and `size:S` fast-ship so they keep mandatory independent `qa-sdet` (and `secops-finops` when applicable) Verdict. The legacy `docs` lane remains for existing markdown-only PRs without `Checks: PASS` receipts. When `ship.sh` lands a PR on `low_risk_fast_ship`, it appends the fast-ship reason to `${SHIP_AUDIT_LOG:-$HOME/.claude/state/ship-audit.log}`.
2. **Idempotent `head-checks` dispatch and posting (`script/fleet-watch.py` and `script/head-checks.sh`).** `head-checks.sh` checks for an existing unflagged `Checks: PASS` receipt at the PR head before creating a worktree, holds a per-(PR, head) lock `_checks-pr<N>-<head12>.lock` through posting the receipt, and re-checks for an existing `Checks: PASS` before posting its comment so concurrent or repeated triggers never post duplicate `Checks: PASS` comments. When another run already holds that lock, the newcomer waits up to `HEAD_CHECKS_WAIT_SECONDS`, skips with exit 0 only if `Checks: PASS` exists after waiting, runs the checks itself if the holder ended without `Checks: PASS`, and exits non-zero on timeout so no run reports green without a verified pass. An explicit `HEAD_CHECKS_FORCE_RECHECK=1` permits a re-check only when `main` has moved past the receipt's `main=` SHA. `fleet-watch.py` suppresses re-queuing when `Checks: PASS` already exists, the per-head lock is live, or an in-flight dispatch for the same `(head, stale_main_key)` is still within `HEAD_CHECKS_IN_FLIGHT_TTL` (600 s).
