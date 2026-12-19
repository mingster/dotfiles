# Model routing

`.agents/skills/orca-adapter/ORCA-ADAPTER.md` gates apply but never override provider policy here.

## Provider chains

A start takes the first allowed entry (`usage-gate.py pick`; `~/.orca/presets.json` matches). Keep bare role names in cell one (`agent-team.sh`).

| Role | Chain |
| --- | --- |
| fullstack-dev | Bounded non-sensitive (`--bounded`: `size:S`, `fullstack-dev-small`, docs, unit tests, single-domain CRUD with clear Allowed files): Grok `grok-4.7` when a `grok_hosts` slot is free, then Claude, then Antigravity. Broad non-sensitive (features, UI): Claude Opus medium, then Antigravity `gemini-4-neon-medium`, then Grok with a free slot, then queue. Sensitive (`--sensitive`: payments, wallet, ledger, sign-in and permissions, schema changes, Traditional Chinese UI, or two Antigravity failures; preset `fullstack-dev-sensitive`): Claude Opus high, then Antigravity `gemini-4-neon-high`, never Grok. Strong or `size:L`: see Tiers, never Grok |
| Light | With `--bounded`: Grok `grok-4.7` when a slot is free, then Claude `haiku`, then Antigravity `gemini-3.8-flash-medium`. Without: Haiku, then Flash |
| elon | Antigravity `gemini-4-neon-high`, then Claude Fable medium, then Opus medium, never Grok (verify its effective model and effort) |
| architect-pm | Claude, then Antigravity, never Grok |
| secops-finops | Claude, then Antigravity, never Grok |
| sales-marketing | Claude Opus high, then Antigravity `gemini-4-neon-high`, then queue. Never Sonnet, Haiku, a Light or medium model, or Grok; `usage-gate.py` drops others, even from a project preset |
| qa-sdet | The verifier table below (also `reviewer`, `pr-review.sh`) |
| Every other role | Claude, then Antigravity, then Grok `grok-4.7` (`release-manager` host SSH stays on Claude) |

`--sensitive` and Strong ignore `--bounded`. Complex debugging takes Claude (`fullstack-dev-debug`). A builder takes Antigravity only when Claude is blocked. Grill and audit workers pass `--avoid-family <coordinator family>`. Host caps set how many run. Antigravity has no Claude hooks or deny list: the `AGENTS.md` strike rule guards it.

Grok (`--agent grok --model grok-4.7`) has no usage API: 2 live grok workers per host (`GROK_MAX_LIVE`); `--on` needs a `grok_hosts` host. With every allowed provider blocked, `pick` queues (`queue: true`, exit 3) until the earliest reset.

Verifier table (one lookup in `usage-gate.py`). `--no-ui` (no UI file) puts Grok first for `qa-sdet` and cold review (`pr-review.sh`); a Grok builder never gets Grok:

| Builder family | Verifiers, in order | When all are blocked |
| --- | --- | --- |
| Claude | Grok (`grok-4.7`, while the host has under 2 live grok workers and no 402 or weekly limit; `qa-sdet` needs a `grok_hosts` host), then Antigravity (`gemini-4-neon-high`) | A different Claude model, tagged `same-family-different-model` |
| Antigravity | Claude (`fable` high, then `opus` high), then Grok; with `--no-ui`: Grok, then Claude. Last in both: Antigravity's Claude pool (`--agent antigravity --model claude-opus-5-5-high`, then `claude-sonnet-5-5-high`) | Queue until the earliest reset |
| Grok | Claude. Never Grok | Queue until Claude resets |

Docs only units and one small script (about 100 changed lines, one script plus test, nothing touching money, sign in, hooks, merge or deploy gates), run on Light.

dotfiles code builds (#2703): a `dotfiles` unit changing any non-Markdown file never takes Sonnet, Haiku or Grok, however small, overriding the small script rule: Claude Opus high, then Antigravity `gemini-4-neon-high` (`size:L`: Strong chain).  fleet-watch starts such a builder or rework with `--sensitive`, titles a `size:S` one `fullstack-dev`, gives a `role:ops` one the same models (no effort). No Allowed files list counts as code. A hand start passes `--sensitive --role fullstack-dev`.

## Tiers

| Tier | Use it for | Roles |
| --- | --- | --- |
| Strong reasoning | Ambiguous decisions, specs, security, financial and PR review, Sales | elon, architect-pm, secops-finops, qa-sdet, sales-marketing |
| Workhorse | Implementation, coordination, QA, release, support, drafts | fullstack-dev, release-manager, support-csm |
| Light | Clerical subtasks, docs only units, small scripts | chosen per task |

Pass `usage-gate.py pick --role <role>` flags to `orca orchestration worker-start`. Sessions are plain Claude until `/elon`, `/ceo` or `team`.

Raise one assignment a tier (never the whole role) for money, auth, tenancy or production, or after two failed attempts at a hard diagnosis (a payment PR's qa-sdet review runs Strong). Record why; no extra strike.

`size:L`, `fullstack-dev-strong` and `--tier strong` go Strong: Fable high, then Opus high (`--skip-model fable`), then Antigravity `gemini-4-neon-high`, then queue. `worker-startup.sh` refuses a Workhorse or Light model on a complex builder start while a Strong one is allowed, unless `--route-override REASON`. fleet-watch routes `size:L` (also `role:ops`) this way, and starts `size:S`, unsized, then `size:L` within a priority. Rework of an unsized PR is Workhorse in round 1, Strong from round 2 (round 1 if PR or issue is `size:L`, which also gets Strong `pr-review.sh`).

Claude by size (`docs/agents/team.md`, Size lanes): `size:L` Fable, then Opus; `size:M` Opus (`--tier medium`), then Sonnet (`--skip-model opus`); `size:S` and unlabelled take the preset (`fullstack-dev` Opus, Light `haiku`). Sensitive `size:L` takes Fable. `worker-startup.sh` refuses another model on a `size:M` Claude start while the pick is allowed. A start swapped off a signed out Antigravity host takes the pick's Claude model. A verifier stays a different model (`--avoid-model`).

## Different family review

qa-sdet: `pick --role qa-sdet --avoid-family <author family>`. Fable, Opus and Sonnet are one family; never the same agent and model.

Extra Fable review (Opus when Fable built) only for money transactions (payments, wallet movements, ledger postings) or a coordinator or user request, reason recorded on the issue or PR. QA and exact-head Checks stay required; when both pass, proceed.

## Worker flags by provider

Pass on every `worker-start`.

| Tier | Claude | Antigravity |
| --- | --- | --- |
| Strong | `--agent claude --model fable --effort high` (then `opus` high; `sales-marketing`: `opus` high only) | `--agent antigravity --model gemini-4-neon-high` |
| Workhorse | `--agent claude --model sonnet --effort medium` (`fullstack-dev`: `opus` medium) | `--agent antigravity --model gemini-4-neon-medium` |
| Light | `--agent claude --model haiku` | `--agent antigravity --model gemini-3.8-flash-medium` |

No `--effort` for Antigravity. Compare `launch.requested` with `launch.effective` and report the effective model.

## Neon builds, Claude debugs

Neon takes broad, multi step Worktree jobs. Claude (Fable for hard cases, else Sonnet) takes terminal debugging: when Neon's pushed code stalls at `bun run build` or a CLI deploy, Neon commits and reports the failing command and output, and a Claude worker in that worktree fixes only the blocker, never rewriting Neon's feature code (`fullstack-dev-debug`: `sonnet` high, `fable` high, `opus` high). No other verifier family: report the gate blocked.

## Saving quota

- Small mechanical units (copy, one-file fixes) take the Light chain.
- Bounded docs take `--agent grok --model grok-4.7` when a `grok_hosts` slot is free, then Claude, then Antigravity. Broad or ambiguous docs (also translation, deploys, Playground walkthroughs) start on `--agent antigravity --model gemini-4-neon-high`; before merge, audit its file list and new i18n keys (Gemini reformats files and copies English into tw and jp).
- Sales copy, reviews, pricing and analysis stay Opus high. Neon high search grounding may supplement market research, competitor prices and Taiwan merchant lookups: a source URL per fact, spot checked by sales-marketing, else unused.
- Antigravity's Claude models have own quota: on a startup quota message take the next provider, no retry.

## Role files and worker launch

A role file's `model:` and `effort:` (its tier's Claude row) apply only to a Claude Code subagent or `claude --agent <role>`; `worker-start` workers ignore them, so set `--model` and `--effort` every time.

1. **Default:** the spec says "read `<repo root>/.claude/agents/<role>.md` first and follow it" (absolute path, main checkout). `tools:` is not enforced, so check read only roles' (secops-finops, support-csm) diffs.
2. **Role enforced (untested):** `orca terminal create --worktree <worktree> --command "claude --agent <role>" --json`, then `worker-start --terminal <handle> --spec "<task spec>" --worktree <worktree> --json` (no `--model` or `--effort` with `--terminal`).

Never change the customer facing AI model catalog or billing to route agents.

## Commit, push and merge

`docs/agents/team.md`, Publication and Gated actions. Every worker spec states:

1. A PR owner commits at green checkpoints on its own branch and worktree, pushes only an explicit branch, and reports branch, worktree, `git diff main...HEAD --stat`, test counts, PR and `ship.sh` status in `worker_done`.
2. A verifier reads the worktree, posts with `~/dotfiles/script/post-verdict.sh` and repeats the Verdict line.
3. Land only with `~/dotfiles/script/ship.sh --repo owner/name --pr N` on a PASS Verdict at head; never raw `gh pr merge` or a hand merge. Merge on completion, release the verifier first, run one post-merge review on `main` (issue only for a real bug); remove a worktree only after merge.

Publish with `coordinator-publication.sh` (`--help`). Money rule or price acceptance and loosening a safety limit in hooks, `.claude/settings.json` or `bin/owner-approve.sh` wait for the owner.

## Starting a worker

`docs/agents/elon-dispatch.md`, Dispatch, plus:

- `pick` before every `worker-start` (pace only ranks builder picks). Only `qa-sdet` among Strong roles gets Grok.
- `usage-gate.py check --provider <p>`: exit 3 blocks only at the weekly ceiling (Claude 99%, Antigravity 95% for `--role elon`, else 90%); 4 is `unknown` (continue, report). `pauses` in `usage-gate.config.json` block until their date. Never raise a ceiling without Mingster. `USAGE_GATE_OVERRIDE='<reason>'` never bypasses it. Report resets.
- Write a brief in its own Bash call, spawn in the next.
- Host ssh work routes to Claude. Browser work needs `--force-host chrome-dev|line-desktop|host-file`. Another host: `bun-pin-check.sh <host> <repo>`, then `--on` with `--base-branch origin/main --setup run`.
- Title `#<issue>|<role>[|text]` (verifier: PR number) via `--task-title`; `--worktree new-child` from a worktree with `.claude/agents`, never `--no-parent`.
- Within 2 minutes run `worker-start-check.sh <dispatch>`; record effective model, Dispatch ID and host. On `outcome_unknown`, retry only on positive process-state evidence.
- After a settled report, `worker-pane-close.sh --release <dispatch_id>`. Task completion never authorizes deleting source.

## Watching a worker

`docs/agents/coordinator-operations.md`, Wake loop; `docs/agents/team.md`, Wait limits; plus:

- Wait in 15 minute slices (`orca orchestration check --run <run> --wait --types worker_done,escalation,status,question,decision_gate --timeout-ms 900000`), never poll; then `worker-watch.sh <run_id>` (exit 4: STOPPED, IDLE, BLOCKED_DIALOG, BLOCKED_APPROVAL: decide at once, LOW_CONTEXT). On IDLE or network STOPPED `terminal send` "Resume the assigned task and report its outcome." with `--enter`.
- Tell the user only `worker_done`, escalations, questions, stopped workers. A completed dispatch rejects messages: send a new one.
- Every spec says: at about 80% context or the 120 turn warning, commit (never push) and send `worker_done --outcome failed` "context exhausted" with what is left (`~/.agents/skills/handoff/SKILL.md`). Start a successor only after settlement or proven exit.
- Deploy workers get 10 minute slices (development pass regression: 20); silence means stuck: restart or report.
- A superseded dispatch or provider limit is settled or replaced only on positive process and settlement evidence (`stop_unknown` is none); keep resources in use. Long suites run in the background with a timeout; stop only your own processes, never shared servers.
- Reach a running worker with `orca-reply.sh --to <handle> --id <msg id> --body "<text>"` and confirm it acts within 2 minutes.

## Fallback when a provider is unavailable

Follow the chain (verifiers skip the author's family). `worker-startup.sh` refuses `fullstack-dev` and Light on another agent unless `--route-override` (logged); sensitive starts pass `--sensitive`. On quota, rate limit, auth or outage: retry one transient error once, then `worker-start --task <id> --worktree <same> --agent <next>`, releasing the old worker only once proven stopped, or wait if the needed family resets before the deadline. Never review with the author's family or downgrade silently; record provider and model in the PR.
