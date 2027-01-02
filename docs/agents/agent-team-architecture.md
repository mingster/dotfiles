# Agent team architecture

Overview of the AI agent team that every adopting project shares. The current rules live in the root [README](../../README.md), `templates/agent-team/docs/agents/team.md` and `.claude/model-routing.md`; when this file disagrees with them, they win.

## 1. Organization

Mingster talks only to **The coordinator (`elon`)**, the shared CEO and single front door of every adopted project. The coordinator delegates to teammates, every teammate reports to the coordinator, and the coordinator reports to Mingster. Each project has ten shared roles (the coordinator and nine specialists); a project may add its own roles in its `.claude/agents/`.

```mermaid
flowchart TD
    Board["Mingster (Human Owner / Board)\nOwner pauses: Money rules and prices, Spending, Customer messages, Data deletion, Prod Go once a real store is live, one look before production"]
    CEO["Elon (shared CEO)\nSingle front door for every project, dispatches with Orca orchestration"]

    subgraph Direct_Reports["Product, Commercial & Customer Specialists"]
        Sales["Sales & Marketing\n(sales-marketing / bot:sales-agent)\nPositioning, acquisition, pricing/marketing copy, store listings, campaigns & inbound leads"]
        UX["UX & Design Review\n(ux-uat / 產品體驗與設計驗收官)\nUI mockups & sign-off, design system review, demo store data polishing. Walks no live screen"]
        BA["BA & Product Architect\n(architect-pm / 需求分析師)\nIntake, one-doc feature design (intent, spec, tickets), triage, audits"]
        Support["Support & CSM\n(support-csm)\nTicket triage, customer reply drafts & recurring pain points"]
    end

    subgraph Tech_Specialists["Technical Execution Specialists (report to Elon with worker_done)"]
        Dev["Fullstack-Dev\n(fullstack-dev)\nTDD implementation in isolated worktrees"]
        QA["QA-SDET\n(qa-sdet)\nCross-family PR review, Gate scripts, Walk staging and verdict, daily staging review"]
        Muggle["Muggle\n(muggle / 麻瓜)\nCode-blind walker for the Walk and the Audit, on real screens"]
        SecOps["SecOps-FinOps\n(secops-finops)\nSecurity, auth, tenancy & money reconciliation audits"]
        RM["Release-Manager\n(release-manager)\nDaily 19:00 staging deploy & production after Playground regression, owner's go once a real store is live"]
    end

    Board --> CEO
    CEO --> Sales
    CEO --> UX
    CEO --> BA
    CEO --> Support

    BA -- "Machine-Checkable Ticket Contracts (GitHub issues)" --> CEO
    CEO --> Dev
    CEO --> QA
    CEO --> Muggle
    Muggle -- "Findings, through Elon" --> QA
    CEO --> SecOps
    CEO --> RM
```

## 2. Responsibilities and decision boundaries

- **Mingster (user / board).** Talks to the coordinator (`/elon` or `/ceo`) as executive peer. Decides only money rules and prices, spending and contracts, sending customer replies, irreversible data deletion, production deploy once a real store is live, and a look at each new feature or page before production (owner, coordinator chat 2026-11-13). Nothing else interrupts the user.
- **The coordinator.** Critical, program driven partner without flattery. The user's window and only contact, off the main line (`README.md` section 3). Turns vision into commercial experiments (Sales), product UX reviews (UX/UAT), requirements (BA) and delivery (workers), sets priorities weekly, handles `needs-elon` exceptions, dispatches ready issues within `usage-gate.py` and `heavy-gate.py`, and contacts the user only for a user decision. Holds each project's `docs/agents/owner-taste.md` (when present) as the shared CEO taste calibration bar when reviewing prototypes, UI mockups, and specs, and dispatches `qa-sdet` (Gate scripts, Walk staging and the `UX-UI-WALK` verdict), a code-blind `muggle` (the Walk) and on-demand `ux-uat` (`role:ux`: UI mockup sign-off, Walk screenshot taste review and demo store data polishing) before releases (#2692, #2793, #2878). Runs `architect-pm` on another model family than its own (`--avoid-family`), so the two never share a blind spot (#2878). Never uses Claude subagents. Commands: `/elon <goal>` or `/ceo <goal>`. Unprompted messages carry a decision, options, a recommendation and any exact command; routine progress, merges, reviews and staging deploys are not reported. On `/elon status` ("what now") the format is **Now**, **Needs user**, **Running**; on "recap" it reports merged, deployed, problems and numbers.
- **Sales and Marketing (`sales-marketing` / `bot:sales-agent`).** Owns 100% sales and marketing work: positioning, self-serve acquisition, public pricing and marketing copy, App Store and Play Store listings and marketing assets, campaigns, inbound sales leads, conversion experiments, and metric definitions (MRR, LTV, CAC, churn, 14 day activation). Runs on Claude Opus high (owner 2026-12-19, #2672; fallback Antigravity `gemini-4-neon-high`). Delegates market research, competitor price comparison and merchant lookups to a Gemini worker on Antigravity (requiring a source URL for every number and merchant fact, spot-checked before use). Never plans manual outbound sales, sends unapproved emails, touches production tables or alters live pricing. UI mockup sign-off (`UI-MOCKUP: PASS`) and demo store data polishing moved to `ux-uat` (#2793); live walks go to a `muggle` (#2878).
- **Product UX and Design Review (`ux-uat` / 產品體驗與設計驗收官).** On-demand team role (`role:ux`, never a persistent Orca bot), running in the same Strong tier as `sales-marketing` (Claude Opus high, then Antigravity `gemini-4-neon-high`, never Grok; #2793). Works before the build, holds every mockup to the Muggle-first rule (a non-technical first-day user finishes with zero training, #2876), with Apple `native-ui` taste calibrated against `docs/agents/owner-taste.md` when present, blind-first before reading repo code. Owns: (1) screen redesigns, interactive HTML mockups (Dark and Light, iPad landscape and portrait, 390x844 phone), and `UI-MOCKUP: PASS|PASS+TWEAKS|REVISE` sign-off before build; (2) design system review, including shared design token PRs; (3) the taste review of Walk screenshots (`ux-ui-walk`, Gate E); and (4) demo store data polishing, so each kind of customer sees a store that looks like theirs. It walks no live screen and posts no Walk verdict (#2878). Working files, screenshots, and mockups live in the project's `fileServer/sales/` folder on the coordinator host (never committed to git). Never edits production app code directly, writes production tables, or sends external customer messages.
- **Muggle (`muggle` / 麻瓜).** On-demand team role with no label, started by hand by the coordinator, on the coordinator host or on another host with `--on <host>`. An ordinary person who never sees code: it starts in a scratch folder outside any repo, and a hook denies every read outside that folder and every `gh`, `git`, `curl` and `ssh` call (Claude only, #1940). It walks the live build on the iOS Simulator (`orca-emulator`), the Android Emulator (`orca-emulator-android`) and the web (`agent-browser`) for the Walk (`ux-ui-walk`) and the Audit (`muggle-audit`), judges confusion and not correctness, and reports findings to the coordinator. `qa-sdet` stages the device, repeats each finding, confirms it in code, files the issues and posts `UX-UI-WALK: PASS | HOLD`. `qa-sdet` also owns the Gate: the scripted Day-1 blank-store journey, form fuzzing, persistence, two-actor and cross-surface sync, and axe checks. The standard: `templates/agent-team/docs/agents/team.md`, Testing standard. The flowchart: [Pipeline gates](pipeline-gates.md#testing-process-gate-walk-audit).
- **BA (`architect-pm` / 需求分析師).** Runs intake, writes one design document per feature (intent, spec and units; the owner approves once, when the intent is Accepted, and looks at a new feature or page before production), slices specs into machine-checkable GitHub issues with `to-tickets`, maintains the weekly list of non-blocker findings, and runs full `/team-audit` reviews on the user's word. Never writes application code.
- **Support tickets (`support-csm`, user rule 2026-10-12).** When a ticket or support email arrives, the underlying problem is resolved first when it needs a fix, `support-csm` drafts the reply in the customer's language, and the coordinator notifies Mingster the same day with the ticket, what was done and the draft. Nothing is sent or closed before the user approves.

## 3. Delivery lifecycle

GitHub issues and PRs are the state of record (`README.md` section 3). After each push, GitHub Actions `Checks` run first; when they pass, Actions `Review` (`script/pr-review.sh`) and the verifier (`qa-sdet` via `script/post-verdict.sh`) run. The 5 minute babysit pass (`fleet-watch.py`) starts one verifier when head-checks passed, the head has a cold `Review: PASS` (or the repo has no online review runner) and no Verdict. The existing fix worker and a Shipping run (`script/ship.sh`) still run for a failing head and for a passing Verdict that matches the head. `wrap-up.sh --daily` cleans up twice a day, at 10:00 and 22:00, on every Orca host. Docs and changelog only PRs, tier 0 PRs and `size:S` PRs need no verifier: a cold `Review: PASS` at the head is enough for `ship.sh` (`team.md`, Size lanes).

```mermaid
sequenceDiagram
    autonumber
    actor Owner as Owner
    participant CEO as Elon (CEO)
    participant BA as architect-pm / ux-uat / sales-marketing
    participant Dev as Fullstack-Dev
    participant QA as Actions Review & QA-SDET Verifier
    participant Ship as Shipping Run (script/ship.sh)
    participant RM as Release-Manager

    Owner->>CEO: Product Vision / Feature Goal
    CEO->>BA: Intake, pre-build grill (money or any UI work), ux-uat signed UI mockup copied to the owner, one design doc (intent, spec, tickets)
    BA->>Owner: One approval, when the intent is Accepted (success measure, never list, rollback trigger). The spec inherits it, and UI work gets one look (the mockup copy, or before production)
    BA->>CEO: Ready GitHub issue tickets (Machine-checkable contracts)

    CEO->>Dev: 5 minute run starts scoped ticket in isolated worktree
    Dev->>Dev: Bug fixes start with a failing test, features, scripts and refactors require tests and proof on the real artifact (refactors prove behavior unchanged), local checks, push once and open PR
    Dev->>QA: Actions Checks pass. Actions Review (pr-review.sh) and verifier Verdict (post-verdict.sh)
    QA->>Ship: 5 minute babysit pass starts a verifier. A fix worker or a Shipping run still runs for the other groups
    Ship->>Ship: Squash merge (gh pr merge --squash), read back as MERGED. The worktree is cleaned up after the merge

    RM->>RM: Daily 19:00 Taiwan time staging deploy
    RM->>QA: swarm staging review (full regression, smoke, changed pages on phone viewport. All pages weekly)
    CEO->>QA: UI release: a code-blind muggle walks the staging build, qa-sdet confirms and posts UX-UI-WALK: PASS or HOLD
    RM->>RM: Playground regression on the staging SHA while production holds only test data
    Owner->>RM: Owner's go for the exact production SHA, only once a real store is live
    RM->>RM: Production backup, deploy and live smoke check (auto code rollback on smoke fail)
```

## 4. Unit and review contracts

Each ready GitHub issue carries in one text (body or a single comment) these three fields:

1. **`## Acceptance criteria`:** observable cases, allowed files, and the exact proving command (the unit's listed test cases from the spec's `## Test plan` plus touched unit tests, never the full regression suite).
2. **`Requirement owner:`** the requester and reason (per The Algorithm: question the requirement first).
3. **`Deleted:`** what requirement or step was removed, or `nothing, because ...`.

Pre-build grill gate (user rule 2026-11-06): a multi-role grill runs only for **money** (payments, billing, refunds, ledger, credits, pricing or entitlements) with `secops-finops`, `architect-pm` and the coordinator, and for **all UI work** with on-demand `ux-uat` (`role:ux`) and the coordinator, which also runs the UI mockup gate (`ux-uat` blind review, owner grill, clickable HTML mockup for Dark/Light, iPad, and 390x844 phone copied to the owner, `ux-uat` `UI-MOCKUP: PASS`, then the spec; `team.md`, #2675, #2793). `bot:sales-agent` reviews all user-facing wording, multi-locale copy, and public pricing and marketing copy (`Sales reviewed:`). The coordinator approves the result; for money rules and prices the build runs while the owner reviews it, and only the merge waits. All other work has no grill: the coordinator decides and records it on the issue. Exact user-facing copy in `tw`, `en` (fluent American English, written natively) and `jp` (natural Japanese, written natively) is reviewed with the spec by the team, and the owner sees it in the look before production (Owner pauses); nobody asks him again at merge.

Every code change passes `script/head-checks.sh` once per head and an independent cross-family review before merge. The verifier never runs unit tests, `tsc` or lint; it reads the diff and the `head-checks.sh` Checks receipt, proves load-bearing behaviour live (browser at phone viewport for UI, real API call or script run), answers the three review questions (does the diff meet each acceptance line, is there a real bug, would the new test go red without the fix), and posts `Verdict: PASS|PASS+NOTES|FAIL head=<full sha> verifier=<dispatch id> author=<dispatch id>` with `Command: <exact test command run>`. Extra Strong (Claude Fable, Opus when Fable built the PR) cross review is required only for money transactions or when the coordinator or the user explicitly requests it on the issue or PR. A PASS Verdict and Checks PASS carry across a clean merge of `main` (`verdict_carry`).

## 5. Persistent memory (`active_run.md`)

A worker on a unit with more than one slice keeps one git-ignored ledger, `active_run.md`, in its worktree root, so a compaction or restart restores state in one turn. It is written once before code changes (program, allowed files, verification command, steps) and updated only when blocked or at a handoff (strike count, `[Blockers]`). It does not replace the coordinator's child ledger (`docs/agents/team.md`, rule Child ledger).

Template and examples: [Persistent memory protocol](persistent-memory-protocol.md).

## 6. Token efficiency and FinOps

1. **Model and effort:** pick the tier by task (Strong for ambiguous decisions, specs, security or financial review, and Sales; Workhorse for implementation, coordination, QA, release and support; Light for clerical subtasks and `fullstack-dev-small` fixes touching 3 files or fewer). Flags: `.claude/model-routing.md`.
2. **Usage gate (fail closed, user 2026-11-06, reworked 2026-11-13):** every provider (`claude`, `antigravity` and `grok`) and every way of starting a worker passes `script/usage-gate.py` and `script/usage-gate-hook.py`. The hook denies any `worker-start` when usage plus the running-worker reserve (2 points per strong model, 1 per other) reaches the provider's ceiling in `script/usage-gate.config.json` (Claude 99, each Antigravity pool 90 for workers and 95 for elon; exit 3; Grok has no usage API, so its gate is at most one live grok worker per host), when no fresh reading is available and the last good reading is over 2 hours old or within 10 points of the ceiling (exit 4; Antigravity is the exception: `check` and `pick` both allow it with a note and the worker stops at its first quota or sign-in error), when `--agent` is missing or unknown, or when `--on` is called directly instead of through `script/start-remote-worker.sh`, or `script/worker-startup.sh`. The daily cap blocks automatic starts only (`--auto`, passed by fleet-watch for the issue scan and babysit); a manual or coordinator start past it gets a note. Claude has no daily cap: its headroom is the weekly percent left over the time to the weekly reset, summed over every managed Orca account (owner 2026-11-21). `fleet-watch.py` logs every refusal and tells the coordinator once after 30 minutes of refusals with over 20 points of headroom. On macOS the gate reads the Claude sign-in from the Keychain first, then `~/.claude/.credentials.json`. When a remote reading fails it uses the freshest reading of another host on the same Claude organization, and a reading whose reset time differs from such a peer by over an hour is flagged `account_mismatch` and never published (#2843). `usage-gate.py show` prints sources, ages and reset times. Decision record: `docs/adr/0001-shared-team-skills-and-usage-caps.md`.
3. **Heavy gate:** Playwright and production builds run through `~/dotfiles/script/heavy-gate.sh --weight 2` (at most 2 per host). Full `tsc` uses `--measure` without a slot. Unit tests and lint skip the gate. Wait in the foreground under the tool timeout, never via background shell polling.
4. **Strikes and Attack the Premise:** at the second failure of the same check, write down and directly test the shared premise before a third attempt. Three behavioural failures of the same command after production edits trigger a hard stop (`.claude/hooks/strikes.py`); tooling or setup failures (missing dependencies, Prisma generation, typegen) do not count toward the three strikes.
5. **On demand memory:** never load `learned.md` or `experiences/` at session start; grep them only when a domain gotcha comes up.
6. **Worktrees and worktree cleanup:** child worktrees go in `~/orca/workspaces/<project>/<lane>`, never `/tmp` or `.claude/worktrees`. When a job merges or settles, release the worker with `worker-pane-close.sh --release <dispatch_id>` and let `script/wrap-up.sh` prune finished branches, worktrees, terminals and temp browsers.
7. **Team audit:** Orca runs `script/team-audit.sh` and `script/team-audit-metrics.ts` weekly for a one-line result. When the user says "team-audit", `architect-pm` runs the full `/team-audit` skill: six deterministic checks (sync, 800-word role budget, banned wording, skills, ready-for-agent label conflicts, and `Owner-approved:` role commit trailers), mistake classes found by `workflow-from-chats` over the last 7 days of transcripts and the observation log `~/agent-state/team-observations.tsv`, each fixed through `/correct`, the Orca stage times, and the six delivery metrics (`median_ticket_start_to_merge_minutes`, `first_pass_checks_fail_rate`, `first_pass_verdict_rate`, `p0_filed_this_month`, `p1_filed_this_month`, `reopened_or_hotfix_rate`).
8. **Context hygiene:** one unit per session (a worker exits once its branch is committed, verified and reported). Keep `active_run.md` current on multi-slice work so `/compact` loses no state. The coordinator delegates heavy reading and test sweeps to Orca workers and reads only diff stats and exit codes.

## 7. Fleet and load distribution

The team operates across a fleet of Macs paired in Orca ADE (`orca environment list`) so PR owners, verifiers and heavy check jobs run in parallel without overloading a single machine.

```mermaid
flowchart LR
    Coord["Active Coordinator Host\n(Elon, coordinator.conf, 10m state sync)"]
    Primary["Primary Code Host\n(load < 12, code/test/review first choice)"]
    Overflow1["Overflow Host 1\n(load < 8, next choice)"]
    Overflow2["Overflow Host 2\n(load < 12, third choice)"]
    Browser["Browser & Secrets Host\n(browser tasks, secrets, main checkouts)"]
    Heavy["Database & Heavy Host\n(dev DB, remote-heavy.sh, no workers)"]

    Coord --> Primary
    Coord --> Overflow1
    Coord --> Overflow2
    Coord --> Browser
    Coord --> Heavy
```

### Coordinator authority and fleet synchronization

- **Single active coordinator:** `agent-state/coordinator.conf` names one `coordinator <host>` and ordered `backup <host>` entries. `script/elon-startup.sh` verifies that the current host matches `coordinator.conf` and `.sync-ok` is under 30 minutes old before any dispatch.
- **State and checkout sync:** the active coordinator pushes state every 10 minutes (`sync.sh push`), while backup hosts run `script/fleet-watch.py` (`coordinator_watch`) to alert if the coordinator goes unreachable or stale. `script/fleet-pull.sh` fast-forwards clean `main` checkouts across fleet hosts (for hosts in `agent_hosts`, resets configured repositories to `origin/main` and cleans untracked files while keeping ignored files and fast-forwarding `~/agent-state` only) and runs `script/secrets-sync.sh`. Before launching any worker, `script/worker-startup.sh` aligns `~/dotfiles`, `~/.orca/presets.json`, repo `main`, Node (`.tool-versions` via `asdf`) and Bun (`package.json`) on the target host.
- **Manual failover only:** failover is never automatic. On the user's instruction, `script/take-over-coordinator.sh --yes` fences the old host via `coordinator.conf`, restores state on the backup host, and starts the sync LaunchAgent there.

### Host placement and routing order

The coordinator picks the target host for each task using `~/.claude/state/fleet-load.sh`:

1. **Primary code host (also hosts the coordinator):** first choice for code, test and review while 1-minute load < 12.
2. **First overflow host:** next choice while 1-minute load < 8.
3. **Second overflow host:** next choice while 1-minute load < 12.
4. **Browser and secrets host:** always used for browser work, secrets and main-checkout operations.
5. **Release-manager host:** runs only on a host named in the project's `docs/agents/deploy-facts.md`. An iOS TestFlight or App Store release starts only on a host in the `ios_release_hosts` fleet key (#2851, [Fleet host setup](fleet-host-setup.md)).
6. **Database and heavy host:** hosts the dev database and runs the `head-checks.sh` steps that need Postgres, via `script/remote-heavy.sh`; never runs interactive agent workers or Playwright.

### Worker admission and load balancing

- **Admission formula (user 2026-11-04):** admit a new worker on a host when `(1-minute load / CPU cores) < 0.7` and `free memory >= 4 GB`, within that host's worker cap (`host_caps`); placement also skips a host on memory percent and swap limits (see `script/worker-placement.py`).
- **Load band target:** host caps are a ceiling, never a target. Fill an idle host up to its cap before any host with queued work waits, and aim to keep each active host between `0.4` and `0.7` load per core.
- **Counting active slots:** count PR owners, verifiers, child dispatches and finished committers still holding a pending-push slot.
- **Per-host heavy job admission (`script/heavy-gate.sh`):** Playwright and builds use weight 2 slots; full `tsc` uses measure mode. `script/fleet-watch.py` alerts when a host's 24-hour median slot wait exceeds 2 minutes.

Operational details: [Coordinator operations](coordinator-operations.md), [Fleet watch](fleet-watch.md), and [Fleet host setup guide](fleet-host-setup.md).

## 8. Providers in Orca ADE

Every provider is driven through Orca orchestration (`orca orchestration worker-start --agent <provider> --model <id> [--effort <level>]`) and reports with `worker_done` to the coordinator. Model names, presets and fallback chains live in `.claude/model-routing.md` and `~/.orca/presets.json`. General fallback order (owner 2026-11-20): **Claude, Antigravity, Grok**, nothing after, starting from each role's default provider. When all three are blocked, `usage-gate.py pick` reports a queue result and the batch waits for the earliest reset:

- **The coordinator:** defaults to Antigravity `gemini-4-neon-high` (`--agent antigravity --model gemini-4-neon-high`), fallback Claude Fable medium (`--agent claude --model fable --effort medium`), then Opus medium when Fable has no quota or is refused, never Grok (owner 2026-12-12, #2499).
- **`fullstack-dev`:** broad work runs on Claude Opus medium (`--agent claude --model opus --effort medium`) first, then Antigravity `gemini-4-neon-medium` (with file-list and i18n-key audit before merge), then Grok (`--agent grok --model grok-4.7`). Sensitive work (`--sensitive`) runs on Claude Opus high, then Antigravity `gemini-4-neon-high`, never Grok (owner 2026-12-13, #2509). `usage-gate.py pick` enforces this order. When Neon stalls on a build or CLI deploy error, hand the same worktree to a Claude worker (`fullstack-dev-debug`).
- **`qa-sdet` (independent family review):** never uses the author's model family; one verifier table in `usage-gate.py` decides (owner 2026-11-21, #1305; owner 2026-12-26, #3055). A Claude author is reviewed by Antigravity `gemini-4-neon-high`, never Grok (a different Claude model, tagged `same-family-different-model`, when blocked). An Antigravity author is reviewed by Claude (with Antigravity's Claude pool strictly as last resort when direct Claude is unavailable), never Grok; when all are blocked and the author's Gemini model is named, it falls back to the other Gemini model (`gemini-4-neon-high` or `gemini-helium-high`, tagged `same-family-different-model`, #3378). A Grok author is reviewed by Claude, then Antigravity Gemini.
- **`sales-marketing`:** runs on Claude Opus high (never Sonnet or Light; owner 2026-12-19, #2672; fallback Antigravity `gemini-4-neon-high`) for positioning, self-serve acquisition, public pricing and marketing copy, store listings, campaigns, inbound leads, and SQL analysis; delegates market research, competitor pricing and merchant lookups to Antigravity `gemini-4-neon-high` (or the next provider passing the usage gate) with mandatory source URLs.
- **`ux-uat` (`role:ux`):** on-demand team role (never a bot) in the exact same Strong tier as `sales-marketing`: Claude Opus high, then Antigravity `gemini-4-neon-high`, never Grok (#2793). Owns interactive HTML mockups and `UI-MOCKUP: PASS`, design system review and demo store data polishing.
- **`muggle`:** started by hand with no label, on the coordinator host or on another host with `--on <host>`. The Walk runs on Antigravity `gemini-4-neon-high`, then Claude Opus medium, then queues. The Audit runs Muggle #1 on Neon high, then Muggle #2 on Opus medium, which reuses #1's raw screenshots but never sees its report. Never Sonnet, a light model or Grok (owner 2026-12-28, #3147). Only Claude runs the blind hook (#1940), so an Antigravity muggle is held by its brief and its empty folder.
- **`support-csm`:** starts on Antigravity `gemini-4-neon-high`, then Claude `sonnet` medium, then queue, never Grok (owner 2026-12-29, #3240).
- **Other specialists (`architect-pm`, `secops-finops`, `release-manager`):** default to Claude for their tier (Strong Fable high, then Opus high, or Workhorse Sonnet medium), falling back per `.claude/model-routing.md`.

| Provider | Role loading | Notes |
| :--- | :--- | :--- |
| **Claude** | Role files in `~/.claude/agents/*.md`, rendered by `agent-team.sh machine` | `model:` and `effort:` in role frontmatter apply only under `claude --agent <role>`. Hooks in `.claude/settings.json` run automatically. |
| **Antigravity** | Spec says read `~/.claude/agents/<role>.md` first, plus `AGENTS.md` and `.agents/skills/` | Effort is in the model id (`gemini-4-neon-high`, `gemini-4-neon-medium`, `gemini-3.8-flash`). Local host only until remote attach is supported. |
| **Grok** | Spec says read `~/.claude/agents/<role>.md` first | One model, `grok-4.7`. `elon`, `architect-pm` and `secops-finops` never take Grok. `script/worker-startup.sh --agent grok --on <environment>` starts only on a host listed under `grok_hosts` in the fleet config, and pre-trusts a new local worktree so Grok does not stop at its folder trust question. |

Sources of truth: `AGENTS.md` for conventions; `templates/agent-team/.claude/agents/` for role boundaries on every provider (a role change merges on a passing non-author Verdict and is listed to the owner weekly; the owner approves only a change that loosens a safety limit, `team.md`, Role changes). Skills come in three tiers: Tier 1 general skills from `~/dotfiles/.agents/skills/`, Tier 2 team skills from `~/dotfiles/templates/agent-team/.agents/skills/` linked on each machine by `script/setup-agent-skills.sh`, and Tier 3 project-specific skills. Details: [Skills inventory](skills-inventory.md).

## 9. Tools

Every repeatable team step is backed by a script under `script/`, `.agents/skills/orca-team/`, or `bin/`:

- **Setup, adoption and skill sync:** `agent-team.sh`, `sync-mattpocock-skills.sh`, `check-skill-collisions.sh`, `bootstrap-asdf-tools.sh`, `bun-pin-check.sh`, `switch-login-shell-zsh.sh`, `agent-settings-check.py`, `backup-claude-desktop.sh`, `contribute-to-agents.sh`.
- **Coordinator, fleet and state sync:** `elon-startup.sh`, `new-coordinator.sh`, `take-over-coordinator.sh`, `check-fleet-host.sh`, `orca-reply.sh`, `fleet-pull.sh`, `fleet-watch.py`, `fleet-workers.py`, `count-agents.sh`, `secrets-pack.sh`, `secrets-unpack.sh`, `secrets-sync.sh`.
- **Worker launch, usage gate and heavy gate:** `worker-startup.sh`, `start-remote-worker.sh`, `worktree-setup.sh`, `usage-gate.py`, `usage-gate-hook.py`, `heavy-gate.sh`, `heavy-gate.py`, `hw-probe.sh`, `remote-heavy.sh`, `run-scoped-tests.py`, and the `orca-team` helpers (`worker-start-check.sh`, `worker-watch.sh`, `worker-pane-close.sh`, and `worker-pane-retry.sh`, its sourced close and verify loop).
- **Checks, review and merge:** `coordinator-publication.sh`, `head-checks.sh`, `head-checks-tsc.sh`, `live-check-server.sh`, `pr-review.sh`, `post-verdict.sh`, `ship.sh`.
- **Cleanup, audits and weekly maintenance:** `wrap-up.sh`, `worktree-idle.py`, `team-audit.sh`, `script/team-audit-metrics.ts`, `weekly-update.sh`, `prepend-recent-change.ts`, `shellcheck-dotfiles.sh`.

Full per-tool reference table: [Agent team reference](team-reference.md).

## 10. Shared and per project

The generic source is `~/dotfiles/templates/agent-team/`. Each project owns its facts (`docs/agents/team-facts.md`, `docs/agents/deploy-facts.md` and the tracker, label and domain files) and holds generated copies of `docs/agents/team.md`, `elon-dispatch.md`, `release-manager-work.md` and `.claude/model-routing.md`. Role files and team skills are not copied into a project; role files are rendered into `~/.claude/agents/` on each machine. For skills, edit `templates/agent-team/.agents/skills/`, and machines read them through links from `script/setup-agent-skills.sh`. `agent-team.sh sync <project>` removes any older copy, and `agent-team.sh check` reports one as drift. `script/weekly-update.sh` keeps upstream Matt Pocock skills, pstack skills, Bun and Node LTS pins current across three tested PRs that merge on green checks and a Verdict.

### Template pin

A merged template change must never turn open project PRs red. `agent-team.sh sync` writes `.claude/agent-team-pin`, the dotfiles commit it rendered from. `head-checks.sh` runs `agent-team.sh check --pinned`, which extracts dotfiles at that commit and checks the project against it, so a PR's result depends only on the PR. A project without a pin gets the plain check against current dotfiles. A pin that is not in the dotfiles history counts as drift.

Moving a project to a newer template is its own PR. When `ship.sh` merges a dotfiles PR that touched `templates/agent-team/` or `script/agent-team.sh`, it starts `script/template-sync-pr.sh` in the background (log in `~/.claude/state/template-sync-after-ship.log`; a failure never undoes the merge). For each project in the fleet-pull config whose repo is in `verdict_from_repos`, that script syncs a worktree off `origin/main` and, on a diff, opens or reuses a PR from branch `team-sync/<last template commit sha>`, one run per project at a time (a lock under `~/.claude/state/template-sync.lock.d`, a second run prints `busy`). On green checks it lands the PR with `ship.sh --verdict-from <owner>/dotfiles#N`. `ship.sh` checks the copies against the render at the PR head's pin, and refuses a pin that is not an ancestor of dotfiles `origin/main` or that moves backwards. That one run can fail or be missed (a merge outside `ship.sh`), so each `fleet-watch` pass also runs `agent-team.sh check --project-only` on a throwaway worktree of each pinned `repo_roots` checkout's `origin/main` and, on drift, starts `template-sync-pr.sh --project <checkout>` for it (log `~/.claude/state/template-sync-reconcile.log`). A project is retried after a new template commit on dotfiles `origin/main` or after 6 hours. `fleet-watch` reports a pin that lags a template change for more than 24 hours, and a bump PR left red (`~/.claude/state/template-sync.json`).
