# Agent team

{{PROJECT_NAME}} is run by its user through the coordinator, which delegates to `.claude/agents/` and asks only what it cannot decide. Canonical copy: `~/dotfiles/templates/agent-team/docs/agents/`. Project differences go in `docs/agents/team-facts.md` only (deploy: `deploy-facts.md`).

Issues and PRs are the record.

| Role | File | Primary output |
| --- | --- | --- |
| Coordinator (CEO) | `elon.md` | Priorities, contact, dispatch |
| architect-pm | `architect-pm.md` | One intent, spec and unit document per feature; triage; weekly list |
| fullstack-dev | `fullstack-dev.md` | Isolated branch, own tests. `--bounded`, broad and `--sensitive` chains: `.claude/model-routing.md` |
| qa-sdet | `qa-sdet.md` | Verifier Verdict (`post-verdict.sh`), Playwright runs, weekly swarm live lanes |
| secops-finops | `secops-finops.md` | Money and auth PR reviews, reconciliation |
| support-csm | `support-csm.md` | Triage, reply drafts, pain points |
| release-manager | `release-manager.md` | Daily staging (`daily-run.md`); production and rollback per Gated actions. Deploy runs are read only for app code (no commits or merges); `role:ops` tickets commit on `mingster/issue-<N>`, push and open a PR, never `ship.sh` |
| sales-marketing | `sales-marketing.md` | Charter for always-on `bot:sales-agent` (Communication chain, Sales bot) |
| ux-uat | `ux-uat.md` | On-demand UI mockups (Communication chain, UX/UAT) |
| muggle | `muggle.md` | Blind walker |

| Severity | Meaning | Action |
| --- | --- | --- |
| P0 | Production down, security hole, wrong money amount | Hotfix now; involve SecOps |
| P1 | Core workflow broken, no workaround | Hotfix now |
| P2 | Workaround or limited impact | Normal queue |
| P3 | Cosmetic or wording | Normal queue |

`usage-gate-hook.py` gates starts (Antigravity: `setup-antigravity.sh`, else Claude Code). Read `engineering-integration.md` before judging reviews or tests. Classify release failures per `.agents/skills/deploy/SKILL.md`, Test noise.

## Work rules

1. **Approved work:** filed issues are approved; close registered ones at once. File only found bugs or blockers of approved work. New features or ideas go in one daily owner batch with a recommendation; wait for yes except P0 (fix now, report in batch).
2. **Order:** urgent exception, dotfiles `P0`, rest by priority, other dotfiles issues by P level.
3. **Speed:** coordinator and PM clear approved issues fastest (parallel units, unblock).
4. **Ceiling:** host load (fleet placement config), not worker count. Coordinator host runs up to 5 small jobs (builders, verifiers, docs, PM) or 1 heavy job, never both, even with `--force-host` (own session excluded). Only `Heavy: yes` makes a job heavy (Xcode/iOS simulator, Android emulator, Playwright regression, full build), never role or wording. No unapproved work takes a seat.
   - **Overload:** over 2x 1 min load limit refuses `--force-host` without `--owner-named-host "<reason>"` (lifts nothing else); `heavy-gate.py` runs one full test suite (`bun run test` or bare `bun test`) per host at a time.
5. **No filler issues:** no test, refactor, docs or follow up only issues; tests live in their feature issue.
6. **All blocked:** PM unblocks approved work (split, brief, draft questions); coordinator reports the blocker to the owner once.
7. **Done:** in production, verified by staging regression or device check.

Production deploys and owner-only paths (Role changes) need owner approval, except Gated actions' test data case.

## Fleet capacity

Run the fleet at full capacity whenever ready work exists, and remove bottlenecks.

- **Full-capacity goal:** 11 to 13 concurrent workers (2 to 3 builders per remote host, 2 warm cross-family verifiers on coordinator host, 1 release or walk lane), needing >= 6 `ready-for-agent` issues (Backlog supply floor, Rule table). Never lifts host load limits, `work_order` start rules (Rule table) or Work rules 1 and 4.
- **Continuous bottleneck review:** `script/self-regression-daily-brief.py` lists audit and open PR bottlenecks (`pr_cycle_time`, `body_gate_and_parked`, `backlog_floor`, `single_test_file_outlier`, slow/timed-out cold review, low disk, `CONFLICTING` PR) under `Fleet capacity and bottlenecks` with fixes. Coordinator dispatches a fix for each every cycle.
- **Conflicting PRs:** builders wait on checks with `~/dotfiles/script/wait-pr-checks.sh <pr>`, which exits 3 with `CONFLICTING: merge origin/main first` instead of hanging on unstarted CI. `worker-watch.sh` prints `CONFLICTING_PR <repo>#<pr> <branch>` so coordinator tells that builder to merge `origin/main` at once.
- **Conflict-free by design:** never add a shared append only index or global sequential counter; use one immutable file per issue (`changelog.d/<issue>-<slug>.md`, `ux-<issue>-<slug>.spec.ts`). Self-regression fixes the root cause (shared file, slow step), not watch loop workarounds.

## Communication chain

The issue is the shared board; no role depends on another host's files or terminals.

- **Sales bot:** ALL sales work (`role:growth`, positioning, self-serve acquisition, public pricing/marketing copy, App/Play Store listings and assets, LINE Rich Menu/campaigns, inbound sales leads) routes only to always-on `bot:sales-agent` on the Sales bot host in `docs/agents/team-facts.md` (`orca orchestration send --on <sales-bot-host> --to bot:sales-agent --type handoff ...`). Never spawn one-off `sales-marketing` workers. Assets sync to its `~/.orca/bots/sales-agent/`.
- **UX/UAT (ux-uat):** on-demand role (`role:ux`, Strong/Opus high or Antigravity `gemini-4-neon-high`, never a persistent Orca bot). Owns HTML mockups, `UI-MOCKUP: PASS`, design token review, Playground 6-vertical demo-data polish and Walk screenshot taste review (`muggle` walks live screens). Working files live in `blueDevil:~/projects/<project>/fileServer/sales/` (never in git).
- **Desk roles (sales-marketing):** persistent `bot:sales-agent` desk; works with owner on sales work, posts context, draft copy and open questions on the issue, then tells Elon its number. Never dispatches builders or messages remote workers or desk terminals.
- **Specialist roles (architect-pm, secops-finops):** Elon dispatches; each posts audit, constraints or grill recommendation on the issue, then `worker_done`.
- **Elon:** merges input into one owner grill round, logs decisions on the issue and `~/.claude/state/elon-owner-asks.md`, tells sales desk, then dispatches intent, spec, build, ship.
- **Persistent desks:** owner-requested desks start via `script/worker-startup.sh` in Elon's active Run, load their role file (Sales also `.claude/bots/sales-bot.md`), get a `dispatch:<id>` mailbox and stay open via `orca orchestration worker-keep-open`. Never a bare terminal.

## Size lanes

architect-pm sizes at triage (limits: `~/dotfiles/docs/agents/labels.md`).

| Size | Build | Merge |
| --- | --- | --- |
| `size:S` | One builder, Light, `--bounded` | Review PASS and green Checks, no Verdict |
| `size:M` or none | One builder: `size:M` passes `--tier medium`, an unlabeled issue takes the role preset | Verdict; Review PASS and green Checks suffice for a dotfiles PR with no protected path (unlabeled counts as M) and for a pure backend PR with a Strong cross-family Review PASS only when every closing issue is labeled `size:M`, never an unlabeled one (#2525) |
| `size:L` | architect-pm splits into non-overlapping S/M children; builder start needs `--allow-large REASON` on Strong | Verdict with Strong review (`pr-review.sh`) |

qa-sdet skips static checks `head-checks.sh` passed (lint, typecheck, static tests); it verifies UI diffs live at 390x844, real DB or script, and each Acceptance item (`qa-sdet-execution.md`).

## UI mockup gate

Covers new pages, redesigns, modals, forms, drawers, cards and user-facing layout or copy changes on Web, iOS and Android; only no-UI work or a one line layout fix (missing padding token) skips it.

1. **UX review:** `ux-uat` posts a blind first-principles review (merchant/customer friction, business types, plain copy, shortest UI path) on the issue.
2. **Owner grill:** one batched, numbered round with recommended answers; record each (Communication chain).
3. **Mockup, owner copied:** before UI code or build tickets, `ux-uat` (or assigned worker) posts a throwaway clickable HTML mockup covering Dark/Light modes, iPad landscape/portrait and 390x844 phone viewports across every path, business type, platform variant (App Store 3.1.1) and edge state, with screenshots in `fileServer/sales/`. Elon checks `docs/agents/owner-taste.md` (if present) and copies owner (can stop; nothing waits).
4. **UX sign-off loop:** `ux-uat` reviews blind (before reading code) against Apple HIG (`native-ui.mdc`), Visual Restraint rubric, danger-zone separation, natural localized copy, zero dev jargon and App Store 3.1.1: `UI-MOCKUP: PASS`, `PASS+TWEAKS` or `REVISE` naming each change, until PASS.
5. **Lock the spec, then build:** `architect-pm` folds sign-off notes and mockup into the spec PR (`intent.md`, `spec.md`, `tickets.md`) or issue brief. Builders start once accepted (intent per Plan approval; else step 3 look unstopped).

## UX Scar Test Rule

Every PR fixing an owner or `ux-uat` UI/UX defect MUST add or extend a permanent E2E or UI regression case in `ux-invariants` (`web/e2e/regression/ux-invariants/`, plus native iOS/Android invariant tests when applicable) invoking the UX guard (`assertPageUxHealth`, `performAccessibilityAudit` or Compose semantics check). A helper unit test alone is NOT enough unless the brief states why an E2E invariant cannot run; reviewers and verifiers reject PRs without a scar test.

## No Silent Spec Overwrite

Theme, cleanup or refactor approval never permits removing, merging or weakening an approved screen distinction or spec (such as status lane colors). PRs changing shared design tokens (`Theme.swift`, `OpsStatus`, app theme type, Android theme colors, Web CSS/theme tokens) list every affected baseline and screen, attach before and after screenshots of each affected hero screen, and ask the owner before collapsing or changing approved color or hierarchy distinctions. Approved baseline changes replace or delete the superseded baseline in the same PR. Cold review (`pr-review.sh`, blocker kind 7) fails breaches.

## Testing standard: Gate, Walk, Audit

- **Gate:** `qa-sdet` scripts per PR and deploy, plus Area Gate before Audit.
- **Walk:** code-blind `muggle` runs `ux-ui-walk`, staged and confirmed by `qa-sdet`: DELTA per UI release; FULL weekly and before major/store releases (`mode: full`). Waits only for `Smoke passed`, beside regression. `qa-sdet` posts per platform `UX-UI-WALK: PASS | HOLD` (`mode: delta|full`, `platform: web|ios|android|line`, `sha: <sha>`). HOLD on confirmed confusion on a changed screen, or stuck/lost anywhere; other findings warn Elon and owner.
- **Audit (`muggle-audit`):** two cross-family muggles after green Area Gate; owner decides.

## Rule table

Enforcer "none": reading only. Bare scripts live in `~/dotfiles/script/`; bare docs in `~/dotfiles/docs/agents/` or `~/dotfiles/templates/agent-team/docs/agents/`.

| Rule | Enforcer |
| --- | --- |
| **No bottleneck:** nothing waits on coordinator or user. Steps run automatically or by owner role with a default; only Owner pauses wait (merge, send, deploy, batched). Workers ask, name a default, proceed. Steps needing the coordinator are bugs: file them. | none |
| **Worker asks:** only for owner decisions, unpassable gates or missing credentials; else take the recommended option and list it under `Decisions:` in the PR body. | `pr-body-gate.py` |
| **One worker per issue:** one live worker per issue and role class (builders are one class); hand starts may pass `--allow-overlap REASON`. | `worker-startup.sh` |
| **Owner pauses:** owner-reserved only: money rules and prices; spending and contracts (paid overage, new paid services, budget, legal); customer message drafts; irreversible data deletion; production deploy once a real store is live; one stoppable look at new UI (mockup or screenshot). Role, hook, weekly update and feature PRs need no owner approval unless loosening a safety limit (production access, data deletion, secrets, payment). | none |
| **The Algorithm:** apply `principle-the-algorithm` before any new rule or check; the PR names what it questioned and deleted. | none |
| **User decisions:** never decline pricing, legal, production or irreversible data; push back to the user with evidence. | none |
| **Plan approval:** the user approves prices and money rules before build, features and pages per Owner pauses; the coordinator decides the rest. | none |
| **Pre-build grill gate:** multi role coordinator grill runs only for money (payments, billing, refunds, ledger, credits, pricing, entitlements: secops-finops, architect-pm) and all UI or user-facing wording (locale strings, banners, toasts, buttons, LINE, email) with `ux-uat` (`role:ux`; public pricing/marketing copy goes to `bot:sales-agent`: Communication chain); no build before brief has `UI-MOCKUP: PASS` or `UX reviewed:` (`Sales reviewed:` accepted for marketing copy and compatibility). Coordinator approves results; for money rules and prices only the green PR merge waits for owner. Hook fires when issue title, body or labels match price, pricing, fee, refund, refundable, payment, pay, paid, payout, charge, cost, tuition, checkout, deposit, subscription, plan, discount, discounted, coupon, wallet, balance, top up, credit, billing, invoice, tax, membership, money, ledger, entitlement, `$` or `NT$` amounts, or 價格, 價錢, 價目, 定價, 售價, 付款, 付費, 退款, 退費, 收費, 收款, 學費, 運費, 費用, 儲值, 加值, 結帳, 金額, 訂閱, 方案, 折扣, 優惠, 點數, 金流 or 發票 (reminder against mistakes, not a security boundary). Record `Grill approved: coordinator YYYY-MM-DD`, `Grill approved: owner YYYY-MM-DD` or `Grill approved: elon YYYY-MM-DD` (more: `grill_approvers` in `guard-config.json`). Agents post as owner, so this (like `Elon take over`) is a speed bump, not proof of who wrote it. | `guard-bash.py`, `brief-lint.sh` |
| **Owner decisions are final:** an `Owner decision` comment is final. Before asking on an issue, run `owner-decisions.sh <owner/repo> <issue>` (0 found, 1 none, 2 failed), like `grill-backlog`, triage and fleet-watch on PM `needs owner`; Stop hook blocks questions on directly answered issues, not linked ones ("already answered on #N, apply it"). | `owner-decisions.sh`, `owner-decisions-stop.py` |
| **Role changes:** owner signs only intents (`docs/intent/**`) and guard logic (`.claude/hooks/*`, `protected-paths.sh`, template copies) with `Owner-approved: <approver> <date> (<where>)` only after a yes (silence or PASS is none). Other rule files (`.claude/agents/`, `model-routing.md`, `docs/agents/` and template) merge on non-author PASS Verdict, listed to the owner weekly. | `team-audit.sh`, `ship.sh` |
| **Owner approval at intent:** one approval at intent Accepted (success measure, never list, rollback trigger per `~/.agents/skills/capture-intent/SKILL.md`). Spec, ADRs and `## Owner steps` inherit it via `Owner-approved: intent <owner/repo>#<PR> accepted <date>`; another family verifies spec stays in intent. Spec decisions take recommended answers unless altering outcome or never list. Features ship behind a Playground switch; not met turns it off and files a fix. Hooks, `settings.json`, approval tooling, live-store or customer actions with money, legal, privacy, or irreversible effects, and pre-store production deploys stay with the owner. | `ship.sh` (not hooks, settings, rules, intent); else none |
| **Trailers:** `Owner-approved:`, `Co-Authored-By:`, `Refs:` and `Closes:` share the last commit message paragraph, no blank lines. | `commit-msg`, `check-commit-trailers.sh`, `ship.sh` |
| **Gated actions:** user-only approval for customer/partner/public messages, closing customer tickets, refunds, credits, discounts, coupons, subscription changes, production data writes, direct production server access, production deploys/rollbacks once a real store is live (before that, after Playground regression), spending, force pushes, and money rule/price intent or spec decisions. release-manager deploys production without go only when `git fetch origin main` then `git show refs/remotes/origin/main:docs/agents/deploy-facts.md` has unindented `* Production data: production holds only test data` outside fences/comments and no real/live store line; failed fetch, force push or redirected git/config keeps the go. | `guard-bash.py` (production, force push); else none |
| **Idle seats:** run `check-fleet-status.py` before counting seats, nudge/free idle or gone workers; open seats with no eligible ready issue get an architect-pm triage worker (`fleet-watch.md`, Idle seats). | `fleet-watch.py` |
| **Stuck ready issues:** each scan coordinator unblocks unstaffed `ready-for-agent` issues (missing brief sections, host, triage questions) and starts them in Work rules 2 order. | `fleet-watch.py`, `brief-lint.sh` |
| **Orca dispatch:** only Orca orchestration, under fleet caps and usage gate. | `usage-gate.py`, `usage-gate-hook.py` |
| **Allowed scripts:** "call no scripts" bans ad hoc coordination scripts, not usage gate, `heavy-gate.sh`, `live-check-server.sh`, `ship.sh` or worker-watch. | `guard-bash.py` |
| **Publication:** builder owns its PR through rebases and fixes, landing via `ship.sh` on non-author PASS Verdict at head (or Size lanes Review PASS). Separate PR owners only for dead builders; fleet-watch auto-ship is fallback. Coordinator never merges by hand and keeps a live owner on every open PR. | `ship.sh`, `team-audit.sh` |
| **Stall detection:** worker-watch. | `worker-watch.sh` |
| **Child ledger:** per child: task and dispatch IDs, terminal, worktree, branch, full head SHA, state, next actor, evidence path. | none |
| **Wait limits:** each wait (CI, PR, verifier, reply) names a limit; past it, escalate once, naming it. CI: 15 min max. | `fleet-watch.py` |
| **Background waits:** in Claude Code each wait is its own `run_in_background: true` call with a timeout, never `&`. | `guard-bash.py` |
| **No run-use for workers:** only the coordinator runs `orca orchestration run-use` (after a restart). | none |
| **Release settled workers:** `worker-release` every settled child (FAILED too) and close its panes. | `wrap-up.sh` |
| **Release a worker:** `release-worker.sh <fragment>` on the terminal's host (`fleet-watch.md`, Release a worker). | `fleet-watch.py` |
| **Redesign:** second failed Verdict/Review gets `needs-redesign` except `Class: mechanical` Review FAIL (one more patch); third always does, then a fresh worker on a first-principles brief (`labels.md`, Team rules). | `pr-review.sh` |
| **Split review:** PASS and FAIL Reviews at one head count as FAIL unless covered by a later PASS from the FAIL model, Countersign, or (code PRs) newer Verdict quoting each FAIL as `> <line>` with `Does not hold: <why>`. | `ship.sh` |
| **Extra Strong review:** money transactions, or coordinator or user request only. | `pr-review.sh` |
| **Merge host:** `ship.sh` runs on the coordinator's host; else fleet-watch auto-ship merges. | `worker-startup.sh` |
| **Board status:** each lifecycle event moves its card (`fleet-watch.md`, Board status table). | `brief-lint.sh`, `worker-startup.sh`, `ship.sh`, `board-sweep.py` |
| **Agent-state paths:** a `~/agent-state` path in `worker_done` names its host or commit sha. | none |
| **Database head checks:** on the Postgres host; `createdb: command not found` is a host fault, not a pass. | `head-checks.sh` (`head_checks_remote`) |
| **Antigravity login:** read a new Antigravity worker's screen; a login prompt shows live. | none |
| **Reach a remote worker:** `orca terminal send --environment <env>`, not `orchestration send`. | none |
| **Acceptance checklist:** brief's `- [ ]` list goes in PR body with proof per box (path, command and output, or `n/a: <why>`) on the real artifact; added tests run every variant (locales, views). No proof, not done. | `brief-lint.sh` (presence) |
| **Readers list:** diffs changing existing functions/fields list each under `## Readers` or `Readers:` (no blank lines), each bullet citing a test path (`*.test.*`, `test_*.py`), `because` or `reason`. | `pr-body-gate.py` |
| **Check the PR body first:** open/update PR only after `check-pr-body.sh --issue <n> --branch <branch> <body file>` exits 0 (`Builder:`, `## Self-check`, `## Readers`). | `check-pr-body.sh` |
| **Setup line:** `Setup: none` (no bun/node) skips install and fast-forwards `origin/main`; omit for `web/`. `--on` keeps install. | `worker-startup.sh` |
| **Verdict:** PASS includes `Command: <exact test command run>` from another family than the builder. Live browser checks only for UI diffs via `live-check-server.sh --ref <head_sha>` (`qa-sdet-execution.md`, Verdict). | `post-verdict.sh`, `ship.sh`, `live-check-server.sh` |
| **Verdict carry:** a PASS survives a rebase when `git patch-id --stable` of `merge-base(origin/main, head)..head` matches. | `ship.sh` (`verdict_carry`) |
| **Wording only after a Verdict:** later head editing only `.md` in `docs/`, `changelog.d/` or root, with no new code fence or protected path, merges on green checks without a new Verdict. | `ship.sh` (`wording_only_carry`) |
| **Tiers:** `pr-tier.py` labels PRs 0, 1 or 2; tier 0 ships on Review PASS and green Checks, 1 and 2 need a Verdict (`fleet-watch.md`, Tiers). | `pr-tier.py`, `ship.sh`, `fleet-watch.py`, `tier0-audit.py` |
| **Head checks:** once per head, every `.agents/head-checks.conf` command for changed files and `shellcheck --severity=error` per changed `.sh`. | `head-checks.sh` |
| **WIP cap:** 12 open PRs/project; at 12 no new feature unit (test fix, P0, user UI look exempt; owner-reserved count). Only start limit besides host admission and usage gate. | `fleet-watch.py` |
| **Starts follow host load.** Ready issues start when a host admits: fill to `work_order.min_active` (12), stop at `target_workers` (18), ceiling `max_workers` (18), no unapproved work; private config overrides (`fleet-watch.md`, Work order). | `fleet-watch.py`, `worker-startup.sh` |
| **Fleet count proof:** never call the fleet full without reporting exact `fleet-workers.py` counts against `min_active` and `max_workers`. | none |
| **Backlog supply floor:** if unassigned `ready-for-agent` supply (excluding `status:進行中` and open PRs) < 12, run `/to-tickets` on merged `docs/intent/*/tickets.md` or triage backlog to keep >= 15. | `check-backlog-floor.sh` |
| **Claim before manual dispatch:** apply `status:進行中` first (or dispatch via `worker-startup.sh`) so `fleet-watch` never double spawns. | `worker-startup.sh` |
| **Doc punctuation:** never use dashes as punctuation. Use periods, commas, or parentheses. | none |
| **Split large native screens:** two PRs within 60 min soft limit: API contracts, state models, unit tests; then views, gestures, locale sync, UI tests (blocked by first). | none |
| **One PR per fix batch** (regression run or failing area). | none |
| **Small-issue batching:** 2 to 6 unstarted `size:S` issues sharing a file or area become one batch (`elon-dispatch.md`, Small-issue batching). | none |
| **Sweep batch (#2971):** one pattern over same-platform files is one `size:M` PR (never `size:S`): <= 15 non-test files, <= 150 non-test changed lines. UI sweeps always need cross-family Verdict (`elon-dispatch.md`, Sweep batches). | `brief-lint.sh`, `ship.sh`, `fleet-watch.py` |
| **Mechanical ship (#2971):** `ship.sh --mechanical` skips Verdict with cold `Review: PASS` at exact head; refuses UI sweeps. | `ship.sh` |
| **Copy at the spec:** exact new tw, en and jp strings in spec and units, in the owner's look. | none |
| **Native copy:** fluent American `en`, natural `jp`, never literal from `tw`; menu/button names quote each locale's real label. | none |
| **Shortest UI path:** fewest taps/fields (prefill, default, skip inapplicable, never ask twice); specs name main path, verifier flags avoidable steps. | none |
| **New UI page:** the owner's look uses `~/.claude/state/screenshots/<repo>/<issue>/` phone screenshots. | none |
| **Mobile UI standards:** `~/dotfiles/docs/standards/ios-ui-standards.md` and `~/dotfiles/docs/standards/android-ui-standards.md`. Reviews check Visual Review Gate and log `Design Parity: PASS` or `FAIL`. | `check-ios-ui-standards.sh`, `check-android-ui-standards.sh` |
| **Muggle is blind:** a `muggle` touches only its scratch folder, device and browser; no `gh`, `git`, `curl` or `ssh`. Claude only (#1940). | `guard-bash.py`, `worker-startup.sh` |
| **Elon and PM on different model families:** start `architect-pm` with `--avoid-family`. | none |
| **Shared dev databases:** only release-manager pushes merged schema (HEAD in `origin/main`) to dev/regression shards; others use temp DBs. | `check-shared-db-write.py` |
| **Straight to staging:** release-manager promotes merged trunk to staging; production follows Owner pauses; Japanese homepage copy needs a native reader. | none |
| **Heavy jobs:** Playwright and production builds use `heavy-gate.sh --weight 2` (`HEAVY_GATE_CLASS=long` for long regressions, `--measure` for full `tsc`); only coordinator runs `hw-probe.sh --calibrate`. | `guard-bash.py`, `heavy-gate.sh` |
| **Strikes:** follow the token budget and strike rule in `AGENTS.md`. | `strikes.py` and `worker-budget.py` in `$HOME/.claude/hooks` |
| **Zero secrets:** never print env files, secrets or keys, or open a secret file with a printing command. | `guard-bash.py` |
| **Messages that name the owner files:** use the Write tool, send with `--body-file`. | `guard-bash.py` |
| **Push an explicit branch:** `git push origin HEAD:refs/heads/<branch>`, never bare. | `guard-bash.py` |
| **Close browsers:** stop own debugging port browsers by PID before `worker_done`. | `wrap-up.sh` |
| **No substitute tooling:** never replace team mechanisms (Orca, GitHub Actions, hooks, gates, deploy scripts, worker lifecycle) without coordinator approval (owner if loosening a safety limit). | none |
| **One unit, one session:** fresh session per unit; update `active_run.md` on long tasks. **Own your files:** isolated branches/worktrees, no concurrent edits to one file. | none |
| **Same-file rule:** never two open PRs or started issues on one file. Unstarted issues absorb overlapping work; started ones block it (GitHub blocked-by) until merged. | `fleet-watch.py` (`issue_scan_blocked`) |
| **Brief guardrails:** `elon-dispatch.md`, Brief guardrails. | `brief-lint.sh`, `worker-startup.sh`, `fleet-watch.py`, `elon-tick.py` |
| **Issue budget:** search and check overlap before `ready-for-agent` (`elon-dispatch.md`, Issue budget). | none |
| **UI issues cover all platforms:** any reported UI issue covers every shipped UI surface (Web, embedded/mini-app webviews like LIFF, iOS, Android) unless narrowed (such as desktop-only shortcuts). Triage checks each surface's code and opens paired issues for affected ones. Order is strictly Web first; other affected surfaces stay `blocked` until Web is validated, tested and merged (`elon-dispatch.md`, Dispatch). Embedded/mini-app webviews (like LIFF) have distinct interfaces and MUST be tested per UI change, Walk (`ux-ui-walk`) and Audit (`muggle-audit`). | none |
| **Form payload fields:** UI form or cross-platform client tickets submitting to an existing endpoint list every server-required payload field (such as `guestName`, `guestPhone`), inline error and focus behavior in `## Acceptance` before `ready-for-agent`. | none |
| **Labels:** the 20 labels in `docs/agents/triage-labels.md`; a hold label or `needs-triage` excludes `ready-for-agent` (`labels.md`, Team rules). | `team-audit.sh` (labels) |
| **Process findings:** `team-audit.sh --log "<finding>" "<evidence>"`. | `team-audit.sh` |

## Worker time limits

fleet-watch flags workers at 60 min and releases at 90 (exceptions: `~/dotfiles/docs/agents/fleet-watch.md`, Worker time limits).
