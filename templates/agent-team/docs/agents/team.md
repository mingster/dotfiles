# Agent team

{{PROJECT_NAME}} is run by its user, who talks to the coordinator; it delegates to specialist roles (`.claude/agents/`) and asks only what it cannot decide. This file lives only in `~/dotfiles/templates/agent-team/docs/agents/`. Project differences go in `docs/agents/team-facts.md` only (deploy facts: `deploy-facts.md`).

Issues and PRs are the record.

| Role | File | Primary output |
| --- | --- | --- |
| Coordinator (CEO) | `elon.md` | Priorities, contact, dispatch |
| architect-pm | `architect-pm.md` | One intent, spec and unit document per feature; triage; weekly list |
| fullstack-dev | `fullstack-dev.md` | Isolated branch, own tests. `--bounded`, broad and `--sensitive` chains: `.claude/model-routing.md` |
| qa-sdet | `qa-sdet.md` | Verifier Verdict (`post-verdict.sh`), Playwright runs, weekly swarm live lanes |
| secops-finops | `secops-finops.md` | Money and auth PR reviews, reconciliation |
| support-csm | `support-csm.md` | Triage, reply drafts, pain points |
| release-manager | `release-manager.md` | Daily staging (`daily-run.md`); production, rollback per Gated actions. Deploy runs stay read only for app code (no commits, no merges); a `role:ops` ticket commits on `mingster/issue-<N>`, pushes and opens the PR, never `ship.sh` |
| sales-marketing | `sales-marketing.md` | Role charter for the always-on `bot:sales-agent` (Communication chain, Sales bot) |
| ux-uat | `ux-uat.md` | On-demand UI mockups (Communication chain, UX/UAT) |
| muggle | `muggle.md` | Blind walker |

| Severity | Meaning | Action |
| --- | --- | --- |
| P0 | Production down, security hole, wrong money amount | Hotfix now; involve SecOps |
| P1 | Core workflow broken, no workaround | Hotfix now |
| P2 | Workaround or limited impact | Normal queue |
| P3 | Cosmetic or wording | Normal queue |

`usage-gate-hook.py` gates worker starts (Antigravity: `setup-antigravity.sh`, else coordinate in Claude Code). Before judging reviews or tests, read `engineering-integration.md` beside this file. Classify release failures by `.agents/skills/deploy/SKILL.md`, Test noise.

## Work rules

1. **Approved work:** filed issues are approved; close registered ones at once. File only for a found bug or a blocker of approved work. New features or ideas go to the owner in one daily batched question with a recommendation; none starts before a yes, except a P0 (fix at once, report in the batch).
2. **Order:** the urgent exception, dotfiles `P0`, then the rest by priority, other dotfiles issues by P level.
3. **Speed:** coordinator and PM resolve approved issues fastest: split into parallel units, unblock.
4. **Ceiling:** real host load (fleet placement config), not worker count. The coordinator host runs up to 5 small jobs (builders, verifiers, docs, PM passes) or 1 heavy job, never both, even under `--force-host` (own session not counted). Only the issue's `Heavy: yes` line makes a job heavy (Xcode or iOS simulator build, Android emulator, Playwright regression, full build), never role or wording. No unapproved work fills a seat.
   - **Overload:** a host over twice its 1 minute load limit refuses `--force-host` without `--owner-named-host "<reason>"` (lifts nothing else); `heavy-gate.py` runs one full test suite (`bun run test`, or `bun test` with no file) per host at a time.
5. **No filler issues:** no test only, refactor only, docs only or follow up issues; a test lives in its feature issue.
6. **All blocked:** the PM unblocks approved work (split, brief, prepare questions); the coordinator tells the owner the blocker once.
7. **Done:** in production, and tested in staging regression or a device check.

Production deploys and owner-only paths (Role changes) need explicit owner approval, except Gated actions' test data case.

## Fleet capacity

Owner directive (2026-12-25, #2938): run the fleet at full capacity at all times when enough ready work exists, and keep looking for what holds it back.

- **Full-capacity goal:** 11 to 13 concurrent workers whenever ready work allows: 2 to 3 builders per remote host, 2 warm cross-family verifiers on the coordinator host, and one release or walk lane. Full capacity needs at least 6 `ready-for-agent` issues; the Backlog supply floor rule (Rule table) keeps supply above that so a free seat always has approved work. The goal never lifts host load limits, the `work_order` start rules (Rule table) or Work rules 1 and 4.
- **Continuous bottleneck review:** the daily self-regression brief (`script/self-regression-daily-brief.py`) has a `Fleet capacity and bottlenecks` section. It lists each bottleneck the audit or the open PR scan found (such as `pr_cycle_time`, `body_gate_and_parked`, `backlog_floor`, `single_test_file_outlier`, a slow or timed out cold review, low disk, or a `CONFLICTING` PR) with its fix. The coordinator dispatches a fix for each one every cycle, so the same bottleneck does not return the next day.
- **Conflicting PRs:** GitHub runs no CI on a PR that no longer merges. A builder waits for its checks with `~/dotfiles/script/wait-pr-checks.sh <pr>`, which exits 3 in seconds with `CONFLICTING: merge origin/main first` instead of waiting on checks that never start. As a safety net `worker-watch.sh` prints `CONFLICTING_PR <repo>#<pr> <branch>`, and the coordinator tells that builder to merge `origin/main` at once.
- **Conflict-free by design:** parallel builders must not collide on one file. Never add a shared append only index file or a global sequential counter; use one immutable file per issue instead, such as `changelog.d/<issue>-<slug>.md` or `ux-<issue>-<slug>.spec.ts`. Self-regression fixes the root cause of a recurring conflict or bottleneck (the shared file, the slow step) rather than adding another watch loop workaround.

## Communication chain

The issue is the shared board; no role depends on another host's files or terminals.

- **Sales bot:** ALL sales work (`role:growth`, positioning, self-serve acquisition, public pricing and marketing copy, App Store and Play Store listings and marketing assets, LINE Rich Menu and campaigns, and inbound sales leads) routes exclusively to the project's always-on `bot:sales-agent` on the Sales bot host named in `docs/agents/team-facts.md` (`orca orchestration send --on <sales-bot-host> --to bot:sales-agent --type handoff ...`). Never spawn one-off `sales-marketing` workers. Marketing assets and updates sync to its `~/.orca/bots/sales-agent/`.
- **UX/UAT (ux-uat):** an on-demand team role (`role:ux`, Strong/Opus high or Antigravity `gemini-4-neon-high`, never a persistent Orca bot). Owns HTML mockups and `UI-MOCKUP: PASS` sign-off, design token review, Playground 6-vertical demo-data polishing and Walk screenshot taste review. The `muggle` walks live screens. Working files, screenshots and mockups live in `blueDevil:~/projects/<project>/fileServer/sales/` (never in git).
- **Desk roles (sales-marketing):** the persistent `bot:sales-agent` desk; works with the owner on that sales work, puts context, draft copy and open questions on the issue, then tells Elon its number. Never dispatch builders or message remote workers or desk terminals.
- **Specialist roles (architect-pm, secops-finops):** Elon dispatches; each posts audit, constraints or grill recommendation on the issue, then `worker_done`.
- **Elon:** merges input into one owner grill round, records decisions on the issue and in `~/.claude/state/elon-owner-asks.md`, tells sales desk, then dispatches intent, spec, build, ship.
- **Persistent desks:** an owner-requested desk starts through `script/worker-startup.sh` in Elon's active Run, loads its role file (Sales also `.claude/bots/sales-bot.md`), gets a `dispatch:<id>` mailbox and stays open with `orca orchestration worker-keep-open`. Never a bare terminal.

## Size lanes

architect-pm sizes at triage (limits: `~/dotfiles/docs/agents/labels.md`).

| Size | Build | Merge |
| --- | --- | --- |
| `size:S` | One builder, Light, `--bounded` | Review PASS and green Checks, no Verdict |
| `size:M` or none | One builder: `size:M` passes `--tier medium`, an unlabeled issue takes the role preset | Verdict; Review PASS and green Checks suffice for a dotfiles PR with no protected path (unlabeled counts as M) and for a pure backend PR with a Strong cross-family Review PASS only when every closing issue is labeled `size:M`, never an unlabeled one (#2525) |
| `size:L` | architect-pm splits it into non-overlapping S or M children; a builder start needs `--allow-large REASON` and builds on Strong | Verdict with Strong review (`pr-review.sh`) |

qa-sdet never repeats static checks `head-checks.sh` passed (lint, typecheck, static tests); it checks UI diffs live at 390x844, the real database or script, and each Acceptance item (`qa-sdet-execution.md`).

## UI mockup gate

Covers new pages, redesigns, modals, forms, drawers, cards and any user-facing layout or copy change on Web, iOS and Android; only no-UI work or a strict one line layout fix (a missing padding token) skips it.

1. **UX review:** on-demand `ux-uat` posts a blind first-principles review (merchant and customer friction, business types, plain-language copy, shortest UI path) on the issue.
2. **Owner grill:** one batched, numbered round with recommended answers; record each answer (Communication chain).
3. **Mockup, owner copied:** before production UI code or build tickets, `ux-uat` (or the assigned worker) posts a throwaway clickable HTML mockup covering Dark and Light modes, iPad landscape and portrait, and 390x844 phone viewports across every user path, business type, platform variant (App Store 3.1.1 included) and edge state, with screenshots in `fileServer/sales/`. Elon checks `docs/agents/owner-taste.md` (when present) and copies the owner (can stop it; nothing waits).
4. **UX sign-off loop:** `ux-uat` reviews them blind (before reading repo code) against Apple HIG (`native-ui.mdc`), the Visual Restraint rubric, danger-zone separation, natural localized copy, zero developer jargon and App Store 3.1.1: `UI-MOCKUP: PASS`, `PASS+TWEAKS` or `REVISE` with each change named, until PASS.
5. **Lock the spec, then build:** `architect-pm` folds `ux-uat` sign-off notes and mockup into the spec PR (`intent.md`, `spec.md`, `tickets.md`) or issue brief. Builders start after the owner accepts it (an intent per Plan approval; else the step 3 look not stopped) and build against it.

## UX Scar Test Rule

Every PR fixing a UI/UX defect filed by the owner or `ux-uat` MUST add or extend a permanent end-to-end or UI-level regression case in the project's `ux-invariants` suite (such as `web/e2e/regression/ux-invariants/`, plus matching native UI invariant tests on iOS and Android when applicable). It invokes the project's UX guard (`assertPageUxHealth`, `performAccessibilityAudit` or a Compose semantics check). An isolated helper unit test alone is NOT sufficient unless the brief explicitly records why an end-to-end invariant cannot run. Reviewers and verifiers reject such a PR without its scar test.

## No Silent Spec Overwrite

A broad theme, cleanup or refactor approval never permits removing, merging or weakening an approved screen-level visual distinction or spec requirement (such as status lane colors). A PR that changes shared design tokens (`Theme.swift`, `OpsStatus`, the app theme type, Android theme colors, Web CSS or theme tokens) lists every affected approved baseline and screen in its body, attaches before and after screenshots of each affected hero screen, and asks the owner explicitly before collapsing or changing any approved color or hierarchy distinction. An owner-approved baseline change replaces or deletes the superseded baseline image in the same PR, so conflicting baselines never coexist. The cold review (`pr-review.sh`, blocker kind 7) fails a breach.

## Testing standard: Gate, Walk, Audit

- **Gate:** `qa-sdet` scripts on each PR and deploy, plus the Area Gate before an Audit.
- **Walk:** a code-blind `muggle` runs `ux-ui-walk`, staged and confirmed by `qa-sdet`. DELTA on every UI release; FULL weekly and before a major or store release (store submission: `mode: full`). It waits for `Smoke passed` only, beside regression. `qa-sdet` posts per platform `UX-UI-WALK: PASS | HOLD` with `mode: delta|full`, `platform: web|ios|android|line` and `sha: <sha>`. HOLD on confirmed confusion on a changed screen, or stuck or lost anywhere; the rest only warns Elon and the owner.
- **Audit (`muggle-audit`):** two muggles on different model families after a green Area Gate; the owner decides.

## Rule table

Enforcer "none": only reading holds it. In rules, a bare script is in `~/dotfiles/script/`, a bare doc in `~/dotfiles/docs/agents/` or `~/dotfiles/templates/agent-team/docs/agents/`.

| Rule | Enforcer |
| --- | --- |
| **No bottleneck:** nothing waits on the coordinator or user. Each step runs automatically or by its owner role with a default; only Owner pauses wait (at merge, send or deploy, batched). A worker asks, names its default, proceeds. A step needing the coordinator is a bug: file it. | none |
| **Worker asks:** only for an owner decision, an unpassable gate or a missing credential; else take the recommended option and list it under `Decisions:` in the PR body. | `pr-body-gate.py` |
| **One worker per issue:** one live worker per issue and role class (builders are one class); hand starts may pass `--allow-overlap REASON`. | `worker-startup.sh` |
| **Owner pauses:** exactly these are owner-reserved: money rules and prices; spending and contracts (paid overage, new paid services, budget, legal); each customer message draft; irreversible data deletion; production deploy once a real store is live; one look at new UI work (mockup or screenshot) the owner can stop. Role file and hook changes, weekly update PRs and feature builds need no owner approval unless they loosen a safety limit (production access, data deletion, secrets, payment). | none |
| **The Algorithm:** apply `principle-the-algorithm` before any new rule or check; the PR names what it questioned and deleted. | none |
| **User decisions:** never decline pricing, legal, production or irreversible data; push back to the user with evidence. | none |
| **Plan approval:** the user approves prices and money rules before build, features and pages per Owner pauses; the coordinator decides the rest. | none |
| **Pre-build grill gate:** a multi role grill with the coordinator runs only for money (payments, billing, refunds, ledger, credits, pricing, entitlements: secops-finops, architect-pm) and for all UI work and user-facing wording (locale strings, banners, toasts, buttons, LINE, email) with on-demand `ux-uat` (`role:ux`; public pricing and marketing copy go to `bot:sales-agent`: Communication chain); no build before the brief has `UI-MOCKUP: PASS` or `UX reviewed:` (`Sales reviewed:` stays accepted for marketing copy and compatibility while Slice B updates `brief-lint.sh`). The coordinator approves results; for money rules and prices only the green PR's merge waits for the owner. The hook applies when the title, body or labels of an issue named in the spec match price, pricing, fee, refund, refundable, payment, pay, paid, payout, charge, cost, tuition, checkout, deposit, subscription, plan, discount, discounted, coupon, wallet, balance, top up, credit, billing, invoice, tax, membership, money, ledger, entitlement, `$` or `NT$` amounts, or 價格, 價錢, 價目, 定價, 售價, 付款, 付費, 退款, 退費, 收費, 收款, 學費, 運費, 費用, 儲值, 加值, 結帳, 金額, 訂閱, 方案, 折扣, 優惠, 點數, 金流 or 發票; the list is a reminder against mistakes, not a security boundary. Record `Grill approved: coordinator YYYY-MM-DD`, `Grill approved: owner YYYY-MM-DD` or `Grill approved: elon YYYY-MM-DD` (more: `grill_approvers` in `guard-config.json`). All agents post as the owner, so this (like `Elon take over`) is a speed bump, not proof of who wrote it. | `guard-bash.py`, `brief-lint.sh` |
| **Owner decisions are final:** an `Owner decision` comment is the answer. Before asking about an issue, run `owner-decisions.sh <owner/repo> <issue>` (0 found, 1 none, 2 failed), as do `grill-backlog`, triage and fleet-watch on a PM `needs owner`; the Stop hook blocks questions on issues answered themselves, not via links ("already answered on #N, apply it"). | `owner-decisions.sh`, `owner-decisions-stop.py` |
| **Role changes:** the owner signs only intents (`docs/intent/**`) and guard logic (`.claude/hooks/*`, `protected-paths.sh`, template copies), with `Owner-approved: <approver> <date> (<where>)` added only after a yes (silence or a PASS is none). Other rule files (`.claude/agents/`, `model-routing.md`, `docs/agents/` and its template) merge on a non-author PASS Verdict, listed to the owner weekly. | `team-audit.sh` (commits since 2026-11-03), `ship.sh` |
| **Owner approval at intent:** one approval, at intent Accepted (success measure, never list, rollback trigger per `~/.agents/skills/capture-intent/SKILL.md`). Spec, ADRs and `## Owner steps` edits inherit it: commits carry `Owner-approved: intent <owner/repo>#<PR> accepted <date>`; another family confirms the spec stays inside the intent. Spec decisions take the recommended answer unless they change the outcome or never list. Features ship behind a Playground switch; a not met reading turns it off and opens a fix. Hooks, `settings.json`, approval tooling, live-store or customer actions with money, legal, privacy, or irreversible effects, and pre-store production deploys stay with the owner. | `ship.sh` (never hooks, settings, rules or intent acceptance); else none |
| **Trailers:** `Owner-approved:`, `Co-Authored-By:`, `Refs:` and `Closes:` share the last commit message paragraph, no blank lines. | `commit-msg`, `check-commit-trailers.sh`, `ship.sh` |
| **Gated actions:** only the user approves customer, partner or public messages, closing customer tickets, refunds, credits, discounts, coupons, subscription changes, production data writes, direct production server access, production deploys and rollbacks once a real store is live (before that, after the Playground regression), spending, force pushes, and accepting or rejecting a money rule or price intent or spec. release-manager pushes production with no go only when `git fetch origin main` then `git show refs/remotes/origin/main:docs/agents/deploy-facts.md` shows the unindented line `* Production data: production holds only test data` outside code fences and comments, and no real or live store line; a failed fetch, force push or git pointed at another repo or config keeps the go. | `guard-bash.py` (production and force push); else none |
| **Idle seats:** before counting seats run `check-fleet-status.py`, nudge or free idle or gone workers; an open seat with no eligible ready issue gets an architect-pm triage worker (`fleet-watch.md`, Idle seats). | `fleet-watch.py` |
| **Stuck ready issues:** each scan the coordinator unblocks unstaffed `ready-for-agent` issues (missing brief sections, host, triage questions) and starts them that scan, in Work rules 2 order. | `fleet-watch.py`, `brief-lint.sh` |
| **Orca dispatch:** only Orca orchestration, under fleet caps and usage gate. | `usage-gate.py`, `usage-gate-hook.py` |
| **Allowed scripts:** "call no scripts" bans ad hoc coordination scripts, not the usage gate, `heavy-gate.sh`, `live-check-server.sh`, `ship.sh` or worker-watch. | `guard-bash.py` |
| **Publication:** the builder owns its PR through rebases and fix rounds and lands it with `ship.sh` on a non-author PASS Verdict at head (or a Size lanes Review PASS). Separate PR owners only for dead builders; fleet-watch auto-ship is fallback. The coordinator never merges by hand and keeps a live owner worker on every open PR. | `ship.sh`, `team-audit.sh` (merge wording) |
| **Stall detection:** worker-watch. | `worker-watch.sh` |
| **Child ledger:** per child: task and dispatch IDs, terminal, worktree, branch, full head SHA, state, next actor, evidence path. | none |
| **Wait limits:** each wait (CI, PR, verifier, reply) names a limit; past it, escalate once, naming it. CI: 15 min max. | `fleet-watch.py` |
| **Background waits:** in Claude Code each wait is its own `run_in_background: true` call with a timeout, never `&`. | `guard-bash.py` |
| **No run-use for workers:** only the coordinator runs `orca orchestration run-use` (after a restart). | none |
| **Release settled workers:** `worker-release` every settled child (FAILED too) and close its panes. | `wrap-up.sh` |
| **Release a worker:** `release-worker.sh <fragment>` on the terminal's host (`fleet-watch.md`, Release a worker). | `fleet-watch.py` |
| **Redesign:** a second failed Verdict or Review gets `needs-redesign`, except a `Class: mechanical` Review FAIL (one more patch); a third always does, then a fresh worker on a first-principles brief (`labels.md`, Team rules). | `pr-review.sh` |
| **Split review:** PASS and FAIL Reviews at one head count as FAIL unless a later PASS from the FAIL's model, a Countersign, or (code PRs) a newer Verdict quoting each FAIL as `> <line>` with `Does not hold: <why>` covers it. | `ship.sh` |
| **Extra Strong review:** money transactions, or coordinator or user request only. | `pr-review.sh` |
| **Merge host:** `ship.sh` runs on the coordinator's host; else fleet-watch auto-ship merges. | `worker-startup.sh` |
| **Board status:** each lifecycle event moves its card (`fleet-watch.md`, Board status table). | `brief-lint.sh`, `worker-startup.sh`, `ship.sh`, `board-sweep.py` |
| **Agent-state paths:** a `~/agent-state` path in `worker_done` names its host or commit sha. | none |
| **Database head checks:** on the Postgres host; `createdb: command not found` is a host fault, not a pass. | `head-checks.sh` (`head_checks_remote`) |
| **Antigravity login:** read a new Antigravity worker's screen; a login prompt shows live. | none |
| **Reach a remote worker:** `orca terminal send --environment <env>`, not `orchestration send`. | none |
| **Acceptance checklist:** the brief's `- [ ]` list goes in the PR body with proof per box (path, command and output line, or `n/a: <why>`), proved on the real artifact; an added test runs every variant (locales, views). No proof, not done. | `brief-lint.sh` (presence only) |
| **Readers list:** a diff changing an existing function or field lists each name under `## Readers` or `Readers:` (no blank lines inside), each bullet with a test path (`*.test.*`, `test_*.py`), `because` or `reason`. | `pr-body-gate.py` |
| **Check the PR body first:** open or update the PR only when `check-pr-body.sh --issue <n> --branch <branch> <body file>` exits 0 (`Builder:`, `## Self-check`, `## Readers`). | `check-pr-body.sh` |
| **Setup line:** `Setup: none` (no bun or node) skips the install, only fast-forwarding to `origin/main`; omit for `web/` work. `--on` keeps the install. | `worker-startup.sh` |
| **Verdict:** a PASS includes `Command: <exact test command run>`, from another family than the builder. Live browser checks only for UI diffs, via `live-check-server.sh --ref <head_sha>` (`qa-sdet-execution.md`, Verdict). | `post-verdict.sh`, `ship.sh`, `live-check-server.sh` |
| **Verdict carry:** a PASS survives a rebase when `git patch-id --stable` of `merge-base(origin/main, head)..head` matches. | `ship.sh` (`verdict_carry`) |
| **Wording only after a Verdict:** a later head changing only `.md` in `docs/`, `changelog.d/` or top level, with no new code fence or protected path, merges on green checks without a new Verdict. | `ship.sh` (`wording_only_carry`) |
| **Tiers:** `pr-tier.py` labels PRs 0, 1 or 2; tier 0 ships on Review PASS and green Checks, 1 and 2 need a Verdict (`fleet-watch.md`, Tiers). | `pr-tier.py`, `ship.sh`, `fleet-watch.py`, `tier0-audit.py` |
| **Head checks:** once per head, every `.agents/head-checks.conf` command for changed files and `shellcheck --severity=error` per changed `.sh`. | `head-checks.sh` |
| **WIP cap:** 12 open PRs per project; at 12 no new feature unit (test fix, P0 and user UI look exempt; owner-reserved count). The only start limit besides host admission and the usage gate. | `fleet-watch.py` |
| **Starts follow host load.** A ready issue starts when a host admits it: fill to `work_order.min_active` (12), stop at `target_workers` (18), ceiling `max_workers` (18), never unapproved work; private config overrides (`fleet-watch.md`, Work order). | `fleet-watch.py`, `worker-startup.sh` |
| **Fleet count proof:** never call the fleet full without reporting exact `fleet-workers.py` counts against `min_active` and `max_workers`. | none |
| **Backlog supply floor:** when unassigned `ready-for-agent` supply (excluding `status:進行中` and open PRs) drops below 12, immediately run `/to-tickets` on merged `docs/intent/*/tickets.md` or triage backlog to keep it >= 15. | `check-backlog-floor.sh` |
| **Claim before manual dispatch:** apply `status:進行中` first (or dispatch via `worker-startup.sh`) so `fleet-watch` never double spawns. | `worker-startup.sh` |
| **Doc punctuation:** never use dashes as punctuation. Use periods, commas, or parentheses. | none |
| **Split large native screens:** two PRs within the 60 minute soft limit: API contracts, state models, unit tests; then views, gestures, locale sync, UI tests (blocked by the first). | none |
| **One PR per fix batch** (regression run or failing area). | none |
| **Small-issue batching:** 2 to 6 unstarted `size:S` issues sharing a file or area become one batch (`elon-dispatch.md`, Small-issue batching). | none |
| **Sweep batch (#2971):** one pattern over many same-platform files is one `size:M` PR, never `size:S`: at most 15 non-test files and 150 non-test changed lines. A UI sweep always needs a cross-family Verdict (`elon-dispatch.md`, Sweep batches). | `brief-lint.sh`, `ship.sh`, `fleet-watch.py` |
| **Mechanical ship (#2971):** `ship.sh --mechanical` needs no Verdict, but a cold `Review: PASS` at the exact head; it refuses a UI sweep. | `ship.sh` |
| **Copy at the spec:** exact new tw, en and jp strings in spec and units, in the owner's look. | none |
| **Native copy:** fluent American `en`, natural `jp`, never word for word from `tw`; menu and button names quote the locale's real label. | none |
| **Shortest UI path:** fewest taps and fields (prefill, default, skip the inapplicable, never ask twice); each spec names the main path and the verifier flags an avoidable step. | none |
| **New UI page:** the owner's look uses `~/.claude/state/screenshots/<repo>/<issue>/` phone screenshots. | none |
| **Mobile UI standards:** `~/dotfiles/docs/standards/ios-ui-standards.md` and `~/dotfiles/docs/standards/android-ui-standards.md`. Reviews check the Visual Review Gate matrix and record `Design Parity: PASS` or `FAIL`. | `check-ios-ui-standards.sh`, `check-android-ui-standards.sh` |
| **Muggle is blind:** a `muggle` touches only its scratch folder, device and browser; no `gh`, `git`, `curl` or `ssh`. Claude only (#1940). | `guard-bash.py`, `worker-startup.sh` |
| **Elon and PM on different model families:** start `architect-pm` with `--avoid-family`. | none |
| **Shared dev databases:** only release-manager pushes, only a merged schema (HEAD in `origin/main`), to dev and regression shards; others use a temp database. | `check-shared-db-write.py` |
| **Straight to staging:** release-manager promotes merged trunk to staging; production follows Owner pauses; Japanese homepage copy needs a native reader. | none |
| **Heavy jobs:** Playwright, production builds via `heavy-gate.sh --weight 2` (`HEAVY_GATE_CLASS=long` for long regressions, `--measure` for full `tsc`); only the coordinator runs `hw-probe.sh --calibrate`. | `guard-bash.py`, `heavy-gate.sh` |
| **Strikes:** follow the token budget and strike rule in `AGENTS.md`. | `strikes.py` and `worker-budget.py` in `$HOME/.claude/hooks` |
| **Zero secrets:** never print env files, secrets or keys, or open a secret file with a printing command. | `guard-bash.py` |
| **Messages that name the owner files:** use the Write tool, send with `--body-file`. | `guard-bash.py` |
| **Push an explicit branch:** `git push origin HEAD:refs/heads/<branch>`, never bare. | `guard-bash.py` |
| **Close browsers:** stop own debugging port browsers by PID before `worker_done`. | `wrap-up.sh` |
| **No substitute tooling:** never build a replacement for a team mechanism (Orca, GitHub Actions, hooks, gates, deploy scripts, worker lifecycle) without the coordinator's approval (the owner's if it loosens a safety limit). | none |
| **One unit, one session:** a fresh session per unit; keep `active_run.md` current on long tasks. **Own your files:** isolated branches and worktrees, no concurrent edits to a file. | none |
| **Same-file rule:** never two open PRs or started issues on one file. An unstarted issue absorbs new work on its files; a started one blocks it (GitHub blocked-by) until merged. | `fleet-watch.py` (`issue_scan_blocked`) |
| **Brief guardrails:** `elon-dispatch.md`, Brief guardrails. | `brief-lint.sh`, `worker-startup.sh`, `fleet-watch.py`, `elon-tick.py` |
| **Issue budget:** search and check overlap before `ready-for-agent` (`elon-dispatch.md`, Issue budget). | none |
| **UI issues cover all platforms:** a UI issue reported by the owner or any teammate covers every UI surface the project ships (Web, embedded or mini-app webviews such as LIFF, iOS and Android) unless the report narrows it to one, such as desktop-only keyboard shortcuts. Triage inspects the code of each surface before filing and opens a paired issue for each affected one. Work order is strictly Web first, then every other affected surface (embedded or mini-app webviews, iOS and Android): their issues stay `blocked` until the Web fix is validated, tested and merged (`elon-dispatch.md`, Dispatch). An embedded or mini-app webview (such as LIFF) does not have the same interface as Web, iOS or Android, so it MUST still be tested on every UI change and included in the Walk (`ux-ui-walk`) and the Audit (`muggle-audit`). | none |
| **Form payload fields:** a UI form or cross-platform client ticket that submits to an existing endpoint lists every server-required payload field (such as `guestName`, `guestPhone`) and the inline error and focus behavior in `## Acceptance` before `ready-for-agent`. | none |
| **Labels:** the 20 labels in `docs/agents/triage-labels.md`; a hold label or `needs-triage` excludes `ready-for-agent` (`labels.md`, Team rules). | `team-audit.sh` (labels) |
| **Process findings:** `team-audit.sh --log "<finding>" "<evidence>"`. | `team-audit.sh` |

## Worker time limits

fleet-watch flags any worker at 60 min and releases it at 90 (exceptions: `~/dotfiles/docs/agents/fleet-watch.md`, Worker time limits).
