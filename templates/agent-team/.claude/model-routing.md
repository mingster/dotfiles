# Model routing

`.agents/skills/orca-adapter/ORCA-ADAPTER.md` gates apply but never override provider policy here.

## Provider chains

A start takes the first allowed entry (`usage-gate.py pick`; `~/.orca/presets.json` matches). Keep bare role names in cell one.

| Role | Chain |
| --- | --- |
| fullstack-dev | Antigravity Gemini first, Claude fallback, then queue (owner 2026-12-27, #3106). Broad (`fullstack-dev`), bounded (`--bounded`: `size:S`, `fullstack-dev-small`, docs, unit tests, single-domain CRUD with clear Allowed files), and medium (`fullstack-dev-medium`, `--tier medium`): Antigravity `gemini-helium-high`, then Claude Opus medium (Sonnet medium on `--skip-model opus` for `--tier medium`), then queue. Sensitive (`--sensitive`: payments, wallet, ledger, sign-in and permissions, schema changes, Traditional Chinese UI, or two Antigravity failures; preset `fullstack-dev-sensitive`): Antigravity `gemini-4-neon-high`, then Claude Opus high, never Grok. Strong, `size:L`, or `P0` (`bug`): Antigravity `gemini-4-neon-high`, then Claude Fable high, then Opus high, never Grok |
| Light | With or without `--bounded`: Antigravity `gemini-helium-high`, then Claude `haiku`, then queue (`light`, `fullstack-dev-small`, `tiers.light.antigravity`) |
| elon | Antigravity `gemini-4-neon-high`, then Claude Fable medium, then Opus medium, never Grok (verify its effective model and effort) |
| architect-pm | Routine triage: Antigravity `gemini-4-neon-high`, then Claude `opus` high, never Fable or Grok (owner 2026-12-29, #3216). Hard architecture, spec or redesign (`--tier strong`): Claude `opus` high, then Antigravity `gemini-4-neon-high`, never Fable or Grok |
| secops-finops | Claude (`fable` high, then `opus` high), then Antigravity `gemini-4-neon-high`, never Grok |
| sales-marketing | Antigravity `gemini-4-neon-high`, then Claude Opus high, then queue. Never Sonnet, Haiku, a Light or medium model, or Grok; `usage-gate.py` drops others, even from a project preset |
| ux-uat | Antigravity `gemini-4-neon-high`, then Claude Opus high, then queue. Never Sonnet, Haiku, a Light or medium model, or Grok; on-demand `role:ux` (same Strong chain as `sales-marketing`) |
| muggle | Antigravity `gemini-4-neon-high`, then Claude Opus medium, then queue (owner 2026-12-28, #3147). Never Opus high, Sonnet, Haiku, a Light model or Grok. An Audit runs Muggle #1 on Neon high and Muggle #2 on Opus medium |
| qa-sdet | The verifier table below (also `reviewer`, `reviewer_light` and `reviewer_strong`; high-risk PRs with `--risk high` keep Claude `opus` high ahead of `fable` high for non-Claude authors, `--sensitive` escalates `fable` high ahead of `opus` high, #3216; Option A non-sensitive `size:S`/`size:M` Gemini-built PRs with `--risk low` keep Claude `sonnet` for `pr-review.sh` and route `qa-sdet` to same-family-different-model Gemini, #3671) |
| release-manager | Antigravity `gemini-helium-high`, then Claude `sonnet` medium, then queue (`release-manager` host SSH stays on Claude when Claude is selected) |
| support-csm | Antigravity `gemini-4-neon-high`, then Claude `sonnet` medium, then queue, never Grok (owner 2026-12-29, #3240) |
| Every other role | Claude, then Antigravity `gemini-helium-high` (`tech-lead`), then queue |

Owner decision (2026-12-27, #3106; 2026-12-29, #3216, #3240): builder and work roles (`fullstack-dev`, `fullstack-dev-medium`, `fullstack-dev-strong`, `fullstack-dev-sensitive`, `light`, `fullstack-dev-small`, `sales-marketing`, `ux-uat`, `muggle`, `release-manager`, `support-csm`) walk Antigravity Gemini first (`gemini-helium-high` for standard, bounded, medium, light builds and `release-manager`; `gemini-4-neon-high` for strong, sensitive, sales, ux-uat, muggle and `support-csm`), falling back to Claude only when Antigravity Gemini is blocked or unavailable, and never Grok. Routine `architect-pm` walks Antigravity `gemini-4-neon-high` first, then Claude `opus` high, never Fable (`--tier strong` walks Claude `opus` high first, then Antigravity `gemini-4-neon-high`). `qa-sdet` and `reviewer_strong` default to Claude `opus` high ahead of `fable` high for non-Claude authors (keeping Antigravity `gemini-4-neon-high` first for Claude authors); `claude/fable` is reserved for explicit high-stakes escalation (`--sensitive`, builder `--tier strong`, `secops-finops`, or explicit `--model fable`). Verifier and reviewer roles (`reviewer`, `reviewer_light`, `reviewer_strong`, `qa-sdet`, `secops-finops`) keep direct Claude first for non-Claude authors (with Antigravity `claude-opus-5-5-high` / `claude-sonnet-5-5-high` strictly as last resort with `--avoid-family gemini`). Antigravity (`agy`) always prefers non Claude Gemini models ahead of any `antigravity/claude-*` model (owner 2026-12-21, #2790).

`--sensitive` and Strong ignore `--bounded`. Complex debugging takes Claude (`fullstack-dev-debug`). A builder or work role falls back to Claude only when Antigravity Gemini is blocked or unavailable. Grill, root cause and audit workers pass `--avoid-family <coordinator family>`. Host caps set how many run. Antigravity has no Claude hooks or deny list: the `AGENTS.md` strike rule guards it.

Fleet-wide operator pauses (#3106): place temporary pauses in the untracked `~/agent-state/usage-gate-pauses.json` (or add `"scope": "fleet"` to an entry in `~/.local/state/agent-team/usage-gate-runtime-pauses.json`). Fleet pauses apply to every host including remote `--host <other>` queries without dirtying `~/dotfiles`, and corrupt fleet pause JSON fails closed (exit 3). Host-local runtime pauses without `"scope": "fleet"` stay scoped to the local host so remote hosts with headroom still work (#3082).

Owner decision (2026-12-26, #3055): Grok exhausts its weekly token limit after roughly 10 jobs and has no usage API. Grok (`--agent grok --model grok-4.7`) is omitted from automatic `usage-gate.py pick` chains and paused in `script/usage-gate.config.json` until explicitly re-enabled by the owner. `--bounded` and `--no-ui` are accepted for caller compatibility and never select Grok. Explicit `--agent grok` runs only after the owner removes the pause (2 live grok workers per host; `--on` needs a `grok_hosts` host). With every allowed provider blocked, `pick` queues (exit 3) until the earliest reset.

Verifier table. `--no-ui` keeps the same order since 2026-12-26 (#3055); a Grok builder never gets Grok:

| Builder family | Verifiers, in order | When all are blocked |
| --- | --- | --- |
| Claude | Antigravity (`gemini-4-neon-high`), never Grok | A different Claude model (`opus` high, then `fable` high, then `sonnet` medium), tagged `same-family-different-model` |
| Antigravity | High-risk (`--risk high`, or default when risk is omitted): Claude (`opus` high, then `fable` high; `--sensitive` escalates `fable` high ahead of `opus` high), then Antigravity's Claude pool (`--agent antigravity --model claude-opus-5-5-high`, then `claude-sonnet-5-5-high`; `reviewer_strong` uses `claude-opus-5-5-high` only) strictly as last resort. Non-sensitive `size:S`/`size:M` Option A (`--risk low`, #3671): `pr-review.sh` stays cross-family using Claude `sonnet` medium, while `qa-sdet` routes to the other Antigravity Gemini model (`gemini-4-neon-high` <-> `gemini-helium-high`, never the builder's exact model, requiring `--avoid-model`) and stamps `Tag: same-family-different-model`. Never Grok in automatic routing | High-risk `qa-sdet` (`--risk high`) fails closed and queues until the earliest reset. Otherwise, a different Antigravity Gemini model (`gemini-4-neon-high` or `gemini-helium-high`, never the author's model, when `--avoid-model` is passed), tagged `same-family-different-model`; otherwise queue until the earliest reset |
| Grok | Claude, then Antigravity Gemini (`gemini-4-neon-high`; `reviewer_light` uses `gemini-helium-high`). Never Grok, never Antigravity Claude | Queue until the earliest reset |

Option A risk-aware verifier routing and Quality Monitoring Canary (owner 2027-01-02, #3671): `usage-gate.py` owns risk classification (`--risk low` vs `--risk high`) and verifier-vs-builder validation (`validate-verifier`). High-risk PRs (`P0`, `bug`, `size:L`, `Secops: required`, or any path hitting `low_risk_high_risk_path`, protected, auth, money, billing, schema, or hooks paths) always pass `--risk high` and keep cross-family Claude Opus/Fable for both `pr-review.sh` and `qa-sdet`. Non-sensitive `size:S` and `size:M` Gemini-built PRs pass `--risk low`: `pr-review.sh` stays cross-family on Claude Sonnet, and `qa-sdet` routes to the other Gemini model (`gemini-4-neon-high` <-> `gemini-helium-high`) tagged `Tag: same-family-different-model` so `ship.sh` accepts it without manual override. Exact or normalized same `agent` + `model` pairs are rejected fail-closed by both `usage-gate.py` and `ship.sh`. Every shipped PR logs `verifier_mode=same-family|cross-family` and `verifier_model=...` to `~/.claude/state/ship-audit.log`; `script/team-audit-metrics.ts` tracks split `Verdict: FAIL` catch rate, rolling 72h post-merge revert/bugfix follow-up defect rate, a rollback alert (same-family rubber-stamp rate >95% over >=20 PRs, or 72h follow-up defect rate >2x the cross-family baseline), and a weekly 3-PR shadow-audit sample for Claude Opus spot checks.

Docs only units and one small script (about 100 changed lines, one script plus test, nothing touching money, sign in, hooks, merge or deploy gates), run on Light.

dotfiles code builds (#2703): a `dotfiles` unit changing any non-Markdown file never takes Sonnet, Haiku or Grok, however small, overriding the small script rule: Antigravity `gemini-4-neon-high`, then Claude Opus high (`size:L`: Strong chain, `gemini-4-neon-high` then Fable high then Opus high). fleet-watch starts such a builder or rework with `--sensitive`, titles a `size:S` one `fullstack-dev`, gives a `role:ops` one the same models (no effort). No Allowed files list counts as code. A hand start passes `--sensitive --role fullstack-dev`.

## Tiers

| Tier | Use it for | Roles |
| --- | --- | --- |
| Strong reasoning | Ambiguous decisions, specs, security, financial and PR review, Sales, UX/UAT | elon, architect-pm, secops-finops, qa-sdet, sales-marketing, ux-uat |
| Workhorse | Implementation, coordination, QA, release, support, drafts | fullstack-dev, release-manager, support-csm |
| Light | Clerical subtasks, docs only units, small scripts | chosen per task |

Pass `usage-gate.py pick --role <role>` flags to `orca orchestration worker-start`. Sessions are plain Claude until `/elon`, `/ceo` or `team`.

Raise one assignment a tier (never the whole role) for money, auth, tenancy or production, or after two failed attempts at a hard diagnosis (a payment PR's qa-sdet review runs Strong). Record why; no extra strike.

`size:L`, `P0` (`bug`), `fullstack-dev-strong` and builder `--tier strong` go Strong on attempt 1: Antigravity `gemini-4-neon-high`, then Claude Fable high, then Opus high (`--skip-model fable`), then queue (`P0` builds skip Workhorse even when `size:S` is also set). `architect-pm --tier strong` walks Claude `opus` high, then Antigravity `gemini-4-neon-high`, never Fable (#3216). `worker-startup.sh` refuses a Workhorse or Light model on a complex builder start (`size:L` or `P0`) while a Strong one is allowed, unless `--route-override REASON`. fleet-watch routes `size:L`, `P0` (`bug`), and `role:ops` with `size:L` this way, and starts `size:S`, unsized, then `size:L` within a priority (among `P0` issues, higher open `Blocked by:` downstream unblock count wins first). Rework of an unsized non-`P0` PR is Workhorse in round 1, Strong from round 2 (round 1 if PR or issue is `size:L` or `P0`, which also gets Strong `pr-review.sh` on `size:L`). On `P0` builds, directly affected consumer test and E2E seed files (`*.test.*`, `*.spec.*`, `*Tests.swift`, `*Test.kt`, `test_*.py`, `e2e/helpers/*`, `api/e2e/*`) are permitted alongside `Allowed files`; unlisted production source files stay strictly forbidden.

Claude by size (`docs/agents/team.md`, Size lanes): `size:L` Fable, then Opus; `size:M` Opus (`--tier medium`), then Sonnet (`--skip-model opus`); `size:S` and unlabelled take the preset (`fullstack-dev` Opus, Light `haiku`). Sensitive `size:L` takes Fable. `worker-startup.sh` refuses another model on a `size:M` Claude start while the pick is allowed. A start swapped off a signed out Antigravity host takes the pick's Claude model. A verifier stays a different model (`--avoid-model`).

## Different family review

qa-sdet: `pick --role qa-sdet --avoid-family <author family>`. Fable, Opus and Sonnet are one family; never the same agent and model.

Extra Fable review (Opus when Fable built) only for money transactions (payments, wallet movements, ledger postings) or a coordinator or user request, reason recorded on the issue or PR. QA and exact-head Checks stay required; when both pass, proceed.

## Worker flags by provider

| Tier | Claude | Antigravity |
| --- | --- | --- |
| Strong | `--agent claude --model opus --effort high` (`fable` high reserved for `--sensitive`, builder `--tier strong`, `secops-finops`, or explicit `--model fable`) | `--agent antigravity --model gemini-4-neon-high` (`tech-lead`: `gemini-helium-high`) |
| Workhorse | `--agent claude --model sonnet --effort medium` (`fullstack-dev`: `opus` medium) | `--agent antigravity --model gemini-helium-high` (`support-csm`: `gemini-4-neon-high`) |
| Light | `--agent claude --model haiku` | `--agent antigravity --model gemini-helium-high` |

No `--effort` for Antigravity. Compare `launch.requested` with `launch.effective` and report the effective model.

## Neon builds, Claude debugs

Neon takes broad, multi step Worktree jobs. Claude (Fable for hard cases, else Sonnet) takes terminal debugging: when Neon's pushed code stalls at `bun run build` or a CLI deploy, Neon commits and reports the failing command and output, and a Claude worker in that worktree fixes only the blocker, never rewriting Neon's feature code (`fullstack-dev-debug`: `sonnet` high, `fable` high, `opus` high). No other verifier family: report the gate blocked.

## Saving quota

- Small mechanical units (copy, one-file fixes) take the Light chain.
- Bounded docs take Antigravity `gemini-helium-high`, then Claude (Grok `grok-4.7` is omitted from automatic routing since 2026-12-26, #3055; Antigravity Gemini first since 2026-12-27, #3106). Broad or ambiguous docs (also translation, deploys, Playground walkthroughs) start on `--agent antigravity --model gemini-4-neon-high`; before merge, audit its file list and new i18n keys (Gemini reformats files and copies English into tw and jp).
- Sales copy, positioning, pricing, and analysis (`bot:sales-agent`), plus blind UX/mobile walks, UI mockups (`UI-MOCKUP: PASS`), and Playground 6-vertical demo-data audits (`ux-uat`), walk Antigravity `gemini-4-neon-high` first (fallback Claude Opus high). Neon high search grounding may supplement market research, competitor prices and Taiwan merchant lookups: a source URL per fact, spot checked by sales-marketing, else unused.
- Antigravity's Claude models have their own quota and are strictly a last resort after non Claude Antigravity Gemini models and direct Claude CLI (`antigravity/claude-*` is never offered when either is available): on a startup quota message take the next provider, no retry.

## Role files and worker launch

A role file's `model:` and `effort:` (its tier's Claude row) apply only to a Claude Code subagent or `claude --agent <role>`; `worker-start` workers ignore them, so set `--model` and `--effort` every time.

1. **Default:** the spec says "read `~/.claude/agents/<role>.md` first and follow it" (user level, on every host). `tools:` is not enforced, so check read only roles' (secops-finops, support-csm) diffs.
2. **Role enforced (untested):** `orca terminal create --worktree <worktree> --command "claude --agent <role>" --json`, then `worker-start --terminal <handle> --spec "<task spec>" --worktree <worktree> --json` (no `--model` or `--effort` with `--terminal`).

Never change the customer facing AI model catalog or billing to route agents.

## Commit, push and merge

`docs/agents/team.md`, Publication and Gated actions. Every worker spec states:

1. A PR owner commits at green checkpoints on its own branch and worktree, pushes only an explicit branch, and reports branch, worktree, `git diff main...HEAD --stat`, test counts, PR and `ship.sh` status in `worker_done`.
2. A verifier reads the worktree, posts with `~/dotfiles/script/post-verdict.sh` and repeats the Verdict line.
3. Land only with `~/dotfiles/script/ship.sh --repo owner/name --pr N` on a PASS Verdict at head; never raw `gh pr merge` or a hand merge. Merge on completion, release the verifier first, run one post-merge review on `main` (issue only for a real bug); remove a worktree only after merge.

Publish with `coordinator-publication.sh` (`--help`). Money rule or price acceptance and loosening a safety limit in hooks, `.claude/settings.json` or `bin/owner-approve.sh` wait for the owner.

## Starting a worker

`docs/agents/elon-dispatch.md`, Starting a worker.

## Watching a worker

`docs/agents/elon-dispatch.md`, Watching a worker.

## Fallback when a provider is unavailable

Follow the chain (verifiers skip the author's family). `worker-startup.sh` refuses `fullstack-dev` and Light on another agent unless `--route-override` (logged); sensitive starts pass `--sensitive`. On quota, rate limit, auth or outage: retry one transient error once, then `worker-start --task <id> --worktree <same> --agent <next>`, releasing the old worker only once proven stopped, or wait if the needed family resets before the deadline. Never review with the author's family or downgrade silently; record provider and model in the PR. Finish where the task landed.
