# Labels

Every label the team uses, in one place. One set of 22 labels serves every repo of the team (6 state including `status:進行中`, 4 priority, 10 routing, `needs-redesign` for PRs, and `status:ideas` for closed issues). `script/fleet-watch.py` reads it to pick, order and route work without a coordinator turn. A normal ready issue carries only `ready-for-agent` and `P2`, and every open issue carries a state and a P label (Gate at filing). The script code is the source of truth: when a script and this page disagree, the script wins and this page is the bug.

Each table row names the label, what it means, who sets it (a role or a script, with the file), when, and what happens next.

## Team rules

Rule text moved verbatim from `team.md` (#2677); Work rules, Size lanes, Same-file rule and other row names in it refer to `team.md`.

- **Labels:** the 22 label set in `docs/agents/triage-labels.md` (meanings, scan order: `~/dotfiles/docs/agents/labels.md`): state `needs-triage`, `ready-for-agent`, `needs-redesign`, `needs-elon`; `P0` to `P3`; routing `size:S`, `size:L`, `role:pm`, `role:qa`, `role:ops`, `role:secops`, `role:growth`, `role:ux`, `role:support`, `role:muggle`; hold `blocked` (names what and who it waits on), `owner` (owner-reserved only), `deferred`, `tracking`. A hold label or `needs-triage` and `ready-for-agent` exclude each other: adding one removes the other. No `bug` or `enhancement` labels (a stray `bug` sorts as `P0`); `hotfix` and `incident` are `P0`; `size:L` replaces `design:architect`, `design:arena` and `review-strong`; no role label means fullstack-dev. A failed start with no PR returns to `needs-triage`. A ready issue is never hand dispatched, except `role:muggle`, which only the coordinator starts; architect-pm triages `needs-triage` in Work rules 2 order. Enforcer: `script/team-audit.sh` (labels).
- **Redesign:** a second failed Verdict or Review gets `needs-redesign` (set only by the coordinator, or `script/pr-review.sh` and fleet-watch for it), except a Review FAIL with `Class: mechanical`, which gets one more patch on the same PR. A third FAIL always gets it. After `Redesign due` `script/pr-review.sh` reviews no new head. The worker stops and reports the PR and both failures. An architect-pm grill (read only, other family) returns root cause and owner questions with recommendations; the coordinator closes the PR and starts a fresh worker on a first-principles brief naming both lessons, asking the owner only if that dead ends. Enforcer: `script/pr-review.sh`.

## The five canonical triage roles

The Matt Pocock skills (`triage`, `to-spec`, `to-tickets`) speak in five triage roles. This table maps them to the label strings used here. When a skill mentions a role (for example "apply the AFK-ready triage label"), use the label string from this table.

| Role in the skills | Label here        | Meaning                                              |
| ------------------ | ----------------- | ---------------------------------------------------- |
| `needs-triage`     | `needs-triage`    | The maintainer needs to evaluate this issue          |
| `needs-info`       | `blocked`         | Waiting on a reporter, a vendor or another repo      |
| `ready-for-agent`  | `ready-for-agent` | Fully specified, ready for an AFK agent              |
| `ready-for-human`  | `owner`           | Waits on the owner                                   |
| `wontfix`          | none              | Close the issue with the reason "not planned"        |

## State (6)

An open issue carries **exactly one** of six state labels. A closed issue carries none. `script/issue_state.py` is the single writer and checker (`move` and `check` subcommands; dry run by default). Every state write adds the target state and removes every other state label plus the retired board labels (`status:接下來`, `status:等你決定`) in one `gh issue edit` call. `deferred`, `ready-for-human`, `needs-elon` and `needs-redesign` on an issue count as old holds: only `pm` or `owner` may move such an issue.

| Label | The one meaning | Who acts next | Notes |
| ----- | --------------- | ------------- | ----- |
| `needs-triage` | The brief is not ready to build. | PM (`architect-pm`) | Set at filing (when no state label is present), on failed `script/brief-lint.sh`, after `close_after_fails`, or when a hold clears without a ready brief. fleet-watch never starts it. |
| `ready-for-agent` | A worker can start from this brief, with no question left. | Cron (`fleet-watch`) | Lint clean brief, one P label, no hold label, no open blocker, not `size:L`. `script/worker-startup.sh` (`claim_issue`) claims it for every role (including `qa-sdet` and `muggle`) through `script/issue_state.py` before starting the worker, and `release_claim` puts it back on a failed start. A verifier start on an issue already in progress changes nothing. |
| `status:進行中` | A live worker or an open PR holds this issue. | Worker | Set by `script/worker-startup.sh` (`claim_issue`) from `ready-for-agent` or `needs-triage`. Removed on merge by `ship.sh` (`closed`), or moved back on failed start (`release_claim`), redesign close (`close_after_fails`), or orphan requeue. |
| `blocked` | Waits for a fact a script can check. | Cron | Must carry one or more typed lines (`Blocked by: #N`, `Blocked until: YYYY-MM-DD`, `Blocked by deploy: <repo>@<sha>`). File overlap is never a `blocked` state. |
| `owner` | Waits for an answer only the owner or an outside party can give. | Owner | Lettered questions with a recommendation posted on the issue. Only `owner` can wait without limit. |
| `tracking` | A parent with child issues. Never built directly. | PM | Tracks child slices; never dispatched to a builder. |

### Transition table

`script/issue_state.py` holds this table as data (`TRANSITIONS`) and refuses any move or actor not in it (exit 1). Actor `owner` is permitted for every transition. "Lint" is `script/brief-lint.sh`.

| From | To | Trigger | Actor | Guard |
| --- | --- | --- | --- | --- |
| none | `needs-triage` | Issue filed, reopened, or seen without a state | `cron` | Adds `P2` if no priority |
| `needs-triage` | `ready-for-agent` | Brief is complete | `pm` | Lint passes, not `size:L`, not already on main, same file issues folded |
| `needs-triage` | `status:進行中` | Worker start on a `needs-triage` issue (hand start or triage worker) | `worker` | Every role (`claim_issue`) |
| `needs-triage` | `blocked` | A true dependency | `pm` | At least one typed blocker line, and no blocker is a parent of this issue |
| `needs-triage` | `owner` | An owner decision is missing | `pm` | No recorded answer covers it; lettered questions with a recommendation posted |
| `needs-triage` | `tracking` | Needs more than one PR | `pm` | At least one child filed |
| `ready-for-agent` | `status:進行中` | Worker start | `worker` | Every role (`claim_issue`), usage gate, free seat, no live duplicate, no live overlap |
| `ready-for-agent` | `needs-triage` | Lint fails, work already delivered, or the brief is withdrawn | `cron`, `pm` | Reason in a comment |
| `ready-for-agent` | `blocked`, `owner` | Dependency or missing owner decision found before start | `pm` | Removes `ready-for-agent` in the same edit |
| `status:進行中` | `ready-for-agent` | Start failed (`release_claim`), or worker is gone | `cron` | No live worker, no open PR, no unpushed work |
| `status:進行中` | `ready-for-agent` | Fix round planned after a FAIL | `pm` | PR open, unanswered FAIL, body has `## Fix round` |
| `status:進行中` | `needs-triage` | PR closed as a redesign (`close_after_fails`), or returned a second time | `cron` | Findings linked on the issue |
| `status:進行中` | `blocked`, `owner` | Worker finds a true dependency or a missing decision | `pm` | Same guards as from `needs-triage` |
| `status:進行中` | `closed` | PR merged | `ship` | PR closes the issue |
| `status:進行中` | `closed` | Work with no PR is done | `pm` | Acceptance evidence on the issue |
| `blocked` | `ready-for-agent` | Every typed line is satisfied | `cron`, `pm` | Lint passes, no line asks for a person |
| `blocked` | `needs-triage` | Lines satisfied but lint fails, no typed line, or block outdated | `cron`, `pm` | Reason recorded on the issue |
| `blocked` | `owner` | Missing owner answer found | `pm` | Never moves directly to `ready-for-agent` |
| `owner` | `needs-triage` | Owner answer recorded on this issue, or settled by an accepted doc | `cron`, `pm` | Link to the answer or accepted doc |
| `tracking` | `closed` | All children closed | `pm` | Parent Acceptance is met |
| `tracking` | `needs-triage` | Actually one unit of work | `pm` | No open child |
| any open | `closed` | Duplicate, already fixed, or not planned | `pm` | Evidence linked; "not planned" on an owner request needs the owner |

**Healing duplicate states.** When `cron` encounters an open issue carrying more than one state label, `script/issue_state.py` keeps the highest-precedence state in this order: `status:進行中`, `owner`, `tracking`, `blocked`, `needs-triage`, `ready-for-agent` (never promoting to `ready-for-agent` by mistake).

### Retired labels

These labels are retired (see `docs/design/dispatch-decision-tree-redesign.md` section 2.2). Until the board migration deletes them from GitHub, `status:接下來` and `status:等你決定` are removed automatically on any `script/issue_state.py` write, and the four old holds (`deferred`, `ready-for-human`, `needs-elon`, `needs-redesign` on issues) restrict moves to `pm` or `owner`.

| Retired label | Replaced by | Why |
| --- | --- | --- |
| `status:接下來` | `ready-for-agent` | Duplicate view that drifted beside `status:進行中`. |
| `status:等你決定` | `owner` | Duplicate view of `owner`. |
| `deferred` | `blocked` with `Blocked until:`, or closed with `status:ideas` | An undated park never ends. |
| `ready-for-human` | `owner` | Duplicate hold label. |
| `needs-elon` | Notice to Elon (design section 3.4) | Escalations are messages, not a state. |
| `needs-redesign` (on issues) | `needs-triage` | `needs-redesign` is PR-only; the issue goes back to `needs-triage`. |
| `role:dev` | No role label | Same meaning as the default (`fullstack-dev`). |
| `needs-info` | `owner`, or `needs-triage` if PM can resolve | Named no next actor. |
| `bug`, `hotfix`, `incident` | `P0` to `P3` | Priority is already carried by `P` labels. |
| `wontfix` | Closed as not planned | GitHub records the close reason. |
| `design:*`, `review-strong` | `size:` and review rules | Old routing labels. |

An issue body whose `## Allowed files` names a page or server action of an admin app that also ships on mobile (the path pattern is in `script/brief-lint.sh`, Mobile parity) also fails `script/brief-lint.sh --issue-body`, with any labels, until it has one of these lines (#2716):

- `Mobile parity: paired #1234` (the iOS and Android work is in that issue)
- `Mobile parity: deferred #1234` (the mobile work comes later, in that issue)
- `Mobile parity: web-only (reason)` (the reason cannot be empty)

Test files (under `__tests__/`, or ending in `.test.ts` or `.test.tsx`) do not count as admin paths. Other pages need no line.

`script/issue_state.py check --repo OWNER/REPO [--issue N]` prints each open issue with no state label or more than one state label and exits 1 when any violation exists. `script/team-audit.sh` (the `labels` check) also flags contradictory pairs.

## Priority (4)

Every `ready-for-agent` issue carries one of these. fleet-watch ranks them in `issue_scan_priority` in `script/fleet-watch.py`. No P label ranks as `P2`. A `bug` label ranks as `P0`.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `P0` | Production down, security hole, wrong money amount, or broken trunk. Replaces `hotfix` and `incident`. | architect-pm at triage. `script/issue-labels-migrate.py` keeps the existing P label on an issue that had `bug`, `hotfix` or `incident` and drops the old label; an issue with no P label is printed for the PM to choose. | Starts first. `script/team-audit-metrics.ts` counts the P0 issues filed this month, and counts a PR titled or labeled `hotfix` as a bad merge. |
| `P1` | Core workflow broken without a workaround, or a release blocking slice. | architect-pm at triage. | Starts after every `P0`. Counted by `script/team-audit-metrics.ts`. |
| `P2` | Standard unit of work. The default. | architect-pm at triage. | Starts after `P1`. |
| `P3` | Minor polish or cleanup. | architect-pm at triage. | Starts last. |

A bug gets the P label of its impact, not `P0` by default (owner 2026-11-30, #2212). There are no `bug` or `enhancement` labels. An issue with several P labels keeps the highest when `script/issue-labels-migrate.py` runs.

## Routing (10)

No routing label means `fullstack-dev` on the Workhorse tier. The role picks the provider and model through `usage-gate.py pick --role`. Labels never name a provider or a model. Routing is read in `issue_scan_route` and `ISSUE_ROLE_ROUTES` in `script/fleet-watch.py`.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `size:S` | Light tier unit. One PR, one builder, at most 3 non-test files plus tests and a changelog fragment. No deploy, no new script, no live or heavy step. Never a `Sweep:` issue. Owner goal: merged within 30 minutes of worker start. Anything else is at least `size:M`. | architect-pm at triage. | Starts as `fullstack-dev-small`. Sorts before an unsized issue of the same priority. |
| `size:M` | Middle unit. One PR, one builder, at most about 5 non-test files plus tests and a changelog fragment. No new script, no deploy step. A `Sweep:` issue is always M and may reach 15 non-test files and 150 non-test changed lines; a UI sweep always needs a cross-family Verdict (`pipeline-gates.md`, Sweep lane). Budget 45 minutes from worker start. The owner gave no M limits, so architect-pm set this midpoint; an owner comment corrects it, not the builder. | architect-pm at triage. | Starts as `fullstack-dev`, like an unsized issue. An unsized issue counts as M for the budget. |
| `size:L` | Strong tier unit and Strong PR review. Replaces `design:architect`, `design:arena` and `review-strong`. One PR, at most about 8 files, one new script at most, no deploy step. A deploy, a migration plus contract, or a change touching two repos is split into one issue per PR, each sized on its own. Owner goal: merged within 60 minutes of worker start. | architect-pm at triage. | Never with `ready-for-agent`: `brief-lint.sh --issue-body --labels` fails that pair, fleet-watch comments on it, and architect-pm slices it (`needs-triage`) or makes it `tracking`. `worker-startup.sh` refuses a builder start on it unless the brief names one slice (`#<n> L<k>`) or `--allow-large REASON` is given, and also refuses when it cannot read the issue labels. Such a start runs as `fullstack-dev` on the Strong tier (`usage-gate.py pick --tier strong`). With `role:ops` it starts as `release-manager` on the Strong tier. Its first rework round is Strong too. `pr-review.sh` gives Strong review when the label is on the PR or its closing issue. Sorts after an unsized issue. |
| `role:pm` | Runs as architect-pm. | architect-pm at triage. | The worker title role is `architect-pm`. |
| `role:qa` | Runs as qa-sdet. | architect-pm at triage. | The worker title role is `qa-sdet`. |
| `role:ops` | Runs as release-manager. | architect-pm at triage. | The worker title role is `release-manager`. |
| `role:secops` | Runs as secops-finops. | architect-pm at triage. | The worker title role is `secops-finops`. |
| `role:growth` | Runs as sales-marketing. | architect-pm at triage. | The worker title role is `sales-marketing`. |
| `role:ux` | Runs as ux-uat. | architect-pm at triage. | The worker title role is `ux-uat`. |
| `role:support` | Runs as support-csm. | architect-pm at triage. | The worker title role is `support-csm`. |
| `role:muggle` | A Walk or Audit by a code-blind `muggle`. Hand dispatch only, whatever other role or size label sits beside it. | architect-pm or the coordinator. | fleet-watch never starts it (`MANUAL_DISPATCH_ROLE_LABELS`) and never lints or relabels it. Each pass records the skip reason `muggle_hand_dispatch`, and a digest line names the issue at most every 6 hours. `elon-tick.sh` names it under W4. Both stay quiet while a blocker is open or a worker is on the issue. It does not count as ready supply. The coordinator starts the muggle in a scratch folder and swaps `ready-for-agent` for `status:進行中` by hand (`coordinator-operations.md`, Walk and Audit dispatch). |

An issue that already needed a second PR or a second Verdict FAIL is resized or split before its next start, whatever its size label.

## Hold states (3)

`blocked`, `owner` and `tracking` are three of the six state labels above (and `deferred` is retired). A hold state keeps fleet-watch from starting the issue (`ISSUE_HOLD_LABELS` in `script/fleet-watch.py`) and never sits with `ready-for-agent`. Every state write goes through `script/issue_state.py`, which removes every other state label in the same edit.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `blocked` | Waits on an external dependency, another repo or reporter detail. The issue names what and who. | architect-pm or the coordinator. | The issue waits until the blocker clears, then the hold label comes off and `ready-for-agent` goes on. fleet-watch makes that change when every blocker is named as `Blocked by: #<n>`, all of them are closed and the body passes brief lint (`fleet-watch.md`, Unblock step). Any other blocker is cleared by hand. |
| `owner` | Waits on the owner: pause decisions, personal accounts, new page screenshots. | architect-pm or the coordinator. Reserved for owner work only. | The owner acts, then the hold label comes off. |
| `tracking` | Umbrella issue that tracks child slices. | architect-pm when slicing a spec. | Never dispatched to one builder. The child slices carry the work, and each names the epic (`#<n>`) in its body. An open epic with no live worker and no open PR on it or a slice is flagged by `elon-tick.sh` (W4) and, at most every 6 hours, by a fleet-watch digest line: audit the remaining slices or close it. `blocked` silences it. |

## Gate at filing

Every open issue carries one state label and one P label from the minute it is filed. `script/issue-label-gate.sh [--apply] [--repo OWNER/REPO]` is the mechanical check (`script/tests/issue-label-gate.test.sh` is its test). The default is a dry run that prints what it would change. It sends every state change through `script/issue_state.py`, keeps overlap and `brief-lint.sh` checks for `--issue N --add-label ready-for-agent`, and never adds `status:接下來` or `status:等你決定`:

- No state label (and no old hold): move to `needs-triage` (`cron`) and add `P2` if no `P0` to `P3` label is present.
- Multiple state labels: heal to the highest-precedence state via `script/issue_state.py`.
- Retired board labels (`status:接下來`, `status:等你決定`): removed on any write.
- Old hold labels (`deferred`, `ready-for-human`, `needs-elon`, `needs-redesign`): left for `pm` or `owner` to move.

Who runs it: `script/worker-startup.sh` runs it with `--apply` before every hand dispatch, so a worker start labels any issue filed without labels. The coordinator and architect-pm also run it right after filing an issue (`templates/agent-team/.claude/agents/elon.md`, Musts), and file with `gh issue create --label needs-triage --label P2` so the labels exist at filing. The gate only fills gaps: architect-pm still sets the real priority and moves the issue to `ready-for-agent` at triage. It never starts an issue. The gate reads only open issues of one repo, so run it once per project repo. fleet-watch does not run it yet.

## Status (board view)

`status:進行中` is now one of the six state labels above. `status:接下來` and `status:等你決定` are retired: `script/issue-label-gate.sh` no longer adds them and `script/issue_state.py` removes them when present. `status:ideas` stays for closed issues only.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `status:進行中` | A live worker or an open PR holds this issue. | `script/worker-startup.sh` (`claim_issue`) moves `ready-for-agent` or `needs-triage` to `status:進行中` through `script/issue_state.py` for every role (including `qa-sdet` and `muggle`). A failed start puts back the previous state (`release_claim`). Rework, verify, and starts on an issue already in progress make no label call. | The issue closes with the merged PR, and `script/ship.sh` removes the label (`clear_in_progress_after_merge`). `worker-startup.sh --close-after-fails` moves linked issues to `needs-triage` through `script/issue_state.py`. |
| `status:ideas` | Ideas and deferred concepts waiting for real demand. | Set by hand or the coordinator when closing a deferred idea as `NOT_PLANNED` to keep it out of `state:open`. `script/issue-label-gate.sh` never adds it to open issues, and `fleet-watch` ignores it. | Stays on the closed issue until real demand warrants reopening or filing a new issue. |

## Start order

The owner's order is Work rules 2 in `templates/agent-team/docs/agents/team.md`: red main or red gate first, then strict cross-repo priority `P0 > P1 > P2 > P3` (`bug` ranks `P0`, no P label counts as `P2`), with `dotfiles` breaking ties only within the same priority level (owner 2027-01-02, #3665). The coordinator passes `--skip-dotfiles-first REASON` when overriding a same or lower priority dotfiles tie-break. Two places enforce the script order:

- fleet-watch orders its issue scan (`issue_scan_queue_key` in `script/fleet-watch.py`): a red main or red gate fix, then `P0` or `bug` issues in any repo, then strict `P1 > P2 > P3` across all repos (no P label counts as `P2`). Within the same priority level it takes `work_order.queue_groups` (when set), then `dotfiles` first, then the project repos in their configured `repos` order, then platform in a project repo (Web, then LIFF, then iOS, then Android, then Locale/Copy), then oldest first, then lowest number, then size (`size:S`, no size label, `size:L`) (owner 2026-12-26, #3047; updated 2027-01-02, #3665). The platform comes from the labels, else from the title before its first colon, else from the whole title. An issue that names no platform counts as Web, and one that names several takes the earliest. `script/elon-tick.py` names the next issue with the same key.
- The coordinator's hand dispatch path enforces it too. A hand start claims its issue (`ready-for-agent` off, `status:進行中` on) before the worker starts. A brief that says `Refs: #n` with no repo claims in the repo of the start (its `--repo` or worktree), not in the directory the script runs from. `script/worker-startup.sh` (`refuse_before_dotfiles`) refuses a builder start whose brief `Refs` another repo while a `dotfiles` issue of the same or higher priority is `ready-for-agent` with no hold label and not in flight. A `ready-for-agent` dotfiles issue counts only when it has acceptance criteria in its body or a comment (`issue_scan_has_acceptance` in `script/fleet-watch.py`, #2047). One without them is dropped before the count, so it never holds other repos back. It follows the same priority tiers as the issue scan above (#1818, #3665): `0` main red or red gate, `1` `P0` or `bug`, `2` `P1`, `3` `P2` or unlabeled, `4` `P3`. A start whose referenced issue has a strictly higher priority (lower tier) than the best waiting dotfiles issue is never refused, so a `dotfiles P3` issue never blocks a product repo `P1` or `P2` start; `dotfiles` only blocks same or lower priority starts. Rework briefs, verify briefs, non-builder roles and a brief with no explicit repo are not refused. A start takes the free seat, so a ready dotfiles issue plus a start request is the whole seat test. A dotfiles issue that cannot start does not hold the other repos back (#1778): when fleet-watch refused it on placement or a host cap in the last 15 minutes it is in `dotfiles_deferred` in the fleet-watch state file (`FLEET_WATCH_STATE`), and `refuse_before_dotfiles` does not count it as waiting. It counts again once a pass starts it or the record is older than 15 minutes. `--skip-dotfiles-first REASON` overrides it and logs the reason. A failed `gh` call lets the start go on with a warning. `script/tests/worker-startup.test.sh` covers it.

An unlabeled or `needs-triage` dotfiles issue is not ready, so the gate above is what keeps it from being invisible: it gets labeled at the next start and architect-pm triages it first (`templates/agent-team/.claude/agents/elon.md`, Musts).

## Stale tasks

An Orca task is a view of work, not the work. `worker-release` settles the worker but leaves its task `blocked` or `failed`, so a task whose PR merged long ago still shows as dead work. `script/task-sweep.sh --run RUN_ID [--repo OWNER/REPO] [--apply]` marks such a task `completed` when the brief names this repo and that issue or PR is closed. Accepted `Refs` forms are `Refs OWNER/REPO#N`, `Refs: OWNER/REPO#N`, the short repo name `Refs REPO#N` or `Refs: REPO#N` (matching the repo part of `OWNER/REPO`), and a bare `Refs #N` or `Refs: #N` (which counts as the host repo unless a later `Refs` line names a repo for the same number `N`). A brief with an unreadable `Refs` line is kept. A `#N|` task title counts only when the brief has no `Refs` line at all. It prints one line per task, and a dry run is the default. A task for another repo, with an unreadable `Refs` line, with neither a `Refs` line nor a `#N|` title, or whose number is not in the repo is left alone. A task that failed on a still open issue stays `failed`. `script/tests/task-sweep.test.sh` is its test. The coordinator runs it with `--apply` at session start and after each merge (`elon.md`, Musts).

## Labels outside the 22

These are not issue labels, but scripts read or create them.

| Label | Meaning | Source and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `review` | The runner label of the self hosted GitHub runner that runs the Review job. Not an issue or PR label. | `script/setup-review-runner.sh` registers a host's runner with `--labels review`. `.github/workflows/review.yml` selects it with `runs-on: [self-hosted, review]`. | The Review job runs on that host after Checks succeed on a PR. |
| `review-strong` | A retired PR label. A PR that still carries it gets a full opus review, never a carried forward pass, and is never skipped as docs only. | Read by `script/pr-review.sh` (`has_review_strong`). `script/issue-labels-migrate.py` maps it to `size:L` on issues. | Nothing sets it any more. Use `size:L` on the issue. |
| `author-family-<family>` | The model family that wrote a PR, so the reviewer can pick a different family. Optional. A trailer line `Author-Family: <family>` in a commit does the same. | Read by `script/pr-review.sh`. No script sets it. | The reviewer uses a family other than the author's. |

## Setting up and migrating labels

- `script/agent-team.sh project <dir> --labels` creates the 22 labels (6 state including `status:進行中`, 4 priority, 10 routing, `needs-redesign` for PRs, and `status:ideas` for closed issues; none of the retired `needs-elon`, `deferred`, `status:接下來`, `status:等你決定`) on the GitHub remote of a new project. The names come from `issue-labels-migrate.py --print-labels`, so the two scripts never drift. It does not relabel issues; run `issue-labels-migrate.py OWNER/REPO --apply` for that.
- `script/issue-labels-migrate.py OWNER/REPO` prints counts, manual-choice issues (`deferred`/`after-go-live`/`phase-2`/`backlog` with no other state, `ready-for-human` alone or with `needs-triage`, `needs-info`, and `bug`/`hotfix`/`incident` with no P label), and `tracking`-replaces-`blocked` blocker-move notices as a dry run. `--apply` creates the missing labels and writes every state change through `move_issue` in `script/issue_state.py` (`cron` and `pm` moves only, e.g. `status:等你決定` alone moves `cron` to `needs-triage` with a temporary `migrate:pending-owner` marker, then `pm` to `owner` and removes the marker; if the second edit fails, the marker stays on GitHub so rerunning `--apply` finishes the move, and unused `migrate:pending-*` labels are deleted once all moves succeed). `--delete-old` (with `--apply`) deletes retired labels (`needs-elon`, `deferred`, `status:接下來`, `status:等你決定`, `role:dev`, `design:architect`, `design:arena`, `review-strong`, `area:e2e`, `secops`, `needs-info`, `owner-action`, `ready-for-human`, `bug`, `hotfix`, `incident` and the rest listed in its `RETIRED` table) only when no open issue or open PR carries them; any label still in use is kept with a reason printed and exit 1, and any failed move or unreadable issue/PR list deletes nothing.
- `docs/agents/triage-labels.md` is a pointer to this page. `agent-team.sh` and a project's own `docs/agents/` expect that path, so it stays.
