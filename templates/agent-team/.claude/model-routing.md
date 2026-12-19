# Model routing

fullstack-dev, qa-sdet and release-manager read `.agents/skills/orca-adapter/ORCA-ADAPTER.md` first; it never overrides provider policy here, and its usage, effort, token, strike, independent-review and publication gates still apply.

## Provider chains

Task-fit routing (#2372, #2398, #2439, #2509). Each start takes the first allowed entry of its chain; `usage-gate.py pick` enforces it and `~/.orca/presets.json` matches it. Keep bare role names in the first cell (`agent-team.sh` reads them for project pins).

| Role | Chain |
| --- | --- |
| fullstack-dev | Bounded non-sensitive (`--bounded`: `size:S`, `fullstack-dev-small`, docs, unit tests, single-domain CRUD with clear Allowed files): Grok `grok-4.7` when a `grok_hosts` slot is free, then Claude, then Antigravity. Broad non-sensitive (features and UI): Claude Opus (`--agent claude --model opus --effort medium`), then Antigravity `gemini-4-neon-medium`, then Grok `grok-4.7` with a free `grok_hosts` slot, then queue. Sensitive (`--sensitive`: payments, wallet, ledger, sign-in and permissions, schema changes, Traditional Chinese UI, or two Antigravity failures; preset `fullstack-dev-sensitive`): Claude Opus high (`--agent claude --model opus --effort high`), then Antigravity `gemini-4-neon-high`, never Grok. Strong or `size:L` (`--tier strong`, below): Claude Fable high, then Opus high, then Antigravity `gemini-4-neon-high`, never Grok |
| Light | With `--bounded`: Grok `grok-4.7` when a slot is free, then Claude Haiku (`--agent claude --model haiku`), then Antigravity `gemini-3.8-flash-medium`. Without: Haiku, then Flash |
| elon | Antigravity `gemini-4-neon-high`, then Claude Fable medium, then Opus medium, never Grok (#2357) |
| architect-pm | Claude, then Antigravity, never Grok |
| secops-finops | Claude, then Antigravity, never Grok |
| sales-marketing | Claude Opus high (`--agent claude --model opus --effort high`), then Antigravity `gemini-4-neon-high`, then queue. Never Sonnet, Haiku, a Light or medium model, or Grok; `usage-gate.py` drops any other entry, even from a project preset (owner 2026-12-19, #2672) |
| qa-sdet | The verifier table below (also `reviewer`, `pr-review.sh`) |
| Every other role | Claude, then Antigravity, then Grok `grok-4.7` (`release-manager` host SSH stays on Claude) |

`--sensitive` and Strong units ignore `--bounded`. Complex debugging takes Claude (`fullstack-dev-debug`). A builder takes Antigravity only when Claude is blocked. A grill, root cause or audit worker passes `--avoid-family <coordinator family>` (`--avoid-family gemini` while `elon` is on Neon). Host caps alone decide how many run. Antigravity runs without the Claude hooks and `settings.json` deny list: the `AGENTS.md` strike rule guards it.

Grok (`--agent grok --model grok-4.7`) has no usage API: its gate is at most 2 live grok workers per host (`GROK_MAX_LIVE`, #2539, a bounded builder and a verifier together), read from Orca worker state. `worker-startup.sh --agent grok --on <environment>` starts only on a `grok_hosts` host. When every allowed provider is blocked, `usage-gate.py pick` reports a queue result (`queue: true` in `--json`, exit 3) and the batch waits for the earliest reset.

Verifier table (owner 2026-11-21, #1305, one lookup in `usage-gate.py`; #2640). `--no-ui` (no UI file) puts Grok first for `qa-sdet` and cold review (`pr-review.sh`); a Grok builder never gets Grok:

| Builder family | Verifiers, in order | When all are blocked |
| --- | --- | --- |
| Claude | Grok (`grok-4.7`, UI or not, while the host has under 2 live grok workers and no 402 or weekly limit; for `qa-sdet` the target host is in `grok_hosts`), then Antigravity (`gemini-4-neon-high`) | A different Claude model, tagged `same-family-different-model` |
| Antigravity | Claude (`fable` high, then `opus` high), then Grok; with `--no-ui`: Grok, then Claude. Last in both: Antigravity's Claude pool (`--agent antigravity --model claude-opus-5-5-high`, then `claude-sonnet-5-5-high`; #2700) | Queue (`queue: true`, exit 3) until the earliest reset |
| Grok | Claude. Never Grok | Queue until Claude resets |

`secops-finops` audits use Claude and Antigravity (chain rows: never Grok).

Units that change only docs, or one small script (about 100 changed lines or less, one script plus its test, nothing touching money, sign in, hooks, merge or deploy gates), run on the Light tier.

dotfiles code builds (#2703, owner 2026-12-19): a `dotfiles` unit that changes any file other than Markdown never takes Sonnet, Haiku or Grok, however small. It takes Claude Opus high, then Antigravity `gemini-4-neon-high` (`size:L` keeps the Strong chain). This overrides the small script rule above; docs only units keep the Light tier. fleet-watch starts such a builder or rework with `--sensitive`, titles a `size:S` one `fullstack-dev`, and gives a `role:ops` one the same models (that start passes no effort). A builder issue with no Allowed files list counts as code. A start by hand passes `--sensitive` with `--role fullstack-dev`.

Coordinator effort (#2357, #2499): `--agent antigravity --model gemini-4-neon-high`, then `--agent claude --model fable --effort medium`, then Opus medium. Verify a running session's effective model and effort separately from presets.

## Tiers

| Tier | Use it for | Roles |
| --- | --- | --- |
| Strong reasoning | Ambiguous decisions, specs, security, financial and PR review, Sales | elon, architect-pm, secops-finops, qa-sdet, sales-marketing |
| Workhorse | Implementation, coordination, QA, release, support, drafts | fullstack-dev, release-manager, support-csm |
| Light | Clerical subtasks (formatting, extraction, changelog fragment lines), docs only units, and small scripts | none by default, chosen per task |

Pass the flags of `python3 ~/dotfiles/script/usage-gate.py pick --role <role>` (for `fullstack-dev`, `release-manager`, `qa-sdet`, `sales-marketing` and Light work) to `orca orchestration worker-start`. A session is plain Claude Code until the user calls `/elon`, `/ceo` or the `team` launcher; the coordinator then follows `elon.md`.

Raise one assignment a tier, never the whole role, when it touches money, auth, tenancy or production, or after two failed attempts at a hard diagnosis (a payment PR's qa-sdet review runs Strong). Record why; a higher tier grants no extra strike.

Complex units go Strong (#1396): `size:L`, the `fullstack-dev-strong` preset or `--tier strong`. `python3 ~/dotfiles/script/usage-gate.py pick --role <role> --tier strong` returns `--agent claude --model fable --effort high`, then `--agent claude --model opus --effort high` (`--skip-model fable`), then `--agent antigravity --model gemini-4-neon-high`, then queue. `worker-startup.sh` refuses a Workhorse or Light model on a complex builder start while a Strong one is allowed, unless `--route-override REASON`. fleet-watch routes `size:L` (and `role:ops` with `size:L`) this way. Rework of an unsized PR stays Workhorse in round 1 and goes Strong from round 2 (round 1 when the PR or its closing issue is `size:L`, which also gets Strong review in `pr-review.sh`). Within a priority fleet-watch starts `size:S`, then unsized, then `size:L`.

Claude model by size (#2499; lanes in `team.md`, Size lanes): `size:L` Fable, then Opus; `size:M` Opus (`usage-gate.py pick --role fullstack-dev --tier medium`), then Sonnet (`--skip-model opus`); `size:S` and unlabelled take the preset (Opus for `fullstack-dev`, `haiku` for Light). Sensitive takes Opus high, but sensitive `size:L` takes Fable (#2509). `worker-startup.sh` refuses a `size:M` Claude start on another model while the pick is allowed; `--tier medium` asks the same pick for an unlabelled issue. A start swapped off a signed out Antigravity host takes the pick's Claude model. A verifier stays a different model (`--avoid-model`).

## Different family review

qa-sdet picks with `usage-gate.py pick --role qa-sdet --avoid-family <author family>` (blocked cases: verifier table). Fable, Opus and Sonnet are one family; never the same agent and model.

Extra Strong / Claude Fable cross review (Opus when Fable built the PR) only for money transactions (payments, wallet movements, ledger postings) or on an explicit coordinator or user request for that issue, recorded with its reason on the issue or PR. Auth, schema, tenant isolation, gate scripts, diff size, uncertainty and a model fallback do not require it, nor does ordinary QA need Fable. Independent QA and exact-head Checks stay required; when both pass, the lead proceeds.

## Worker flags by provider

Pass these on every `worker-start` (ids from `claude --help` and `agy models`; re-check on drift). Antigravity also runs on remote hosts (`--on <host>`); a signed out agy host gets Claude.

| Tier | Claude | Antigravity |
| --- | --- | --- |
| Strong | `--agent claude --model fable --effort high` (then `opus` high; `sales-marketing`: `opus` high only, #2672) | `--agent antigravity --model gemini-4-neon-high` |
| Workhorse | `--agent claude --model sonnet --effort medium` (`fullstack-dev`: `opus` medium, #2509) | `--agent antigravity --model gemini-4-neon-medium` |
| Light | `--agent claude --model haiku` | `--agent antigravity --model gemini-3.8-flash-medium` |

Antigravity puts the effort in the model id (no `--effort`); `gemini-4-neon` is the Gemini family. After each start, compare `launch.requested` with `launch.effective` in the receipt and report the effective model.

## Neon builds, Claude debugs

- Neon (`--agent antigravity --model gemini-4-neon-high` or `-medium`) takes broad, multi step Worktree jobs: high throughput, multimodal input, wide generation of base code and unit tests.
- Claude (Fable 5.2 for hard cases, Sonnet 5.5 otherwise) takes terminal debugging: when Neon's pushed code stalls at `bun run build` or a CLI deploy step, Neon commits and reports the failing command and output, and a Claude worker in the same worktree fixes only what blocks it, never rewriting Neon's feature code. Preset `fullstack-dev-debug` (Claude `sonnet` high, then `fable` high, then `opus` high).
- Verifier: the verifier table (a Grok author: `usage-gate.py pick --avoid-family grok`). No other family available: report gate blocked.

## Saving quota

- Small mechanical units (copy, substitutions, one-file fixes) take the Light chain and send `worker_done` like any other.
- Bounded docs take `--agent grok --model grok-4.7` when a `grok_hosts` slot is free, then Claude, then Antigravity. Broad or ambiguous docs (also translation, deploys, Playground walkthroughs) start on `--agent antigravity --model gemini-4-neon-high` (check its pool with `--provider antigravity --model <id>`). Before merge, audit a Gemini worker's file list and new i18n keys: it reformats files and copies English into tw and jp.
- Sales: Claude Opus high, never Sonnet or Light, for Traditional Chinese copy, positioning, outreach, UX and onboarding reviews, pricing strategy, data analysis and `ui-walk-mobile` (owner 2026-12-19, #2672). Market web search grounding may supplement it: market research, competitor prices and Taiwan merchant lookups on Neon high (search grounding), with a source URL for every fact, spot checked by sales-marketing (no source, not used).
- Antigravity's Claude models have their own quota that can run out for days: on a startup quota message, fall back to the next provider; do not retry.

## Role files and worker launch

A role file's `model:` and `effort:` (kept equal to the Claude row for its tier) apply only to a Claude Code subagent or `claude --agent <role>`; a `worker-start --agent ... --model ...` worker ignores them, so set `--model` and `--effort` on every `worker-start`.

1. **Default:** the spec says "read `<repo root>/.claude/agents/<role>.md` first and follow it" (absolute path, main checkout). `tools:` is then not enforced, so a read only role (secops-finops, support-csm) is held only by its Never section: check its diff.
2. **Claude with the role enforced (optional, untested):** `orca terminal create --worktree <worktree> --command "claude --agent <role>" --json`, then `orca orchestration worker-start --terminal <handle> --spec "<task spec>" --worktree <worktree> --json` (frontmatter sets model, effort, tools, skills; `--model` and `--effort` cannot be combined with `--terminal`).

A model named in documentation is not proof this account can run it: check the selector. Never change the customer facing AI model catalog or billing settings to route development agents.

## Commit, push and merge

Publication authority (#986): the PR owner carries its PR to merge under `~/dotfiles/templates/agent-team/docs/agents/team.md`, rule Publication. Every worker spec states rules 1, 2 and 6.

1. A PR owner commits on its own branch and worktree at each green checkpoint, pushes only an explicit branch, merges only under rule 6. Its `worker_done` reports the branch, worktree path, `git diff main...HEAD --stat`, test counts, the pushed PR and its `ship.sh` merge status.
2. A verifier reads the worker's worktree locally and posts its Verdict with `~/dotfiles/script/post-verdict.sh`; its `worker_done` repeats the Verdict line.
3. The PR owner pushes and opens the PR, for example with `~/dotfiles/script/coordinator-publication.sh --repo owner/name --branch <engineering-branch> --body-file <path>` (optional `--title`, `--worktree`): it refuses `main`, `staging`, `production`, force pushes and tracked secret `.env` files, never derives the branch from upstream, wants three `## Verification` bullets (no Test plan or tool credit) and one `Closes` per line, tries at most 3 times, and writes a resume receipt. Money rule or price acceptance, and a `.claude/hooks/`, `.claude/settings.json` or `bin/owner-approve.sh` change that loosens a safety limit, wait for owner approval through the coordinator. Remove a worktree only after its PR merged.
4. The release manager pushes only `staging` and `production`; production after the Playground regression while production holds only test data, and with the owner's approval once a real store is live.
5. Merge on completion: once required reviews and checks pass, merge under rule 6; never hold a finished branch for another round. Release the verifier first, then run one post-merge review on `main` and file an issue only for a real bug (`team.md`, Work rules 1 and 5).
6. **PR owner lands PRs (#986):** only with `~/dotfiles/script/ship.sh --repo owner/name --pr N` on a PASS Verdict at the current head. The coordinator does not merge by hand; raw `gh pr merge` stays forbidden.

## Starting a worker

Host ssh work routes to a Claude worker. **Usage gate (never run out of AI usage)**, before every `worker-start`:

- Pick: `~/dotfiles/script/usage-gate.py pick --role <role>` takes the chain's first allowed entry; headroom never reorders it, and pace only ranks builder picks (a pool under 5 points per day goes last). Strong roles other than `qa-sdet` never receive Grok. `worker-startup.sh` runs `pick` after placement with `--host <placed host>` and the task-fit flags. A verifier adds `--avoid-family <author family>`, a grill or analysis worker `--avoid-family <coordinator family>`.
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

1. Heartbeats do not prove progress. Wait in slices of at most 15 minutes (`orca orchestration check --run <child> --wait --types worker_done,escalation,status,question,decision_gate --timeout-ms 900000`; never poll `worker-list`, `check --terminal`, grep or sleep loops); after each wake or empty slice run `~/.claude/skills/orca-team/worker-watch.sh <run_id>`. Exit 4 names a worker that is STOPPED (provider limit, "Context limit reached", network), IDLE, BLOCKED_DIALOG (trust prompt), BLOCKED_APPROVAL (approve or deny at once) or LOW_CONTEXT (ctx 80% or more). On IDLE or network STOPPED send the `orca-team` resume line at once: `orca terminal send --terminal <handle> --text "Resume the assigned task and report its outcome." --enter`.
2. Heartbeats and "Setup succeeded" need only an ack. Report to the user only `worker_done`, an escalation, a question or a stopped worker. A completed dispatch rejects messages (`dispatch_inactive`): send a new dispatch.
3. On a provider limit, keep the worktree, check fresh usage and process state, and move the same Task to a provider with headroom only after positive exit evidence; a notice or `stop_unknown` alone never authorizes abandon or a duplicate launch.
4. Every spec says: at about 80% context or the worker budget warning (120 turns), commit (never push) and send `worker_done --outcome failed` with "context exhausted" and a "what is left" list written with the `handoff` skill (`~/.agents/skills/handoff/SKILL.md`), and never start a big step past that point. On LOW_CONTEXT, request it; start a successor only after settlement or proven exit.
5. A deploy or release-manager worker gets 10 minute slices and steps, except the development pass regression suite (up to 20 minutes; the Ten minute limit in the deploy skill). No new screen output means stuck: stop the hung process, restart or report; never keep waiting on a deploy.
6. **Superseded dispatch:** inspect both dispatches and their exact resources; settle the old attempt natively only on positive process-state and settlement evidence; preserve resources still used by the replacement; record it before the next status report. A shipped replacement does not prove the old one exited.
7. When the provider that gives the verifier a different family is out, wait for its reset if it lands before the deadline. Never review with the author's family.
8. **Bounded runtime:** dev servers and long suites run in the background (log path and owned PID recorded), each wait bounded (`timeout 600` or the tool timeout), never bare `tail -f` or an unbounded loop. On timeout inspect progress and stop only processes the worker owns, never shared servers.
9. **Reaching a running worker:** `~/dotfiles/script/orca-reply.sh --to <handle> --id <msg id> --body "<text>"` (`--subject "<s>"` in place of `--id` for a new message; a bare `orca orchestration reply` leaves an idle session asleep), or send to `dispatch:<id>`; a plain `send` to a terminal handle can land in a mailbox nobody reads. Within 2 minutes `orca terminal read --terminal <handle> --screen` must show it acting; if not, resend with `orca terminal send --terminal <handle> --text "<message>" --enter`.

## Fallback when a provider is unavailable

Order: the start's chain (Provider chains); a verifier skips the author's family. `worker-startup.sh` refuses `fullstack-dev` and light-tier roles on any agent but the one pick returns, unless `--route-override` gives a reason (logged). A sensitive start passes `--sensitive` (fleet-watch does for a sensitive issue). Pass `orca orchestration worker-start --agent <provider> --model <id> --effort <level>` with the tier's model (strongest, mid-size or fastest); check ids with `orca orchestration worker-start --help` and the tool's selector.

1. **Unavailable:** quota exhausted, a rate limit outlasting the task, an auth error, or an outage. Retry one transient error once and stay put.
2. **Switch:** `orca orchestration worker-start --task <task_id> --worktree <same worktree> --agent <next provider> --model <id> --effort <level> --json`; release the failed worker only once proven stopped. An unsupervised transfer uses the `orca-cli` handoff.
3. **Never downgrade silently:** report any model fallback. It adds no mandatory Strong verifier.
4. **Hooks run only in Claude Code;** elsewhere the strike rule in `AGENTS.md` is the only guard.
5. **Finish the task where it landed;** the next starts on the preferred provider.
6. **Record the runner** (provider and model) in the PR description.
