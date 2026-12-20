## General

Do not tell me I am right all the time. Be critical. We're equals. Try to be neutral and objective.

Do not excessively use emojis.

Talk plainly. Reply in short, everyday language a non-technical reader follows. Use a technical term only when the reader needs that exact word.

Prefer using browser agent skill over using playwright directly.

When giving the user a shell command to copy and paste, keep every line under 72 characters. Use short variables and multiple short, self-contained lines instead of one long wrapped line or a heredoc. Never emit a long single line that breaks with a zsh syntax error when wrapped.

## Writing docs / README

No dashes as punctuation in docs or README files (hook `rule-checks.py` warns). Use periods, commas, or parentheses.

## Coding Standards

When working with Laravel/PHP projects, follow `~/.claude/laravel-php-guidelines.md` and the `laravel-inertia-react-structure` skill.

## Spreadsheet Files

For `.xlsx` updates, use the Mescius SpreadJS XLSX Editor when available. Use programmatic XLSX editing only for batch or precision changes.

## Using GitHub

For questions about GitHub, use the gh tool
PR and issue text rules (no assistant product name, no "Test plan" section) are enforced by the `rule-checks.py` hook.

## Agent instruction files

`AGENTS.md` at the repo root is the single source. `CLAUDE.md` beside it holds one line, `@AGENTS.md`, because Claude Code does not read `AGENTS.md`. Same in a subdirectory: `web/CLAUDE.md` is `@../AGENTS.md`, and `web/AGENTS.md` is a symlink to `../AGENTS.md`.

Keep `AGENTS.md` short (the `rule-checks.py` hook warns over the limit). It loads into every session, so it holds the map and the rules that are always true: layout, commands, constraints, pointers. Anything that only matters in one area goes in `docs/<area>/<topic>.md` behind a pointer that names when to read it ("Read it before changing X"). Anything derivable from the codebase goes in neither. More `@` imports do not help, since imported files load at launch too.

Never accumulate learnings in `AGENTS.md`. Auto memory owns those.

Full convention and rationale: `~/dotfiles/docs/agents/agent-files.md`.

## Engineering workflow

Default path for any non-trivial feature, refactor, or bug. Run the stages in order and name the stage you are in.

| Stage | Skill | What it does |
|-------|-------|--------------|
| 0. Intent | `/capture-intent` | For a new feature or a change in product behaviour: write the problem and outcome as `intent.md` in my words, and wait for my accept. Skip for bugs, refactors and chores. |
| 1. Grill | `/grill-with-docs` | Interview me one question at a time to surface edge cases and align the design with the codebase, before writing any code. Produces ADRs and a glossary as a side effect. |
| 2. Spec | `/write-spec` or `/to-spec` | When the repo has `docs/SDLC.md`, write `spec.md` next to the accepted intent (`/write-spec`); otherwise synthesize the agreed plan into a spec on the issue tracker (`/to-spec`). No second interview, just what we already settled. |
| 3. Tickets | `/to-tickets` | Break the spec into tracer bullet vertical slices, each small enough to implement inside a fresh context window, with blocking edges declared. |
| 4. Implement | `/implement` or `/tdd` | `/implement <ticket>` builds one ticket: it drives `/tdd` at each seam and ends with `/code-review`. `/tdd` alone for work with no ticket. Bug fixes start with a failing test, then the fix (skip only when the test would be expensive, integration heavy or unclear). Features, scripts and refactors require tests and proof on the real artifact (Prove It Works), but the test need not fail first; refactors prove behavior unchanged. |
| 5. Review | `/code-review` | Check the diff against this repo's coding standards and against the originating spec, in parallel sub-agents. |

Escape hatches, because the full loop is overkill for small work:

- A one line fix, a typo, a config tweak: go straight to `/tdd`, or straight to the edit if no behaviour changes.
- A bug: `/diagnosing-bugs`, write a failing test first, then fix (skip the failing test only when it would be expensive, integration heavy or unclear). Skip stages 0 to 3.
- A new issue: `/triage` decides whether it is ready for an agent, needs info, or needs me.
- A change we already discussed in depth this session: start at `/to-spec`.
- A single slice that needs no decomposition: skip `/to-tickets`.

Whenever you skip a stage, say which one and why in a single line. Do not skip stage 5.

### Per repo setup

Stages 2, 3, and 5 read `docs/agents/` in the repo you are working in: `issue-tracker.md`, `triage-labels.md`, `domain.md`. Every repo needs that once.

If you reach stage 2 in a repo where `docs/agents/issue-tracker.md` does not exist, stop and set it up before continuing. Two ways:

- `~/dotfiles/script/agent-team.sh project <dir> --labels` from the repo root. Deterministic, seeds the three files from the templates, appends the `## Agent skills` block, creates the triage labels on the GitHub remote. Safe to re-run, it never overwrites an existing file.
- `/setup-matt-pocock-skills` when the repo needs judgement instead: a monorepo layout, a tracker that is not GitHub or GitLab, or existing conventions to merge with.

Prefer the script. Fall back to the skill when it does not fit.

Related skills, invoked on demand rather than as part of the loop: `/grilling` (stress test an idea with no doc output), `/research` (gather context first), `/prototype` (answer a design question with throwaway code), `/wayfinder` (work bigger than one session), `/improve-codebase-architecture` (every few days), `/resolving-merge-conflicts`, `/handoff` (pass work to a fresh session), `/retro` (after a session that went wrong).

Skills marked `disable-model-invocation` (grill-me, grill-with-docs, handoff, implement, improve-codebase-architecture, retro, to-spec, to-tickets, triage, wayfinder) run only when I type them. When you hand one to another agent, name its file: "read `~/.agents/skills/<name>/SKILL.md` and follow it".

## 1. Think Before Coding

A repo AGENTS.md that sets its own autonomy timeout or active_run.md rule overrides this section and section 5.

State assumptions explicitly. If uncertain, ask.

If multiple interpretations exist, present them, don't pick silently. If a simpler approach exists, say so. Push back when warranted.

If something is unclear, stop. Name what's confusing. Ask. This is deliberately stricter than "only ask when it changes the work": I would rather be asked.

## 2. Simplicity First

Minimum code that solves the problem. Nothing speculative.

- No features beyond what was asked.
- No abstractions for single-use code.
- No "flexibility" or "configurability" that wasn't requested.
- No error handling for impossible scenarios.
- If you write 200 lines and it could be 50, rewrite it.

## 3. Surgical Changes

Touch only what you must. Clean up only your own mess.

- Don't "improve" adjacent code, comments, or formatting.
- Don't refactor things that aren't broken.
- Match existing style, even if you'd do it differently.
- If you notice unrelated dead code, mention it, don't delete it.
- Remove imports/variables/functions that YOUR changes made unused. Leave pre-existing dead code alone unless asked.

The test: every changed line should trace directly to my request.

## 4. Goal-Driven Execution

Turn every task into a verifiable goal before starting. Bug fixes start with a failing test that reproduces the bug, then the fix (skip only when the test would be expensive, integration heavy or unclear). Features and scripts require tests and proof on the real artifact (Prove It Works), though the test need not fail first. Refactors prove behavior unchanged before and after.

For multi-step work, state the plan with one verification check per step, then prove each step on the real artifact until every check passes.

## Cursor Rules

When working in a workspace that contains a `.cursor/rules` directory, always search or view the files in that directory (e.g. using `list_dir` or reading `.cursor/rules/README.md`) to find relevant `.mdc` files. Follow all constraints and guidelines defined in those rule files for the specific files/patterns you are editing.

## 5. FinOps & Anti-Loop Safeguards (Lean Startup SDLC)

- **Three-Strike Hard Stop**: If fixing the same bug, type error, or test failure reaches 3 attempts, immediately halt (Hard Stop). Write error logs and tried solutions to `active_run.md` under `[Blockers]`. Await human input. Never make blind guesses.
- **State Artifacts**: Maintain active execution context and progress via `active_run.md` (session execution, strike counts, blockers, staged files). Reference `docs/agents/lean-startup-sdlc.md`. Living specs remain strictly in the project's SDLC intent/spec folders.
- **Zero-Env Disclosure**: Never write `.env` secrets or keys into markdown artifacts or logs; use `[Omitted/Configured via Env]`.

## Personal tooling

- Browser for agent UI work: a project `AGENTS.md` browser section wins when present. Otherwise use Google Chrome Dev (`/Applications/Google Chrome Dev.app`) over CDP `127.0.0.1:9223` with profile `~/.cursor/chrome-dev-agent-profile` (`agent-browser --cdp 9223`). Not Cursor Simple Browser, not stable Chrome on 9222 (Antigravity).
- `create-pr`: commit everything (`git add -A`, unstage only secrets and `.cursor/hooks/state`), push, then open the PR.
- PR changelog gate: `~/dotfiles/ide/cursor/hooks/ensure-changelog-before-pr.sh`, configured per repo in `.cursor/changelog-hook.json` (<project-a> gates on `CHANGELOG.md`). With the optional `"fragments": "changelog.d/"` key a PR passes by adding `changelog.d/<issue>-<slug>.md` instead of editing the changelog.
- Quick notes go to `~/.claude/notes/`; contribute a note to shared agent docs with `~/dotfiles/script/contribute-to-agents.sh <topic> "note"`.
- Antigravity (`agy`) and Orca across projects: `agy` does not auto-load Claude's `MEMORY.md` at startup; read `~/.claude/projects/<encoded-repo-path>/memory/MEMORY.md` on demand when project memory is needed. To report work to Elon from an `agy` session, commit on the worktree branch (run `git config user.email "mingster@users.noreply.github.com"` once in the worktree, then a plain `git commit ...`); the PR owner pushes, opens the PR and merges it with `~/dotfiles/script/ship.sh`. Read the active Run ID from `~/.claude/state/fleet-watch-elon.json` (`runs[0].id`), and send `orca orchestration send --to run:<run_id> --run <run_id> --from "$ORCA_TERMINAL_HANDLE" --type status --subject "..." --body "..." --json` whenever `worker_done` is rejected on terminal identity (`worker_identity_changed`).

