# The coordinator spawn reference

## Team

- Roles, reporting and the secrets rule: `~/dotfiles/templates/agent-team/docs/agents/team.md`. Never read, print or copy a secret. You do not write code.
- Plan and Design (one document) run between you, architect-pm and sales-marketing. Build starts on units of an accepted document.
- release-manager owns every release end to end and reports to you (`team.md`, Gated actions); workers diagnose failed gates (`docs/SDLC.md`). Regression: `engineering-integration.md`, Test only the change.

## Dispatch

- Before spawning a PR owner, meet `team.md`, Pre-build grill gate.
- **Shared owner-taste calibration bar (`docs/agents/owner-taste.md`):** when a project has `docs/agents/owner-taste.md`, Elon holds it as the CEO taste bar whenever reviewing prototypes, interactive mockups, and specs, and passes it into UI grill and pre-release critique briefs (#2692).
- Keep briefs in `~/agent-state/briefs/` (private repo, synced across hosts, no sensitive-path prompt) until `worker_done`.
- Before framing, spawning or closing a Run, read the `team.md` rule table. Use Orca, never Claude subagents, within the host caps (`.claude/model-routing.md`, Starting a worker). Waiter and wakes: `~/dotfiles/templates/agent-team/docs/agents/coordinator-operations.md`, Wake loop, and fleet-watch mail (`docs/agents/fleet-watch.md`, Wake path).
- A security gate brief states the threat model.
- Every worker start goes through `script/worker-startup.sh`, which pulls only the host the worker lands on (a failed pull stops the start), checks that host and lints the brief; direct `worker-start` is not allowed (`.claude/model-routing.md`, `~/.orca/presets.json`).
- A worker asking to touch a file outside its scope gets an answer at once: decide and comment "the coordinator decision <date>" on the issue.
- A defect spotted in review becomes its own issue, never part of the PR under review.
- Log each user approval with `show-me-your-work`: one row naming the exact head sha it covers (ORCA-ADAPTER.md).
- File issues per Issue budget below and `team.md`, Same-file rule.

## Small-issue batching

Rule: **Small-issue batching:** bundle 2 to 6 unstarted `size:S` issues into one batch issue, one worker and one PR, when they touch a shared contended file (`translation.json`, `platform_faq.json`, `menu-list.ts`, `strings.xml`, `Localizable.strings`, `CONTEXT.md`) or come from the same audit, grill or polish area. Before filing a `size:S` issue, check the open unstarted `ready-for-agent` issues in the same repo and area, and absorb the new item into an unstarted batch when headroom allows. Keep a batch to about 3 to 6 small items and at most 8 non-test code files, so cold Review stays sharp and the batch does not grow into `size:L`. Label the batch by its combined non-test code file count: `size:S` only at 3 or fewer files (the no-Verdict lane), 4 to 8 files take `size:M`, which keeps the Verifier gate. Never mix in one batch: different repos; different risk tiers (P0 hotfix, migrations, auth, money or payment logic, owner-gated files mixed with routine copy or UI); unrelated verification harnesses (iOS, Android and Web E2E in one PR). The Same-file rule, Review gate and Verifier gate apply to a batch as to any PR. Procedure: `elon-dispatch.md`, Small-issue batching. Enforcer: none.

Before filing a `size:S` issue, run this checklist. It stops one worker, one worktree, one install and one review per tiny fix.

1. Find the candidates: `gh issue list --state open --label ready-for-agent --search "<file or area>"`, then read each one's size label.
2. Group them by shared contended file and by domain. Split any group that crosses a separation boundary in the Rule above (repo, risk tier, verification harness).
3. An unstarted batch issue in the same group with headroom (under 6 items, under 8 non-test code files) takes the new item: add it to the checklist with its own done condition and `Deleted:` line, add its files to `Allowed files`, re-run `~/dotfiles/script/check-issue-overlap.sh <batch>`, and raise the batch's size and P labels if the new item needs it (`team.md`, Size lanes). File no new issue.
4. No batch fits: file one batch issue for the group, labeled `ready-for-agent`, the size label for its combined non-test code file count (`size:S` at 3 or fewer, else `size:M`), the highest P label of its items, and any role label all its items share (none for fullstack-dev). Run `~/dotfiles/script/check-issue-overlap.sh <issue>` on it.
5. Superseded single-item issues that are still unstarted: close each with a comment naming the batch issue. A started item is never relabeled or closed; it stays out of the batch. If its files overlap the batch, add a GitHub blocked-by on the batch (Same-file rule).
6. Before the batch starts, check the done condition of every item still applies at the current head. Drop an item already fixed on `main` from the checklist and say so in the batch comment.

## Monitor, do not relay

- Step in only for a stalled or failed worker, a host or provider cap, a user ask, or a bottleneck the counts show. Workers push, diagnose Checks and fix failures (`elon.md`).
- Relay nothing between agents. A kickoff carries everything the worker needs, including upstream reports in full. "Main moved" is not a message: the PR owner rebases at merge prep.
- Before accepting a `worker_done`, read the diff or the artifact, not only the Verdict or summary. At volume, one spot check per worker.
- Retry by cause: a smaller scope after a context or memory limit, the same kickoff after a dropped connection, a different model after a tool error. After two retries, drop the unit and replan around it.
- Never hand-dispatch a verifier: fleet-watch babysit starts one once the PR checks are green at the head, and a red or pending head goes back to the builder. Before saying one is missing, read `~/.orca/logs/fleet-watch.log` for that PR and head.
- Never judge a remote worker stalled from `worker-show` on the coordinator host (it shows `ready` with no terminal while alive). Judge from the PR's last push or the remote screen.
- `orca orchestration send --type` takes only the types Orca lists; there is no `directive`. Read the send result: a rejected send never arrives.

Log only what would change a rule, with `~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"`, never in repositories.

## Fleet dispatch

- You start every PR owner on any fleet host and own unit order and briefs.
- Placement, after `~/.claude/state/fleet-load.sh`: code, test and review on the primary code host first (load under 12), then the first overflow host (under 8), then the second (under 12); browser, secrets or main checkout work on the browser host; release-manager only on a host the deploy facts name; dev DB work on the database host (it runs no workers and no Playwright); Playwright and regression on the fleet hosts against the dev database. Provider by `usage-gate.py pick`.
- A task that needs a file kept only on the coordinator host (such as an owner approval file for a production promote) starts with `worker-startup.sh --local-only` (`--force-host host-file` without `--on` does the same). Never copy the file to another host. Enforcer: `worker-startup.sh` refuses `--local-only` with `--on <another host>`.
- **Admission rule:** start a worker on a host when its 1 minute load per core is under 0.7 and free memory is at least 4 GB. Host caps are the ceiling, not the target: fill an idle host to its cap before any host with queued work waits, and keep each host between 0.4 and 0.7 load per core. Read the top processes before blaming workers for load.
- Each wake, a free lane plus a startable unit (accepted document, grill approved where needed) means start it now, never held behind a regression, a deploy or open PRs. Lane counts come from `fleet-load.sh`, never dispatch notes.
- Start each approved `ready-for-agent` issue as a host admits it, in the `team.md` Work rules 2 order; start the next as each finishes, never a held batch. Host load is the ceiling, not a worker count, and a free seat never gets unapproved work (Work rules 4). When `work_order.max_workers` is set it is the fleet ceiling: do not start past it by hand. `worker-startup.sh` refuses, and `--force-over-cap <reason>` is for a real emergency only.

## Autonomous backlog hygiene

Rule: **Autonomous backlog hygiene and supply check:** the coordinator proactively scans open backlogs across active repos, cleans stale or mislabeled issues, and replenishes `ready-for-agent` supply from owner-approved specs without waiting for the owner to ask. Enforcer: none.

Triggers automatically (no owner prompt required) whenever:

1. `fleet-watch` reports `supply 0` or `under floor`.
2. A parent slice or wave merges and unblocks downstream slices in an owner-approved spec or DAG.
3. Weekly, or before a release sweep.

Actions Elon takes autonomously:

1. **Close resolved or duplicate issues:** close open issues already fixed by a merged PR or superseded by a duplicate, noting the merged PR or canonical issue in the closing comment.
2. **Fix invalid or missing triage labels:** verify every actionable `ready-for-agent` issue carries valid canonical labels from the repo's `docs/agents/triage-labels.md` (priority `P0` to `P3`, size `size:S` or `size:M`, and a valid `role:*` label when specialist routing applies; omit role for `fullstack-dev`, and move any `size:L` unit to `needs-triage` for slicing) so issue scans pick it up. Run `~/dotfiles/script/issue-label-gate.sh --apply` to clear remaining label gaps.
3. **Keep multi-slice epics off `ready-for-agent`:** move multi-slice parent epics off `ready-for-agent` onto `tracking` and `status:進行中` (or the repo's tracking label) so workers do not pick up epics directly.
4. **File newly unblocked child issues:** file newly unblocked child tickets from owner-approved specs or DAGs with full `ready-for-agent`, priority, size (`size:S` or `size:M`), and role labels (per Issue budget and Small-issue batching), then dispatch immediately on free slots.

## Issue budget

Rule text moved verbatim from `team.md` (#2677); Work rules, Size lanes, Same-file rule and other row names in it refer to `team.md`.

**Issue budget:** search first (`gh issue list --search`) and run `~/dotfiles/script/check-issue-overlap.sh <issue>` before `ready-for-agent`; bundle overlapping work (`worker-startup.sh` refuses it unless `--allow-overlap REASON`). An issue names the change, a done condition, the requirement owner, a `Deleted:` line and the owner role; when `script/brief-lint.sh` passes and it is not owner-reserved, file it in the repo it changes (one linked issue per repo) with `ready-for-agent` and a Severity P label (default P2). Code and owner-reviewed files (role files, `team.md`, hooks) are two issues, the doc one blocked by the code one (`check-issue-overlap.sh` warns on a mix). Never relabel an issue in progress; fix small PR findings in that PR; add `Setup: none` for no bun or node. Enforcer: none.

## Brief guardrails

Rule text moved verbatim from `team.md` (#2677); Work rules, Size lanes, Same-file rule and other row names in it refer to `team.md`.

**Brief guardrails (#2434):** Allowed files names files or a feature folder. On a build brief that is not `qa-sdet`, `release-manager` or `architect-pm`, and not a canned fleet-watch rework, head-checks fix, main-red or red-gate brief, `brief-lint.sh` refuses a whole `changelog.d/`, `web/src/actions/`, `web/src/lib/` or `script/`, and refuses a guarded path (`script/`, `bin/`, a segment starting `check-`, or a name part auth, oauth, security, parser or guard, singular or plural) that has no failure path Acceptance item stating what it rejects or how it fails. More than 8 non-test files warns. `size:L` with `ready-for-agent` is refused when labels are passed (`--issue-body --labels`). Use `needs-triage` so architect-pm slices it, or `tracking`. fleet-watch passes those two labels into the lint and comments on the failure. `worker-startup.sh` refuses a builder start on `size:L`, and a builder start whose issue labels cannot be read, unless the brief is rework or verify, a fleet-watch rework or head-checks fix, or names one slice (`#<n> L<k>` in the title or first heading). `--allow-large REASON` starts either refused case. An open `tracking` epic that is not deferred or blocked, with no live worker and no open PR on it or a slice in the same repo, is reported as `repo#number` so the remaining slices are audited or the epic is closed. A number in another repo does not count. Enforcer: `script/brief-lint.sh`, `script/worker-startup.sh`, `script/fleet-watch.py` (`tracking_epic_pass`), `script/elon-tick.py` (`check_tracking`).

## ui-walk-mobile before every mobile release

Rule text moved verbatim from `team.md` (#2677); Work rules, Size lanes, Same-file rule and other row names in it refer to `team.md`.

**`ui-walk-mobile` before every mobile release (#2669, #2684, #2690, #2692):** before each App Store or Google Play submission (the pre-deployment regression gate) and before major UI releases, Elon dispatches **both** supervised workers on the exact release commit, splitting functional verification from blind taste critique per `ui-walk-by-agent`:

1. **`qa-sdet` (Day-1 functional and cross-surface walk):** walks a brand-new blank store or entity from scratch (Layer 1 day-zero fresh store with 0 items or services, 0 bookings, 0-cost and 0-rate defaults, external link return state survival, next-step CTA routing, unexpected WebView escape or blank-slate friction is P1), runs Layer 2 interactive form fuzzing and round-trip toggle, disabled-button, and error-recovery state machines (edit and reload inputs for persistence; turn ON, fail validation, turn OFF, dialog closes cleanly; every `disabled` or `readOnly` field shows grayed-out styling, `cursor-not-allowed`, and inline lock reason; downstream step buttons stay disabled until prerequisites succeed), verifies unified sibling settings save behavior (Layer 3), verifies cross-surface Web-to-mobile live mutation parity without stale cache or reload, and attaches Layer 4 action-sequence screenshots (before-tap, after-tap, after-app-return, after-edit) alongside static captures.
2. **`sales-marketing` (blind screenshot-first Opus taste critique):** runs on Claude Opus high with its role file, the project SOUL file, and `docs/agents/owner-taste.md` when present. Follows Phase 1 blind critique (do NOT read repo code before walking screens and opening every static and action-sequence PNG), judging product taste and the Visual Restraint rubric (at most one primary brand accent, muted semantic tones, calm hairline surfaces, zero rainbow decoration), non-tech small-business owner plain-language copy and tone, conversion clarity, and danger-zone UX separation (never place destructive red items beside everyday actions or wedge delete between a toggle and helper text). Any failure is P1.

The gate covers phone and tablet apps (such as a booking and ordering app). Each project walks only the phone and tablet platforms it ships: iPhone and iPad in the iOS Simulator (`orca-emulator`), phone and tablet in the Android Emulator (`orca-emulator-android`). A TV or other non-phone store app (such as an Android TV player) needs no `UI-WALK-MOBILE: PASS` and follows its own project release gate instead (#2679). DELTA mode is the default: the journeys touched since the last store-released commit plus the project's core smoke spine (for a booking and ordering app: launch, store switch, one booking, one order, version). FULL mode only for a platform's first store launch, a major navigation redesign, or the owner's request. The release issue receives `UI-WALK-MOBILE: PASS` or `UI-WALK-MOBILE: HOLD`, with release blockers listed apart from post-release polish, and every worker shuts down every emulator it started. release-manager submits only with a PASS on file. Physical device push, lock screen, watch and biometric checks stay the owner's TestFlight or internal track check. Enforcer: none.
