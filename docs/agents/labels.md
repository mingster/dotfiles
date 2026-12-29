# Labels

Every label the team uses, in one place. One set of 22 issue labels serves every repo of the team. `script/fleet-watch.py` reads it to pick, order and route work without a coordinator turn. A normal ready issue carries only `ready-for-agent` and `P2`, and every open issue carries a state and a P label (Gate at filing). The script code is the source of truth: when a script and this page disagree, the script wins and this page is the bug.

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

## State (4)

An open issue without a hold label carries `needs-triage` or `ready-for-agent`, never both.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `needs-triage` | Brief incomplete, failed `script/brief-lint.sh`, or awaiting priority and routing review. | architect-pm (Team rules below, Labels). `script/fleet-watch.py` adds it and removes `ready-for-agent` when the brief lint fails on a ready issue, and when a worker start fails with no PR. `script/issue-labels-migrate.py` gives it to an open issue with no state and no hold label. | architect-pm rewrites and labels the issue. fleet-watch never starts it. A second lint failure on the same brief adds an `issue_lint_stuck=<n>` digest line instead of another comment. |
| `ready-for-agent` | Lint clean brief, one P label, no hold label, no open `blockedBy` edge. | architect-pm or the owner, after triage. | fleet-watch starts it when it is eligible (acceptance criteria present, no hold label, not blocked, no open PR already closing it, unless a planned fix round is due). A planned fix round (#3239) starts through the same issue start path with `--pr <n>` when the body carries `## Fix round` and the non-draft open PR has an unanswered Review or Verdict FAIL at its head (no live worker, no `needs-redesign` or `needs-elon` label, once per head, up to 2 rounds). `script/worker-startup.sh` claims the issue before a builder start (`claim_issue`) and `script/fleet-watch.py` removes the label when its start succeeds, so the issue scan never starts a second worker. issue_scan also skips any issue with a live dispatch whose title starts with `#<n>|`, whatever its labels. `script/worker-startup.sh` (`refuse_live_duplicate`) refuses, with exit 2, any start for an issue that already has a live worker of the same role class in the same repo (builder roles are one class; a bundle covers every `#n` on its `Issues:` and `Refs:` lines). An unreadable task list refuses too. A hand start overrides both with `--allow-overlap REASON`. fleet-watch never passes it, and with `FLEET_WATCH=1` in the environment an unreadable list refuses even with it. fleet-watch parks a refused issue and relabels it `needs-triage`, except transient waits (including `is already checked out` on `--pr`, which tries another free host or defers and keeps `ready-for-agent`). A builder start whose last closed, unmerged PR that Closes, Fixes or Resolves the issue has two `Review: FAIL` comments is refused until `ready-for-agent` is added again after the close (`refuse_after_two_fails`). `worker-startup.sh --close-after-fails` closes such a PR and moves its issues to `needs-triage`. |
| `needs-redesign` | A PR failed Verdict or Review twice with a repeated defect or a design flaw, or failed three times. | Automation only. `script/fleet-watch.py` adds it to the PR when the second rework round is spent and the head is still red. `script/pr-review.sh` adds it when it posts a `Review: FAIL` that is the third FAIL on the PR, or the second with a class other than `mechanical` (#2559). A second FAIL with `Class: mechanical` gets no label and one more patch on the same PR (`Third patch allowed`). Every Review or Verdict FAIL by the reviewer login counts, edited ones included. Once the label is on, a `Redesign due:` line was posted, or the PR has three FAIL comments, `pr-review.sh` refuses every later review on the PR: it posts nothing, runs no reviewer and exits 3. | The coordinator closes the PR with the lesson and dispatches a redesign. fleet-watch skips a PR that carries it. |
| `needs-elon` | An automation cap was reached. | Read by `script/fleet-watch.py` (the name comes from `worker_stall.needs_elon_label` in `script/fleet-watch.config.example.json`) and skipped for rework. No script adds it today (the "failed twice" issue was retired, see `docs/agents/fleet-watch-design.md`), so a person or a role applies it. | The coordinator decides and removes it. |

An issue body whose `## Allowed files` names a page or server action of an admin app that also ships on mobile (the path pattern is in `script/brief-lint.sh`, Mobile parity) also fails `script/brief-lint.sh --issue-body`, with any labels, until it has one of these lines (#2716):

- `Mobile parity: paired #1234` (the iOS and Android work is in that issue)
- `Mobile parity: deferred #1234` (the mobile work comes later, in that issue)
- `Mobile parity: web-only (reason)` (the reason cannot be empty)

Test files (under `__tests__/`, or ending in `.test.ts` or `.test.tsx`) do not count as admin paths. Other pages need no line.

`script/team-audit.sh` (the `labels` check) reports any open `ready-for-agent` issue that also carries `blocked`, `owner`, `deferred`, `tracking`, `needs-triage`, `needs-elon` or `needs-redesign`. The remedy is to remove `ready-for-agent` until the conflicting label is cleared.

## Priority (4)

Every `ready-for-agent` issue carries one of these. fleet-watch ranks them in `issue_scan_priority` in `script/fleet-watch.py`. No P label ranks as `P2`. A `bug` label ranks as `P0`.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `P0` | Production down, security hole, wrong money amount, or broken trunk. Replaces `hotfix` and `incident`. | architect-pm at triage. `script/issue-labels-migrate.py` gives it to an issue that had `bug`, `hotfix` or `incident`, and drops its other P labels. | Starts first. `script/team-audit-metrics.ts` counts the P0 issues filed this month, and counts a PR titled or labeled `hotfix` as a bad merge. |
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

## Hold (4)

A hold label keeps fleet-watch from starting the issue (`ISSUE_HOLD_LABELS` in `script/fleet-watch.py`) and never sits with `ready-for-agent`. When `script/issue-labels-migrate.py` finds both on an issue it removes `ready-for-agent`.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `blocked` | Waits on an external dependency, another repo or reporter detail. The issue names what and who. | architect-pm or the coordinator. | The issue waits until the blocker clears, then the hold label comes off and `ready-for-agent` goes on. fleet-watch makes that change when every blocker is named as `Blocked by: #<n>`, all of them are closed and the body passes brief lint (`fleet-watch.md`, Unblock step). Any other blocker is cleared by hand. |
| `owner` | Waits on the owner: pause decisions, personal accounts, new page screenshots. | architect-pm or the coordinator. Reserved for owner work only. | The owner acts, then the hold label comes off. |
| `deferred` | Parked until a later milestone. | architect-pm or the coordinator. | Reviewed when the milestone arrives. |
| `tracking` | Umbrella issue that tracks child slices. | architect-pm when slicing a spec. | Never dispatched to one builder, so it does not need `deferred` (which is only for parked work). The child slices carry the work, and each names the epic (`#<n>`) in its body. An open epic with no live worker and no open PR on it or a slice is flagged by `elon-tick.sh` (W4) and, at most every 6 hours, by a fleet-watch digest line: audit the remaining slices or close it. `deferred` or `blocked` silences it. |

## Gate at filing

Every open issue carries one state label and one P label from the minute it is filed. `script/issue-label-gate.sh [--apply] [--repo OWNER/REPO]` is the mechanical check (`script/tests/issue-label-gate.test.sh` is its test). The default is a dry run that prints what it would change. It applies these rules:

- No state label (`needs-triage`, `ready-for-agent`, a hold label or `status:進行中`): add `needs-triage`.
- No `P0` to `P3` label: add `P2`.
- `status:進行中` beats a leftover `needs-triage` or `ready-for-agent`: both come off.
- Board status labels follow the state (see Status below).

Who runs it: `script/worker-startup.sh` runs it with `--apply` before every hand dispatch, so a worker start labels any issue filed without labels. The coordinator and architect-pm also run it right after filing an issue (`templates/agent-team/.claude/agents/elon.md`, Musts), and file with `gh issue create --label needs-triage --label P2` so the labels exist at filing. The gate only fills gaps: architect-pm still sets the real priority and moves the issue to `ready-for-agent` at triage. It never starts an issue. The gate reads only open issues of one repo, so run it once per project repo. fleet-watch does not run it yet.

## Status (board view)

Four labels show the state on the board in plain words. They are views of the state above, never routing inputs: fleet-watch ignores them. They sit outside the 22 issue labels.

| Label | Meaning | Set by and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `status:接下來` | Ready and queued: the next batch to dispatch. | `script/issue-label-gate.sh`: added to a `ready-for-agent` issue with no hold label and not in flight, removed when the issue is no longer ready. | Goes when the worker starts. |
| `status:進行中` | A worker is building it now. | `script/worker-startup.sh` (`claim_issue`): added before a builder start, with `needs-triage` and `ready-for-agent` removed in the same edit. A failed start puts back the labels it changed (`release_claim`). Rework and verify starts leave it alone. | The issue closes with the merged PR, and `script/ship.sh` removes the label from every issue the PR body closes, in this repo or another (`clear_in_progress_after_merge`). A failed removal only warns. An issue closed any other way keeps the label until someone removes it by hand. If the worker dies without a PR, the coordinator removes the label and relabels the issue. |
| `status:等你決定` | Waits on the owner. | `script/issue-label-gate.sh`: added to an issue that carries `owner`, removed when `owner` is gone. | The owner acts and the `owner` label comes off. |
| `status:ideas` | Ideas and deferred concepts waiting for real demand. | Set by hand or the coordinator when closing a deferred idea as `NOT_PLANNED` to keep it out of `state:open`. `script/issue-label-gate.sh` never adds it to open issues, and `fleet-watch` ignores it. | Stays on the closed issue until real demand warrants reopening or filing a new issue. |

## Start order

The owner's order is Work rules 2 in `templates/agent-team/docs/agents/team.md`: the urgent exception, dotfiles `P0`, the project web go-live list (`P0` then `P1`), the project iOS go-live list, then the rest by priority, with other dotfiles issues ranked by their own P level (owner 2026-11-30, #2212). The scripts below do not read the go-live lists yet and still put dotfiles first in each tier; the coordinator passes `--skip-dotfiles-first REASON` when Work rules 2 ranks another issue higher. Two places enforce the script order:

- fleet-watch orders its issue scan (`issue_scan_queue_key` in `script/fleet-watch.py`): a red main or red gate fix, then `P0` or `bug` issues in any repo, then the rest. In each of these tiers it takes dotfiles first, then the project repos in their configured `repos` order (`work_order.queue_groups`, when set, ranks ahead of this repo order), then priority (`P0` first, no P label counts as `P2`), then platform in a project repo (Web, then LIFF, then iOS, then Android), then oldest first, then lowest number, then size (`size:S`, no size label, `size:L`) (owner 2026-12-26, #3047). The platform comes from the labels, else from the title before its first colon, else from the whole title. An issue that names no platform counts as Web, and one that names several takes the earliest. `script/elon-tick.py` names the next issue with the same key.
- The coordinator's hand dispatch path enforces it too. A hand start claims its issue (`ready-for-agent` off, `status:進行中` on) before the worker starts. A brief that says `Refs: #n` with no repo claims in the repo of the start (its `--repo` or worktree), not in the directory the script runs from. `script/worker-startup.sh` (`refuse_before_dotfiles`) refuses a builder start whose brief `Refs` another repo while a dotfiles issue is `ready-for-agent` with no hold label and not in flight. A `ready-for-agent` dotfiles issue counts only when it has acceptance criteria in its body or a comment (`issue_scan_has_acceptance` in `script/fleet-watch.py`, #2047). One without them is dropped before the count, so it never holds other repos back. It follows the three tiers of the issue scan above (#1818): a start whose referenced issue sits in an earlier tier than the best waiting dotfiles issue (a main red or red gate fix, then a `P0` or `bug` issue, then the rest) is not refused. Rework briefs, verify briefs, non-builder roles and a brief with no explicit repo are not refused. A start takes the free seat, so a ready dotfiles issue plus a start request is the whole seat test. A dotfiles issue that cannot start does not hold the other repos back (#1778): when fleet-watch refused it on placement or a host cap in the last 15 minutes it is in `dotfiles_deferred` in the fleet-watch state file (`FLEET_WATCH_STATE`), and `refuse_before_dotfiles` does not count it as waiting. It counts again once a pass starts it or the record is older than 15 minutes. `--skip-dotfiles-first REASON` overrides it and logs the reason. A failed `gh` call lets the start go on with a warning. `script/tests/worker-startup.test.sh` covers it.

An unlabeled or `needs-triage` dotfiles issue is not ready, so the gate above is what keeps it from being invisible: it gets labeled at the next start and architect-pm triages it first (`templates/agent-team/.claude/agents/elon.md`, Musts).

## Stale tasks

An Orca task is a view of work, not the work. `worker-release` settles the worker but leaves its task `blocked` or `failed`, so a task whose PR merged long ago still shows as dead work. `script/task-sweep.sh --run RUN_ID [--repo OWNER/REPO] [--apply]` marks such a task `completed` when the `Refs` line of its brief names this repo (or is a bare `#N`, which the dispatch scripts read as the host repo) and that issue or PR is closed. It prints one line per task, and a dry run is the default. A task with no `Refs` line, with another repo's `Refs`, or whose number is not in the repo is left alone. A task that failed on a still open issue stays `failed`. `script/tests/task-sweep.test.sh` is its test. The coordinator runs it with `--apply` at session start and after each merge (`elon.md`, Musts).

## Labels outside the 22

These are not issue labels, but scripts read or create them.

| Label | Meaning | Source and when | What happens next |
| ----- | ------- | --------------- | ----------------- |
| `review` | The runner label of the self hosted GitHub runner that runs the Review job. Not an issue or PR label. | `script/setup-review-runner.sh` registers a host's runner with `--labels review`. `.github/workflows/review.yml` selects it with `runs-on: [self-hosted, review]`. | The Review job runs on that host after Checks succeed on a PR. |
| `review-strong` | A retired PR label. A PR that still carries it gets a full opus review, never a carried forward pass, and is never skipped as docs only. | Read by `script/pr-review.sh` (`has_review_strong`). `script/issue-labels-migrate.py` maps it to `size:L` on issues. | Nothing sets it any more. Use `size:L` on the issue. |
| `author-family-<family>` | The model family that wrote a PR, so the reviewer can pick a different family. Optional. A trailer line `Author-Family: <family>` in a commit does the same. | Read by `script/pr-review.sh`. No script sets it. | The reviewer uses a family other than the author's. |

## Setting up and migrating labels

- `script/agent-team.sh project <dir> --labels` creates the 22 labels and the four `status:` labels on the GitHub remote of a new project. The names come from `issue-labels-migrate.py --print-labels`, so the two scripts never drift. It does not relabel issues; run `issue-labels-migrate.py OWNER/REPO --apply` for that.
- `script/issue-labels-migrate.py OWNER/REPO` prints counts as a dry run. `--apply` creates the 22 labels and relabels open issues. `--delete-old` then deletes the retired labels (`design:architect`, `design:arena`, `review-strong`, `area:e2e`, `secops`, `needs-info`, `owner-action`, `ready-for-human`, `bug`, `hotfix`, `incident` and the rest listed in its `RETIRED` table).
- `docs/agents/triage-labels.md` is a pointer to this page. `agent-team.sh` and a project's own `docs/agents/` expect that path, so it stays.
