# SDLC skill map

Which role owns each SDLC stage and recurring job, which Matt Pocock or team skill it runs, and how the 2026-11-06 team guideline applies them. Read it before changing a role file, the elon skill, `model-routing.md`, a project `daily-run.md` or the Engineering workflow table in `.agents/claude/CLAUDE.md`.

## Two rules for invoking skills in Orca workers

1. **A `disable-model-invocation` skill runs only when named.** `grill-me`, `grill-with-docs`, `handoff`, `implement`, `improve-codebase-architecture`, `retro`, `to-spec`, `to-tickets`, `triage` and `wayfinder` carry the flag. Claude Code skips them in a role's `skills:` list and refuses them through the Skill tool; Antigravity hides them until the prompt names them. Because an Orca worker spec is not a typed slash command, the spec names the file path: "read `~/.agents/skills/<name>/SKILL.md` and follow it".
2. **`skills:` preloads the whole skill on every start.** Only `claude --agent <role>` reads frontmatter `skills:`; default Orca workers read the role body. Keep `skills:` limited to a role's primary skills (`qa-sdet` preloads `[tdd, code-review]`; `secops-finops` preloads `[code-review]`) and name on-demand skills in the role body with when to load them.

## Stage and job map

| Job | Owner | Skill or tool | Current rule |
| --- | --- | --- | --- |
| Intake and triage of an issue | `architect-pm`, the coordinator as maintainer | `triage` (agent brief per `AGENT-BRIEF.md`) | Each `ready-for-agent` issue carries `## Acceptance criteria`, `Requirement owner` and `Deleted` in one text. |
| Intent, Grill and Spec (Design) | `architect-pm` with the coordinator; `ux-uat` (`role:ux`) for UI/UX/wording and mockups; `bot:sales-agent` for public pricing and marketing copy; `secops-finops` for money | `capture-intent`, `grill-with-docs` (`grilling` and `domain-modeling`), `write-spec` (or `to-spec`) | One design document per feature (intent, spec and units) with one owner approval, given when the intent is Accepted (success measure, never list, rollback trigger). The spec, its ADRs and the gated files it lists under `## Owner steps` inherit it (`Owner-approved: intent <owner/repo>#<PR> accepted <date>`), agents decide spec questions and list them under Decisions, and the owner's look before production stays (`docs/agents/team.md`, Owner approval at intent and Owner pauses). Every spec committed since 2026-10-21 has a sibling `intent.md` and a `## Test plan` section. |
| Sales work (`role:growth`, positioning, pricing/marketing copy, store listings, campaigns, inbound leads) | `bot:sales-agent` on the Sales bot host named in `docs/agents/team-facts.md` | `orca orchestration send --on <sales-bot-host> --to bot:sales-agent --type handoff ...` | Owner directives 2026-12-20 and 2026-12-21 (#2793): ALL sales work (positioning, self-serve acquisition, public pricing and marketing copy, App Store and Play Store listings and marketing assets, LINE Rich Menu and campaigns, and inbound sales leads) routes exclusively to the always-on `bot:sales-agent`, never to one-off `sales-marketing` workers. |
| UX/UAT work (`role:ux`, blind UX/mobile walks, UI mockups, Playground demo-data polishing) | On-demand `ux-uat` team role (never a persistent bot) | `ui-walk-by-agent`, `orca-emulator`, `orca-emulator-android`, `line-oa-liff-ui-walk` | Owner decision 2026-12-21 (#2793): runs in Strong tier (Claude Opus high, then Antigravity `gemini-4-neon-high`, never Grok). Blind-first before reading repo code; owns live user walks (`UI-WALK-MOBILE: PASS|HOLD`), interactive HTML mockups (Dark and Light, iPad, 390x844 phone) and `UI-MOCKUP: PASS`, Playground 6-vertical demo-data polishing, and filing UX defect issues. Working files live in `blueDevil:~/projects/<project>/fileServer/sales/`. |
| Units | `architect-pm` | `to-tickets` (GitHub issues with blocking edges) | Invoked by file path; slices accepted specs into GitHub issues with test cases from `## Test plan` and native GitHub sub-issue / dependency links. |
| Implement | `fullstack-dev` | `implement` per unit (drives `tdd`, ends with `code-review`); `tdd` on the fast path | Writes the unit's listed test cases (red on `main` for a bug fix, green after), runs the project's full local check and proves the behaviour on the real artifact; as PR owner it pushes, opens the PR and merges it with `ship.sh`, then reports `worker_done`. |
| Bug diagnosis | `qa-sdet` reproduces, `fullstack-dev` fixes | `diagnosing-bugs`, then `tdd` | `qa-sdet` records a failing reproduction test; `fullstack-dev` makes it pass. |
| Head checks | GitHub Actions `Checks` | `script/head-checks.sh` | Runs the repo's `.agents/head-checks.conf` checklist once on a trial merge of the PR head with `main` in a throwaway worktree under `script/heavy-gate.sh`, posting the `Checks` receipt. |
| Review and Verdict | GitHub Actions `Review` and `qa-sdet` verifier (`secops-finops` for money) | `script/pr-review.sh`, `code-review`, `script/post-verdict.sh` | After `Checks` pass, `pr-review.sh` runs the read only bot review in Actions, and `qa-sdet` (another model family) runs the change as a user would (parent against head) and posts the `Verdict:` line via `post-verdict.sh`. |
| Merge conflicts | `fullstack-dev` | `resolving-merge-conflicts` | Used when rebasing or merging `origin/main` into a worker branch. |
| Babysit and ship | `fleet-watch.py` 5 minute pass | `script/ship.sh` | One babysit pass per open PR starts one verifier when head-checks passed, the head has a cold `Review: PASS` (or the repo has no online review runner) and no Verdict. The existing fix worker still runs for a failing head. A Shipping run (`ship.sh`) still checks `git patch-id` against the Verdict head, squash merges, and reads back as `MERGED` when a passing Verdict already matches. |
| Architecture review and prototyping | `architect-pm` | `improve-codebase-architecture`, `codebase-design`, `prototype` | Loaded on demand; competing prototypes (Exhaust the Design Space) require the coordinator's approval. |
| Weekly architecture and performance hot spot scan | `architect-pm`, dispatched by the coordinator | `improve-codebase-architecture`, `thermo-nuclear-code-quality-review`, `benchmark-checklist`, `typescript-best-practices`, `principle-encode-lessons-in-structure` | Runs weekly alongside `team-audit`. See Weekly hot spot scan below. |
| Retro | The coordinator / `architect-pm` | `retro` | Runs on about one session in five (failures first) and after a task fails both rework rounds. |
| Session handoff and startup | Worker at budget or the coordinator at session start | `handoff`, `recall`, `ketchup` | Workers at 80% context or 120 turns write a `handoff` artifact; the coordinator runs `recall` then `ketchup` at session start. |
| Deploy and swarm live lanes | `release-manager`, `qa-sdet` | `deploy`, `swarm` | Staging deploys daily at 19:00 Taiwan time, followed immediately by the pstack `swarm` live lanes and full regression; page-by-page review runs weekly; production deploys after the Playground regression while production holds only test data, and on the owner's go once a real store is live. |
| Worktree cleanup | The coordinator / host schedule | pstack `worktree-cleanup` (`script/wrap-up.sh`) | Scheduled twice a day at 10:00 and 22:00 on each Orca host (`--daily`) and run after merges to clear finished worktrees, branches, terminals and temp files. |
| Team audit and weekly update | Orca schedule / `architect-pm` | `team-audit` (`script/team-audit.sh`, `script/team-audit-metrics.ts`), `script/weekly-update.sh` | Orca runs the audit script and five metrics weekly for one line; `architect-pm` runs the full `/team-audit` skill on the user's word; `weekly-update.sh` opens three upstream update PRs that merge on green checks and a Verdict. |

## Weekly hot spot scan

Once a week, alongside the `team-audit` run, the coordinator dispatches `architect-pm` to look for recurring bad patterns, giant file growth and performance hot spots. These skills carry `disable-model-invocation`, so the worker spec names each path with "read the file and follow it":

* `~/.agents/skills/improve-codebase-architecture/SKILL.md`: structure and module depth.
* `~/.agents/skills/thermo-nuclear-code-quality-review/SKILL.md`: maintainability, giant files and tangled branching.
* `~/.agents/skills/benchmark-checklist/SKILL.md`: before trusting or reporting a performance number.
* `~/.agents/skills/typescript-best-practices/SKILL.md`: for TypeScript projects only.
* `~/.agents/skills/principle-encode-lessons-in-structure/SKILL.md`: turn a pattern seen twice into a `check-*.ts` or `check-*.sh` guard.

The scan reports and files issues. Fixes and new guards go through the normal issue, PR and Verdict path.

## Pre-build grill gate (user rule 2026-11-06)

A multi-role pre-build grill runs only for two categories:

* **Money** (payments, billing, refunds, ledger, credits, pricing or entitlements): `secops-finops`, `architect-pm` and the coordinator.
* **New UI pages:** on-demand `ux-uat` (`role:ux`, Opus high or Antigravity `gemini-4-neon-high`, never a persistent bot) and the coordinator, with interactive HTML mockups and screenshots (Dark and Light, iPad, and 390x844 phone) attached to the spec and `UI-MOCKUP: PASS` (`~/.claude/state/screenshots/<repo>/<issue>/` or `fileServer/sales/`). Public pricing and marketing copy goes to `bot:sales-agent` on the Sales bot host named in `docs/agents/team-facts.md` via `orca orchestration send --on <sales-bot-host> --to bot:sales-agent --type handoff ...`, never a one-off `sales-marketing` worker.
* **Approval:** the coordinator approves the grill result. For money rules and prices the build runs while the owner reviews it, and only the merge waits. Beyond the grill, the owner is asked only when a decision changes the accepted intent's outcome or touches its never list.
* **All other work:** no multi-role grill; the coordinator decides and records the decision on the issue.
