# Agent team reference

Long reference moved out of the root [README](../../README.md). Read it when you need the full role list, the project file map, the per stage command table, the fleet and load distribution rules, the full tool reference, or the skill sharing rules.


## Team guideline

### Goal

An agent team that follows the [Matt Pocock](https://github.com/mattpocock/skills) and [pstack](https://github.com/cursor/plugins/tree/main/pstack) skills and their design, in Orca ADE. A unit goes from ready to merged with no agent relaying a message and no human in the loop. Main reaches staging every day by itself. Production needs green swarm live lanes, then the Playground regression while production holds only test data, or the owner's go once a real store is live.

### Principles

* Use Orca, pstack and Matt Pocock skills as they are. Customize only when we must, and record why.
* Improve what exists before adding anything. rule table and scripts must not grow in total.
* Each role takes the shortest path that still reaches the targets.
* When speed and quality conflict, quality wins for money, sign-in, database schema and hooks. Everything else takes the fast lane, and daily staging is the second line of defence.
* State lives only in GitHub and Orca. After a restart the team carries on from there.

### Targets

| Measure | Target |
| --- | --- |
| Start to merge, median | 60 minutes or less |
| Checks fail on first pass | 15% or less |
| Reopened or hotfix | 2% or less |
| P0 reaching production | 0 per month |
| Ready to worker start | 15 minutes |
| Build | 40 minutes |
| Checks | 10 minutes |
| Review | 10 minutes |
| Daily staging tests | 15 minutes |
| `heavy-gate` wait, median | 2 minutes or less |
| Worktrees on a host | Running workers plus a fixed list |

Missing data reads as unknown, never zero.

### Lifecycle

Each step is one run that does one job and ends. It never waits on a person or another agent. The next run reads GitHub.

```mermaid
flowchart TD
    Req["Request from the owner or Elon"] --> Intake["Intake: architect-pm grills with Elon"]
    Intake --> Design["Design, features only: one document; the owner approves once, at intent acceptance"]
    Intake & Design --> Ready["Issue is ready"]
    Ready --> Build["Build: fullstack-dev, TDD, local checks, pushes and opens PR"]
    Build --> Checks["Actions Checks"]
    Checks --> Review["Actions Review and verifier Verdict (another model family)"]
    Review --> Babysit["5 minute babysit pass"]
    Babysit -->|"Fix needed"| Build
    Babysit --> Ship["Shipping run (script/ship.sh): squash merge and read back"]
    Ship --> Wrap["Wrap-up: daily Orca automation"]
    Ship --> Staging["Staging: daily at 19:00, staging review, full regression"]
    Staging --> Go["Playground regression, or the owner's go once a real store is live"] --> Prod["Production: backup, deploy, smoke"]
```

| Step | Starts when | Who | Done when |
| --- | --- | --- | --- |
| Intake | A request arrives | architect-pm with the coordinator. Sales joins for UI or wording, support for support matters | Issue is ready, or closed as a duplicate |
| Design | Intake says it is a feature | Same people, with `capture-intent`, grill, spec and units | One document; the owner approves once, when the intent is Accepted, and the spec, its ADRs and its Owner steps files inherit that approval (`team.md`, Owner approval at intent); the owner looks before production. UI work first passes the UI mockup gate (`team.md`): a clickable HTML mockup and 390x844 phone screenshots copied to the owner, signed off with `UI-MOCKUP: PASS` by `sales-marketing` on Claude Opus high |
| Build | The 5 minute run finds a ready issue that passes the gates | fullstack-dev | Touched checks green locally, PR open and pushed once |
| Actions Checks | Push to a PR | GitHub Actions | Required checks pass (`head-checks` on app repos) |
| Actions Review | Actions Checks pass | `script/pr-review.sh` in GitHub Actions, read only | Bot review comment and `review` status posted |
| Verifier Verdict | Actions Checks pass | `qa-sdet` (another model family, runs parent against head as a user would) | `Verdict: PASS` or `PASS+NOTES` posted via `script/post-verdict.sh` |
| Babysit | 5 minute babysit pass on each open PR in `check` mode | `fleet-watch.py` | Starts one verifier when head-checks passed, the head has a cold `Review: PASS` (or the repo has no online review runner) and no Verdict. The existing fix worker and a Shipping run still cover a failing head and a passing Verdict |
| Shipping run | Checks pass and verifier Verdict matches head `git patch-id` | `script/ship.sh` | Squash merge (`gh pr merge --squash`) and PR read back as merged |
| Worktree cleanup | Twice a day at 10:00 and 22:00 on each Orca host (`--daily`) | Orca automation (`script/wrap-up.sh`) | Finished worktrees, terminals and merged branches read back as gone |
| Staging and review | Daily at 19:00 Taiwan time | `release-manager`, then `qa-sdet` and full regression | Latest trunk deployed, swarm live lanes and regression green (or issue opened) |
| Production | Playground regression while production holds only test data; the user's go once a real store is live | `release-manager` | Backup, deploy and smoke pass, or code rolls back |

**Babysit.** Every 5 minutes fleet-watch looks at each open PR once and puts it in one group.

* Ready: checks are green and a verifier PASS covers this head. It starts a Shipping run.
* Missing Verdict: head-checks succeeded, this head has a `Review: PASS` (or the repo has no online review runner) and no Verdict. It starts one verifier (`qa-sdet` from `usage-gate.py pick`, a different agent and model from the builder) once per head.
* Needs a fix: a conflict with trunk, an unresolved review thread, a review FAIL, a failed head-checks result, or a red check on a file the PR changed. The existing `classify_open_pr` rework start in `issue_scan` starts one fresh fix worker, which fixes, pushes once and ends. Babysit does not start a second one. One PR never has two fix workers at once.
* A pull request that touches an owner-only path is reported to the coordinator once per head and still gets its verifier; only the ship waits for the owner. Drafts are skipped. At most two verifier dispatches run per pass. A new push re-arms that head.
* Anything else waits for the next pass.

**Shipping run.** One run of `script/ship.sh` handles one PR. It merges only when all of these hold:

* The PR is open and mergeable, and every check passed.
* The newest Verdict is PASS or PASS+NOTES, from a real verifier who is not the author.
* The Verdict covers this head, or a rebase of it with the same patch id.
* Changes to intents and the guard logic carry the owner's `Owner-approved:` trailer. Role files, `model-routing.md` and `docs/agents/` merge on a passing Verdict with no trailer (owner decision 2026-11-28).
* Owner-only paths (hooks, `.claude/settings.json`, `*.rules`, `script/lib/protected-paths.sh` and their template copies) wait for the owner. Before `go_live_date` (`ship.config.example.json`, default 2026-11-30) they pass instead when a cold `Review: PASS` and a Verdict PASS cover the head, the verifier is another model family than the builder, and every commit touching them carries a non-empty `Owner-approved:` trailer; `ship.sh` prints `ship: owner-only path waived until <date> (pre go-live rule)`. On or after that date the refusal returns, and `bin/owner-approve.sh` is never waived.

It squash merges, reads the PR back as merged and ends. If any condition fails, it prints one line saying why and merges nothing.

**Who can send a request.** The user and the coordinator. Sales and support send requests to the coordinator, and the coordinator passes it to architect-pm; only an owner pause in it (money rules and prices, spending) waits on the user.

**Start rule.** An issue starts when it has `ready-for-agent`, evidence and predicate and no blocker, and the usage and load gates pass. The issue scan order is in [Labels](labels.md): a red main or red gate fix, then `P0` or `bug` issues in any repo, then the rest, dotfiles first in each group, then priority, size and age. The owner's order is Work rules 2 in `templates/agent-team/docs/agents/team.md`; the scan does not read the go-live lists yet (#2212). A worker starts only from a complete brief: `Refs` to the issue, evidence and predicate, out of scope, verify and finish. The issue scan takes the newest Agent Brief comment (else the issue body) and adds `Refs`, verify and finish itself. `script/worker-startup.sh` runs `script/brief-lint.sh` once per start (Verify must call `script/checks-local.sh`, which runs the Checks workflow for the changed files) and appends the fixed Finish block; and an issue that fails gets `needs-triage` instead of a worker. A builder brief whose `Allowed files` names an owner gated path (`script/lib/protected-paths.sh`) passes with a `brief-lint: warning:` line that `worker-startup.sh` prints to stderr. A change to the brief goes to the issue, never in a message after the worker is done.

**Failure.** A worker with no progress for 30 minutes restarts once. The same error fixed 3 times stops the work. Review sends a PR back at most 2 times. Past any limit a label goes to the coordinator.

**Worktree cleanup.** A finished worker loses its terminal and worktree. A merged or closed PR loses its branches and anything left. Work that exists nowhere else is kept and listed for the coordinator.

**Deploy safety.** Schema changes stay backward compatible. Production always backs up first, and a failed backup stops the deploy. If smoke fails, code rolls back by itself, and the database waits for the user.

### Roles

| Role | Job |
| --- | --- |
| User | Decides the items listed under User decisions |
| The coordinator | The user's window and only contact. Off the main line: the lifecycle runs without it. Answers "what now" and "recap", handles exceptions, sets priorities weekly |
| `architect-pm` | Intake, the design document, the weekly list, full audits |
| `fullstack-dev` | Builds one unit with tests by TDD |
| `qa-sdet` | Verifier Verdict, Playwright runs and the swarm live lanes |
| `release-manager` | Staging on schedule, production after the Playground regression, or on the owner's go once a real store is live |
| `secops-finops` | Its check is part of Strong review. Weekly reconciliation |
| `sales-marketing` | Joins the grill for UI and wording. Sends requests to the coordinator |
| `support-csm` | Joins the grill for support matters. Sends requests to the coordinator. Replies go out only after the owner approves |

### Team files

The team docs live once, in `~/dotfiles/templates/agent-team/`. Role files and skills read them there by path, and no project keeps a copy.

A project's `docs/agents/` holds only five files, because shared skills, scripts and hooks read them by a fixed path:

* `issue-tracker.md`, `triage-labels.md`, `domain.md`: read by the Matt Pocock skills and `script/agent-team.sh project`.
* `team-facts.md`: the project's own team facts, such as hosts, lanes, times and its differences from `team.md`.
* `deploy-facts.md`: deploy targets and production hosts, read by the deploy skill.

Anything else in a project's `docs/agents/` is a special case that needs the coordinator's approval, recorded in an ADR. Area notes go in `docs/<area>/`, history stays in git and GitHub, and learnings go to auto memory.

### User decisions

Money rules and prices, spending and contracts, customer messages, irreversible data deletion, production deploy once a real store is live, and one look at a new feature, page or other UI work (the UI mockup gate copy, or a screen before production; owner, coordinator chat 2026-11-13 and #2675; the Owner pauses row in `templates/agent-team/docs/agents/team.md`). Nothing else interrupts the user.

### Review

Shipping follows the Verdict at once: the verifier passes `--ship` to `post-verdict.sh`, which runs `ship.sh` at the exact head (ship.sh's gates stay the authority) and reports a refusal in its `worker_done`. As a fallback, fleet-watch ships a PR whose PASS Verdict is at the current head and 15 minutes old, once per head, and reports a refusal once in the digest. When the latest push Checks run on main fails, fleet-watch files or reuses a P1 issue `main red: <run id>` once per run id and the issue scan starts its fixer ahead of every other issue; the fix PR body carries `Fixes main: <run id>` (`script/check-main-fix.sh`, run by `checks-local.sh`). `script/check-pr-body-issues.sh` (run by `checks-local.sh` and `pr-review.sh`) refuses a body that does not close or refer to each issue number in the PR title, or that closes a number missing from this repo (a body pasted from another repo's PR).

**Red gate (#1746).** A broken shared gate gets one fixer at once, like red main. A gate tool that fails for its own reason prints `infra: <tool>: <reason>` and exits nonzero (`run-scoped-tests.py` on a usage error or crash, `remote-heavy.sh` on a usage error, and a test database preflight prints a bare `infra: <reason>`, which names the tool `test-database`). A test failure never prints it. `head-checks.sh` sees the line in a failed step, ends the run as `Checks: INFRA`, and `script/red-gate.py` files or comments on one open issue `red gate: <tool>` (P1, ready-for-agent, with the failing output). The receipt carries `blocked by red gate #<n> (<tool>)` on its second line. The issue scan starts a `red gate:` issue ahead of every other issue, like `main red:`. While that issue is open, fleet-watch does not rerun head checks for a PR whose newest INFRA receipt names it (log token `head_checks_red_gate`); closing the issue lets the rerun happen. The red main rule is unchanged.

**Shared database drift (#1745).** `.agents/head-checks.conf` may carry two optional lines. `# db-preflight: <command>` runs once in `head-checks.sh` before the first database step, under its own `Command:` line. A non zero exit ends the run as `Checks: INFRA` with `infra: shared database behind main, not this PR`, which the red gate rule above files as `red gate: test-database`. `# post-merge-schema: <command>` with `# schema-paths: <glob> ...` (space separated bash globs on repo relative paths) runs in `ship.sh` after a merge whose diff touches a watched path, with `SHIP_PR` and `SHIP_MERGE_SHA` set and a cut off of `SHIP_POST_MERGE_TIMEOUT` seconds (default 900). One `post-merge schema:` line goes to the ship output. A failure files or updates the same red gate issue, and never undoes the merge or changes ship's exit code.

**Red main hold stays (#1732).** A PR that does not touch the files the red run tested still waits for a green main run. In the 48 hours to 2026-11-24 only 1 of 112 PRs overlapped a red main run (#1663, 62.3 minutes, the longest wait), and main was red in 2 of 122 runs. A push run on main tests only the files that push changed, so a green run after an unrelated merge would hide the red one, and the next fixer would chase a failure with a second suspect. The cost is rare and short, so `ship.sh` step 2b keeps refusing every PR except one that carries `Fixes main: <run id>` and touches what that run tested. Reopen this when `script/verdict-to-merge.py` shows more than 5% of PRs with the `main-red` cause in a week.

A PR owner never reviews its own PR. Review has two layers after Actions Checks pass: the read only bot review in Actions (`script/pr-review.sh`) and the verifier Verdict (`qa-sdet` from another model family running the change as a user would, parent against head, posted via `script/post-verdict.sh`). Review checks the diff against `## Scope` and answers three questions: does the diff meet each acceptance line, is there a real bug, would the new test go red without the fix. The first round lists every finding; later rounds check only earlier points plus the new diff. Style is never a FAIL. A flake reruns the job once, never an empty commit.

Standard depth is one read. Strong depth adds a stronger model and the security check for money, sign-in, schema, hooks and workflows. A script picks the depth from the file list. Changes only to docs and changelog, and tier 0 PRs, take the docs lane: `ship.sh` lands them on a cold `Review: PASS model=<name>` at the head. `Review: PASS` with `model=none` (or no model) is not a cold review. Such a PR needs a `Verdict: PASS` (or `PASS+NOTES`) at the head before `ship.sh` merges, and fleet-watch starts that verifier (#2025).

### Team tools

These are the only team tools we keep or build. Full contracts live in each project's process spec.

| Tool | Job | Runs |
| --- | --- | --- |
| Orca automation | Starts every scheduled script. A script only job uses a precheck, so it spends no AI quota | On schedule |
| [`fleet-watch.py`](../../script/fleet-watch.py) | The 5 minute run: copies usage readings, reruns failed workflows once, finds stuck workers, checks backups, starts ready issues, runs the babysit pass | Every 5 minutes on the coordinator |
| [`usage-gate.py`](../../script/usage-gate.py) | Blocks a worker start at the provider's ceiling (`script/usage-gate.config.json`: Claude 99, Antigravity pools 95; Grok, which has no usage API, at one live grok worker per host) or with no usable reading. Paid overage needs the user's approval with an amount and an expiry | Every worker start |
| [`heavy-gate.py`](../../script/heavy-gate.py) | Holds Playwright and production builds on each host; type checks use measure mode with no slot | Every Playwright run, build and full `tsc` |
| `worker-startup` | Brings a host and worktree up to date, then starts the worker. A host that cannot be fixed takes no work | Daily, and before each worker |
| [`head-checks.sh`](../../script/head-checks.sh) | Runs a repository's checks on a trial merge of one head with trunk | Every PR push |
| Review and Verdict | Actions Review (`script/pr-review.sh`) and verifier Verdict ([`post-verdict.sh`](../../script/post-verdict.sh)) | After Checks pass |
| [`ship.sh`](../../script/ship.sh) | Shipping run: checks `git patch-id` against the verifier Verdict, squash merges and reads the PR back as merged | When Checks and Verdict pass |
| [`wrap-up.sh`](../../script/wrap-up.sh) | Clears finished work. Never deletes the last copy. Removes only worktrees whose Orca board status is `completed`. Add `--apply` to run it by hand | Once a day at 04:00 on every Orca host (`--daily`) |
| [`orca-board-backfill.sh`](../../script/orca-board-backfill.sh) | One time: sets the board status of existing worktrees from their PR (merged or closed to `completed`, open to `in-review`). Dry run by default, `--apply` to write. `--environment` for another host | By hand |
| `/deploy` | Moves a commit to staging or production | Daily; production after the Playground regression, or on the owner's go once a real store is live |
| pstack `swarm` live lanes | Smoke, tests for what changed, changed pages on phone size. Every page weekly | After each staging deploy |
| Test selection | Compares with the last green staging commit and follows real imports | Every swarm live lanes run |
| Weekly update | Matt Pocock and pstack upstream, bun and Node. Three tested PRs, a skill-impact draft on the skill PR branches, and report-only software lines in the stdout summary. Merged automatically on green checks and a Verdict | Weekly |
| [`team-audit.sh`](../../script/team-audit.sh) | Checks team files and reports the target numbers | Weekly one line result, full audit on the user's word |
| `/elon status` | "what now": waiting on the user, running, problems. "recap": merged, deployed, problems and numbers | Only on request |
| Agent state backup | Private repository with memory, schedules and host config, used to rebuild the coordinator | Every 10 minutes |

Project hooks stay small: a command guard for production, secrets and destructive commands, the three strike stop and the worker turn limit.

The coordinator Stop hook `owner-decisions-stop.py` blocks a reply that asks the owner about an issue already decided. In the asks log it counts a line only when it records "owner approved" or "owner answered". A line that only awaits, negates or quotes those words (for example the coordinator's own new ask, "waiting until owner approved") is ignored (#2698).

The command guard also refuses a builder (`Worker role:` first line of the brief is `fullstack-dev`, `fullstack-dev-*` or `builder`) an Edit or Write on an owner only path from `script/lib/protected-paths.sh` unless the brief's `Allowed files:` names it. A brief with no stamp (a coordinator hand start) is not refused.

## Agent team template

Use `script/agent-team.sh` for machine setup (`machine`), new projects (`project`) and drift checks (`check`). See [Agent team setup](#agent-team-setup) below for commands and user steps.

The team files give agents their jobs, working rules and repeatable steps. The coordinator is the user's window and only contact, off the main line: he sets priorities weekly, handles `needs-elon` exceptions, dispatches ready issues within the usage and load gates, and contacts the user only on user decisions. See [Agent team architecture](agent-team-architecture.md) for the full design.

`script/agent-team.sh project <dir> [--project-name <name>] [--labels]` installs from [templates/agent-team](../../templates/agent-team/): facts file skeletons, synced team docs, compiled settings, guard config, model routing, tracker files and the Token budget block for `AGENTS.md`. Review the project copies and fill in their facts before using the team.

Role instructions live at `<project>/.claude/agents/<role>.md`. Give workers their role file path in the task prompt (using the main checkout's absolute path so a branch worktree never reads a stale copy), including workers on other providers. Every role edit merges on a passing non-author Verdict with no `Owner-approved:` trailer (`team.md`, Role changes).

| Role | Owns |
| --- | --- |
| `elon` | User's window and only contact, weekly priorities, `needs-elon` exceptions, autonomous backlog hygiene and supply checks, ready issue dispatch, and user decisions. |
| `architect-pm` | Intake, one design document per feature (intent, spec and units), issue triage, the weekly non-blocker list and full `/team-audit` runs. |
| `fullstack-dev` | Features and fixes built with tests first by TDD (Claude Opus first, then Antigravity, then Grok `grok-4.7`; sensitive work never takes Grok; a dotfiles code build never takes Sonnet, Haiku or Grok, #2703), running touched checks locally before pushing once and opening its PR. |
| `qa-sdet` | Cross-family verifier Verdict (`script/post-verdict.sh`, running parent against head as a user would), Playwright proving runs and the daily/weekly pstack `swarm` live lanes. |
| `release-manager` | Daily 19:00 Taiwan time staging deploy, production deploy after the Playground regression (owner's go once a real store is live), release evidence and rollback plans. |
| `sales-marketing` | Self-serve acquisition, positioning, conversion experiments, weekly metrics (MRR, LTV, CAC, churn), the pre-build grill for all UI work and wording, and the `UI-MOCKUP: PASS` visual sign-off on Claude Opus high (`team.md`, UI mockup gate). Delegates market research and merchant lookups to a Gemini worker on Antigravity with source URLs. |
| `secops-finops` | Security, auth, tenant isolation, money PR reviews (part of Strong review and the money pre-build grill) and weekly financial reconciliation. |
| `support-csm` | Customer ticket triage, reply drafts (sent only after owner approval), recurring pain points and support grill input. |

The adoption script installs every role in the template, including support.

Team skills come from [templates/agent-team/.agents/skills](../../templates/agent-team/.agents/skills/): `elon` is the entry point, `ceo` is its alias, `deploy` holds the release gates, `grill-backlog` lists owner decisions and asks them one at a time, `team-audit` checks team files and metrics, and `poteto-mode` (with `ORCA-ADAPTER.md`, `ketchup`, `recall`, `show-me-your-work`, `correct`, `unslop` and the `principle-*` skills) supplies the vendored pstack playbooks and decision cues. `script/agent-team.sh project` generates project `.agents/skills/` copies with links from `.claude/skills/` and `.cursor/skills/`. Edit the template source and rerun it; `script/agent-team.sh check` fails on drift. Do not edit generated copies.

Team skills add project policy and call Orca and Matt Pocock skills for shared procedures. See [Skills inventory](skills-inventory.md) for the three-tier layout and upstream sync rules.

Other project files tell the team how this repo works:

| File | What to set or read |
| --- | --- |
| `.claude/model-routing.md` | Provider and model choices, worker launch rules, fail-closed usage gate and publication/merge authority. |
| `.claude/settings.json`, `.claude/hooks/` | Claude session setup, Bash safeguards (`guard-bash.py`), fail-closed usage gate (`usage-gate-hook.py`), repeated test failure limits (`strikes.py`), turn budget (`worker-budget.py`) and the mechanical CLAUDE.md and AGENTS.md rules (`rule-checks.py`: PR and issue text, dashes in docs, AGENTS.md length, `CHANGELOG.md` edits). |
| `docs/agents/team.md` | Team roles, 2026-11-06 process, role changes (owner only when a safety limit loosens), orchestration, the verification rule and Opening a PR, handoffs, Bug fix, urgent (fast mode), rules and gated actions. |
| `docs/agents/team-facts.md` | Repository, check commands, review rules and project shortcuts. |
| `docs/agents/deploy-facts.md` | Components, hosts, stage commands, production approval and rollback steps. |
| `docs/agents/coordinator-operations.md`, `elon-dispatch.md`, `engineering-integration.md` | Coordinator wake loop, failover, fleet placement, autonomous backlog hygiene and supply checks, review tiers and merge rules. |
| `docs/agents/architect-pm-work.md`, `qa-sdet-execution.md`, `release-manager-work.md` | Role-specific work references loaded on demand to keep `.claude/agents/*.md` under the 800-word budget. |
| `docs/agents/issue-tracker.md` | Where specs and units go and how to read or update them (including sub-issues and native blocking dependencies). |
| `docs/agents/triage-labels.md` | The project's issue labels and what each means. |
| `docs/agents/domain.md` | Where agents read domain terms (`CONTEXT.md`) and design decisions (`docs/adr/`). |

Adoption creates `team.md`, `team-facts.md`, `deploy-facts.md`, the role reference docs, and (with `--labels`) the tracker, label and domain files (`script/agent-team.sh project <dir> --labels`). Configure `docs/agents/daily-run.md` in the project before turning on the `daily-program-1900` automation. Decisions belong in `docs/adr/`.

Use slash commands below in Claude Code, Cursor and Antigravity. A worker prompt can instead name the skill's `SKILL.md` path and ask it to follow the file.

| Stage | What happens | Skill or command | Example prompt |
| --- | --- | --- | --- |
| Adopt the team | Install the files, then fill in project facts and tracker setup. | `script/agent-team.sh project <dir> --project-name <name>` | Adopt the team into `~/projects/acme` and show me the facts I need to fill in. |
| Start a session | Talk to the coordinator, who routes the work and runs `recall` and `ketchup`. | `/elon` or `/ceo` | `/elon Help me choose the next objective.` |
| Intake and Design | For a new feature, produce one design document (intent, spec and units). The owner approves once, when the intent is Accepted: the intent carries a success measure, a never list and a rollback trigger. Agents decide spec questions with the recommended answer and list them under Decisions in the PR; the owner is asked only when a decision changes the intent outcome or touches the never list. A new feature or page builds and gets the owner's look before production. All UI work (new pages, redesigns, modals, forms, layout or copy changes) passes the UI mockup gate in `team.md` before build: a clickable HTML mockup with 390x844 phone screenshots, a copy to the owner, and a Sales `UI-MOCKUP: PASS`. | `/capture-intent`, `/write-spec`, `/to-spec`, `/to-tickets` | `/capture-intent New users cannot tell whether setup is complete.` |
| Pre-build grill | Run a multi-role grill only for money (`secops-finops`, `architect-pm`, the coordinator) or all UI work (`sales-marketing` on Claude Opus high, the coordinator), followed by the UI mockup gate (`team.md`). The owner reviews money results while the build runs, and only the merge waits; UI work gets the owner's look through the mockup copy. The coordinator decides all other work on the issue. | `/grill-with-docs`, `/grilling`, `/grill-backlog` | `/grill-backlog Run the pre-build grill on the pending money and UI issues.` |
| Dispatch and build | The coordinator assigns ready units (`Acceptance criteria`, `Requirement owner`, `Deleted`) under the usage and host gates; `fleet-watch.py` starts builders on `ready-for-agent` units; each builder runs the project's full local check, proves the behaviour on the real artifact, and as PR owner pushes, opens the PR and merges it with `ship.sh` before `worker_done`. | `/elon <objective>` (pstack Orchestrate), `script/worker-startup.sh`, `/tdd` | `/elon Deliver the ready setup tickets.` |
| Checks and review | Actions `Checks` (`head-checks.sh`) run on push; Actions `Review` (`script/pr-review.sh`) runs the read only bot review, and a cross-family `qa-sdet` verifier runs parent against head as a user would and posts the `Verdict` via `script/post-verdict.sh`. | `script/head-checks.sh`, `script/pr-review.sh`, `script/post-verdict.sh`, `/code-review` | `/code-review Check this branch against main and its ticket.` |
| Babysit, ship and worktree cleanup | The 5 minute pass (`fleet-watch.py`) starts one verifier when head-checks passed, the head has a cold `Review: PASS` (or the repo has no online review runner) and no Verdict. The existing fix worker and a Shipping run (`script/ship.sh`) still cover a failing head and a passing Verdict; `wrap-up.sh --daily` runs once a day at 04:00. | `script/ship.sh`, `script/wrap-up.sh`, pstack `worktree-cleanup` | Run a Shipping pass on the verified PR and wrap up finished worktrees. |
| Deploy and swarm live lanes | Staging deploys daily at 19:00 Taiwan time, followed by the pstack `swarm` live lanes and full regression; a green review leads to production after the Playground regression, or once a real store is live to a one-line summary and same-day owner go. | `/deploy local`, `/deploy staging`, pstack `swarm`, `/deploy production` | `/deploy staging Promote main and start the daily staging review.` |
| Status | Get company status (**Now**, **Needs user**, **Running**) or a recap. The daily program starts from the `daily-program-1900` automation, not a command. | `/elon status` | `/elon status Show Now, Needs owner and Running.` |
| Audit and weekly update | Orca runs `team-audit.sh` and `script/team-audit-metrics.ts` weekly for one line; `architect-pm` runs `/team-audit` on the user's word; `weekly-update.sh` opens three upstream PRs that merge on green checks and a Verdict. | `/team-audit`, `script/weekly-update.sh` | `/team-audit Check this repo's team files, metrics and observations.` |
| Support | The coordinator routes fixes and `support-csm` drafts the customer reply in the customer's language; the user approves before sending or closing. | Ask the coordinator to assign `support-csm` | The coordinator, resolve this support ticket and bring me the reply draft for approval. |

## Fleet and load distribution

The team runs across a fleet of Macs paired in Orca ADE (`orca environment list`) and coordinated from a single active coordinator host named in `agent-state/coordinator.conf`.

1. **Coordinator and host sync:** `script/elon-startup.sh` checks that the current machine is the named coordinator, `agent-state` is fresh (`.sync-ok` under 30 minutes), and every fleet host has fast-forwarded `main` checkouts (`script/fleet-pull.sh`) and synced secrets (`script/secrets-sync.sh`). Backup hosts watch the coordinator via `script/fleet-watch.py` (`coordinator_watch`) and take over only when the user runs `script/take-over-coordinator.sh --yes`.
2. **Host placement order (`~/.claude/state/fleet-load.sh`):**
   - **Primary code host (also hosts the coordinator):** first choice for code, test and review while 1-minute load < 12.
   - **First overflow host:** next choice while 1-minute load < 8.
   - **Second overflow host:** next choice while 1-minute load < 12.
   - **Browser and secrets host:** always used for browser work, secrets and main-checkout operations.
   - **Release-manager host:** runs only on a host named in the project's `docs/agents/deploy-facts.md`.
   - **Database and heavy host:** runs the dev database and the `head-checks.sh` steps that need Postgres, via `script/remote-heavy.sh`; never runs interactive agent workers or Playwright. Playwright and regression runs go to fleet hosts against the dev database.
3. **Worker admission and load targets (user 2026-11-04):** admit a new worker on a host when `(1-minute load / CPU cores) < 0.7` and `free memory >= 4 GB`, within the host's worker cap (`host_caps`). Caps are a ceiling, never a target: fill an idle host up to its cap before any host with queued work waits, and keep each active host between `0.4` and `0.7` load per core. Count PR owners, verifiers, child dispatches and finished committers still holding a pending-push slot.
4. **Per-host heavy job admission (`script/heavy-gate.sh` and `script/heavy-gate.py`):** Playwright and production builds are heavy: at most 2 per host (unless calibrated higher), waiting until 1-minute load is below the host limit (default 12) and free RAM is at least 20%. They use `--weight 2`; `HEAVY_GATE_CLASS=long` leaves 1 slot free. Full `tsc` uses `--measure` (no slot, logs metrics for the user trial week). Unit tests and lint skip the gate.
5. **Provider quota distribution (`script/usage-gate.py` and `script/usage-gate-hook.py`):** every worker launch checks real weekly quota across Claude and Antigravity (Grok has no usage API, so its gate is at most one live grok worker per host), reserving 2 points per running strong model and 1 point per other worker on that provider, and refusing dispatch at the provider's ceiling from `script/usage-gate.config.json` (exit 3; Claude 99, Antigravity pools 95). With no fresh reading it uses the last good one if that is under 2 hours old and 10 points under the ceiling, else it refuses (exit 4); Antigravity with no reading starts anyway, in `check` and `pick` alike. A `pauses` entry in `script/usage-gate.config.json` (`provider`, `until` `YYYY-MM-DD`, `reason`) blocks starts on that provider until local midnight starting `until` (exit 3) and expires automatically on `until`; by default it matches only the provider name (leaving other providers that serve the same model family, such as Antigravity's Claude pool, allowed) unless the entry sets `"match_family": true`. Malformed pause entries are ignored safely. The daily cap blocks automatic starts only (`--auto`: fleet-watch issue scan and babysit) and never applies to Claude. Claude headroom is the weekly percent left over the time to the weekly reset, summed over every managed Orca account (`show` prints the combined figure). The gate switches the active Claude account when its weekly percent reaches the Claude ceiling (99, owner 2026-11-29) or Orca reports it rate limited (owner 2026-11-23), and then picks the least used other managed account under the ceiling; with none left it blocks. The reserve never switches. An account whose reading fails keeps its last good reading, an inactive one is read again once its retryAtMs passes, and `show` names an account with no reading yet as "not read yet". `pick` ranks non builder roles by headroom per day left until reset. `fleet-watch.log` gets a `usage_gate_refused` line per refusal, and the coordinator one notice after 30 minutes of refusals with over 20 points of headroom.

See [Agent team architecture](agent-team-architecture.md) and [Coordinator operations](coordinator-operations.md) for full details.

## Tools

All team tools live under `script/`, `.agents/skills/orca-team/`, and `bin/`.

### Setup, adoption and skill sync

| Tool | Purpose |
| --- | --- |
| `script/agent-team.sh` | Single entry point: `machine` setup, `project` adoption (seeds `docs/agents/{issue-tracker,triage-labels,domain}.md`, appends `## Agent skills` to `AGENTS.md`, and with `--labels` creates the triage labels on GitHub), `sync`, read-only `check` for drift, and `all`. |
| `script/sync-fleet-hosts.sh` | Syncs the managed `# BEGIN FLEET HOSTS` block of `/etc/hosts` from the private fleet file (`--hosts-file`, default `$AGENT_STATE_DIR/fleet-hosts.txt` or `~/agent-state/fleet-hosts.txt`; a missing or empty file is refused), in place or appended, and keeps lines outside the markers. Dry run by default for `/etc/hosts`, `--apply` to write (sudo when needed), `--file <path>` for another file, `--dry-run` to print the diff, `--prune-dups` to drop plain duplicate lines. Malformed markers are refused. |
| `script/sync-mattpocock-skills.sh` | Refreshes the 22 vendored Matt Pocock skills from upstream and reapplies `CONTEXT.md` naming and `.mattpocock-local.patch`. |
| `script/check-skill-collisions.sh` | Checks for project skills that shadow shared or Orca-bundled skills, broken symlinks, or missing `SKILL.md` files. |
| `script/check-skill-refs.sh` | Run by `agent-team.sh check`. Reports each `/<skill>` that a project's `AGENTS.md`, `docs/` or `.claude/` Markdown names when no skill of that name exists under the project, user or dotfiles trees. A retired skill (`staging-review`, `crew`, `team-grill-backlog`, `wrap-up`) names its replacement. Built in commands, URL paths and file paths are skipped. |
| `script/check-agent-guide.sh` | Run by hand. Fails when a guide file under `templates/agent-team/` names a missing `.md`, `.sh` or `.py` file or is over `GUIDE_MAX_BYTES` (default 40000), and lists files over 25000 bytes. `--project <repo>` also fails on a skill in `.agents/skills/` with no `.claude/skills/` entry and reports how far `.claude/agent-team-pin` is behind. |
| `script/bootstrap-asdf-tools.sh` | Installs and pins `python` and `nodejs` from `.tool-versions` via `asdf`. |
| `script/bun-pin-check.sh` | Warns when a local or remote host's `bun` version is older than the repo's `package.json` pin (`packageManager` or `engines.bun`). |
| `script/switch-login-shell-zsh.sh` | Links zsh dotfiles and switches the host's login shell to `zsh` so remote Orca probes and hooks share one PATH. |
| `script/agent-settings-check.py` | Read-only coverage check classifying local agent settings against public templates and `AGENT_PRIVATE_BACKUP_MANIFEST`. |
| `script/backup-claude-desktop.sh` | Copies sanitized live Claude Desktop settings into `init/claude_desktop_config.json`, replacing the home path with `__HOME__` only at a path boundary. Covered by `script/tests/claude-desktop-roundtrip.test.sh`. |
| `script/contribute-to-agents.sh` | Appends a dated reusable lesson to `.agents/claude/notes/<topic>.md`. |

### Coordinator, fleet and state sync

| Tool | Purpose |
| --- | --- |
| `script/elon-startup.sh` | Coordinator session-start check: verifies `coordinator.conf` and `.sync-ok` freshness in `agent-state`, then runs `fleet-pull.sh` and reports host status. |
| `script/new-coordinator.sh` | Bootstraps a new Mac as the coordinator from `agent-state` (Homebrew bundle, repo clones, state restore, LaunchAgents, Orca data restore and health checks). |
| `script/take-over-coordinator.sh` | Manual coordinator failover and handback using `coordinator.conf` in `agent-state` (`--dry-run` first, `--yes` to execute). |
| `script/elon-tick.sh`, `script/elon-tick.py` | One read only coordinator tick (`--run <run_id>`): the Wake loop checks and the checks in `docs/agents/elon-mistakes.md`, printed as a numbered ACTION list or `OK nothing to do`. |
| `script/orca-reply.sh` | Sends `orca orchestration reply` to a worker and nudges its terminal so an idle session wakes up immediately. |
| `script/fleet-pull.sh` | Fast-forwards clean `main` checkouts across configured fleet hosts (for hosts in `agent_hosts`, resets configured repositories to `origin/main` and cleans untracked files while keeping ignored files and fast-forwarding `~/agent-state` only) and triggers `secrets-sync.sh`. |
| `script/fleet-watch.py` | Independent 5-minute watchdog: monitors inbox waiters, host caps, lead panes, stalled workers (`worker_stall`), backup freshness (`backup`), failed PR checks (`pr_watch`), `heavy_gate` wait medians, `wrap_up` freshness, `coordinator_watch` on backup hosts, and opt-in `issue_scan` auto-dispatch. |
| `script/fleet-workers.py` | Counts live, in progress dispatched workers across local and remote fleet environments. |
| `script/count-agents.sh` | Counts active coding agent CLI processes (`claude` only when invoked bare, so path qualified helpers are skipped; `agy` and `grok` bare or by path) from a process snapshot. |
| `script/secrets-pack.sh` | Packs local secrets into an AES-256 encrypted `hdiutil` disk image for transfer between Macs. |
| `script/secrets-unpack.sh` | Unpacks an AES-256 secrets disk image onto a host. Refuses a target that exists and is not an empty folder. |
| `script/secrets-sync.sh` | Syncs the shared secrets directory across reachable fleet hosts. |
| `script/secrets-gate.sh`, `script/secrets-gate-setup.sh`, `script/secrets-refs.sh`, `script/set-env-key.py` | The root owned gate to the credential folder, the owner's once per host setup, the file:line search that never prints text, and the one URL host edit that asks for permission. Read `docs/agents/credential-folder.md` before changing any of them. |

### Worker launch, usage gate and heavy gate

| Tool | Purpose |
| --- | --- |
| `script/worker-startup.sh` | Unified worker launcher and daily `--host-check`: aligns `~/dotfiles`, Orca presets, repo `main`, Node `.tool-versions` via `asdf` and Bun pins, checks `usage-gate.py`, and delegates to the provider starter. |
| `Worker role:` stamp | `worker-startup.sh` writes `Worker role: <role>` (the role from the `#<issue>\|<role>` title) as the first line of the brief copy it hands to Orca, once, on every start path. |
| `script/grok-trust.sh` | Adds worker worktrees to Grok's folder trust store (`~/.grok/trusted_folders.toml`). `worker-startup.sh` runs it before a local Grok start, and `start-remote-worker.sh` runs it on the remote host after pulling `~/dotfiles`, so the new worktree does not block on the trust question (`agent-trust-workspace`). A linked git worktree also trusts its main checkout, because Grok asks trust on the repo root. Idempotent. |
| `script/start-remote-worker.sh` | Checks `usage-gate.py`, probes the remote CLI in an Orca terminal, refreshes remote `~/dotfiles` and `~/.orca/presets.json`, and calls `orca orchestration worker-start --on`. |
| `script/start-cursor-worker.sh` | Creates a local or remote `--on` worktree, writes `.workspace-trusted` via Python 3 in an Orca terminal, checks `usage-gate.py`, and starts a Cursor worker. |
| `Worker role:` stamp on Cursor | `start-cursor-worker.sh` stamps its brief with the same first line through the shared `script/lib/worker-role.sh`: the role from the `#<issue>\|<role>` title, else `--role`. |
| `script/worktree-setup.sh` | Orca worktree setup hook: fetches and fast-forwards `origin/main` and runs `bun install --frozen-lockfile` when `node_modules` is missing. |
| `script/usage-gate.py` | Reads real Claude and Antigravity quota (Grok: one live worker per host), publishes readings to runner hosts (`--publish`), checks the per provider ceiling (`check`; `--auto` marks an automatic start), and ranks candidates by headroom per day left (`pick`). On Antigravity (owner 2026-12-20, #2727), Coordinator, Planner, Reviewer and Sales roles (`elon`, `architect-pm`, `secops-finops`, `qa-sdet`, `sales-marketing`, `reviewer`, `reviewer_strong`) stay on `gemini-4-neon-high`, while executors and Light (`fullstack-dev`, `fullstack-dev-sensitive`, `fullstack-dev-strong`, `fullstack-dev-small` / Light, `tech-lead`, `release-manager`, `support-csm`) use `gemini-helium-high` (mapped to the `gemini-pro` pool and counted in `strong_models`). For a Gemini-built PR with no Claude CLI or Grok verifier, `pick` falls back to Antigravity's Claude models ([Model routing](../../templates/agent-team/.claude/model-routing.md), verifier table). Settings: `script/usage-gate.config.json`. |
| `script/usage-gate-hook.py` | Fail-closed Claude `PreToolUse` hook blocking any `worker-start` that bypasses `usage-gate.py`, lacks fresh readings, or calls `--on` directly. |
| `script/check-shared-db-write.py` | Claude `PreToolUse` hook on Bash refusing DDL or migrations (psql CREATE, ALTER or DROP, `prisma db push`, `db execute`, `migrate`, `dbpush`) aimed at a shared dev database, named in the command or in `DATABASE_URL`. The names come from the private `~/.config/dotfiles/shared-db.pattern` (`shared: <regex>`, `verifier: <prefix>`), set on every host; without it nothing is checked. Allowed: verifier temp databases, `bin/bootstrap-regression-shard.ts`, and the release-manager role. The refusal names the verifier temp database commands (#1680). A quoted heredoc body fed to a text sink (`cat > f`, `tee f`, `git commit -F -`, `gh --body-file -`) counts as text, not a command (#1796). |
| `script/heavy-gate.sh` | Shell wrapper around `heavy-gate.py` for Playwright and production builds (`--weight 2`), plus `--measure` type checks without a slot. |
| `script/heavy-gate.py` | Enforces per-host slot limits, load ceiling, free memory floor, and `HEAVY_GATE_CLASS=long` reservation; logs slot waits and measure runs. |
| `script/hw-probe.sh` | Probes host CPU cores and RAM and calibrates per-host `heavy-gate` slots and load limits into `~/.config/heavy-gate/slots.conf`. |
| `script/remote-heavy.sh` | Syncs a commit to a remote fleet host, runs a heavy command there under that host's `heavy-gate.sh`, and copies artifacts back. |
| `script/run-scoped-tests.py` | Selects and runs unit tests scoped to changed files and their direct importers. Reports tests that import Playwright directly or through bounded local relative or `@/` alias helper modules (up to two hops) as `UNCHECKED` when no Playwright browser is installed. |

### Checks, review and merge

| Tool | Purpose |
| --- | --- |
| `script/pr-review.sh` | Runs the read only cold PR review on the self hosted `Review` runner after GitHub Actions `Checks` pass (uses `script/review-prompt.txt`). It exits 1 before any agent runs when the PR body fails `pr-body-gate.py` (given the PR diff, so the `Readers:` rule applies, #1882), so a builder fixes `## Self-check` before `worker_done`, not at `ship.sh`. Every FAIL comment carries line 2 `Class: <mechanical, repeat or design> agent=<reviewer agent>`, written by the script from the reviewer's `Class:` line (missing means `design`, a `Still broken:` line means `repeat`). Cap (#2559): the third FAIL, or a second FAIL that is not `mechanical`, adds `needs-redesign` and `Redesign due:`; a second `mechanical` FAIL allows one more patch. With the label on, a `Redesign due:` line posted, or three FAIL comments, it exits 3 before posting or reviewing, with no bypass. Fix round: when the newest earlier Review or Verdict on another head is a FAIL, the reviewer gets `prior-fails.md` (every earlier FAIL), `incr.patch` (the compare from the failed head, only when it is an ancestor) and a block asking for `Fixed:` or `Still broken:` per earlier finding, and the same reviewer is preferred when the usage gate returns it within 4 picks. A PASS that lists `Still broken:` is malformed. |
| `script/live-check-server.sh` | Takes a lock on the live-check host (waiting up to 30 minutes), reuses one running dev server on latest `main` when healthy (starting it once if not), and releases the lock after without stopping the shared server. Exit 3 means the host is not set up: no checkout is configured, so add `live_check_server.<repo>.dir` to the host's `script/ship.local.json` (see the header comment of the script). The Verdict then reports the phone check as blocked, not skipped. |
| `script/coordinator-publication.sh` | Pushes an explicit engineering branch (`--branch <branch> --worktree <path>`) and opens or updates its PR after validating `Closes #<n>`, `## Verification` bullets, and zero `.env` secrets. |
| `script/head-checks.sh` | Runs a repo's `.agents/head-checks.conf` checklist once on a trial merge of the PR head with `main` in a throwaway worktree; in other repos, Playwright, build and regression steps wait on `heavy-gate.sh` at weight 2 and type check steps at weight 1. A step that needs Postgres runs on the database host, and a database step that ran no tests or a host that is busy reports INFRA (rerun, no rework). |
| `script/dotfiles-sync.sh` | Fast-forwards `~/dotfiles` when it is on main, clean and behind, with the rule `session-sync.sh` uses; a dirty, diverged or offline checkout prints one line and the job still runs. A project workflow that runs `$HOME/dotfiles/script/head-checks.sh` (or any other dotfiles script) on a self-hosted runner calls `bash "$HOME/dotfiles/script/dotfiles-sync.sh"` as its first step. |
| `script/head-checks-tsc.sh` | TypeScript check helper invoked by `head-checks.sh` profiles. |
| `script/post-verdict.sh` | Validates and posts a canonical `Verdict: PASS|PASS+NOTES|FAIL head=<sha> verifier=<id> author=<id>` comment and `review` status on a PR, refusing self-review and a stale head (#1386). `--ship` runs `ship.sh` after a PASS, in the repo's own checkout (#1836). |
| `script/ship.sh` | Shipping run: verifies required checks and matching `git patch-id` Verdict, merges with `gh pr merge --squash`, and reads the PR back as `MERGED`. |

### Cleanup, audits and weekly maintenance

| Tool | Purpose |
| --- | --- |
| `script/wrap-up.sh` | Previews and prunes finished worktrees, merged branches (protecting `archive/*` tags), ended Orca terminals/panes (25s budget), stale temp browsers, Chrome clones and agent temp files (`--fleet`, `--scheduled`, `--daily`). |
| `script/worktree-idle.py` | Exits 0 only when `orca terminal list` positively confirms a worktree has zero active terminals. |
| `script/team-audit.sh` | Six deterministic checks: skill sync (`agent-team.sh check` per project), 800-word role budget, banned wording, skills (frontmatter, lock, helpers, role `skills:` names), ready-for-agent label conflicts, and `Owner-approved:` trailers after a baseline sha. `--log` writes the observation TSV; `--report` adds the metrics. |
| `script/team-audit-metrics.ts` | `bun script/team-audit-metrics.ts --repo <owner/name> [--days <n>] [--json] [--dispatches <tsv>]` prints the weekly delivery metrics from GitHub PRs and issues (`median_ticket_start_to_merge_minutes`, `first_pass_checks_fail_rate`, `first_pass_verdict_rate`, `p0_filed_this_month`, `p1_filed_this_month`, `reopened_or_hotfix_rate`) and, with `--dispatches <tsv>` (the worker dispatch log, one `issue<TAB>dispatched_at` row per dispatch), the queue, build and merge stage times per merged PR. `--fixture <data.json>` reads a file instead of GitHub. No project keeps its own copy. |
| `script/verdict-to-merge.py` | `python3 script/verdict-to-merge.py --repo <owner/name> [--hours <n>] [--split <ISO time>] [--json]` prints the minutes from the PASS Verdict at the merged head to the merge for each PR merged in the window: p50, p75, p90, p95, max, a bucket count and the slowest PRs, each with a cause by wait time (`ship-at-verdict`, `waited-for-pass`, `waited-over-15`, `main-red`). `--split` compares the Verdicts before and after a change. `--fixture <data.json>` reads a file instead of GitHub (#1731). |
| `script/weekly-update.sh` | Weekly maintenance runner that updates Matt Pocock skills, pstack template skills, Bun and Node LTS across three tested PRs and one user summary. The summary also carries the dependency lines from `check-deps-weekly.sh`. |
| `script/check-deps-weekly.sh` | `check-deps-weekly.sh [--dry-run] [<project dir>...]` runs `bun outdated` and `bun audit --json` in each project (root and `web/`; the Orca repo list when no directory is given) and prints one line each: `ACTION REQUIRED` for critical or high advisories or an outdated `better-auth`, `next` or `prisma`, `CHECK FAILED` when bun could not answer, else `clean`. Read only: it never updates a project or calls `gh`. |
| `script/prepend-recent-change.ts` | Prepends dated change summaries to project changelog or recent-change files. |
| `script/shellcheck-dotfiles.sh` | Runs `shellcheck --severity=error` on the repository's shell entrypoints. |

### Gates, approvals, overlays and installers

| Tool | Purpose |
| --- | --- |
| `script/check-project-names.sh` | The one checker for project, host and company names in this public repo. Run by the `commit-msg` hook, `checks-local.sh` (worker self-check) and `ship.sh`. It reads the private pattern file `~/.config/dotfiles/project-names.pattern` (`$XDG_CONFIG_HOME/dotfiles/project-names.pattern`); `NO_PROJECT_NAMES_FILE` points it at another file. A missing file fails, unless `--allow-missing` (hook and CI) prints `SKIPPED`. A failing PR: run `bash script/check-project-names.sh --show-match --changed origin/main --commits origin/main..HEAD` and reword each match. |
| `.githooks/pre-push` | Refuses a push to `main`, `production` or `staging` when `CLAUDECODE` or `ORCA_TERMINAL_HANDLE` is set. Agents merge with `script/ship.sh` instead, which uses `gh pr merge` and runs no push. `install.sh` sets `core.hooksPath` to `.githooks`. Tested by `script/tests/pre-push-hook.test.sh`. |
| `script/check-dotfiles-fresh.sh` | Fails when `worker-startup.sh`, `ship.sh`, or `head-checks.sh` does not source `lib/dotfiles-fresh.sh`. Run by `checks-local.sh`. |
| `script/script-test-skip.list` | Script tests hosted CI skips, one `<path> <reason>` per line. `script/checks-local.sh` on macOS runs the entries whose reason ends `rerun on macOS` and still skips the rest, so a failure there fails the check. A heavy-gate test runs on macOS only after it sets a temp `HOME` (the lock lives in `$HOME/.cache/heavy-gate`) and passes; `heavy-gate.test.sh` waits on #1665. No GitHub Actions macOS job (owner, 2026-11-23). |
| `script/approval-root-setup.sh` | Owner run, once per host, with sudo: creates the root owned approval folder and installs `approval-write.sh` with sudo asking every time. |
| `script/approval-write.sh` | Writes one owner approval file as root, from the copy `approval-root-setup.sh` installs. Called through sudo by `bin/owner-approve.sh`. |
| `script/approval-sign.sh` | Owner run: signs approvals and moves secrets into the Keychain behind Touch ID. Never run by a worker. |
| `script/apply-local-overlay.py` | Prints a JSON file merged with an untracked local overlay (project names, hosts, paths). Called by `ship.sh`, `post-verdict.sh`, `template-sync-pr.sh` and `live-check-server.sh`. |
| `script/apply-ide-overlay.py` | Prints an IDE settings file with list items (such as `cSpell.userWords`) added from an untracked overlay. Called by `setup-antigravity.sh` and `link-cursor-user.sh`. |
| `script/receipt-state.py` | Finds the newest Checks, Review or Verdict comment at an exact head. Called by `fleet-watch.py` and `coordinator-publication.sh`. |
| `script/worker-preamble.py` | Resolves the `poteto-mode`, `ORCA-ADAPTER` and role file paths for a worker brief. Called by `worker-startup.sh`, `fleet-watch.py` and `select-changed-script-tests.sh`. |
| `script/dotfiles-unblocked.py` | Drops issues whose body says `Blocked by #N` with #N still open or unreadable, using fleet-watch's own blocker parser. Called by the dotfiles first gate in `worker-startup.sh`. |
| `script/agy-signin.py` | Matches the Antigravity sign-in screen and keeps the per host `agy-unavailable` mark. Called by `worker-startup.sh` and `fleet-watch.py`. |
| `script/fleet-watch-record.py` | Records the Orca and `gh` replies that the fleet watch tests replay. Run by hand, `--dry` first. |
| `script/install_asdf.sh`, `script/install_node.sh`, `script/install_java_dev.sh` | Install `asdf`, Node.js (version from `.tool-versions`) and Java through `asdf`. Called by the `system_setup.sh` of each platform and `weekly-update.sh` (Node). |
| `script/install_aws_cli.sh`, `script/install_gcloud.sh`, `script/install_zed.sh` | Install the AWS CLI v2, the Google Cloud CLI and the Zed editor when missing. Called by the `system_setup.sh` of each platform. |

`script/tests/script-docs-coverage.test.sh` fails when a `script/*.sh`, `*.py` or `*.ts` file is named in no doc. Add a row here for a new script, or list it in the test's exempt list.

### Orca-team pane and watch helpers (`.agents/skills/orca-team/`)

| Tool | Purpose |
| --- | --- |
| `worker-start-check.sh` | Runs `usage-gate.py check` for the chosen `--agent` and `--model`, then calls `orca orchestration worker-start`. |
| `worker-watch.sh` | Polls active Orca workers and detects stalled sessions so the coordinator can nudge, retry or respawn them. |
| `worker-panes.sh`, `worker-pane.sh` | Opens and colors supervised worker panes in Orca by role (`role-colors.tsv`). |
| `worker-pane-close.sh` | Closes ended worker panes/terminals (`--ended` or `--release <dispatch_id>`) and kills leftover process groups. |
| `worker-pane-retry.sh` | Shared close and verify loop (`close_rpc`, `close_verified`) that `worker-pane.sh` and `worker-pane-close.sh` source. A library, not run directly, and it never retries or respawns a pane. |

## Skills

Reusable skills live in `.agents/skills/<name>/` and are visible to Claude Code, Cursor and Antigravity through individual links in `~/.agents/skills` and `~/.claude/skills` (also read by Cursor), and the Antigravity `skills.json`. A project skill with the same name as a central one silently wins, so keep the two sets apart:

| Kind | Lives in |
| --- | --- |
| Reusable across projects | here, `.agents/skills/<name>/`, and nowhere else |
| Project specific | `<project>/.agents/skills/<name>/`, with symlinks from `<project>/.claude/skills/` and `<project>/.cursor/skills/` |

Run `bash script/setup-agent-skills.sh` to migrate legacy tree links to real directories. It retains tool-installed skills and their lock data, leaves the old source intact, links only tracked dotfiles skills, runs `orca skills install --all` when `orca` is on `PATH`, and prints its actions. Existing tool folders and foreign links are preserved, including same-name conflicts. `DOTFILES_SKIP_SYSTEM_SETUP=1 bash install.sh` also performs this migration without installing software. The skill inventory requires a Git checkout.

Run `script/check-skill-collisions.sh` to find a project skill that shadows a central or Orca-bundled one, a broken symlink, or a missing `SKILL.md`. MCP secrets go in `~/.claude/settings.local.json` (gitignored). Paths reference: [AGENTS.md](../../AGENTS.md).

## Context, notes and backups

Project instructions (`AGENTS.md`) load always. Short cross-project rules live in `~/.claude/notes/` (`.agents/claude/notes/`) and the Obsidian vault holds deep docs. Add a lesson from any project:

```bash
~/dotfiles/script/contribute-to-agents.sh nextjs "Nested route-group layouts cause dev 404s"
```

```bash
bash script/backup-claude-desktop.sh   # Claude Desktop settings into init/
```

## Agent team setup

Use `script/agent-team.sh` as the entry point for machine setup and project adoption.
Run `script/agent-team.sh --help` for the supported commands.

```bash
script/agent-team.sh machine
script/agent-team.sh project /path/to/project --project-name acme
script/agent-team.sh check /path/to/project
script/agent-team.sh all /path/to/project
```

Machine setup configures Claude Code, Cursor, Antigravity, Orca and shared
skill links. Verification reports missing commands and user login steps without
reading credential files. Missing user prerequisites are warnings; a failed setup
script is an error. Use `--dry-run` to preview machine setup without running it.

Missing provider CLIs are installed once using `install_claude.sh`, the official
Cursor and Antigravity installers. Installer references:
[Claude Code](https://code.claude.com/docs/en/setup),
[Cursor](https://cursor.com/docs/cli/installation) and
[Antigravity](https://antigravity.google/docs/cli/install/).
Existing differing configuration files are moved to `<file>.bak.<date>` before
replacement. `setup-orca.sh` links `~/.orca/presets.json` to `~/dotfiles/.orca/presets.json`
after backing up any differing file. Usage gate (`usage-gate-hook.py`) and worker budget
(`worker-budget.py`) hooks are composed into Claude Code, Cursor and Antigravity hook
files via `setup-agent-hooks.sh`, which keeps one usage gate entry, one `worker-budget.py` per event and one `guard-bash.py` per tool, preferring the `$HOME` form (#1797; it skips a copy `agent-team.sh machine`
already wrote and removes an older absolute path duplicate, and refuses to run from a linked worktree, #1536). The usage gate hook caches an allowed
reading per provider for 30 seconds; a block is never cached. The same script carries the fleet defaults
in `.agents/claude/settings.json` (model, effort, output style, status line, plugins, permission rules and
similar) into a kept `~/.claude/settings.json`, where the tracked value wins. It never touches `env`,
`mcpServers`, `feedbackDrafts` or other keys only the machine holds, leaves hooks to Orca and
`agent-team.sh machine`, and leaves `permissions.defaultMode` to the team template. A `skillOverrides`
entry (a skill the guide never names, set to `off`) already set on the machine wins; delete an entry
to turn a skill back on. Logins and credentials are never migrated or inspected.
Orca installation and sign in remain user steps when its CLI is missing.

`project` adopts a project: it installs the team files, generated team skills and tracker seeds, and
`team-audit.sh` then reports findings. The user or architect must review
`docs/agents/team.md` and fill in
`docs/agents/team-facts.md`, `docs/agents/deploy-facts.md` and
`docs/agents/domain.md`, then establish the project's domain context and deployment
commands. Label creation requires GitHub access. Customized role files are
preserved and reported for manual reconciliation. It also refreshes the Token budget, Compact
instructions and User context commands sections in `AGENTS.md`, keeping other project
instructions. Product facts, domain context, ADRs and intents
stay project owned; never put product facts in generated team skills. `check` is read only and
exits non zero on drift. `all` configures the machine first, then runs `project`; `all --dry-run`
previews both stages.

The commands use the vendored skills already in dotfiles. Updating that snapshot
from upstream is a separate maintainer operation through
`script/weekly-update.sh` (which refreshes Matt Pocock skills, pstack template skills,
Bun and Node LTS across three tested PRs that merge on green checks and a Verdict, with one summary for the owner) or
`script/sync-mattpocock-skills.sh`; project setup never refreshes upstream or
changes the dotfiles checkout. No command commits or pushes the target project.

### Fleet readiness

After `install.sh` finishes on a host, add it to the private `~/agent-state` repository and register its scheduled Orca jobs.

Roles live in `~/agent-state/coordinator.conf` with one `coordinator <name>` line for the active coordinator and ordered `backup <name>` lines for backup hosts, where `<name>` matches `hostname -s`. Every host in the fleet keeps a clean `main` checkout of `~/agent-state` and the configured project repositories.

```bash
~/dotfiles/script/fleet-pull.sh
~/dotfiles/script/fleet-toolchain-check.sh
~/dotfiles/script/install-fleet-automations.sh --dry-run --install
~/dotfiles/script/install-fleet-automations.sh --install
~/dotfiles/script/install-fleet-automations.sh --status
```

| Command | Effect |
| --- | --- |
| `script/fleet-pull.sh` | Fast-forward `main` in `~/agent-state` and each configured repository on every host, then run `agent-team.sh machine` from `~/dotfiles` so role files and `session-start.md` follow the template. Prints `ok` with the short commit, or exits non-zero with `fail <host> <repo>` when a checkout is `dirty`, `not on main: detached` (or on another branch). A detached HEAD on origin/main history with a clean tree is switched back to main and printed as `fix`, so a detached HEAD with local commits or changes stays `not on main: detached`; `diverged: not fast-forward`, `behind after pull`, or unreachable  After the pull it runs `script/check-hook-paths.sh` on `~/.claude/settings.json` and prints `fail <host> <repo> (stale hook <event>: <path>)` for each hook that points at a removed `~/dotfiles/script` file |
| `script/check-hook-paths.sh [settings.json]` | Prints `stale hook <event>: <path>` for each hook command in a Claude settings file that points at a `$HOME/dotfiles/script` path that does not exist, and exits 1 when it finds any. Prints no other settings value |
| `script/check-display-settings.sh [settings.json]` | Prints `display key <name>: <value or missing>` for each of `verbose=false`, `spinnerTipsEnabled=false`, `prefersReducedMotion=true`, `tui="fullscreen"` that a Claude settings file does not hold, and exits 1 when any differs. `fleet-pull.sh` runs it on each host's `~/.claude/settings.json` and on every Orca Claude profile `settings.json`, printing `fail <host> <repo> (display key ...)` |
| `script/fix-display-settings.sh <settings.json>...` | Sets the same four display keys to the fleet value with python3 (no jq), writing each file atomically and only when a key differs. Other keys are untouched, a symlink prints `skip`, and invalid JSON prints `fail` and is never overwritten. `fleet-pull.sh --fix-display` runs it on each host before the display check and prints `fix <host> <repo> (display keys set in <file>)` |
| `script/fleet-toolchain-check.sh` | Compare each fleet host's CLI versions against the coordinator in `coordinator.conf`, and the coordinator against the latest release (`-h` or `--help` prints the usage and any other argument but `--apply` exits 2; add `--apply` to align `.tool-versions` pins and upgrade supported tools; peers move to the coordinator's claude, bun and Orca, never past it, and each failed step prints `<host> apply: <step> failed: <error>`. Orca is upgraded only on a host with no live claude, agent, agy or grok process, since the upgrade restarts Orca; a busy host prints `<host> apply: orca upgrade skipped, live agents: <names>`. macOS replaces `Orca.app` (found in /Applications, else the old folder) from the release zip, Arch installs `stably-orca-bin` only when the AUR has the target version) |
| `script/install-fleet-automations.sh --dry-run --install` | Print the planned `orca automations` commands without changing Orca |
| `script/install-fleet-automations.sh --install` | Create or update the six fleet automations on this host (safe to run again) |
| `script/install-fleet-automations.sh --status` | Print enabled or disabled status for each fleet automation on this host |
| `script/worker-startup.sh --host-check` | Verify `~/dotfiles`, Orca presets, repository checkouts and runtime pins before the host takes work |

Each automation runs a shell precheck that exits `1` when done, so Orca starts no agent session and spends no AI quota. Orca caps every precheck at 600 seconds (`wrap-up-scheduled` and `weekly-update` bound their timeouts so each run finishes inside the 600 second cap). When `~/dotfiles` is a symlink on a host, `install-fleet-automations.sh` resolves the canonical path and matches the checkout in Orca by repository ID. Hosts without the Orca app installed (such as a headless host) are skipped with a clear message and exit `0`.

| Automation | Schedule | Enabled where |
| --- | --- | --- |
| `fleet-watch` | `*/5 * * * *` | Coordinator only |
| `fleet-toolchain` | `0 5 * * *` | Coordinator only |
| `wrap-up-scheduled` | `*/10 * * * *` | Every Orca host (skipped on a headless host without the Orca app) |
| `sync-team-skills-drift` | `0 6 * * *` | Created disabled for the user to turn on |
| `team-audit-weekly` | `0 7 * * 1` | Created disabled for the user to turn on |
| `weekly-update` | `0 8 * * 1` | Created disabled for the user to turn on |

Readiness checklist for a fleet host:

* [ ] `hostname -s` is set under `coordinator` or `backup` in `~/agent-state/coordinator.conf` and listed in the fleet pull config.
* [ ] `~/dotfiles/script/fleet-pull.sh` prints `ok` for `~/agent-state` and every configured repository on every host, with no `dirty` or `detached` checkouts.
* [ ] `~/dotfiles/script/fleet-toolchain-check.sh` reports all required CLIs present and aligned with the coordinator.
* [ ] `~/dotfiles/script/install-fleet-automations.sh --status` shows `wrap-up-scheduled` enabled on every Orca host, `fleet-watch` and `fleet-toolchain` enabled on the coordinator only, and `sync-team-skills-drift`, `team-audit-weekly` and `weekly-update` created disabled for the user to turn on (or skips cleanly on a headless host without the Orca app).
* [ ] `~/dotfiles/script/worker-startup.sh --host-check` passes cleanly.

See [Orca automations](orca-automations.md), [Fleet watch](fleet-watch.md) and [Coordinator operations](coordinator-operations.md) for full details.



### Blocked scripts in the Bash guard

`.claude/hooks/guard-config.json` can name scripts that only the deploy wrapper may run. `blocked_scripts` is a list of script names (a path is cut to its file name). `blocked_script_reasons` maps a script name to the text the guard shows when it denies that script. A script with no entry gets a generic reason that names the script and does not say "deploy pipeline".

The guard reads the command text and does not run it. Four shapes cannot be resolved from the text alone, so they are known limits (#1389, Elon decision, option C):

1. A script name that comes from an external or positional variable, with no literal blocked name in the command.
2. A name read from a file or from stdin.
3. A `printf` with a format string that is not a literal, building the name by substitution.
4. Copying or symlinking a blocked script to a new name, then running the new name.

Closing these would need the guard to run or rewrite the command (a realpath check or an environment token). That is not planned. The wrapper's own runtime approval gates stop a blocked script that gets past the text check.

### Merging through ship.sh

The PR owner runs `script/ship.sh --repo owner/name --pr N` on its own PR; a stack lands bottom up
(add `--mechanical` for a pure substitution or deletion, `--verdict-from <owner/dotfiles#N>` for
generated team copies that are not the current template render). No merge worker is dispatched.
Some project files are merged by sync, not copied: `.claude/hooks/guard-config.json` (project keys kept, template
defaults filled in) and `.claude/settings.json` (compiled from the template and `.claude/settings.project.json`).
`.claude/settings.project.json` may also carry `enabledPlugins` and `skillOverrides` objects. Sync merges them over the template's values, so a project can turn off a plugin or a skill without editing the compiled file (#1403).
They are not byte renders. `--verdict-from` runs `agent-team.sh sync` on the base tree against the dotfiles tree at
the pin, and counts such a file as a generated team copy only when the head equals that result. A changed, removed
or new project key is a real edit and is refused (#1366, #1374). A new merged file needs one entry in
`MERGED_FILES` in `script/ship.sh`.
A kept `.claude/hooks/guard-bash.py` and `.claude/hooks/tests/test_guard_bash.py` belong to the project, with one
exception: a copy that equals an older template release is a stale stock copy, so sync rewrites it to the current
template and `check` (also `check --pinned`, which reads releases from the dotfiles history up to the pin) reports
it (#1392). A copy no template release had is a customization and stays (#1179). Both files are merged files in
`ship.sh`: `--verdict-from` accepts a head that equals the sync result for the base file, and a project PR that
edits them is an ordinary protected hook edit, not a generated copy.
The script refuses unless the PR is open, mergeable, every required check is SUCCESS and the
newest Verdict is PASS (carried across a rebase by `git patch-id`). It also refuses user
only files (`.claude/hooks/`, `.claude/settings.json`, `bin/owner-approve.sh`, `*.rules`,
and intents that become Accepted) until #1018 lands. Under the pause list a role or hook change
merges on a passing non-author Verdict with the coordinator's approval, and the owner approves
only one that loosens a safety limit (the protected paths rule above). On the generated lane, a pure deletion of a canonical
role file or of a shared hook copy that `agent-team.sh check` flags may ride along with the
generated copies. On the verdict lane, a generated copy is accepted when its content at the
head equals the template render at dotfiles `origin/main`, using the same `{{PROJECT_NAME}}`
substitution as `agent-team.sh`, or when the path is a deletion `agent-team.sh check` demands.
A copy that differs from that render still needs `--verdict-from`. An Accepted intent passes when every commit
in the PR that touches that intent file carries a non-empty `Owner-approved: <owner> <date>
(<where approved>)` trailer, meaning the approver already accepted it in chat; one commit without
it refuses the PR. A gated file that the spec beside an Accepted intent lists under `## Owner steps` also passes with `Owner-approved: intent <owner/repo>#<PR> accepted <date>`, when the cited PR is merged, its intent says Accepted on that date and the file is in that list (`script/lib/protected-paths.sh`). The form never covers hooks, `settings.json`, the approval tooling or accepting an intent, which keep the owner's own trailer. In an agent team the owner approves once, when the intent is Accepted; the spec, its ADRs and its Owner steps files inherit that approval through that trailer (`team.md`, Owner approval at intent).
It squash merges and reads the PR back as `MERGED`.

### Interpreters (asdf)

The root `.tool-versions` pins python and nodejs. Every host runs both through asdf, so
`python3` and `node` resolve the same way everywhere. Scripts keep `#!/usr/bin/env python3`
and never hardcode an interpreter path.

The user runs the bootstrap once per host:

```bash
bash ~/dotfiles/script/bootstrap-asdf-tools.sh
```

It installs asdf if missing, adds the plugins, installs the pinned versions, writes the same
pins into `~/.tool-versions`, and prints the resolved `python3` and `node`. A second run
changes nothing and says so. Pass `--dotfiles <dir>` to read the pins from another checkout.

Tests that set `HOME` to a temp dir source `script/tests/lib/asdf-pin.sh` (python tests import
`asdf_pin.py`) first. It exports the version pins and `ASDF_DATA_DIR`, since asdf looks for its
installs under `$HOME/.asdf`. `script/tests/asdf-pin-coverage.test.sh` fails when a test skips it.

## Fleet status check

`script/check-fleet-status.py` compares what Orca reports with what runs. It asks this machine and every `orca environment list` host (aliases from `fleet-workers.local.json`) for live, in progress workers, then reads each worker's terminal. A worker is really active when its terminal has a live agent process and its screen changed in the last 10 minutes (`--window-minutes N`) or shows a running tool. Others are listed as "reported active, actually idle" or "actually gone" with the dispatch id and title. Load and memory come from the fleet load sensor `worker-placement.py` reads. An unreachable host is named, never counted as 0 or full. Exit 0 when report and reality match, 1 on any mismatch or unreachable host. It only reports; the coordinator nudges or frees the workers before filling seats.

`check-fleet-status.py --count` prints one number, the workers really active on every host whose worker list it can read (a failed load probe does not matter). It exits 1 and names the hosts on stderr when a list cannot be read. `elon-tick.sh` (W3) and fleet-watch (the `work order:` line, the hourly `live=` metric) print this number, with `(Orca lists N)` in W3 when Orca rows differ, and fall back to Orca rows only when the count cannot be read. Caps and start decisions still read Orca rows. `FLEET_WATCH_REAL_COUNT_COMMAND` and `ELON_TICK_REAL_COUNT` replace the command in tests.

`script/settle-orphan-task.sh` (runs `settle-orphan-task.py`) `--run <run_id> --task <task_id> [--dry-run]` settles a `dispatched` task whose dispatch record is gone. It runs `dispatch-show --task` on this machine and every paired server first and refuses when any shows a dispatch or cannot be read. Then it runs `task-update --status failed`; if Orca still refuses because a start on a paired server is active, it fences that worker with `worker-abandon` and retries once. It never edits Orca's database.
## Builder gates (#1675, #1676, #1678)

| Script | What it does |
|--------|-------------|
| `script/check-builder-review.sh <pr> <sha>` (or `--worktree <dir>`) | Exits 1 unless the PR has a `Review: PASS head=<sha>` comment at that head, and prints `bash ~/dotfiles/script/pr-review.sh <pr> <sha>`. A builder runs `pr-review.sh` itself (it starts a fresh cold reviewer); FAIL means fix, push, rerun. |
| `script/check-pr-body.sh [--issue <n>] [--title <PR title>] [--repo <owner/name>] [--diff <file>] [--asked yes\|no] [--branch <name>] <body file>` | With `--branch <user>/issue-<N>` the body must close #N, and a Closes line naming only other numbers is refused (#2106). Runs `pr-body-gate.py` before the PR opens (with `--title`, also `check-pr-body-issues.sh`, so a body that skips a title issue is refused) and names the missing section (closing line, `Builder:` line, `## Self-check` with a command and its output). The diff for the `Readers:` rule is `--diff`, else the checkout's branch diff against `origin/main`; `--asked no` turns on the `Decisions:` rule (#1882). A `Readers:` list must have no blank lines inside it (a blank line truncates inline `Readers:`), and each bullet needs a test file path (such as `*.test.*` or `test_*.py`) or `because` or `reason`; failures name the exact missing symbols, bare bullets and blank line truncation (#2347). Then it reads the linked issue (`--issue`, else the first `Closes`, `Fixes`, `Resolves` or `Refs` line, with `gh api`) and refuses unless each box under the issue's `## Acceptance` has its own `## Self-check` list entry holding the box's first 4 words (text in code fences and outside the section does not count) (#2334). A failed issue lookup refuses, naming the issue. `coordinator-publication.sh` (after its origin, fetch and env checks, with `GH_HOST=github.com`) and the `create-pr` skill run it. The builder brief's Finish block lists the required sections. |
| `script/check-issue-overlap.sh [--repo r] [--spec file] <issue>` | Prints each file in the issue's Allowed files that is also in an open `status:進行中` issue's Allowed files or an open PR's file list, and exits 1. `worker-startup.sh` runs it for builder starts and refuses unless `--allow-overlap REASON`. The architect-pm role and `team.md` Issue budget are to run it before filing (owner gated change, pending). It also warns, without refusing, when the Allowed files mix owner reviewed files (hooks, settings, rules, `protected-paths.sh` and `docs/intent/`, as in #2061) with code: file two issues, the doc one blocked by the code one (#1748). The config key `overlap_shared_paths` (globs in `$FLEET_WATCH_CONFIG` or `~/.config/fleet-watch/config.json`) names shared append-only files such as locale files: an overlap on one is ignored and printed (#2050). |
