# Agent team

{{PROJECT_NAME}} is run by its user through the coordinator, which delegates to `~/.claude/agents/` and asks only what it cannot decide. Canonical copy: `~/dotfiles/templates/agent-team/docs/agents/`. Project differences go in `docs/agents/team-facts.md` only (deploy: `deploy-facts.md`).

Issues and PRs are the record. Worker contract, scope discipline, and PR conciseness: `.agents/skills/poteto-mode/worker.md` and `.agents/skills/poteto-mode/playbooks/opening-a-pr.md`. Shipping and automation: `.agents/skills/poteto-mode/playbooks/shipping.md`, `.agents/skills/poteto-mode/playbooks/autopilot-full.md`. Shared principles: `principle-never-block-on-the-human`, `principle-separate-before-serializing-shared-state`, `principle-sequence-verifiable-units`, `principle-encode-lessons-in-structure`, `principle-the-algorithm`.

## Pack vs project config boundary

- **Template-managed pack** (from `~/dotfiles/templates/agent-team/`): `team.md`, `elon-dispatch.md`, `release-manager-work.md`, `~/.claude/agents/`, synced skills. Sync stops rather than overwriting a diverged target.
- **Project-owned config** (never overwritten by sync): `docs/agents/team-facts.md`, `docs/agents/deploy-facts.md`, project feature map, `.claude/settings.project.json`, `.claude/hooks/guard-config.json`, `.claude/bots/*`.

## Roles and severity

| Role | File | Primary output |
| --- | --- | --- |
| Coordinator (CEO) | `elon.md` | Priorities, contact, dispatch |
| architect-pm | `architect-pm.md` | Feature plan, triage, weekly list |
| fullstack-dev | `fullstack-dev.md` | Isolated branch, own tests. `--bounded`, broad and `--sensitive` chains: `.claude/model-routing.md` |
| qa-sdet | `qa-sdet.md` | Verdict (`post-verdict.sh`), Gate scripts, Walk verdict, swarm live lanes |
| secops-finops | `secops-finops.md` | Money/auth reviews, reconciliation |
| support-csm | `support-csm.md` | Triage, reply drafts, pain points |
| release-manager | `release-manager.md` | Daily staging (`daily-run.md`), production/rollback (Gated actions); deploy runs read only for app code; `role:ops` opens PRs, never `ship.sh` |
| sales-marketing | `sales-marketing.md` | Charter for `bot:sales-agent` |
| ux-uat | `ux-uat.md` | On-demand UI mockups and design review |
| muggle | `muggle.md` | Code-blind walker |

Severity: **P0** (prod down, security hole, wrong money: hotfix + SecOps), **P1** (core broken, no workaround: hotfix), **P2** (workaround/limited), **P3** (cosmetic/wording). `usage-gate-hook.py` gates starts (`setup-antigravity.sh` for Antigravity). Read `engineering-integration.md` before judging reviews/tests. Release failures: `.agents/skills/deploy/SKILL.md`, Test noise.

## Work rules and fleet capacity

1. **Approved work:** filed issues are approved; close registered ones at once. File only found bugs/blockers. New ideas go in one daily owner batch; wait for yes except P0.
2. **Order and multi-lane parallel fill (owner 2026-12-29):** urgent exception, then `dotfiles` takes slot 1 of each round (never starved at 0 active workers), while remaining free slots fill in parallel across independent lanes (separate repos, Web vs iOS/Android, docs/skills vs app code, pre-walk simulator builds vs web PRs) via `fleet-watch.py` and `worker-startup.sh`, with zero dependence on Elon unless no automated lane can run.
3. **Speed and capacity (#2938):** clear approved issues fast in parallel (fill every free slot up to each host's live CPU and memory headroom, `target_workers` and `max_workers` `"auto"`; warm cross-family verifiers on coordinator host, 1 release/walk lane; `min_active` is a floor, not a ceiling; Backlog supply floor >= 15 non-overlapping ready issues, refill to 24). Dispatch root fixes for bottlenecks from `script/self-regression-daily-brief.py`.
4. **Hardware-driven concurrency (owner 2026-12-29):** active worker count scales with live fleet CPU load headroom and memory pressure across online hosts, never capped at an arbitrary fixed global number. Coordinator host runs up to 5 small jobs or 1 `Heavy: yes` job (Xcode/iOS sim, Android emulator, Playwright regression, full build), never both. Over 2x 1 min load refuses `--force-host` without `--owner-named-host "<reason>"`; `heavy-gate.py` serializes full `bun test` per host. No unapproved work takes a seat.
5. **No filler issues** (tests live in feature issues). **All blocked:** PM unblocks; coordinator reports once. **Done:** in production and tested in staging regression or device check.
6. **Conflict-free by design (Zero Same-File Overlap & Auto-Sequenced DAG, owner 2026-12-29):** one immutable file per issue (`changelog.d/<issue>-<slug>.md`, `ux-<issue>-<slug>.spec.ts`). Filing or triaging small issues that share `Allowed files` batches them into one issue; a later one that cannot be batched stays `needs-triage` until the other merges. `blocked` with `Blocked by: #<N>` is only for a true runtime, schema, API or semantic dependency (`fleet-watch.py` auto-unblocks it), never for file overlap. Builders wait via `~/dotfiles/script/wait-pr-checks.sh <pr>` (exit 3 on conflict); `worker-watch.sh` flags `CONFLICTING_PR`.

## Communication chain

Issues are the shared board; no role depends on another host's files/terminals.

- **Sales bot (`bot:sales-agent`):** ALL sales work (`role:growth`, positioning, pricing/marketing copy, store listings/assets, LINE Rich Menu/campaigns, inbound leads) and every user-facing wording or multi-locale copy change across Web, iOS, and Android (even when the owner supplies one language such as `tw`) route automatically by default via `orca orchestration send --on <sales-bot-host> --to bot:sales-agent --type handoff ...` (host in `docs/agents/team-facts.md`; assets in `~/.orca/bots/sales-agent/`) to craft natural, business-savvy phrasing across all affected locales (`tw`, `en`, `jp`, plus customer locales `vi`, `id`, `th` when touched) before any builder starts. Coordinator and PM never hand-translate other locales or self-stamp `Sales reviewed:` to bypass `bot:sales-agent`. Never spawn one-off `sales-marketing` workers.
- **UX/UAT (`ux-uat`):** on-demand (`role:ux`, Opus high or Neon high; never persistent bot). Owns mockups, `UI-MOCKUP: PASS`, design token review, Playground 6-vertical demo data, Walk screenshot taste review. Working files: `<sales-fileserver-host>:~/projects/<project>/fileServer/sales/` (host in `docs/agents/team-facts.md`, never in git).
- **Specialists (`architect-pm`, `secops-finops`, `bot:sales-agent`):** post findings on issue, then `worker_done` (or send Elon the issue number). Never dispatch builders or message remote workers.
- **Elon:** batches owner grill rounds, logs decisions on issue + `~/.claude/state/elon-owner-asks.md`, notifies sales desk, dispatches. Persistent desks start via `script/worker-startup.sh` with `orca orchestration worker-keep-open`.

## Size lanes

`architect-pm` sizes at triage (`~/dotfiles/docs/agents/labels.md`).

| Size | Build | Merge |
| --- | --- | --- |
| `size:S` | One builder, Light, `--bounded` | Review PASS + green Checks, no Verdict |
| `size:M` or none | One builder: `size:M` passes `--tier medium`, an unlabeled issue takes the role preset | Verdict; Review PASS and green Checks suffice for dotfiles PR with no protected path (unlabeled counts as M) and pure backend PR with Strong cross-family Review PASS only when every closing issue is labeled `size:M`, never an unlabeled one (#2525) |
| `size:L` | `architect-pm` splits into S/M children; builder needs `--allow-large REASON` on Strong | Verdict + Strong review (`pr-review.sh`) |

`qa-sdet` skips static checks `head-checks.sh` passed; verifies UI live at 390x844, real DB/script, and each Acceptance item (`qa-sdet-execution.md`).

## UI mockup gate, UX Scar Test, No Silent Spec Overwrite, Testing standard

- **UI mockup gate:** applies to new pages, redesigns, modals, forms, drawers, cards, and layout/copy changes on Web, iOS, and Android (only no-UI or 1-line layout fixes skip). Flow: (1) `ux-uat` blind review; (2) batched owner grill; (3) clickable HTML mockup (Dark/Light, iPad, 390x844, App Store 3.1.1, edge states) in `fileServer/sales/`, owner copied (stoppable, non-blocking; check `docs/agents/owner-taste.md`); (4) `ux-uat` blind sign-off until `UI-MOCKUP: PASS`; (5) `architect-pm` locks spec/brief. Every user-facing wording or multi-locale copy change (even when the owner supplies one language such as `tw`) routes automatically to `bot:sales-agent` on `<sales-bot-host>` by default for business-savvy phrasing across all affected locales (`tw`, `en`, `jp`, plus `vi`, `id`, `th` when touched) before locking the brief (`Sales reviewed: Yes (bot:sales-agent ...)`).
- **UX Scar Test Rule:** PRs fixing an owner, `ux-uat`, or `muggle` UI/UX defect MUST add/extend a permanent E2E/UI invariant (`web/e2e/regression/ux-invariants/` + native iOS/Android) calling the UX guard (`assertPageUxHealth`, `performAccessibilityAudit`, Compose semantics). Helper tests alone are rejected unless brief explains why.
- **No Silent Spec Overwrite:** follow `.agents/skills/poteto-mode/playbooks/visual-parity.md`. Shared token PRs (`Theme.swift`, `OpsStatus`, theme colors, Web CSS tokens) list affected baselines/screens, attach before and after screenshots of hero screens, ask owner before collapsing distinctions, and replace/delete the superseded baseline in the same PR (`pr-review.sh` blocker kind 7).
- **Testing standard (Gate, Walk, Audit):** **Gate:** `qa-sdet` scripts per PR/deploy + Area Gate. **Walk:** code-blind `muggle` runs `ux-ui-walk`, staged/confirmed by `qa-sdet` (DELTA per UI release, FULL weekly/major/store; waits only for `Smoke passed`; `qa-sdet` posts `UX-UI-WALK: PASS | HOLD` with `mode:`, `platform:`, `sha:`; HOLD on confirmed confusion on changed screen or stuck/lost). **Audit (`muggle-audit`):** two cross-family muggles after green Area Gate; owner decides.

- **Blocking carelessness classes (`Verdict: FAIL`, never a note):** (1) **Duplicate producer:** a 2nd seed/import/cron/backfill/sync path for records another path produces without merge, exclusion or removal (normal user actions writing one table are not this); (2) **Dropped source field:** a mapped/imported/seeded record silently drops a field the source and target/screens hold (e.g. `phone`); (3) **Orphaned downstream reference:** a removed/renamed key, text or UI contract still used in tests, E2E, native app or locales, or an unused locale key.

## Rule table

Bare scripts: `~/dotfiles/script/`; bare docs: `~/dotfiles/docs/agents/` or canonical template above.

| Rule | Enforcer |
| --- | --- |
| **Adopt existing first (pstack):** guide/workflow changes first adopt an existing pstack skill, principle or `poteto-mode` playbook; custom prose is only for a named Orca/project gap. | none |
| **Human-facing prose (`unslop`):** roles writing human-facing text (owner, customer, merchant, partner) apply `unslop`. | none |
| **Verify-existing-fix mode:** if an open PR or recent `main` commit targets the defect, run `verify-this` (no competing PR): `Confirmed`, `Insufficient fix`, or `Inconclusive`. | none |
| **No bottleneck:** only Owner pauses wait (`principle-never-block-on-the-human`). Workers ask, name default, proceed; non-owner choices go under `Decisions:`. | `pr-body-gate.py` |
| **One worker per issue:** one live worker per role class (`--allow-overlap REASON` to override). | `worker-startup.sh` |
| **Owner pauses:** owner-reserved only: money/prices, spending/contracts, customer drafts, irreversible deletion, production deploy once a real store is live, one stoppable UI look. Role/hook/feature PRs need no approval unless loosening a safety limit. Never decline pricing/legal/prod/deletion; push back with evidence. | none |
| **Pre-build grill gate:** coordinator grill for money/pricing (`secops-finops`, `architect-pm`) and UI/wording (`ux-uat`; all user-facing wording/multi-locale copy and marketing copy default to `bot:sales-agent` on `<sales-bot-host>`); App UI briefs need `UI-MOCKUP: PASS` or `UX reviewed:`, and wording/locale briefs need `Sales reviewed: Yes (bot:sales-agent ...)` or `Sales reviewed: exempt (<reason>)` (coordinator and PM never hand-translate or self-stamp). Hook matches money/price terms (e.g. `tuition`, `paid`, `charge`, `定價`, `付費`, `退費`, `收費`, `收款`, `費用`, `金額`, `價目`; full list in `guard-bash.py`; reminder against mistakes, not a security boundary). Record `Grill approved: coordinator YYYY-MM-DD`, `Grill approved: owner YYYY-MM-DD`, or `Grill approved: elon YYYY-MM-DD` (more: `grill_approvers` in `guard-config.json`); speed bump, not proof of who wrote it. | `guard-bash.py`, `brief-lint.sh` |
| **Owner decisions are final:** run `owner-decisions.sh <owner/repo> <issue>` before asking (0 found, 1 none, 2 failed). | `owner-decisions.sh`, `owner-decisions-stop.py` |
| **Role changes:** owner signs `docs/intent/**` and guard logic (`.claude/hooks/*`, `protected-paths.sh`, template copies) with `Owner-approved: <approver> <date> (<where>)` after explicit yes. Other rule files merge on non-author PASS Verdict, listed weekly. | `team-audit.sh`, `ship.sh` |
| **Owner approval at intent:** one approval at intent Accepted (`~/.agents/skills/capture-intent/SKILL.md`); spec/ADRs/`## Owner steps` inherit via `Owner-approved: intent <owner/repo>#<PR> accepted <date>` with cross-family check. Ship behind Playground switch. Hooks, `settings.json`, approval tooling, live-store or customer actions with money, legal, privacy, or irreversible effects, and pre-store production deploys stay with owner. | `ship.sh`; else none |
| **Trailers:** `Owner-approved:`, `Co-Authored-By:`, `Refs:`, `Closes:` share last commit paragraph, no blank lines. | `commit-msg`, `check-commit-trailers.sh`, `ship.sh` |
| **Gated actions:** owner approval for customer/public messages, closing tickets, refunds/credits/discounts/subscriptions, prod data writes/server access, prod deploys/rollbacks once a real store is live, spending, force pushes, money intent/spec. release-manager pushes production without go only when `git fetch origin main` then `git show refs/remotes/origin/main:docs/agents/deploy-facts.md` has unindented `* Production data: production holds only test data` outside fences/comments and no real/live store line; failed fetch, force push or redirected git/config keeps the go. | `guard-bash.py`; else none |
| **Idle seats and stuck ready:** check `check-fleet-status.py`; empty ready queue starts `architect-pm` triage (`fleet-watch.md`). Unblock stuck `ready-for-agent` in Work rules 2 order. | `fleet-watch.py`, `brief-lint.sh` |
| **Orca dispatch and scripts:** Orca orchestration only under caps and usage gate. "Call no scripts" bans ad hoc scripts, not usage gate, `heavy-gate.sh`, `live-check-server.sh`, `ship.sh`, `worker-watch.sh`. Background waits use `run_in_background: true`, never `&`. | `usage-gate.py`, `usage-gate-hook.py`, `guard-bash.py` |
| **No run-use for workers:** `orca orchestration run-use` is coordinator only. | none |
| **Publication and lifecycle:** builder owns PR through rebases/fixes, lands via `ship.sh` on coordinator host (or fleet-watch auto-ship) on non-author PASS Verdict (or Size lanes Review PASS). Separate owner only for dead builders; coordinator never merges by hand. Release settled children via `release-worker.sh <fragment>` (`wrap-up.sh`). Board moves via `board-sweep.py`. | `ship.sh`, `team-audit.sh`, `wrap-up.sh`, `fleet-watch.py`, `worker-startup.sh`, `board-sweep.py` |
| **Redesign and split review:** 2nd failed Verdict/Review gets `needs-redesign` except `Class: mechanical` Review FAIL (1 more patch); 3rd always does (`labels.md`). PASS+FAIL Reviews at one head count as FAIL unless cleared by later PASS from FAIL model, Countersign, or newer Verdict quoting `> <line>` + `Does not hold: <why>`. Extra Strong review only for money transactions or explicit request. | `pr-review.sh`, `ship.sh` |
| **Waits, ledger, remote workers:** bound waits (CI 15m); keep child ledger; check new Antigravity screens for login prompts; reach remote workers via `orca terminal send --environment <env>`; `~/agent-state` paths in `worker_done` name host or SHA. | `fleet-watch.py` |
| **PR body, Readers, Acceptance, Setup:** run `check-pr-body.sh --issue <n> --branch <branch> <body file>` first (`Builder:`, `## Self-check`, `## Readers`). Proof per box on real artifact. `Setup: none` skips bun/node. DB head checks run on Postgres host (`head_checks_remote`). | `check-pr-body.sh`, `pr-body-gate.py`, `brief-lint.sh`, `worker-startup.sh`, `head-checks.sh` |
| **Verdict, carry, tiers, mechanical:** PASS includes `Command:` from another family; UI live checks via `live-check-server.sh --ref <head_sha>` (`qa-sdet-execution.md`). `ship.sh` carries Verdict on matching `git patch-id --stable` (`verdict_carry`) and wording-only heads (`wording_only_carry`); `--mechanical` skips Verdict on non-UI sweeps (#2971). `pr-tier.py` labels 0/1/2 (`tier0-audit.py`). | `post-verdict.sh`, `ship.sh`, `live-check-server.sh`, `pr-tier.py`, `fleet-watch.py`, `tier0-audit.py` |
| **Starts, counts, backlog floor:** `min_active` (12) is a floor, not a ceiling; scale active workers to live CPU/memory headroom automatically across parallel lanes (`fleet-workers.py` proves fleet state). Below 15 non-overlapping ready issues (`check-backlog-floor.sh`), refill to 24. Apply `status:進行中` before manual dispatch. | `fleet-watch.py`, `worker-startup.sh`, `check-backlog-floor.sh` |
| **Batching, splitting, same-file:** split large native screens (models/tests then views, 60m soft limit); 1 PR per fix batch; batch 2 to 6 `size:S` (`elon-dispatch.md`). Never two open PRs or started issues on one file (`check-issue-overlap.sh`). | `fleet-watch.py`, `brief-lint.sh` |
| **Pre-Dispatch Collision Gate (owner 2026-12-29):** (1) Before `ready-for-agent`, batch small same-file issues into one and keep any other overlapping issue `needs-triage`, never `blocked` for file overlap (`issue-label-gate.sh` refuses overlapping `ready-for-agent`). (2) Before spawning any worker, verify zero live worker/terminal on `<repo>#<issue>` across all build/ops roles and zero `Allowed files` overlap with live workers or open PRs. (3) One dispatch owner: `fleet-watch.py` owns automated builder/ops dispatch so manual `worker-startup.sh` runs never race it (manual starts cover non-scanned walk/staging/deploy roles and run the same gate). Zero dependence on Elon. | `issue-label-gate.sh`, `worker-startup.sh`, `fleet-watch.py` |
| **UI, copy, forms, mobile:** exact tw/en/jp strings in spec (natural copy, real labels); shortest UI path; UI issues cover all platforms including LIFF (Web first); form tickets list payload fields, inline error, focus in `## Acceptance`. Mobile: `~/dotfiles/docs/standards/ios-ui-standards.md`, `~/dotfiles/docs/standards/android-ui-standards.md` (`Design Parity: PASS|FAIL`). | `check-ios-ui-standards.sh`, `check-android-ui-standards.sh` |
| **Central scratch root:** all ephemeral work (briefs, profiles, screenshots, QA, `decisions.tsv`) goes under `~/.cache/agent-team/` (`briefs/`, `profiles/`, `screenshots/`, `qa/`, `tmp/`). `wrap-up.sh --daily` prunes >14d, `~/.node-modules-store/retired/` >7d, muggle transcripts >3d. | `brief-lint.sh`, `wrap-up.sh` |
| **Muggle is blind:** `muggle` touches only its scratch folder, device, and browser; no `gh`, `git`, `curl`, or `ssh`. | `guard-bash.py`, `worker-startup.sh` |
| **Cross-family PM:** start `architect-pm` with `--avoid-family`. | none |
| **Shared dev databases:** only release-manager pushes merged schema (HEAD in `origin/main`) to dev/regression shards; others use temp DBs. | `check-shared-db-write.py` |
| **Straight to staging:** release-manager promotes trunk; prod follows Owner pauses; jp homepage copy needs native reader. | none |
| **Heavy jobs:** Playwright/prod builds use `heavy-gate.sh --weight 2` (`HEAVY_GATE_CLASS=long`, `--measure` for `tsc`); only coordinator runs `hw-probe.sh --calibrate`. | `guard-bash.py`, `heavy-gate.sh` |
| **Strikes:** `AGENTS.md` token budget and strike rule. Strike 2 on one premise (same test, CI, review or QA gate): stop editing, write the premise in one sentence, run one observation to test it before attempt 3 (`principle-attack-the-premise`). | `strikes.py` and `worker-budget.py` in `$HOME/.claude/hooks` |
| **Zero secrets and owner files:** never print secrets/env files; messages naming owner files use Write tool then `--body-file`. | `guard-bash.py` |
| **Git, browsers, tooling, docs:** push explicit branches (`git push origin HEAD:refs/heads/<branch>`), stop own debug browsers by PID, never substitute team mechanisms without approval, use `active_run.md`/`.agents/skills/poteto-mode/playbooks/pause-safely.md`, no dashes in docs, keep 22 labels (`docs/agents/triage-labels.md`), log findings via `team-audit.sh --log`. | `wrap-up.sh`, `team-audit.sh` |

## Worker time limits

Self-regression reviews any `size:S` task/PR > 30m. `fleet-watch` flags at 60m and releases at 90m (`~/dotfiles/docs/agents/fleet-watch.md`).
