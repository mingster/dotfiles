# Agent team

{{PROJECT_NAME}} is run by its user, the coordinator and specialist roles. The user talks to the coordinator, who delegates and contacts the user only when it cannot decide. Role files live in `.claude/agents/`; this file lives once in `~/dotfiles/templates/agent-team/docs/agents/team.md`. Project differences go in `docs/agents/team-facts.md` only (deploy facts in `docs/agents/deploy-facts.md`).

GitHub issues and PRs are the state of record.

| Role | File | Primary output |
| --- | --- | --- |
| The coordinator (CEO) | `elon.md` | Priorities, user contact, dispatch |
| architect-pm | `architect-pm.md` | One document per feature (intent, spec and units), issue triage, weekly list |
| fullstack-dev | `fullstack-dev.md` | Isolated branch, own tests. Provider chains in `.claude/model-routing.md`: bounded units (`--bounded`, `size:S`) start on Grok `grok-4.7` when a `grok_hosts` slot is free; broad units on Claude Opus (#2509); sensitive units (`--sensitive`) on Claude Opus high, then Antigravity `gemini-4-neon-high`, never Grok |
| qa-sdet | `qa-sdet.md` | Verifier Verdict (`script/post-verdict.sh`), Playwright runs, weekly swarm live lanes |
| secops-finops | `secops-finops.md` | Money and auth PR reviews, weekly reconciliation |
| support-csm | `support-csm.md` | Ticket triage, reply drafts and recurring pain points |
| release-manager | `release-manager.md` | Staging in the daily program (`daily-run.md`), production and rollback (a production deploy) per Gated actions |
| sales-marketing | `sales-marketing.md` | Positioning, acquisition plans, growth experiments, weekly numbers |

| Severity | Meaning | Action |
| --- | --- | --- |
| P0 | Production down, a security hole or a wrong money amount | Hotfix immediately; involve SecOps |
| P1 | Core workflow broken without a workaround | Hotfix immediately |
| P2 | Issue with a workaround or limited impact | Normal queue |
| P3 | Cosmetic or wording issue | Normal queue |

`usage-gate-hook.py` gates every worker start from Claude Code and Antigravity (`~/dotfiles/script/setup-antigravity.sh` installs it; else the coordinator runs in Claude Code). Before judging engineering reviews or tests, read `~/dotfiles/templates/agent-team/docs/agents/engineering-integration.md`. Release failure classification follows `.agents/skills/deploy/SKILL.md`, Test noise.

## Work rules (owner 2026-11-30, #2212)

1. **Approved work:** every filed issue counts as approved; close registered issues at once. File a new issue only for a bug found or a blocker of approved work. New features or ideas go to the owner daily as one batched question with a recommendation; nothing starts before a yes, except a P0 (fixed at once, reported in the batch).
2. **Order:** the urgent exception, dotfiles `P0`, the project web go-live list (`P0` then `P1`), the project iOS go-live list, then the rest by priority, other dotfiles issues by their P level.
3. **Speed:** the coordinator and PM resolve approved issues fastest, with every resource, split into parallel units and unblocked to free capacity.
4. **Ceiling:** real host load from the fleet placement config, not a worker count. The coordinator host runs up to 5 small jobs (builders, verifiers, docs, PM passes) or 1 heavy job, never both, even under `--force-host` (own session not counted). Only the issue's `Heavy: yes` line makes a job heavy (Xcode or iOS simulator build, Android emulator, Playwright regression, full build), never role or brief wording. Never fill a seat with unapproved work.
   - **Overload:** a host whose 1 minute load is over twice its limit refuses `--force-host` unless it carries `--owner-named-host "<reason>"` (which lifts nothing else); `heavy-gate.py` runs one full test suite (`bun run test`, or `bun test` with no file) per host at a time (#2505).
5. **No filler issues:** never file test only, refactor only, docs only or follow up issues. A test lives inside the feature issue it proves.
6. **All blocked:** the PM unblocks approved work (split, brief, prepare questions) and the coordinator tells the owner once what blocks it.
7. **Done:** deployed to production, tested in staging regression or a device check, and ticked on the go-live list with both links.

## Communication chain (Option A, owner 2026-12-18)

The GitHub issue (body and comments) is the one shared board every role on every host reads and writes; no role depends on another host's local files or terminals.

- **Desk roles (sales-marketing):** work with the owner directly on positioning, copy and page reviews; put commercial context, draft copy and open questions on the issue, then tell Elon its number. Never dispatch builders or message a remote worker or an interactive desk terminal, which another host cannot reach (`terminal not found`).
- **Specialist roles (architect-pm, secops-finops):** Elon dispatches them. Each posts its codebase audit, constraints or grill recommendation on the issue, then sends `worker_done` to Elon.
- **Elon:** combines the Sales, PM and SecOps input into one owner grill round, records each owner decision on the issue and in `~/.claude/state/elon-owner-asks.md`, tells the sales-marketing desk, then dispatches intent, spec, build and ship.
- **Persistent desks (owner addendum 2026-12-18):** a persistent interactive desk the owner asks for (such as sales-marketing, always for a Sales agent) starts through `script/worker-startup.sh` inside Elon's active orchestration Run, loads its native role file (Sales also reads `.claude/bots/sales-bot.md`), gets a durable `dispatch:<id>` mailbox and stays open with `orca orchestration worker-keep-open`. Never start it as a bare, un-orchestrated terminal.

## Size lanes (#2523)

architect-pm sizes at triage (limits: `~/dotfiles/docs/agents/labels.md`; models: `.claude/model-routing.md`).

| Size | Build | Merge |
| --- | --- | --- |
| `size:S` | One builder, Light, `--bounded` | Review PASS and green Checks, no Verdict (#2259) |
| `size:M` or none | One builder: `size:M` passes `--tier medium`, an unlabeled issue takes the role preset | Verdict, except two lanes that merge on Review PASS and green Checks: a dotfiles PR with no protected path, where an unlabeled issue counts as M (#2361); a pure backend PR with a Strong cross-family Review PASS only when every closing issue is labeled `size:M`, never an unlabeled one (#2525) |
| `size:L` | architect-pm first splits it into non-overlapping S or M child issues; `worker-startup.sh` refuses a builder start unless `--allow-large REASON` (#2434), which builds on the Strong tier | Verdict with Strong review (`pr-review.sh`) |

qa-sdet never repeats lint, typecheck or static tests `head-checks.sh` passed at the head; it checks the live 390x844 phone check on UI diffs, the real database or script run, and each Acceptance item (`~/dotfiles/templates/agent-team/docs/agents/qa-sdet-execution.md`).

## UI mockup gate (owner 2026-12-19, #2675)

All UI work follows it: every new page, redesign, modal, form, drawer, card, or user-facing layout or copy change on Web, iOS and Android. Only work with no UI (backend, infra) or a strict one line layout fix (such as a missing padding token) skips the mockup. `sales-marketing` runs on Claude Opus high (`.claude/model-routing.md`).

1. **Sales review:** Elon dispatches `sales-marketing` for a first principles review of the current code, merchant and customer friction, business type differences and natural localized copy, posted on the issue.
2. **Owner grill:** Elon sends the owner one batched, numbered decision round, each question with a recommended answer, and records each answer (Communication chain).
3. **Mockup, owner copied:** before any production UI code or build ticket, a worker builds a throwaway, self contained clickable HTML mockup covering every user path, business type, platform variant (iOS App Store guideline 3.1.1 included) and edge state, with 390x844 phone screenshots (plus tablet or iPad where the app ships there), and posts both on the issue for `sales-marketing`; Elon sends the owner a copy. The copy is the owner's look (Owner pauses): the owner can stop it, and nothing waits for a reply.
4. **Sales sign-off loop:** `sales-marketing` checks the HTML and screenshots against Apple HIG (`native-ui.mdc`), the Visual Restraint rubric (at most one primary brand accent, muted semantic tones, calm hairline surfaces, zero rainbow decoration), unified save behavior across sibling settings, natural localized copy, zero developer jargon and App Store 3.1.1, and posts `UI-MOCKUP: PASS`, `UI-MOCKUP: PASS+TWEAKS` or `UI-MOCKUP: REVISE` on the issue. The mockup worker revises until Sales posts `UI-MOCKUP: PASS`.
5. **Lock the spec, then build:** `architect-pm` folds the Sales sign-off notes and the mockup into the spec PR (`intent.md`, `spec.md`, `tickets.md`) or the issue brief before build tickets are filed. Builders start after the owner accepts it (an intent per Plan approval; otherwise the step 3 look the owner did not stop) and build against the signed mockup.

## Rule table

Enforcer "none": only the agent's reading holds the rule.

| Rule | Enforcer |
| --- | --- |
| **No bottleneck:** nothing waits on the coordinator or the user. Each step (labeling, dispatch, verifier, rebase, merge, worker release) runs automatically or by its owner role, with a written default. Only Owner pauses wait, at their merge, send or deploy step, in one batch. A worker never ends its turn waiting: it asks, names its default and proceeds. A step that still needs the coordinator is a bug: file it. | none |
| **Worker asks:** only for an owner decision, a gate you cannot pass, or a missing credential; else pick the recommended option and list it under `Decisions:` in the PR body (#1838). | `script/pr-body-gate.py` (`--asked no` needs `Decisions:`) |
| **One worker per issue:** one live worker per issue and role class (all builder roles are one class); only a hand start may pass `--allow-overlap REASON` (#1839). | `script/worker-startup.sh` |
| **Owner pauses:** exactly these wait on the owner ("owner-reserved"): money rules and prices; spending and contracts (paid overage, new paid services, budget, legal); each customer message draft; irreversible data deletion; production deploy once a real store is live; one look at a new feature, page or other UI work (the UI mockup gate copy, or a screen or screenshot before production), which the owner can stop. Role file and hook changes, weekly update PRs and new feature builds need no owner approval unless they loosen a safety limit (production access, data deletion, secrets, payment). | none |
| **The Algorithm:** apply `principle-the-algorithm` before any new rule, step or check; the PR names the requirement it questioned and what it deleted. | none |
| **User decisions:** pricing, legal, production and irreversible data are never declined by the team, only pushed back to the user with evidence. | none |
| **Plan approval:** the user approves prices and money rules before build; new features and pages follow Owner pauses; the coordinator decides the rest on the issue. | none |
| **Pre-build grill gate:** a multi role grill runs only for money (payments, billing, refunds, ledger, credits, pricing, entitlements) with secops-finops, architect-pm and the coordinator, and for all UI work with sales-marketing and the coordinator (UI mockup gate). The coordinator approves grill results; for money rules and prices only the merge of the green, verified PR waits for the owner. The hook keeps the gate when the title, body or labels of any issue the spec names match price, pricing, fee, refund (or refundable), payment, pay, paid, payout, charge, cost, tuition, checkout, deposit, subscription, plan, discount (or discounted), coupon, wallet, balance, top up, credit, billing, invoice, tax, membership, money, ledger, entitlement, `$` or `NT$` amounts, or 價格, 價錢, 價目, 定價, 售價, 付款, 付費, 退款, 退費, 收費, 收款, 學費, 運費, 費用, 儲值, 加值, 結帳, 金額, 訂閱, 方案, 折扣, 優惠, 點數, 金流 or 發票; the list is a reminder against mistakes, not a security boundary. Record `Grill approved: coordinator YYYY-MM-DD`, `Grill approved: owner YYYY-MM-DD` or `Grill approved: elon YYYY-MM-DD` (more in `grill_approvers` of `.claude/hooks/guard-config.json`). Every agent posts as the owner, so this check (like `Elon take over`) is a speed bump, not proof of who wrote it. | `.claude/hooks/guard-bash.py` (grill check on build worker starts) |
| **Owner decisions are final:** a comment starting `Owner decision` is the answer. Before asking the owner about an issue, run `script/owner-decisions.sh <owner/repo> <issue>` (0 prints decisions, 1 none, 2 failed); the Stop hook blocks a question (a "?", "A or B", "needs you") on an issue with one recorded on itself, not a linked issue ("already answered on #N, apply it"). `grill-backlog`, triage and fleet-watch on a PM `needs owner` report (#1283) run it first. | `script/owner-decisions.sh`, `.claude/hooks/owner-decisions-stop.py` |
| **Role changes (2026-11-28):** the owner signs off only on intents (`docs/intent/**`) and guard logic (`.claude/hooks/*`, `script/lib/protected-paths.sh`, template copies), with `Owner-approved: <approver> <date> (<where approved>)` added only after a yes (silence, QA PASS or Checks PASS is not approval). Other rule files (`.claude/agents/`, `.claude/model-routing.md`, `docs/agents/`, `templates/agent-team/docs/agents/`) merge on a passing non-author Verdict, listed to the owner weekly. | `script/team-audit.sh` (flags commits from 2026-11-03 without the trailer), `script/ship.sh` |
| **Owner approval at intent:** the owner approves once, at intent Accepted; the intent's success measure, never list and rollback trigger follow `~/.agents/skills/capture-intent/SKILL.md`. Spec, ADRs and edits under `## Owner steps` inherit it: commits carry `Owner-approved: intent <owner/repo>#<PR> accepted <date>`, and another family confirms the spec stays inside the intent. Spec decisions take the recommended answer (Decisions), asking the owner only when one changes the outcome or never list. Features ship behind a Playground switch; a not met reading turns it off and opens a fix. Hooks, `settings.json`, approval tooling, live-store or customer actions with money, legal, privacy, or irreversible effects, and pre-store production deploys stay with the owner. | `script/ship.sh` (`script/lib/protected-paths.sh` checks the cited PR is merged, Accepted that date, and lists the file; never for hooks, settings, rules or accepting an intent); none for the rest |
| **Trailers:** `Owner-approved:`, `Co-Authored-By:`, `Refs:` and `Closes:` sit in the last commit message paragraph with no blank line between, or git does not parse them. | `.githooks/commit-msg`, `bin/check-commit-trailers.sh`, `script/ship.sh` |
| **Gated actions:** only the user approves messages to customers, partners or the public, closing customer tickets, refunds, credits, discounts, coupons, subscription changes, production data writes, direct production server access, production deploys and rollbacks once a real store is live (before that, after the Playground regression), spending, force pushes, and accepting or rejecting an intent or spec on money rules or prices. release-manager pushes production with no go only when `git fetch origin main` then `git show refs/remotes/origin/main:docs/agents/deploy-facts.md` (guard's repo) shows the unindented line `* Production data: production holds only test data` outside a code fence or HTML comment, and no real or live store line. A failed fetch, a force push, `cd`, `pushd`, `git -C`, `--git-dir`, `--work-tree`, `GIT_*` env, `-c` or a URL remote to another repo keeps the go. | `.claude/hooks/guard-bash.py` (production push, force push, approval scope); none for the rest |
| **Idle seats:** before counting seats run `script/check-fleet-status.py` and nudge or free each idle or gone worker; an open seat with no eligible ready issue gets an architect-pm triage worker (Work rules 4 and 5). Full rule: `~/dotfiles/docs/agents/fleet-watch.md`, Idle seats. | `script/fleet-watch.py` (`issue_scan_try_triage`, brief `triage-worker-brief.md`) |
| **Stuck ready issues:** each scan, the coordinator fixes what blocks a `ready-for-agent` issue with no worker or PR (missing Setup, Acceptance, Out of scope or Verify for `brief-lint.sh`, host, triage questions) and starts it the same round, in Work rules 2 order. | `script/fleet-watch.py` (issue scan), `script/brief-lint.sh` |
| **Orca dispatch:** only through Orca orchestration, counted by fleet caps and the usage gate. | `script/usage-gate.py`, `usage-gate-hook.py` |
| **Allowed scripts:** "call no scripts" bans ad hoc coordination scripts; the usage gate, `~/dotfiles/script/heavy-gate.sh`, `~/dotfiles/script/live-check-server.sh`, `ship.sh` and worker-watch stay. | `.claude/hooks/guard-bash.py` (un-gated heavy jobs) |
| **Publication:** the builder owns its PR until merge (#2245), through rebases and fix rounds, and lands it with `ship.sh` on a non-author PASS Verdict at the head (or a Size lanes Review PASS). A separate PR owner starts only for a dead builder; fleet-watch auto-ship is the fallback. The coordinator never merges by hand and gives every open PR a live owner worker (Wake loop, `coordinator-operations.md`). | `script/ship.sh`, `script/team-audit.sh` (merge wording) |
| **Stall detection:** worker-watch. | `~/dotfiles/.agents/skills/orca-team/worker-watch.sh` |
| **Child ledger:** a row per child (task ID, dispatch ID, terminal, worktree, branch, full head SHA, state, next actor, evidence path). | none |
| **Wait limits:** each wait (CI, a blocking PR, a verifier, a reply) names its limit; past it, escalate once naming what it waits on. CI waits at most 15 min. | `script/fleet-watch.py` |
| **Background waits:** in Claude Code each wait is its own Bash call with `run_in_background: true` and a timeout, never a shell `&`. | `.claude/hooks/guard-bash.py` |
| **No run-use for workers:** only the coordinator runs `orca orchestration run-use` (`run-use --id <run>` after a restart). | none |
| **Release settled workers:** every settled child, FAILED too, gets `worker-release` and its panes closed. | `script/wrap-up.sh` |
| **Release a worker:** stop plus close on the terminal's host (`script/release-worker.sh <fragment>`). Reaping rules: `~/dotfiles/docs/agents/fleet-watch.md`, Release a worker. | `script/fleet-watch.py` |
| **Redesign:** a second failed Verdict or Review gets `needs-redesign`, except a Review FAIL with `Class: mechanical` (one more patch); a third FAIL always gets it, then a fresh worker on a first-principles brief. Full rule: `~/dotfiles/docs/agents/labels.md`, Team rules. | `script/pr-review.sh` |
| **Split review:** PASS and FAIL Reviews at one head is a FAIL unless a later PASS from the FAIL's model, a Countersign, or (code PRs) a newer Verdict quoting the line as `> <line>` with `Does not hold: <why>` covers every FAIL. | `script/ship.sh` |
| **Extra Strong review:** only for money transactions, or when the coordinator or the user asks on that issue. | `script/pr-review.sh` (money paths) |
| **Merge host:** `ship.sh` runs on the coordinator's host; elsewhere fleet-watch auto-ship lands the verified PR. | `script/worker-startup.sh` |
| **Board status:** each lifecycle event moves its own card (table: `~/dotfiles/docs/agents/fleet-watch.md`, Board status table). | `script/brief-lint.sh`, `script/worker-startup.sh`, `.agents/skills/orca-team/worker-pane-close.sh`, `script/ship.sh`, `script/board-sweep.py` |
| **Agent-state paths:** a `~/agent-state` path in `worker_done` names its host or agent-state commit sha. | none |
| **Database head checks:** run on the database host, never one without Postgres; `createdb: command not found` is a host fault, not a pass. | `script/head-checks.sh` (`head_checks_remote`) |
| **Antigravity login:** read a new Antigravity worker's screen; a login prompt still shows live. | none |
| **Reach a remote worker:** `orca terminal send --environment <env>`, never `orchestration send`. | none |
| **Acceptance checklist:** the brief's `- [ ]` Acceptance list goes in the PR body with proof per box (a path, a command and its output line, or `n/a: <why>`). Behaviour is proved on the real artifact, and an added test runs every variant it covers (locales, views). No proof, not done. | `script/brief-lint.sh` (Acceptance present); none for the proofs |
| **Readers list:** a diff changing an existing function or field lists each name under `## Readers` or `Readers:`, no blank lines inside, each bullet with a test path (`*.test.*`, `test_*.py`) or `because` or `reason`. | `script/pr-body-gate.py` |
| **Check the PR body first:** run `~/dotfiles/script/check-pr-body.sh --issue <n> --branch <branch> <body file>` and open or update the PR only on exit 0 (`Builder:` line, `## Self-check`, `## Readers`). | `script/check-pr-body.sh` (same rules as `script/pr-body-gate.py`) |
| **Setup line:** `Setup: none` (a brief that never runs bun or node) makes `worker-startup.sh` skip the install and only fast-forward to `origin/main`; omit it for `web/` work. `--on` keeps the install. | `script/worker-startup.sh` |
| **Verdict:** a PASS includes `Command: <exact test command run>`, from another family than the builder. A live browser check runs only for UI diffs, on `~/dotfiles/script/live-check-server.sh --ref <head_sha>` so the shared port 3100 server runs the exact PR head. Full rule: `~/dotfiles/templates/agent-team/docs/agents/qa-sdet-execution.md`, Verdict. | `script/post-verdict.sh`, `script/ship.sh`, `script/live-check-server.sh` |
| **Verdict carry:** a PASS survives a rebase when `git patch-id --stable` of `merge-base(origin/main, head)..head` matches. | `script/ship.sh` (`verdict_carry`) |
| **Wording only after a Verdict:** a later head whose changes are only `.md` in `docs/`, `changelog.d/` or the top level, with no new code fence and no protected path (`script/lib/protected-paths.sh`), merges on green checks without a new Verdict. | `script/ship.sh` (`wording_only_carry`) |
| **Tiers (#1730):** `script/pr-tier.py` labels PRs 0, 1 or 2. Tier 0 (only tests and docs, 150 changed lines or fewer, no protected path) ships on Review PASS and green required Checks; tiers 1 and 2 need a Verdict. Full rule and trial bar: `~/dotfiles/docs/agents/fleet-watch.md`, Tiers. | `script/pr-tier.py`, `script/ship.sh`, `script/fleet-watch.py`, `script/tier0-audit.py` |
| **Head checks:** every `.agents/head-checks.conf` command for the changed files, plus `shellcheck --severity=error` per changed `.sh`, once at the head. | `script/head-checks.sh` |
| **WIP cap:** at most 12 open PRs per project; at 12 no new feature unit (test fix, P0 and user UI look PRs exempt; owner-reserved PRs count). With host admission and the usage gate, it is the only start limit. | `script/fleet-watch.py` (issue scan starts when a host admits) |
| **Starts follow host load.** A ready issue starts when a host admits it, filling seats to `work_order.min_active` and stopping at `work_order.target_workers`, never on unapproved work. Full rule: `~/dotfiles/docs/agents/fleet-watch.md`, Work order. | `script/fleet-watch.py` (issue scan, `work_order_supply_line`, `at_max_workers`), `script/worker-startup.sh` (`--force-over-cap`) |
| **Split large native screens:** two PRs under the 60 minute soft limit: PR 1 API contracts, state models and unit tests; PR 2 views, gestures, locale sync and UI tests, blocked by PR 1. | none |
| **One PR per fix batch:** one regression run or failing area, one PR. | none |
| **Small-issue batching:** bundle 2 to 6 unstarted `size:S` issues that share a contended file or area into one batch issue, worker and PR (at most 8 non-test code files). Rule and procedure: `elon-dispatch.md`, Small-issue batching. | none |
| **Copy at the spec:** exact new strings in tw, en and jp in the spec and each unit, in the owner's look. | none |
| **Native copy:** `en` fluent American English, `jp` natural Japanese, never word for word from `tw`; menu and button names quote that locale's real label. | none |
| **Shortest UI path:** fewest taps and fields (prefill, pre-select a default, skip what does not apply, never ask twice); each spec names the main path, and the verifier flags an avoidable step. | none |
| **New UI page:** the owner's look uses phone screenshots in `~/.claude/state/screenshots/<repo>/<issue>/`. | none |
| **Mobile UI standards and visual review gate:** `~/dotfiles/docs/standards/ios-ui-standards.md` and `~/dotfiles/docs/standards/android-ui-standards.md` and their checkers (flags in those docs). Mobile UI reviews check their Visual Review Gate matrix and record `Design Parity: PASS` or `Design Parity: FAIL`. | `script/check-ios-ui-standards.sh`, `script/check-android-ui-standards.sh` |
| **`ui-walk-mobile` before every mobile release (#2669, #2684):** before each App Store or Google Play submission Elon dispatches a `sales-marketing` worker to walk the exact release commit on emulators for the phone and tablet platforms the project ships, following the four-layer interactive walk in `ui-walk-by-agent` (day-zero fresh entity journey, form fuzzing and locked-field reason, cross-screen save consistency and Visual Restraint rubric, action-sequence screenshots); TV and other non-phone apps follow their own project gate (#2679); release-manager submits only with `UI-WALK-MOBILE: PASS` on file. Full rule: `elon-dispatch.md`, ui-walk-mobile. | none |
| **Shared dev databases:** only release-manager pushes, and only a merged schema (HEAD an ancestor of `origin/main`), to the dev and regression shards; others use a verifier temp database. | `script/check-shared-db-write.py` (PreToolUse hook) |
| **Straight to staging:** release-manager promotes trunk to staging after merges; production follows Owner pauses; Japanese homepage copy needs a native reader. | none |
| **Heavy jobs:** Playwright and production builds via `~/dotfiles/script/heavy-gate.sh --weight 2` (`HEAVY_GATE_CLASS=long` for a long regression, `--measure` for full `tsc`); only the coordinator runs `hw-probe.sh --calibrate`. | `.claude/hooks/guard-bash.py`, `script/heavy-gate.sh` |
| **Strikes:** follow the project's token budget and strike rule in `AGENTS.md`. | `strikes.py` and `worker-budget.py` in `$HOME/.claude/hooks` (dotfiles, wired in `.claude/settings.json`) |
| **Zero secrets:** never print env files, secrets or keys, nor open a secret file with a printing command. | `.claude/hooks/guard-bash.py` (secret readers, `.env` copies) |
| **Messages that name the owner files:** write the message with the Write tool and send it with `--body-file`. | `.claude/hooks/guard-bash.py` (text guard) |
| **Push an explicit branch:** `git push origin HEAD:refs/heads/<branch>`, never a bare `git push`. | `.claude/hooks/guard-bash.py` (push to a protected branch) |
| **Close browsers:** a browser started with its own debugging port is stopped by PID before `worker_done`. | `script/wrap-up.sh` |
| **No substitute tooling:** no self built replacement for a team mechanism (Orca orchestration, GitHub Actions, hooks, gates, deploy scripts, worker lifecycle) without the coordinator's approval (the owner's when it loosens a safety limit). | none |
| **One unit, one session:** start a fresh session per new unit; keep `active_run.md` current on long tasks. **Own your files:** isolated branches and worktrees, no concurrent edits to one file. | none |
| **Same-file rule:** never two open PRs or started issues on one file. An unstarted issue absorbs new work on its files; a started one gets it as a GitHub blocked-by, which issue scan skips until it merges. | `script/fleet-watch.py` (`issue_scan_blocked`) |
| **Brief guardrails (#2434):** `brief-lint.sh` refuses vague Allowed files and a guarded path with no failure path Acceptance item; `worker-startup.sh` refuses a `size:L` builder start without `--allow-large REASON`. Full rule: `elon-dispatch.md`, Brief guardrails. | `script/brief-lint.sh`, `script/worker-startup.sh`, `script/fleet-watch.py` (`tracking_epic_pass`), `script/elon-tick.py` (`check_tracking`) |
| **Issue budget:** search first and run `~/dotfiles/script/check-issue-overlap.sh <issue>` before `ready-for-agent`; bundle overlapping work. Full rule: `elon-dispatch.md`, Issue budget. | none |
| **Labels:** the 20 label set in `docs/agents/triage-labels.md`; a hold label or `needs-triage` and `ready-for-agent` exclude each other. Full rule: `~/dotfiles/docs/agents/labels.md`, Team rules. | `script/team-audit.sh` (labels) |
| **Process findings:** `~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"`. | `script/team-audit.sh` |

## Worker time limits

fleet-watch flags a worker past the soft limit (60 min) and releases it past the hard limit (90 min), every role and size (#1978). Exemptions, refresh and hung checks: `~/dotfiles/docs/agents/fleet-watch.md`, Worker time limits.
