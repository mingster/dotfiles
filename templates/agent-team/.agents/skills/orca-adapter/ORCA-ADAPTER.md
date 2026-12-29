# Pstack in Orca

Thin layer over pstack's `poteto-mode`. Principles, playbook steps and the playbook catalog live there; read them from `.agents/skills/poteto-mode/` and do not restate them here. This file holds only tool mappings, the allowlist and gates. Our gates win on conflict. The pin and license are in `~/dotfiles/templates/agent-team/docs/agents/pstack-attribution.md`. No plugin install, automatic update or Cursor cloud execution.

Playbook `<name>` resolves to `playbooks/<name>.md` next to this adapter when it exists (an Orca overlay: read the shared playbook first, then the overlay), else the shared `poteto-mode/playbooks/<name>.md`.

## Gates

- Project instructions, the assigned brief, standing authority, token budget, the strike rule and user approval gates override every upstream autonomy instruction. A playbook never widens scope or changes their numbers.
- The coordinator is the user's only contact; workers ask the coordinator. The PR owner pushes its branch and merges it with `~/dotfiles/script/ship.sh` on a passing non-author Verdict (owner 2026-11-13, #986). No external message because a playbook suggests one.
- Read `.claude/model-routing.md` and run `~/dotfiles/script/usage-gate.py` as it prescribes before dispatch or a provider change. One gate governs every provider. A depleted provider never authorizes on-demand spending or a bypassed gate.
- Implementation workers walk Antigravity Gemini first, then Claude, never Grok (owner 2026-12-26 #3055, 2026-12-27 #3106): standard, bounded, medium and light builds take Antigravity `gemini-helium-high`, then Claude (`opus` medium, or `haiku` for Light); `--sensitive` (payments, wallet, ledger, sign-in and permissions, database schema changes, Traditional Chinese UI, or two Antigravity failures) takes Antigravity `gemini-4-neon-high`, then Claude Opus high; builder `--tier strong` (`size:L`) takes Antigravity `gemini-4-neon-high`, then Claude Fable high, then Opus high. Routine `architect-pm` walks Antigravity `gemini-4-neon-high`, then Claude Opus high (never Fable), and `architect-pm --tier strong` walks Claude Opus high, then Antigravity `gemini-4-neon-high` (owner 2026-12-29, #3216). The verifier is from a different model family than the author; which family verifies comes from the verifier table in `.claude/model-routing.md`: a Claude author gets Antigravity `gemini-4-neon-high` (never Grok), an Antigravity author gets Claude (`opus` high ahead of `fable` high by default, `--sensitive` escalates `fable` high ahead of `opus` high, Antigravity Claude pool strictly as last resort), and a Grok author gets Claude, then Antigravity Gemini. Grill, root-cause analysis and audit workers run on a different model family than the coordinator and than the authors of the work under review. Upstream model slugs and `high`/`xhigh` tiers map through `.claude/model-routing.md`; they are never literal CLI arguments.
- A fallback without the needed machine or independent model family reports that gate blocked. A skipped or blocked check is not a pass. Source tests never stand in for a browser, device, provider, host or deployment check.
- Keep review, security, money, tenancy, exact-head and release evidence requirements. Production (and a production rollback) needs the owner's go relayed by the coordinator once a real store is live; before that it runs after the Playground regression passes.
- A verifier never becomes a production-code fixer without a new assignment.
- Standing role gates belong to kickoff (`poteto-mode/worker.md` is injected on line 1 of non-muggle kickoffs alongside the role file) rather than being repeated in per-task specs.
- Keep PR bodies concise at 40 to 60 lines; put long evidence logs, run histories and large tables in PR comments (or linked files).
- Open a Ready PR for normal `ready-for-agent` tasks; open a Draft PR only for unsupervised external-report repros.

## Tool mappings

| Upstream concept | Orca execution |
| --- | --- |
| Subagent, `Task`, cloud subagent, `poteto-agent` | A supervised Orca worker with a complete local brief, started per `.claude/model-routing.md`. No cloud worker. |
| Agent prompt | Role, unit, worktree and cwd, file allowlist, evidence and predicate, exact checks, budget and escalation gates, the role's Standing authority verbatim, and absolute paths to this adapter, `poteto-mode` and the selected leaf skills. |
| Agent result | `worker_done` with matching task and dispatch IDs, evidence, the pushed head and PR, and remaining gates (the PR owner merges it with `ship.sh`). A terminal message alone does not settle a dispatch. Before `worker_done`, run `orca worktree set --worktree active --workspace-status in-review` (add `--environment <env>` on another fleet host). |
| PR watch, `watch-pr` | Not used. The PR owner publishes and merges through `~/dotfiles/script/ship.sh` (`team.md`, Publication). |
| Stall detection | `~/dotfiles/.agents/skills/orca-team/worker-watch.sh`. |
| Heavy or live work | `~/dotfiles/script/heavy-gate.sh`. |
| `/visualize` | Not vendored; use Mermaid. |

## Allowlist

Read a skill before using it. Anything not listed here is not available: skip it and say what was omitted.

| Item | Use |
| --- | --- |
| pstack skills under `.agents/skills/` and their `principle-*` leaves | As written, under the gates above. |
| `poteto-mode/scripts/worktree-audit.sh`, `show-me-your-work/scripts/log.sh` | As written. |
| `poteto-mode/scripts/watch-pr` | Not allowed. |
| `deslop`, `verify-this`, `check-compiler-errors`, `get-pr-comments`, `workflow-from-chats`, `fix-merge-conflicts` | As written. |
| `loop-on-ci` | Fixes on the worker's own branch only. |
| `ci-watcher` agent (`vendor/cursor-team-kit/agents/ci-watcher.md`) | As written. |
| `control-ui`, `control-cli` | Browsers follow the `AGENTS.md` split: Orca embedded browser for local preview, `agent-browser --session` for QA, Chrome Dev on 9223 only under the `AGENTS.md` rule for test agents on the coordinator host, Playwright only for a project's own test suites. Heavy work through `heavy-gate.sh`. |
| `make-pr-easy-to-review` | Agent branches: Reviewer Guidance only (no History Cleanup, interactive rebase or force push; `ship.sh` squash-merges); human PRs: full skill. |
| `what-did-i-get-done` | Merged team commits of all active repos. |
| `thermo-nuclear-code-quality-review` | `needs-redesign` and weekly scan only; never blocks a PR. |
| `new-branch-and-pr`, `review-and-ship` | Not allowed. |
| Local team skills (`elon`, `ceo`, `deploy`, `grill-backlog`, `team-audit`) | As their own `SKILL.md` says. |

## Session skills

- `recall` then `ketchup` run at every coordinator session start and handoff, read only: no code change, dispatch or message during the catch up. A source we do not have is skipped and named.
- `show-me-your-work`: each user approval is one row in `~/.cache/agent-team/decisions.tsv` (outside git) naming the exact head sha it covers. A new head needs a new row before a gated merge. Cross model review with only Claude available is reported blocked, never self reviewed.
- `correct`: the rule table lives in `~/dotfiles/templates/agent-team/docs/agents/team.md`, never in `AGENTS.md`. A hook or protected path change merges on a passing non-author Verdict with the coordinator's approval; it needs the owner only when it loosens a safety limit (`team.md`, Role changes).
- Daily program: when the `daily-program-1900` automation wakes the coordinator, run `~/dotfiles/templates/agent-team/docs/agents/daily-run.md` as the kickoff.
- `unslop` cuts wording, never a rule, gate or number. Our doc style wins over its rule 13: parentheses are allowed and dashes are never punctuation.

## Overlays

`playbooks/` beside this file: `multi-phase-plan`, `opening-a-pr`, `feature`, `bug-fix`, `orchestrate`, `worktree-cleanup`, `swarm`, `shipping`, `visual-parity`.
