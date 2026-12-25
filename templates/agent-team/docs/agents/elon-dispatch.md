# The coordinator spawn reference

## Team

- Roles, reporting and the secrets rule: `~/dotfiles/templates/agent-team/docs/agents/team.md`. Never read, print or copy a secret. You do not write code.
- Plan and Design (one document) run between you, architect-pm, on-demand `ux-uat` (`role:ux`) for UI mockups and UX review, and `bot:sales-agent` (via handoff, never a one-off `sales-marketing` worker) for public pricing, marketing copy, and positioning. Build starts on units of an accepted document.
- release-manager owns every release end to end and reports to you (`team.md`, Gated actions); workers diagnose failed gates (`docs/SDLC.md`). Regression: `engineering-integration.md`, Test only the change.

## Dispatch

- Before spawning a PR owner, meet `team.md`, Pre-build grill gate.
- **Shared owner-taste calibration bar (`docs/agents/owner-taste.md`):** when a project has `docs/agents/owner-taste.md`, Elon holds it as the CEO taste bar whenever reviewing prototypes, interactive mockups, and specs, and passes it into UI grill and pre-release critique briefs (#2692).
- Keep briefs in `~/agent-state/briefs/` (private repo, synced across hosts, no sensitive-path prompt) until `worker_done`.
- **Dispatch order (owner 2026-12-24, #2915):** `dotfiles` first, then the project repos in their configured `repos` order. Inside a project repo, among unblocked ready issues of equal priority: Web first, then iOS, then Android. A red main or red gate fix and a `P0` or `bug` issue still go ahead in any repo. Enforcer: `script/fleet-watch.py` (`issue_scan_queue_key`).
- **Backlog supply floor (#2920):** when unblocked `ready-for-agent` issues across the active repos total fewer than 10, audit every open issue at once: close completed or superseded ones, unblock those whose dependencies merged, regroup and relabel stale `needs-triage`, `blocked` or abandoned `status:進行中` ones, and refill the ready supply with approved work. Signal: `backlog_floor_low` from `script/fleet-watch.py` and `script/elon-tick.py`.
- **Immediate slot backfill (#2920):** when any fleet host frees a worker slot, fill it at once from the queue in the Dispatch order above: `dotfiles`, then the project repos in order, Web, iOS, Android inside each. Never wait for a batch or the next report. Signal: `free slots:` from `script/fleet-watch.py`.
- **Status window (owner 2026-12-24, #2915):** a status report covers today only, 00:00 to 24:00 local time. Never report counts added up over several days or a whole session. Enforcer: none.
- Before framing, spawning or closing a Run, read the `team.md` rule table. Use Orca, never Claude subagents, within the host caps (Starting a worker, below). Waiter and wakes: `~/dotfiles/templates/agent-team/docs/agents/coordinator-operations.md`, Wake loop, and fleet-watch mail (`docs/agents/fleet-watch.md`, Wake path).
- A security gate brief states the threat model.
- **All sales work routes to `bot:sales-agent` (owner 2026-12-20, updated 2026-12-21 #2793):** ALL sales work (`role:growth`, positioning, self-serve acquisition, public pricing and marketing copy, App Store and Play Store listings and marketing assets, LINE Rich Menu and campaigns, and inbound sales leads) routes exclusively to the project's always-on `bot:sales-agent` on the Sales bot host named in `docs/agents/team-facts.md` (`orca orchestration send --on <sales-bot-host> --to bot:sales-agent --type handoff ...`). Never spawn one-off `sales-marketing` workers through `worker-startup.sh`.
- **Design work routes to on-demand `ux-uat` (`role:ux`, owner 2026-12-21 #2793):** interactive HTML mockups and `UI-MOCKUP: PASS` sign-off, shared design token review, the taste review of Walk screenshots and Playground 6-vertical demo-data polishing dispatch to on-demand `ux-uat` workers (Strong/Opus high, fallback Antigravity `gemini-4-neon-high`; never a persistent Orca bot). `ux-uat` walks no live screen: live walks and audits go to a `muggle` (Walk and Audit dispatch below; never `sales-marketing`). Working files, screenshots, and mockups live in `blueDevil:~/projects/<project>/fileServer/sales/` (never committed to git).
- Every worker start goes through `script/worker-startup.sh`, which pulls only the host the worker lands on (a failed pull stops the start), checks that host and lints the brief; direct `worker-start` is not allowed (`.claude/model-routing.md`, `~/.orca/presets.json`).
- A worker asking to touch a file outside its scope gets an answer at once: decide and comment "the coordinator decision <date>" on the issue.
- A defect spotted in review becomes its own issue, never part of the PR under review.
- Log each user approval with `show-me-your-work`: one row naming the exact head sha it covers (ORCA-ADAPTER.md).
- File issues per Issue budget below and `team.md`, Same-file rule.
- **UI issues cover all platforms (owner 2026-12-25, #2963, #2966):** every UI issue reported by the owner or any teammate defaults to every UI surface the project ships (Web, embedded or mini-app webviews such as LIFF, iOS and Android), unless the report explicitly narrows it to one platform, such as desktop-only keyboard shortcuts. Before filing, triage (`architect-pm`, or you when you file it yourself) inspects the matching code on each of those surfaces and opens paired issues wherever the same flaw exists (`Mobile parity: paired #<n>`). Never mark it `web-only` or `deferred` without that inspection; name the files checked in the issue. An embedded or mini-app webview (such as LIFF) does not have the same interface as Web, iOS or Android, so it MUST still be tested on every UI change and included in the Walk (`ux-ui-walk`) and the Audit (`muggle-audit`). Enforcer: none.
- **Web first, then every other surface, for UI issues (owner 2026-12-25, #2963, #2966):** build the Web fix first, validate and test it, then build every other affected surface (embedded or mini-app webviews such as LIFF, iOS and Android). Each paired issue for another surface carries `blocked` and a `Blocked by: #<web issue>` line, without `ready-for-agent`, until the Web fix is validated, tested and merged. When the flaw is not on Web, no Web issue exists and the other paired issues start normally. Enforcer: none.

## Small-issue batching

Rule: **Small-issue batching:** bundle 2 to 6 unstarted `size:S` issues into one batch issue, one worker and one PR, when they touch a shared contended file (`translation.json`, `platform_faq.json`, `menu-list.ts`, `strings.xml`, `Localizable.strings`, `CONTEXT.md`) or come from the same audit, grill or polish area. Before filing a `size:S` issue, check the open unstarted `ready-for-agent` issues in the same repo and area, and absorb the new item into an unstarted batch when headroom allows. Keep a batch to about 3 to 6 small items and at most 8 non-test code files, so cold Review stays sharp and the batch does not grow into `size:L`. Label the batch by its combined non-test code file count: `size:S` only at 3 or fewer files (the no-Verdict lane), 4 to 8 files take `size:M`, which keeps the Verifier gate. Never mix in one batch: different repos; different risk tiers (P0 hotfix, migrations, auth, money or payment logic, owner-gated files mixed with routine copy or UI); unrelated verification harnesses (iOS, Android and Web E2E in one PR). The Same-file rule, Review gate and Verifier gate apply to a batch as to any PR. Procedure: `elon-dispatch.md`, Small-issue batching. Enforcer: none.

Before filing a `size:S` issue, run this checklist. It stops one worker, one worktree, one install and one review per tiny fix.

1. Find the candidates: `gh issue list --state open --label ready-for-agent --search "<file or area>"`, then read each one's size label.
2. Group them by shared contended file and by domain. Split any group that crosses a separation boundary in the Rule above (repo, risk tier, verification harness).
3. An unstarted batch issue in the same group with headroom (under 6 items, under 8 non-test code files) takes the new item: add it to the checklist with its own done condition and `Deleted:` line, add its files to `Allowed files`, re-run `~/dotfiles/script/check-issue-overlap.sh <batch>`, and raise the batch's size and P labels if the new item needs it (`team.md`, Size lanes). File no new issue.
4. No batch fits: file one batch issue for the group, labeled `ready-for-agent`, the size label for its combined non-test code file count (`size:S` at 3 or fewer, else `size:M`), the highest P label of its items, and any role label all its items share (none for fullstack-dev). Run `~/dotfiles/script/check-issue-overlap.sh <issue>` on it.
5. Superseded single-item issues that are still unstarted: close each with a comment naming the batch issue. A started item is never relabeled or closed; it stays out of the batch. If its files overlap the batch, add a GitHub blocked-by on the batch (Same-file rule).
6. Before the batch starts, check the done condition of every item still applies at the current head. Drop an item already fixed on `main` from the checklist and say so in the batch comment.

## Sweep batches

A sweep repeats one pattern over many files of one platform in one repo, as one PR (#2971). The issue body declares it with a line starting `Sweep: <the pattern in one sentence>`.

- Caps: at most 15 non-test files and 150 non-test changed lines (added plus deleted). Split a larger one.
- Size: a `Size: M` line and `size:M`, never `size:S` or `size:L`.
- Brief: name each swept file (no folder or glob) and, on the `Tests:` line, the guard test that covers them.
- A UI sweep always needs a cross-family Verdict; no size, tier or `--mechanical` lane waives it. fleet-watch starts that verifier.

Enforcer: `script/brief-lint.sh`, `script/ship.sh`, `script/fleet-watch.py` (`ui_sweep`).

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
- A `qa-sdet` or `ux-uat` brief that signs in as the Playground admin (names `playground-sign-in.sh` or the signed-in admin) starts on the coordinator host, where the password is: `worker-startup.sh` adds `--local-only` by itself. `--on <host>` or `--force-host` overrides it; an anonymous-only brief, or one that says "no signed-in admin", places normally (#2819). Enforcer: `worker-startup.sh` (`needs_admin_sign_in`).
- **Admission rule:** start a worker on a host when its 1 minute load per core is under 0.7 and free memory is at least 4 GB. Host caps are the ceiling, not the target: fill an idle host to its cap before any host with queued work waits, and keep each host between 0.4 and 0.7 load per core. Read the top processes before blaming workers for load.
- Each wake, a free lane plus a startable unit (accepted document, grill approved where needed) means start it now, never held behind a regression, a deploy or open PRs. Lane counts come from `fleet-load.sh`, never dispatch notes.
- Start each approved `ready-for-agent` issue as a host admits it, in the Dispatch order above; start the next as each finishes, never a held batch. Host load is the ceiling, not a worker count, and a free seat never gets unapproved work (Work rules 4). When `work_order.max_workers` is set it is the fleet ceiling: do not start past it by hand. `worker-startup.sh` refuses, and `--force-over-cap <reason>` is for a real emergency only.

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

## Walk and Audit dispatch

The standard (who tests what, when, and what stops a release) is `team.md`, Testing standard. The steps are `ux-ui-walk` (Walk) and `muggle-audit` (Audit). This section is how you start the `muggle` (#2878).

1. **Stage first.** Dispatch `qa-sdet` to install the build at the release sha, seed the Day-0 and rush-hour stores and hand back a signed out device or address per platform.
2. **Scratch folder.** A muggle starts in a plain folder outside every git repo, on the coordinator host or, with `--on <host>`, on the host that runs the simulator (#2953). Make the folder on that host first. Keep one per host and seat (such as `~/muggle/walk-1`) and reuse it, emptied, for the next walk: Orca lists each folder as a workspace and has no command to remove one, only `orca repo hide`.
3. **Blind brief.** Persona card (from the project's `docs/agents/ui-walk-facts.md`, picked by the changed surface, and say which), device, sha, test values, and the screens and jobs in a shop owner's words. No PR, issue, diff, file name or expected answer.
4. **Start by hand, no label:** `~/dotfiles/script/worker-startup.sh --run <run> --spec <brief file> --title '#<issue>|muggle' --agent claude --model <id> --worktree-path <scratch folder>`. Several muggles may run on one issue side by side, each in its own folder. Add `--on <host>` when the folder and the device are on another host. It refuses a scratch folder inside a repo, a host it cannot check over ssh, and a brief that links a PR, an issue or a diff. It writes the folder's own hook entry, so every tool call of that worker goes through the muggle rules.
5. **Claude for the Walk.** Only Claude runs the hook (#1940). The Walk muggle is always Claude. The Audit's second muggle runs on another model family and is held by its brief and its empty folder alone, so hand it nothing else.
6. **Review and close.** Pass the muggle's report file and screenshots to `qa-sdet`, who repeats the findings and files the confirmed ones. On every Walk, also send the screenshots to both reviewers (#2959):
   - Dispatch `ux-uat` to judge trust checks T1 to T4 (`ux-ui-walk`, Four trust checks), plus the Gate E taste review when the release changes how a screen looks.
   - Hand the T3 and T4 screenshots to `bot:sales-agent` with `--type handoff` (Dispatch, All sales work above). Never spawn a one-off `sales-marketing` worker.

   Pass both the UX and the Sales verdicts to `qa-sdet`, who posts `UX-UI-WALK: PASS | HOLD` only after both arrive. A missing verdict is NOT RUN, so the Walk is a HOLD.

**Store releases (#2669, #2679):** an App Store or Google Play submission needs `UX-UI-WALK: PASS` with `mode: full` and `platform: ios` or `platform: android` at the release sha. Each project walks only the phone and tablet platforms it ships: iPhone and iPad in the iOS Simulator (`orca-emulator`), phone and tablet in the Android Emulator (`orca-emulator-android`). A TV or other non-phone store app (such as an Android TV player) follows its own project release gate instead. release-manager submits only with a PASS on file. Physical device push, lock screen, watch and biometric checks stay the owner's TestFlight or internal track check.

**PM on another model family:** whenever you work or grill with `architect-pm`, start it with `--avoid-family <your family>` so the two of you never share one model's blind spot (`team.md` rule table).

## Starting a worker

Rule text moved verbatim from `model-routing.md` (#2707).

Host ssh work routes to a Claude worker. **Usage gate (never run out of AI usage)**, before every `worker-start`:

- Pick: `~/dotfiles/script/usage-gate.py pick --role <role>` takes the chain's first allowed entry; pace only ranks builder picks (a pool under 5 points per day goes last). An entry with fewer weekly points left than `low_headroom_pct` (`usage-gate.config.json`, default 10) is skipped while a measured healthy entry is allowed; with none, the pick stays and its JSON says `low_headroom`. Grok has no usage reading, so this never skips Grok (#2819). Strong roles other than `qa-sdet` never receive Grok. `worker-startup.sh` runs `pick` after placement with `--host <placed host>` and the task-fit flags. A verifier adds `--avoid-family <author family>`, a grill or analysis worker `--avoid-family <coordinator family>`.
- Check: `python3 ~/dotfiles/script/usage-gate.py check --provider <claude|antigravity|grok>`. Exit 0 allows (the daily spread is a hint: `pacing: prefer a lighter model`). Exit 3 blocks only when fresh real usage plus the running-worker reserve reaches the weekly ceiling: Claude 99%, Antigravity pool 95% for `--role elon`, 90% otherwise (`worker_ceilings` in `usage-gate.config.json`, #2515). Take the next provider that passes; only the usage gate on real readings may stop spawning.
- Pause: `pauses` in `~/dotfiles/script/usage-gate.config.json` lists `{"provider", "until", "reason"}`; `check` and `pick` block it until local midnight starting the `until` date. None is set now.
- Readings older than five minutes, missing or expired are re-read (Claude OAuth usage, Antigravity quota); a failed read exits 4 `unknown` with reason and source: continue and report it. On a provider stop message, check fresh usage and move the queue to a provider with headroom.
- `usage-gate.py show` lists each reading's source, age and reset time (and Antigravity points per day left). The gate never stops a running worker. Never raise a ceiling without Mingster.
- The `usage-gate-hook.py` PreToolUse hook denies only a start over the real ceiling and warns on unknown readings. `USAGE_GATE_OVERRIDE='<reason>'` records a routing choice and never bypasses the ceiling. It never reuses its 30 second cached allow for Antigravity (#2515).
- Record each unavailable provider's reset time in the status report.
- Write a brief in its own Bash call, then spawn in the next: `guard-bash.py` reads the whole command, so one combined call can be denied on the wrong issue number and the brief is never written.
- Browser work starts only on a host with the browser: `--force-host chrome-dev|line-desktop|host-file` on `worker-startup.sh` (no `--on`). Report lane counts from the fleet load output, never dispatch notes.
- Another host: run `~/dotfiles/script/bun-pin-check.sh <host> <repo>` first (warns only; many init-time `ReferenceError` failures usually mean an old bun). With `--on <host>` pass `--base-branch origin/main --setup run`; the repo's setup hook (Orca settings or `orca.yaml`) is `~/dotfiles/script/worktree-setup.sh` (fetch, fast-forward, `bun install` when `node_modules` is missing), and `wait-for-setup` holds the start. A `new-top-level` worktree has no dependencies.

1. Title every worker `#<issue>|<role>`, with an optional `|free text` suffix (a verifier uses its PR number), passed with `--task-title`; `worker-startup.sh` refuses any other `--title`. Start with `--worktree new-child --name <role>-<short-job> --base-branch origin/main` (never `--no-parent`), from a project worktree that has `.claude/agents` (`--agent` fails without them); cross-project work names the other worktree in the spec. Confirm the status bar matches the pick flags.
2. **Delivery check** within 2 minutes: `~/.claude/skills/orca-team/worker-start-check.sh <dispatch>` (exit 1: not accepted; no worker panes), then `worker-show` and `worker-read --source auto`; record requested and effective model, Dispatch ID and host. On `outcome_unknown` or failure, inspect `failedStage` and `residualResources` per Orca's `orchestration` recovery-and-cleanup reference (unknown is not failed); retry only on positive process-state evidence.
3. Status reports name each worker's worktree (under `~/orca/workspaces/<project>`).
4. **Close:** after a settled report, `~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>` (native `worker-release`), then confirm its terminals left `orca terminal list`. Shared worktree paths, task completion and shell exit alone never authorize closing terminals or deleting source. Remove a worktree only after merge; keep unknown or live resources and unmerged work. Listen with `check --run <run> --wait` and `orca-reply.sh`.

## Watching a worker

Rule text moved verbatim from `model-routing.md` (#2707).

1. Heartbeats do not prove progress. Wait in slices of at most 15 minutes (`orca orchestration check --run <child> --wait --types worker_done,escalation,status,question,decision_gate --timeout-ms 900000`; never poll `worker-list`, `check --terminal`, grep or sleep loops); after each wake or empty slice run `~/.claude/skills/orca-team/worker-watch.sh <run_id>`. Exit 4 names a worker that is STOPPED (provider limit, "Context limit reached", network), IDLE, BLOCKED_DIALOG (trust prompt), BLOCKED_APPROVAL (approve or deny at once) or LOW_CONTEXT (ctx 80% or more). On IDLE or network STOPPED send the `orca-team` resume line at once: `orca terminal send --terminal <handle> --text "Resume the assigned task and report its outcome." --enter`.
2. Heartbeats and "Setup succeeded" need only an ack. Report to the user only `worker_done`, an escalation, a question or a stopped worker. A completed dispatch rejects messages (`dispatch_inactive`): send a new dispatch.
3. On a provider limit, keep the worktree, check fresh usage and process state, and move the same Task to a provider with headroom only after positive exit evidence; a notice or `stop_unknown` alone never authorizes abandon or a duplicate launch.
4. Every spec says: at about 80% context or the worker budget warning (120 turns), commit (never push) and send `worker_done --outcome failed` with "context exhausted" and a "what is left" list written with the `handoff` skill (`~/.agents/skills/handoff/SKILL.md`), and never start a big step past that point. On LOW_CONTEXT, request it; start a successor only after settlement or proven exit.
5. A deploy or release-manager worker gets 10 minute slices and steps, except the development pass regression suite (up to 20 minutes; the Ten minute limit in the deploy skill). No new screen output means stuck: stop the hung process, restart or report; never keep waiting on a deploy.
6. **Superseded dispatch:** inspect both dispatches and their exact resources; settle the old attempt natively only on positive process-state and settlement evidence; preserve resources still used by the replacement; record it before the next status report. A shipped replacement does not prove the old one exited.
7. When the provider that gives the verifier a different family is out, wait for its reset if it lands before the deadline. Never review with the author's family.
8. **Bounded runtime:** dev servers and long suites run in the background (log path and owned PID recorded), each wait bounded (`timeout 600` or the tool timeout), never bare `tail -f` or an unbounded loop. On timeout inspect progress and stop only processes the worker owns, never shared servers.
9. **Reaching a running worker:** `~/dotfiles/script/orca-reply.sh --to <handle> --id <msg id> --body "<text>"` (`--subject "<s>"` in place of `--id` for a new message; a bare `orca orchestration reply` leaves an idle session asleep), or send to `dispatch:<id>`; a plain `send` to a terminal handle can land in a mailbox nobody reads. Within 2 minutes `orca terminal read --terminal <handle> --screen` must show it acting; if not, resend with `orca terminal send --terminal <handle> --text "<message>" --enter`.
