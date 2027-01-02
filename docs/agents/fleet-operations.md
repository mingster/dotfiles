# Fleet operations

Read before changing fleet-watch, work orders, host placement, `heavy-gate`, stall handling, `worker-startup`, remote hosts, or team setup and adoption. Index: [Agent team reference](team-reference.md).

### Team tools

These are the only team tools we keep or build. Full contracts live in each project's process spec.

| Tool | Job | Runs |
| --- | --- | --- |
| Orca automation | Starts every scheduled script. A script only job uses a precheck, so it spends no AI quota | On schedule |
| [`fleet-watch.py`](../../script/fleet-watch.py) | The 5 minute run: copies usage readings, reruns failed workflows once, finds stuck workers, checks backups, starts ready issues, runs the babysit pass | Every 5 minutes on the coordinator |
| [`usage-gate.py`](../../script/usage-gate.py) | Blocks a worker start at the provider's ceiling (`script/usage-gate.config.json`: Claude 99, Antigravity pools 90 for workers and 95 for elon; Grok is demoted from automatic routing and paused until owner re-enables it, owner 2026-12-26, #3055) or with no usable reading. Reads the Claude sign-in from the macOS Keychain first, falls back to a fresh reading of another host on the same Claude organization, and flags an account mismatch instead of publishing it (#2843). Paid overage needs the user's approval with an amount and an expiry | Every worker start |
| [`heavy-gate.py`](../../script/heavy-gate.py) | Holds Playwright and production builds on each host; type checks use measure mode with no slot | Every Playwright run, build and full `tsc` |
| `worker-startup` | Brings a host and worktree up to date, then starts the worker. A host that cannot be fixed takes no work | Daily, and before each worker |
| [`head-checks.sh`](../../script/head-checks.sh) | Runs a repository's checks on a trial merge of one head with trunk | Every PR push |
| Review and Verdict | Actions Review (`script/pr-review.sh`) and verifier Verdict ([`post-verdict.sh`](../../script/post-verdict.sh)) | After Checks pass |
| [`ship.sh`](../../script/ship.sh) | Shipping run: checks `git patch-id` against the verifier Verdict, squash merges and reads the PR back as merged | When Checks and Verdict pass |
| [`wrap-up.sh`](../../script/wrap-up.sh) | Clears finished work. Never deletes the last copy. Removes only worktrees whose Orca board status is `completed`. In `--daily` mode, caps host prep (`WRAP_UP_DAILY_HOST_BUDGET`, default 180 s), divides remaining time fairly across repos while holding back `WRAP_UP_DAILY_GIT_CLEAR_RESERVE` (default 60 s) and `kill_grace`, bounds `terminal_dispatches` to `WRAP_UP_TERMINAL_BUDGET`, scales inner child timeouts to `child_limit`, and falls back to one batched `gh pr list --state merged --limit 200` (with verified open PRs) when the full PR list fails or hits 1000 rows. `wrap-up-fleet.sh` scans open files with one `lsof -nP -Fn` snapshot instead of per directory `lsof +D`. Add `--apply` to run it by hand | Twice a day at 10:00 and 22:00 on every Orca host (`--daily`) |
| [`orca-board-backfill.sh`](../../script/orca-board-backfill.sh) | One time: sets the board status of existing worktrees from their PR (merged or closed to `completed`, open to `in-review`). Dry run by default, `--apply` to write. `--environment` for another host | By hand |
| `/deploy` | Moves a commit to staging or production | Daily; production after the Playground regression, or on the owner's go once a real store is live |
| pstack `swarm` live lanes | Smoke, tests for what changed, changed pages on phone size. Every page weekly | After each staging deploy |
| Walk (`ux-ui-walk`) and Audit (`muggle-audit`) | A code-blind `muggle` uses the live app; `qa-sdet` confirms and posts `UX-UI-WALK: PASS` or `HOLD`. Flowchart: [Pipeline gates](pipeline-gates.md#testing-process-gate-walk-audit) | Walk on every UI release, FULL weekly and before a major or store release. Audit on demand |
| Test selection | Compares with the last green staging commit and follows real imports | Every swarm live lanes run |
| Weekly update | Matt Pocock and pstack upstream, bun and Node. Three tested PRs, a skill-impact draft on the skill PR branches, and report-only software lines in the stdout summary. Merged automatically on green checks and a Verdict | Weekly |
| [`team-audit.sh`](../../script/team-audit.sh) | Checks team files and reports the target numbers. `--check` also runs `runner-capability`: 2 or more failed `head-checks` receipts in 24 hours on one repository that name the same missing capability (Playwright browser, tool, database host or Xcode) are one finding, which `--auto-file` can file. The receipt names what the runner lacks, not always what failed, so read the host split and the PRs first. | Weekly one line result, full audit on the user's word |
| [`self-regression-daily-brief.py`](../../script/self-regression-daily-brief.py) | Writes the daily self-regression brief after the `team-audit-daily` run and tells the coordinator where it is | Daily, see [Daily self-regression brief](#daily-self-regression-brief) |
| `/elon status` | "what now": waiting on the user, running, problems. "recap": merged, deployed, problems and numbers | Only on request |
| Agent state backup | Private repository with memory, schedules and host config, used to rebuild the coordinator | Every 10 minutes |

Project hooks stay small: a command guard for production, secrets and destructive commands, the three strike stop and the worker turn limit.

The coordinator Stop hook `owner-decisions-stop.py` blocks a reply that asks the owner about an issue already decided. In the asks log it counts a line only when it records "owner approved" or "owner answered". A line that only awaits, negates or quotes those words (for example the coordinator's own new ask, "waiting until owner approved") is ignored (#2698).

The command guard also refuses a builder (`Worker role:` first line of the brief is `fullstack-dev`, `fullstack-dev-*` or `builder`) an Edit or Write on an owner only path from `script/lib/protected-paths.sh` unless the brief's `Allowed files:` names it. A brief with no stamp (a coordinator hand start) is not refused.

The guard keeps a builder to the brief's `Allowed files:` list for every other path too. Only when that list does not name the path does it read the live issue on the brief's first `Refs` line, with one `gh issue view` call (5 second limit, no cache between commands). `worker-startup.sh` puts `Refs #<issue>` from the start title first in a builder's brief, above any other issue the brief quotes, so that line always names the started issue. The edit goes ahead when the issue's `## Allowed files` section names the path, so the coordinator widens a running builder's scope by editing the issue. The edit stays refused when the issue omits the path, the brief names no issue, or `gh` gives no readable issue body. An owner only path must still be in the brief itself. Builders may not edit issues: `gh issue edit` and a `gh api` write to an issue are refused in a builder session, whatever the flags (comments are allowed). In a list entry, `[name]` and `(group)` are plain folder names, `{a,b}` is expanded, and only `*` and `?` are wildcards (#3430).

## Agent team template

Use `script/agent-team.sh` for machine setup (`machine`), new projects (`project`) and drift checks (`check`). See [Agent team setup](#agent-team-setup) below for commands and user steps.

The team files give agents their jobs, working rules and repeatable steps. The coordinator is the user's window and only contact, off the main line: he sets priorities weekly, handles `needs-elon` exceptions, dispatches ready issues within the usage and load gates, and contacts the user only on user decisions. See [Agent team architecture](agent-team-architecture.md) for the full design.

`script/agent-team.sh project <dir> [--project-name <name>] [--labels]` installs from [templates/agent-team](../../templates/agent-team/): facts file skeletons, generated team docs, compiled settings, guard config, model routing, tracker files and the Token budget block for `AGENTS.md`. Review the project copies and fill in their facts before using the team.

Role instructions live in `templates/agent-team/.claude/agents/<role>.md`, and `agent-team.sh machine` renders them into `~/.claude/agents/<role>.md` on each host. A shared role file inside a project is drift. Give workers their role file path in the task prompt (the absolute `~/.claude/agents/` path), including workers on other providers. Every role edit merges on a passing non-author Verdict with no `Owner-approved:` trailer (`team.md`, Role changes).

| Role | Owns |
| --- | --- |
| `elon` | User's window and only contact, weekly priorities, `needs-elon` exceptions, autonomous backlog hygiene and supply checks, ready issue dispatch, and user decisions. |
| `architect-pm` | Intake, one design document per feature (intent, spec and units), issue triage, the weekly non-blocker list and full `/team-audit` runs. Always on another model family than the coordinator (`--avoid-family`). |
| `fullstack-dev` | Features and fixes built with tests first by TDD (Antigravity Gemini first: `gemini-helium-high` for standard, bounded, medium and light builds, `gemini-4-neon-high` for strong and sensitive; Claude fallback only when Antigravity Gemini is blocked or unavailable; Grok is demoted from automatic routing and paused since 2026-12-26, #3055; owner 2026-12-27, #3106), running touched checks locally before pushing once and opening its PR. |
| `qa-sdet` | Cross-family verifier Verdict (`script/post-verdict.sh`, running parent against head as a user would), Playwright proving runs, the Gate scripts, the Walk stage and `UX-UI-WALK` verdict, and the daily/weekly pstack `swarm` live lanes. |
| `release-manager` | Daily 19:00 Taiwan time staging deploy, production deploy after the Playground regression (owner's go once a real store is live), release evidence and rollback plans. |
| `sales-marketing` | Role charter for always-on `bot:sales-agent`: positioning, self-serve acquisition, public pricing and marketing copy, App Store and Play Store listings and marketing assets, campaigns, inbound sales leads, conversion experiments, and weekly metrics (MRR, LTV, CAC, churn). Delegates market research and merchant lookups to a Gemini worker on Antigravity with source URLs. |
| `ux-uat` | On-demand `role:ux` (never a persistent bot, Strong/Opus high or Antigravity `gemini-4-neon-high`): interactive HTML mockups (Dark and Light, iPad, 390x844 phone) and `UI-MOCKUP: PASS`, design system review, the taste review of Walk screenshots, and demo store data polishing. Walks no live screen. |
| `muggle` | On-demand, no label, started by hand on the coordinator host, or on another host with `--on <host>`, in a scratch folder outside any repo. Code-blind walker for the Walk and the Audit: a hook denies every read outside its folder and `gh`, `git`, `curl` and `ssh` (Claude only, #1940). Reports findings to the coordinator; `qa-sdet` confirms and files them. |
| `secops-finops` | Security, auth, tenant isolation, money PR reviews (part of Strong review and the money pre-build grill) and weekly financial reconciliation. |
| `support-csm` | Customer ticket triage, reply drafts (sent only after owner approval), recurring pain points and support grill input. |

The adoption script installs every role in the template, including support.

Team skills come from [templates/agent-team/.agents/skills](../../templates/agent-team/.agents/skills/): `elon` is the entry point, `ceo` is its alias, `deploy` holds the release gates, `grill-backlog` lists owner decisions and asks them one at a time, `muggle-audit` runs the Audit, `team-audit` checks team files and metrics, and `poteto-mode` (with `ORCA-ADAPTER.md`, `ketchup`, `recall`, `show-me-your-work`, `correct`, `unslop` and the `principle-*` skills) supplies the vendored pstack playbooks and decision cues. `script/setup-agent-skills.sh` links them into each machine's home skill folders. A project holds no copy: `script/agent-team.sh sync` removes an old one and `check` reports it as drift. Edit the template source.

Team skills add project policy and call Orca and Matt Pocock skills for shared procedures. See [Skills inventory](skills-inventory.md) for the three-tier layout and upstream sync rules.

Other project files tell the team how this repo works:

| File | What to set or read |
| --- | --- |
| `.claude/model-routing.md` | Provider and model choices, worker launch rules, fail-closed usage gate and publication/merge authority. |
| `.claude/settings.json`, `.claude/settings.project.json` | Compiled session settings, and the project's own additions to them. They turn on the shared hooks in `~/.claude/hooks/`; a project keeps only `.claude/hooks/guard-config.json`. The hooks are the session setup, Bash safeguards (`guard-bash.py`), fail-closed usage gate (`usage-gate-hook.py`), repeated test failure limits (`strikes.py`), turn budget (`worker-budget.py`) and the mechanical CLAUDE.md and AGENTS.md rules (`rule-checks.py`: PR and issue text, dashes in docs, AGENTS.md length, `CHANGELOG.md` edits). |
| `docs/agents/team.md` | Generated copy, never edited in the project. Team roles, the testing standard, role changes (owner only when a safety limit loosens), orchestration, the verification rule and Opening a PR, handoffs, Bug fix, urgent (fast mode), rules and gated actions. |
| `docs/agents/team-facts.md` | Repository, check commands, review rules and project shortcuts. |
| `docs/agents/deploy-facts.md` | Components, hosts, stage commands, production approval and rollback steps. |
| `elon-dispatch.md` (generated copy), `coordinator-operations.md`, `engineering-integration.md` (read from `~/dotfiles/templates/agent-team/docs/agents/`) | Coordinator wake loop, failover, fleet placement, autonomous backlog hygiene and supply checks, review tiers and merge rules. |
| `release-manager-work.md` (generated copy), `architect-pm-work.md`, `qa-sdet-execution.md` (read from the template folder) | Role-specific work references loaded on demand to keep `.claude/agents/*.md` under the 800-word budget. |
| `docs/agents/ui-walk-facts.md` | Written by the project when it ships a UI: walk lanes, devices, persona cards and cleanup for the Walk and the Audit. |
| `docs/agents/issue-tracker.md` | Where specs and units go and how to read or update them (including sub-issues and native blocking dependencies). |
| `docs/agents/triage-labels.md` | The project's issue labels and what each means. |
| `docs/agents/domain.md` | Where agents read domain terms (`CONTEXT.md`) and design decisions (`docs/adr/`). |

Adoption creates `team-facts.md`, `deploy-facts.md` and the tracker, label and domain files, renders `team.md`, `elon-dispatch.md` and `release-manager-work.md`, and with `--labels` also creates the labels on GitHub (`script/agent-team.sh project <dir> --labels`). Fill in the Daily run part of `docs/agents/team-facts.md` before turning on the `daily-program-1900` automation; its steps are in `templates/agent-team/docs/agents/daily-run.md`. Decisions belong in `docs/adr/`.

Use slash commands below in Claude Code, Cursor and Antigravity. A worker prompt can instead name the skill's `SKILL.md` path and ask it to follow the file.

| Stage | What happens | Skill or command | Example prompt |
| --- | --- | --- | --- |
| Adopt the team | Install the files, then fill in project facts and tracker setup. | `script/agent-team.sh project <dir> --project-name <name>` | Adopt the team into `~/projects/acme` and show me the facts I need to fill in. |
| Start a session | Talk to the coordinator, who routes the work and runs `recall` and `ketchup`. | `/elon` or `/ceo` | `/elon Help me choose the next objective.` |
| Intake and Design | For a new feature, produce one design document (intent, spec and units). The owner approves once, when the intent is Accepted: the intent carries a success measure, a never list and a rollback trigger. Agents decide spec questions with the recommended answer and list them under Decisions in the PR; the owner is asked only when a decision changes the intent outcome or touches the never list. A new feature or page builds and gets the owner's look before production. All UI work (new pages, redesigns, modals, forms, layout or copy changes) passes the UI mockup gate in `team.md` before build: a clickable HTML mockup (Dark and Light, iPad, 390x844 phone), a copy to the owner, and an `ux-uat` `UI-MOCKUP: PASS`. | `/capture-intent`, `/write-spec`, `/to-spec`, `/to-tickets` | `/capture-intent New users cannot tell whether setup is complete.` |
| Pre-build grill | Run a multi-role grill only for money (`secops-finops`, `architect-pm`, the coordinator) or all UI work (on-demand `ux-uat` on `role:ux` Opus high or Antigravity `gemini-4-neon-high`, the coordinator; `bot:sales-agent` handles public pricing and marketing copy), followed by the UI mockup gate (`team.md`). The owner reviews money results while the build runs, and only the merge waits; UI work gets the owner's look through the mockup copy. The coordinator decides all other work on the issue. | `/grill-with-docs`, `/grilling`, `/grill-backlog` | `/grill-backlog Run the pre-build grill on the pending money and UI issues.` |
| Dispatch and build | The coordinator assigns ready units (`Acceptance criteria`, `Requirement owner`, `Deleted`) under the usage and host gates; `fleet-watch.py` starts builders on `ready-for-agent` units; each builder runs the project's full local check, proves the behaviour on the real artifact, and as PR owner pushes, opens the PR and merges it with `ship.sh` before `worker_done`. | `/elon <objective>` (pstack Orchestrate), `script/worker-startup.sh`, `/tdd` | `/elon Deliver the ready setup tickets.` |
| Checks and review | Actions `Checks` (`head-checks.sh`) run on push; Actions `Review` (`script/pr-review.sh`) runs the read only bot review, and a cross-family `qa-sdet` verifier runs parent against head as a user would and posts the `Verdict` via `script/post-verdict.sh`. | `script/head-checks.sh`, `script/pr-review.sh`, `script/post-verdict.sh`, `/code-review` | `/code-review Check this branch against main and its ticket.` |
| Babysit, ship and worktree cleanup | The 5 minute pass (`fleet-watch.py`) starts one verifier when head-checks passed, the head has a cold `Review: PASS` (or the repo has no online review runner) and no Verdict. The existing fix worker and a Shipping run (`script/ship.sh`) still cover a failing head and a passing Verdict; `wrap-up.sh --daily` runs twice a day at 10:00 and 22:00. | `script/ship.sh`, `script/wrap-up.sh`, pstack `worktree-cleanup` | Run a Shipping pass on the verified PR and wrap up finished worktrees. |
| Deploy and swarm live lanes | Staging deploys daily at 19:00 Taiwan time, followed by the pstack `swarm` live lanes, full regression and, on a UI release, the Walk (a code-blind `muggle`, `UX-UI-WALK: PASS`); a green review leads to production after the Playground regression, or once a real store is live to a one-line summary and same-day owner go. | `/deploy local`, `/deploy staging`, pstack `swarm`, `/deploy production` | `/deploy staging Promote main and start the daily staging review.` |
| Status | Get company status (**Now**, **Needs user**, **Running**) or a recap. The daily program starts from the `daily-program-1900` automation, not a command. | `/elon status` | `/elon status Show Now, Needs owner and Running.` |
| Audit and weekly update | Orca runs `team-audit.sh` and `script/team-audit-metrics.ts` weekly for one line; `architect-pm` runs `/team-audit` on the user's word; `weekly-update.sh` opens three upstream PRs that merge on green checks and a Verdict. | `/team-audit`, `script/weekly-update.sh` | `/team-audit Check this repo's team files, metrics and observations.` |
| Support | The coordinator routes fixes and `support-csm` drafts the customer reply in the customer's language; the user approves before sending or closing. | Ask the coordinator to assign `support-csm` | The coordinator, resolve this support ticket and bring me the reply draft for approval. |

## Fleet and load distribution

The team runs across a fleet of Macs paired in Orca ADE (`orca environment list`) and coordinated from a single active coordinator host named in `agent-state/coordinator.conf`.

1. **Coordinator and host sync:** `script/elon-startup.sh` checks that the current machine is the named coordinator, `agent-state` is fresh (`.sync-ok` under 30 minutes), and every fleet host has fast-forwarded `main` checkouts (`script/fleet-pull.sh`) and synced secrets (`script/secrets-sync.sh`). Backup hosts watch the coordinator via `script/fleet-watch.py` (`coordinator_watch`) and take over only when the user runs `script/take-over-coordinator.sh --yes`.
2. **Host placement order (`~/.claude/state/fleet-load.sh`):**
   - **Primary code host (also hosts the coordinator):** first choice for code, test and review while 1-minute load < 12.
   - **First overflow host:** next choice while 1-minute load < 8.
   - **Second overflow host:** next choice while 1-minute load < 12.
   - **Browser and secrets host:** always used for browser work, secrets and main-checkout operations.
   - **Release-manager host:** runs only on a host named in the project's `docs/agents/deploy-facts.md`.
   - **Database and heavy host:** runs the dev database and the `head-checks.sh` steps that need Postgres, via `script/remote-heavy.sh`; never runs interactive agent workers or Playwright. Playwright and regression runs go to fleet hosts against the dev database.
3. **Worker admission and load targets (user 2026-11-04):** admit a new worker on a host when `(1-minute load / CPU cores) < 0.7` and `free memory >= 4 GB`, within the host's worker cap (`host_caps`); placement also skips a host on memory percent and swap limits (see `script/worker-placement.py`). Caps are a ceiling, never a target: fill an idle host up to its cap before any host with queued work waits, and keep each active host between `0.4` and `0.7` load per core. Count PR owners, verifiers, child dispatches and finished committers still holding a pending-push slot.
4. **Per-host heavy job admission (`script/heavy-gate.sh` and `script/heavy-gate.py`):** Playwright and production builds are heavy: at most 2 per host (unless calibrated higher), waiting until 1-minute load is below the host limit (default 12) and free RAM is at least 20%. They use `--weight 2`; `HEAVY_GATE_CLASS=long` leaves 1 slot free. Full `tsc` uses `--measure` (no slot, logs metrics for the user trial week). Unit tests and lint skip the gate.
5. **Provider quota distribution (`script/usage-gate.py` and `script/usage-gate-hook.py`):** every worker launch checks real weekly quota across Claude and Antigravity (owner 2026-12-26, #3055: Grok exhausts its weekly token limit after roughly 10 jobs and has no usage API, so it is omitted from automatic `pick` chains and paused in `script/usage-gate.config.json` until explicitly re-enabled by the owner), reserving 2 points per running strong model and 1 point per other worker on that provider, and refusing dispatch at the provider's ceiling from `script/usage-gate.config.json` (exit 3; Claude 99, Antigravity pools 90 for workers and 95 for elon). With no fresh reading it uses the last good one if that is under 2 hours old and 10 points under the ceiling, else it refuses (exit 4); Antigravity with no reading starts anyway, in `check` and `pick` alike. A `pauses` entry in `script/usage-gate.config.json` (`provider`, `until` `YYYY-MM-DD`, `reason`) blocks starts on that provider until local midnight starting `until` (exit 3) and expires automatically on `until`; by default it matches only the provider name (leaving other providers that serve the same model family, such as Antigravity's Claude pool, allowed) unless the entry sets `"match_family": true`. Untracked fleet-wide operator pauses in `~/agent-state/usage-gate-pauses.json` (or entries with `"scope": "fleet"` in `~/.local/state/agent-team/usage-gate-runtime-pauses.json`) apply to every host including remote `--host <other>` queries without dirtying `~/dotfiles` (#3106); corrupt fleet or runtime pause JSON fails closed (exit 3), while host-local runtime pauses without `"scope": "fleet"` stay scoped to the local host so remote hosts with headroom continue to work (#3082). Malformed individual pause entries are ignored safely. The daily cap blocks automatic starts only (`--auto`: fleet-watch issue scan and babysit) and never applies to Claude. Claude headroom is the weekly percent left over the time to the weekly reset, summed over every managed Orca account (`show` prints the combined figure). The gate switches the active Claude account when its weekly percent reaches the Claude ceiling (99, owner 2026-11-29) or Orca reports it rate limited (owner 2026-11-23), and then picks the least used other managed account under the ceiling; with none left it blocks. The reserve never switches. An account whose reading fails keeps its last good reading, an inactive one is read again once its retryAtMs passes, and `show` names an account with no reading yet as "not read yet". `pick` keeps chain order (healthy Antigravity Gemini first for builder and work roles, Claude/GPT cross-family Strong first for verifier and reviewer roles, #3106). `fleet-watch.log` gets a `usage_gate_refused` line per refusal, and the coordinator one notice after 30 minutes of refusals with over 20 points of headroom.

See [Agent team architecture](agent-team-architecture.md) and [Coordinator operations](coordinator-operations.md) for full details.

## Tools

All team tools live under `script/`, `.agents/skills/orca-team/`, and `bin/`.

### Setup, adoption and skill sync

| Tool | Purpose |
| --- | --- |
| `script/agent-team.sh` | Single entry point: `machine` setup, `project` adoption (seeds `docs/agents/{issue-tracker,triage-labels,domain}.md`, appends `## Agent skills` to `AGENTS.md`, and with `--labels` creates the triage labels on GitHub), `sync`, read-only `check` for drift, and `all`. |
| `script/sync-fleet-hosts.sh` | Syncs the managed `# BEGIN FLEET HOSTS` block of `/etc/hosts` from the private fleet file (`--hosts-file`, default `$AGENT_STATE_DIR/fleet-hosts.txt` or `~/agent-state/fleet-hosts.txt`; a missing or empty file is refused), in place or appended, and keeps lines outside the markers. Dry run by default for `/etc/hosts`, `--apply` to write (sudo when needed), `--file <path>` for another file, `--dry-run` to print the diff, `--prune-dups` to drop plain duplicate lines. Malformed markers are refused. |
| `script/sync-mattpocock-skills.sh` | Refreshes the 21 vendored Matt Pocock skills from upstream and reapplies `CONTEXT.md` naming and `.mattpocock-local.patch`. |
| `script/check-skill-collisions.sh` | Checks for project skills that shadow shared or Orca-bundled skills, broken symlinks, or missing `SKILL.md` files. |
| `script/check-skill-refs.sh` | Run by `agent-team.sh check`. Reports each `/<skill>` that a project's `AGENTS.md`, `docs/` or `.claude/` Markdown names when no skill of that name exists under the project, user or dotfiles trees. A retired skill names its replacement (the list is `retired_replacement` in the script). Built in commands, URL paths and file paths are skipped, and so is `.claude/worktrees/`, which holds other checkouts. |
| `script/check-agent-guide.sh` | Run by hand. Fails when a guide file under `templates/agent-team/` names a missing `.md`, `.sh` or `.py` file or is over `GUIDE_MAX_BYTES` (default 40000), and lists files over 25000 bytes. `--project <repo>` also fails on a skill in `.agents/skills/` with no `.claude/skills/` entry and reports how far `.claude/agent-team-pin` is behind. |
| `script/bootstrap-asdf-tools.sh` | Installs and pins `python` and `nodejs` from `.tool-versions` via `asdf`. |
| `script/bun-pin-check.sh` | Warns when a local or remote host's `bun` version is older than the repo's `package.json` pin (`packageManager` or `engines.bun`). |
| `script/switch-login-shell-zsh.sh` | Links zsh dotfiles and switches the host's login shell to `zsh` so remote Orca probes and hooks share one PATH. |
| `script/agent-settings-check.py` | Read-only coverage check classifying local agent settings against public templates and `AGENT_PRIVATE_BACKUP_MANIFEST`. |
| `script/backup-claude-desktop.sh` | Copies sanitized live Claude Desktop settings into `init/claude_desktop_config.json`, replacing the home path with `__HOME__` only at a path boundary. Covered by `script/tests/claude-desktop-roundtrip.test.sh`. |
| `script/contribute-to-agents.sh` | Appends a dated reusable lesson to `.agents/claude/notes/<topic>.md`. |

### Coordinator, fleet and state sync

| Tool | Purpose |
| --- | --- |
| `script/elon-startup.sh` | Coordinator session-start check: verifies `coordinator.conf` and `.sync-ok` freshness in `agent-state`, then runs `fleet-pull.sh` and reports host status. |
| `script/new-coordinator.sh` | Bootstraps a new Mac as the coordinator from `agent-state` (Homebrew bundle, repo clones, state restore, LaunchAgents, Orca data restore and health checks). |
| `script/take-over-coordinator.sh` | Manual coordinator failover and handback using `coordinator.conf` in `agent-state` (`--dry-run` first, `--yes` to execute). |
| `script/elon-tick.sh`, `script/elon-tick.py` | One read only coordinator tick (`--run <run_id>`): the Wake loop checks and the checks in `docs/agents/elon-mistakes.md`, printed as a numbered ACTION list or `OK nothing to do`. |
| `script/orca-reply.sh` | Sends `orca orchestration reply` to a worker and nudges its terminal so an idle session wakes up immediately. |
| `script/fleet-pull.sh` | Fast-forwards clean `main` checkouts across configured fleet hosts and triggers `secrets-sync.sh`. When a `main` checkout is dirty and no other process holds it open, rescues tracked diffs (`git diff --binary HEAD` and `--cached HEAD`) plus pre-reset untracked non-ignored files (set A) into `~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/`, resets to `origin/main`, and removes only the pre/post-reset untracked intersection (A intersect B) plus empty non-ignored parent directories so gitignored paths (such as `fileServer/`) and untracked `agent-state` runtime files (`usage-gate-pauses.json`, `fleet-pull.json`, `fleet-config.json`, `.sync-ok`, `.last-push-stamp`) stay untouched (#3153). Fails closed when held open, `lsof` is missing or fails, rescue fails, an ignored file collides with `origin/main`, or `main` is diverged. On `agent_hosts`, also rescues and resets off-main or ahead checkouts of non-state repositories. |
| `script/fleet-watch.py` | Independent 5-minute watchdog: monitors inbox waiters, host caps, lead panes, stalled workers (`worker_stall`), backup freshness (`backup`), failed PR checks (`pr_watch`), `heavy_gate` wait medians, `wrap_up` freshness, `coordinator_watch` on backup hosts, Claude account health per host (`claude_health_probe`), workers parked at their prompt with unread mail (`parked_unread`), and `issue_scan` auto-dispatch. |
| `script/fleet-health-check.sh` | Tiered health report (`--tier fast\|medium\|deep`, `--alert`) of every configured fleet host. Deep writes `fleet-health-daily.json` (schema v1) and `fleet-health-daily.md` (with `## 7-day trends` from rolling history in `fleet-health-state.json`). Read only, unless `--auto-heal` is given. Exits 0 healthy, 1 with a P0 or P1 alert, 2 on a usage or config error. The `launchagents` check is described under [LaunchAgents](#launchagents). |
| `script/fleet-health-heal.sh` | One bounded recovery pass on one host, started by `fleet-health-check.sh --auto-heal`. Rules under [Automatic recovery](#automatic-recovery). |
| `script/check-fleet-agents.py` | Probes each `host_caps` host for Claude usage-gate health (account mismatch) and agy sign-in status. Throttled to once every 30 minutes per host. Publishes the coordinator's fresh same-org reading to stale peers (with `--host`, to that host only). Called by `fleet-watch.py` with `--host <host> --json`; also runs standalone with `--fleet-config`. Exits 0 all healthy, 1 alert found, 2 config error. |
| `script/fleet-workers.py` | Counts live, in progress dispatched workers across local and remote fleet environments. |
| `script/count-agents.sh` | Counts active coding agent CLI processes (`claude` only when invoked bare, so path qualified helpers are skipped; `agy` and `grok` bare or by path) from a process snapshot. |
| `script/secrets-pack.sh` | Packs local secrets into an AES-256 encrypted `hdiutil` disk image for transfer between Macs. |
| `script/secrets-unpack.sh` | Unpacks an AES-256 secrets disk image onto a host. Refuses a target that exists and is not an empty folder. |
| `script/secrets-sync.sh` | Syncs the shared secrets directory across reachable fleet hosts. |
| `script/secrets-gate.sh`, `script/secrets-gate-setup.sh`, `script/secrets-refs.sh`, `script/set-env-key.py` | The root owned gate to the credential folder, the owner's once per host setup, the file:line search that never prints text, and the one URL host edit that asks for permission. Read `docs/agents/credential-folder.md` before changing any of them. |

### Worker launch, usage gate and heavy gate

| Tool | Purpose |
| --- | --- |
| `script/worker-startup.sh` | Unified worker launcher and daily `--host-check`: aligns `~/dotfiles`, Orca presets, repo `main`, Node `.tool-versions` via `asdf` and Bun pins, checks `usage-gate.py`, and delegates to the provider starter. Every worker start strictly fast-forwards both `~/dotfiles` and the target project repo under `pull_lock` (never bypassed by `fleet-pull.stamp`), refuses missing, dirty, non-`main`, or diverged checkouts, and never writes `fleet-pull.stamp` when any repo is skipped. With `--pr N`, it still strictly fast-forwards `~/dotfiles` and fetches the PR head branch before checkout. |
| `Worker role:` stamp | `worker-startup.sh` writes `Worker role: <role>` (the role from the `#<issue>\|<role>` title) as the first line of the brief copy it hands to Orca, once, on every start path. |
| `script/grok-trust.sh` | Adds worker worktrees to Grok's folder trust store (`~/.grok/trusted_folders.toml`). `worker-startup.sh` runs it before a local Grok start, and `start-remote-worker.sh` runs it on the remote host after pulling `~/dotfiles`, so the new worktree does not block on the trust question (`agent-trust-workspace`). A linked git worktree also trusts its main checkout, because Grok asks trust on the repo root. Idempotent. |
| `script/start-remote-worker.sh` | Refuses (exit 2) a missing or malformed `#<issue>\|<role>` title or an unknown role (a `--retry-of` start needs no title), checks `usage-gate.py`, probes the remote CLI in an Orca terminal, aligns remote `~/dotfiles` (required) and the target project repo (resolved from the remote worktree git common dir before falling back to `REMOTE_REPO`, while skipping missing secondary repos in `fleet-pull.json`) under `locked_pull`, refreshes `~/.orca/presets.json`, and calls `orca orchestration worker-start --on`. Clean `main` checkouts fast-forward (`fetch` and `merge --ff-only`, verifying `HEAD..origin/main == 0`); dirty `main` checkouts use the same rescue-then-reset path with pre/post-reset untracked intersection as `fleet-pull.sh` (preserving gitignored files and `agent-state` runtime files such as `usage-gate-pauses.json`) (#3153). On a repo preflight refusal (exit 76) it reads the remote terminal tail and prints the exact failing repo path and reason (`missing`, `held open`, `lsof`, `collides`, `rescue failed`, `not on main`, `fetch failed`, or `not fast-forward`) to stderr before exiting 1, without a CLI reinstall hint. |
| `script/start-cursor-worker.sh` | Creates a local or remote `--on` worktree, writes `.workspace-trusted` via Python 3 in an Orca terminal, checks `usage-gate.py`, and starts a Cursor worker. |
| `Worker role:` stamp on Cursor | `start-cursor-worker.sh` stamps its brief with the same first line through the shared `script/lib/worker-role.sh`: the role from the `#<issue>\|<role>` title, else `--role`. |
| `script/worktree-setup.sh` | Orca worktree setup hook: fetches and fast-forwards `origin/main` and, when `node_modules` is missing, clones it from the host's shared store (`script/lib/node-modules-store.sh`, one install per lockfile; [Fleet install](fleet-install.md#the-shared-node_modules-store)). |
| `script/usage-gate.py` | Reads real Claude and Antigravity quota (Grok is omitted from automatic `pick` chains and paused in `script/usage-gate.config.json` since 2026-12-26, #3055; when unpaused, explicit `--agent grok` is capped at 2 live workers per host), publishes readings to runner hosts (`--publish`), checks the per provider ceiling (`check`; `--auto` marks an automatic start), and picks candidates under the owner routing policy (`pick`). Builder and work roles (`fullstack-dev`, `fullstack-dev-medium`, `fullstack-dev-strong`, `fullstack-dev-sensitive`, `light`, `fullstack-dev-small`, `sales-marketing`, `ux-uat`, `muggle`, `release-manager`, `support-csm`) walk Antigravity Gemini first (`gemini-helium-high` for standard, bounded, medium, light builds and `release-manager`; `gemini-4-neon-high` for strong, sensitive, sales, ux-uat, muggle and `support-csm`), falling back to Claude only when Antigravity Gemini is blocked or unavailable (owner 2026-12-27, #3106; 2026-12-29, #3240). Verifier and reviewer roles (`reviewer`, `reviewer_light`, `reviewer_strong`, `qa-sdet`, `architect-pm`, `secops-finops`) keep Claude/GPT cross-family Strong first, falling back to Antigravity's Claude models only when direct Claude CLI is unavailable for `--avoid-family gemini` ([Model routing](../../templates/agent-team/.claude/model-routing.md), verifier table). Fleet-wide untracked pauses in `~/agent-state/usage-gate-pauses.json` or `"scope": "fleet"` entries in `~/.local/state/agent-team/usage-gate-runtime-pauses.json` apply across all hosts including remote `--host` queries and fail closed on corrupt JSON; host-local runtime pauses stay scoped to the local host (#3082). Settings: `script/usage-gate.config.json`. |
| `script/usage-gate-hook.py` | Fail-closed Claude `PreToolUse` hook blocking any `worker-start` that bypasses `usage-gate.py`, lacks fresh readings, or calls `--on` directly. |
| `script/check-shared-db-write.py` | Claude `PreToolUse` hook on Bash refusing DDL or migrations (psql CREATE, ALTER or DROP, `prisma db push`, `db execute`, `migrate`, `dbpush`) aimed at a shared dev database, named in the command or in `DATABASE_URL`. The names come from the private `~/.config/dotfiles/shared-db.pattern` (`shared: <regex>`, `verifier: <prefix>`), set on every host; without it nothing is checked. Allowed: verifier temp databases, `bin/bootstrap-regression-shard.ts`, and the release-manager role. The refusal names the verifier temp database commands (#1680). A quoted heredoc body fed to a text sink (`cat > f`, `tee f`, `git commit -F -`, `gh --body-file -`) counts as text, not a command (#1796). |
| `script/heavy-gate.sh` | Shell wrapper around `heavy-gate.py` for Playwright and production builds (`--weight 2`), plus `--measure` type checks without a slot. |
| `script/heavy-gate.py` | Enforces per-host slot limits, load ceiling, free memory floor, and `HEAVY_GATE_CLASS=long` reservation; logs slot waits and measure runs. |
| `script/hw-probe.sh` | Probes host CPU cores and RAM and calibrates per-host `heavy-gate` slots and load limits into `~/.config/heavy-gate/slots.conf`. |
| `script/remote-heavy.sh` | Syncs a commit to a remote fleet host, runs a heavy command there under that host's `heavy-gate.sh`, and copies artifacts back. The command travels over stdin, so a very long one no longer fails with "Argument list too long" (#2841, [Heavy gate](../heavy-gate.md)). |
| `script/run-scoped-tests.py` | Selects and runs unit tests scoped to changed files and their direct importers. Reports tests that import Playwright directly or through bounded local relative or `@/` alias helper modules (up to two hops) as `UNCHECKED` when no Playwright browser is installed. |

### Orca-team pane and watch helpers (`.agents/skills/orca-team/`)

| Tool | Purpose |
| --- | --- |
| `worker-start-check.sh` | Runs `usage-gate.py check` for the chosen `--agent` and `--model`, then calls `orca orchestration worker-start`. |
| `worker-watch.sh` | Polls active Orca workers and detects stalled sessions so the coordinator can nudge, retry or respawn them. |
| `worker-pane-close.sh` | Closes ended worker panes/terminals (`--ended` or `--release <dispatch_id>`) and kills leftover process groups. |
| `worker-pane-retry.sh` | Shared close and verify loop (`close_rpc`, `close_verified`) that `worker-pane-close.sh` sources. A library, not run directly, and it never retries or respawns a pane. |

## Agent team setup

Use `script/agent-team.sh` as the entry point for machine setup and project adoption.
Run `script/agent-team.sh --help` for the supported commands.

```bash
script/agent-team.sh machine
script/agent-team.sh project /path/to/project --project-name acme
script/agent-team.sh check /path/to/project
script/agent-team.sh all /path/to/project
```

Machine setup configures Claude Code, Cursor, Antigravity, Orca and shared
skill links. Verification reports missing commands and user login steps without
reading credential files. Missing user prerequisites are warnings; a failed setup
script is an error. Use `--dry-run` to preview machine setup without running it.

Missing provider CLIs are installed once using `install_claude.sh`, the official
Cursor and Antigravity installers. Installer references:
[Claude Code](https://code.claude.com/docs/en/setup),
[Cursor](https://cursor.com/docs/cli/installation) and
[Antigravity](https://antigravity.google/docs/cli/install/).
Existing differing configuration files are moved to `<file>.bak.<date>` before
replacement. `setup-orca.sh` links `~/.orca/presets.json` to `~/dotfiles/.orca/presets.json`
after backing up any differing file. Usage gate (`usage-gate-hook.py`) and worker budget
(`worker-budget.py`) hooks are composed into Claude Code, Cursor and Antigravity hook
files via `setup-agent-hooks.sh`, which keeps one usage gate entry, one `worker-budget.py` per event and one `guard-bash.py` per tool, preferring the `$HOME` form (#1797; it skips a copy `agent-team.sh machine`
already wrote and removes an older absolute path duplicate, and refuses to run from a linked worktree, #1536). The usage gate hook caches an allowed
reading per provider for 30 seconds; a block is never cached. The same script carries the fleet defaults
in `.agents/claude/settings.json` (model, effort, output style, status line, plugins, permission rules and
similar) into a kept `~/.claude/settings.json`, where the tracked value wins. It never touches `env`,
`mcpServers`, `feedbackDrafts` or other keys only the machine holds, leaves hooks to Orca and
`agent-team.sh machine`, and leaves `permissions.defaultMode` to the team template. A `skillOverrides`
entry (a skill the guide never names, set to `off`) already set on the machine wins; delete an entry
to turn a skill back on. Logins and credentials are never migrated or inspected.
Orca installation and sign in remain user steps when its CLI is missing.

`project` adopts a project: it installs the team files and tracker seeds, and
`team-audit.sh` then reports findings. The user or architect must review
`docs/agents/team.md` and fill in
`docs/agents/team-facts.md`, `docs/agents/deploy-facts.md` and
`docs/agents/domain.md`, then establish the project's domain context and deployment
commands. Label creation requires GitHub access. A role file left in an older project is removed after its
own lines move to `docs/agents/team-facts.md`. It also refreshes the Token budget, Compact
instructions and User context commands sections in `AGENTS.md`, keeping other project
instructions. Product facts, domain context, ADRs and intents
stay project owned; never put product facts in the shared team skills. `check` is read only and
exits non zero on drift. `all` configures the machine first, then runs `project`; `all --dry-run`
previews both stages.

The commands use the vendored skills already in dotfiles. Updating that snapshot
from upstream is a separate maintainer operation through
`script/weekly-update.sh` (which refreshes Matt Pocock skills, pstack template skills,
Bun and Node LTS across three tested PRs that merge on green checks and a Verdict, with one summary for the owner) or
`script/sync-mattpocock-skills.sh`; project setup never refreshes upstream or
changes the dotfiles checkout. No command commits or pushes the target project.

### Fleet readiness

After `install.sh` finishes on a host, add it to the private `~/agent-state` repository and register its scheduled Orca jobs.

Roles live in `~/agent-state/coordinator.conf` with one `coordinator <name>` line for the active coordinator and ordered `backup <name>` lines for backup hosts, where `<name>` matches `hostname -s`. Every host in the fleet keeps a clean `main` checkout of `~/agent-state` and the configured project repositories.

```bash
~/dotfiles/script/fleet-pull.sh
~/dotfiles/script/fleet-toolchain-check.sh
~/dotfiles/script/install-fleet-automations.sh --dry-run --install
~/dotfiles/script/install-fleet-automations.sh --install
~/dotfiles/script/install-fleet-automations.sh --status
```

| Command | Effect |
| --- | --- |
| `script/fleet-pull.sh` | Fast-forward `main` in `~/agent-state` and each configured repository on every host, then run `agent-team.sh machine` from `~/dotfiles` so role files and `session-start.md` follow the template. Dirty `main` checkouts (tracked diffs or untracked non-ignored files, excluding nested git repos and `agent-state` runtime files such as `usage-gate-pauses.json`) are rescued into `~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/` and reset cleanly to `origin/main` using pre/post-reset untracked intersection so gitignored files stay untouched under both pre-reset and post-reset `.gitignore` rules (#3153). Prints `ok` with the short commit (and `fix` with the rescue path plus `(reset)` when rescued), or exits non-zero with `fail <host> <repo>` when a checkout is `held open`, `lsof` is unavailable or fails, rescue fails, an ignored file collides with `origin/main`, `not on main: detached` (or on another branch), `diverged: not fast-forward`, `behind after pull`, or unreachable. A detached HEAD on origin/main history with a clean tree is switched back to main and printed as `fix`, so a detached HEAD with local commits or changes stays `not on main: detached`. After the pull it runs `script/check-hook-paths.sh` on `~/.claude/settings.json` and prints `fail <host> <repo> (stale hook <event>: <path>)` for each hook that points at a removed `~/dotfiles/script` file |
| `script/check-hook-paths.sh [settings.json]` | Prints `stale hook <event>: <path>` for each hook command in a Claude settings file that points at a `$HOME/dotfiles/script` path that does not exist, and exits 1 when it finds any. Prints no other settings value |
| `script/check-display-settings.sh [settings.json]` | Prints `display key <name>: <value or missing>` for each of `verbose=false`, `spinnerTipsEnabled=false`, `prefersReducedMotion=true`, `tui="fullscreen"` that a Claude settings file does not hold, and exits 1 when any differs. `fleet-pull.sh` runs it on each host's `~/.claude/settings.json` and on every Orca Claude profile `settings.json`, printing `fail <host> <repo> (display key ...)` |
| `script/fix-display-settings.sh <settings.json>...` | Sets the same four display keys to the fleet value with python3 (no jq), writing each file atomically and only when a key differs. Other keys are untouched, a symlink prints `skip`, and invalid JSON prints `fail` and is never overwritten. `fleet-pull.sh --fix-display` runs it on each host before the display check and prints `fix <host> <repo> (display keys set in <file>)` |
| `script/fleet-toolchain-check.sh` | Compare each fleet host's CLI versions against the coordinator in `coordinator.conf`, and the coordinator against the latest release (`-h` or `--help` prints the usage and any other argument but `--apply` exits 2; add `--apply` to align `.tool-versions` pins and upgrade supported tools; peers move to the coordinator's claude, bun and Orca, never past it, and each failed step prints `<host> apply: <step> failed: <error>`. Orca is upgraded only on a host with no live claude, agent, agy or grok process, since the upgrade restarts Orca; a busy host prints `<host> apply: orca upgrade skipped, live agents: <names>`. macOS replaces `Orca.app` (found in /Applications, else the old folder) from the release zip, Arch installs `stably-orca-bin` only when the AUR has the target version) |
| `script/install-fleet-automations.sh --dry-run --install` | Print the planned `orca automations` commands without changing Orca |
| `script/install-fleet-automations.sh --install` | Create or update the fleet automations on this host (safe to run again) |
| `script/install-fleet-automations.sh --status` | Print enabled or disabled status for each fleet automation on this host |
| `script/worker-startup.sh --host-check` | Verify `~/dotfiles`, Orca presets, repository checkouts and runtime pins before the host takes work |

Each automation runs a shell precheck that exits `1` when done, so Orca starts no agent session and spends no AI quota. Orca caps every precheck at 600 seconds (`wrap-up-daily` and `weekly-update` bound their timeouts so each run finishes inside the 600 second cap). When `~/dotfiles` is a symlink on a host, `install-fleet-automations.sh` resolves the canonical path and matches the checkout in Orca by repository ID. Hosts without the Orca app installed (such as a headless host) are skipped with a clear message and exit `0`.

| Automation | Schedule | Enabled where |
| --- | --- | --- |
| `fleet-watch` | `*/5 * * * *` | Coordinator only |
| `fleet-toolchain` | `0 5 * * *` | Coordinator only |
| `fleet-health-daily` | `0 4,16 * * *` | Coordinator only (disabled on macOS when the tiered LaunchAgents below bootstrap cleanly) |
| `wrap-up-daily` | `0 10,22 * * *` | Every Orca host (a headless Linux host uses a systemd timer, [Fleet install](fleet-install.md#disk-timers-on-linux)) |
| `board-sweep` | `20 * * * *` | Coordinator only |
| `daily-program-1900` | `0 19 * * *` (`Asia/Taipei`) | Coordinator only |
| `team-audit-daily` | `30 6 * * *` | Coordinator only; a later pause by the owner is kept |
| `team-audit-weekly` | `0 7 * * 1` | Coordinator only; a later pause by the owner is kept |
| `sync-team-skills-drift` | `0 6 * * *` | Created disabled for the user to turn on |
| `weekly-update` | `0 8 * * 1` | Created disabled for the user to turn on |

On macOS, `install-fleet-automations.sh` also manages tiered OS LaunchAgents for health checks (#3081):

| LaunchAgent label | Schedule | Installed where |
| --- | --- | --- |
| `com.dotfiles.fleet-health-fast` | Every 300 s (`RunAtLoad`, read only, `--alert`) | Coordinator |
| `com.dotfiles.fleet-health-medium` | Every 3600 s (`RunAtLoad`, `--auto-heal --alert`, gets `FLEET_HEALTH_DB_PROBE`) | Coordinator |
| `com.dotfiles.fleet-health-deep` | Daily at 04:00 (`--auto-heal --alert`, gets `FLEET_HEALTH_DB_PROBE`) | Coordinator |
| `com.dotfiles.coordinator-watch` | Every 300 s (`RunAtLoad`, fast check targeting coordinator) | `backup` hosts in `coordinator.conf` |

### LaunchAgents

The `launchagents` check reads `~/Library/LaunchAgents` on a Mac and the jobs `launchctl list` shows for that user. It is read only. It never deletes, unloads, or rewrites a job, and it never calls `osascript` or `sfltool`. It reads each plist with `python3`, and a Mac where `python3` does not run gets a P2 that says so. A host that is not a Mac, or a Mac with no `launchctl` or no such folder, is OK.

P1 means a loaded job is in a crash loop: `state` is `spawn scheduled`, or the last exit code is not zero and `runs` is 20 or more, or a KeepAlive job has exited and started again more than once. P2 means a loaded job that is not running whose last exit code is not zero, a plist whose `Program` or first `ProgramArguments` file is not on disk, a plist with no `Label`, or a leftover `.disabled` or `.bak` file in that folder (including `.bak` with a suffix, such as `.bak1`). Labels under `com.apple.*` are skipped. A job that is running is healthy even when an older exit code was not zero, unless it is already a crash loop. When every job is healthy and nothing is left over, the check is OK.

### Automatic recovery

On a macOS coordinator, `com.dotfiles.fleet-health-medium` (every 60 minutes) and `com.dotfiles.fleet-health-deep` (daily at 04:00) run `script/fleet-health-check.sh --auto-heal --alert`, while `com.dotfiles.fleet-health-fast` runs read only every 5 minutes with `--alert`. As the Orca fallback (when LaunchAgent bootstrap fails or on Linux), `fleet-health-daily` runs `script/fleet-health-check.sh --auto-heal` at 04:00 and 16:00. Without `--auto-heal` the check changes nothing on any host.

With it, each host that has a recoverable finding gets one pass of `script/fleet-health-heal.sh` (280 seconds, `FLEET_HEALTH_HEAL_TIMEOUT`), and is then checked again. The reports show the state after that second check, so an alert goes away only when the check agrees. Nothing is tried twice in one run.

| Finding | What the pass does |
| --- | --- |
| `claude`: another organization, 99 percent or more used, or no reading | Selects an account of the coordinator's organization that is under 99 percent, clears the old usage reading (`pct`/`observed_at`) while keeping each account's saved reset time (`resets_at`), and sends the coordinator's reading. With no reading on the host it sends none, since that would hide a real sign out |
| `toolchain`: Node is missing or is not the one in `~/.tool-versions` | Runs `asdf install nodejs <version>` |
| `runners`: a configured GitHub runner is not running | Restarts its LaunchAgent, or its systemd user unit on Linux |
| `orca_daemon`: `orca_daemon_mismatch` | Quits Orca, ends the old daemon and opens Orca again, on an idle Mac only |
| `disk`, `worktrees`, `wrap_up`: `LOW_DISK`, dead worktrees, a failed or old `wrap-up-daily` | Removes retired `node_modules` snapshots, cleans each repository with `wrap-up.sh --worktrees-only --apply` inside a time share, then runs `wrap-up-daily` when `disk` or `wrap_up` is flagged. A long list gets shorter with each run |

Every attempt is in `heals` in the JSON (`host`, `check`, `action`, `status`, `detail`) and under `## Auto-recovery` in the Markdown:

* `healed`: the action worked and the second check agrees.
* `failed`: the action did not work, or the finding is still there. The alert stays open for a person.
* `deferred`: it was not safe or there was no time. The next run looks again.

Limits that must stay:

* Orca is never restarted on the coordinator, nor on a host where Orca reports a worker or a terminal, a process still runs under a terminal daemon, or one of these cannot be read. A PID that is not an Orca terminal daemon is never stopped.
* The pass never signs in, never touches a credential, and prints no command output. A login that expired needs a person.
* It never deletes a Time Machine snapshot, or a file outside the managed worktrees and caches.

### Daily self-regression brief

`team-audit-daily` (06:30, coordinator only) runs `script/automation-precheck-team-audit-daily.sh`. When the audit ends, that script passes its output to `script/self-regression-daily-brief.py`, which covers the last 24 hours in every repository of the fleet-watch config and in `mingster/dotfiles`:

* Findings by check and severity, and the checks that only gave a warning.
* Issues the audit filed, and merged pull requests about self-regression, audits, guards or ratchets (by title, or because they close such an issue).
* Every item that got no issue, with its reason: `rate_cap`, `cooldown`, `digest_only`, `dedup`, `circuit_breaker` or `refused`.
* The open self-regression backlog count and its top five items.

The newest brief is `~/.local/state/agent-team/self-regression-daily.md`. Dated copies are in `~/.local/state/agent-team/self-regression-briefs/`. The coordinator gets a status message with the counts and the path, and briefs the owner from it. The automation's summary line ends with `brief=<path> notice=<sent|skipped|failed>`.

A failed `gh` call, a missing coordinator run or an audit that did not finish shows under "Degraded mode". Counts that could not be read say `unknown` or `at least N`, never 0. A brief failure shows as `brief=failed` or `brief=unsaved` and never fails the audit job.

The audit has a time budget of 480 seconds, because Orca stops the whole job at 600 and the brief needs up to 110. `script/team-audit.sh` leaves out a check that runs past its own time limit. If the audit still runs at the end of the budget, the job stops it, keeps the findings it already printed and writes the brief. In both cases the brief says `incomplete (audit time limit reached)` and the summary line says `exit 124`. `TEAM_AUDIT_TIME_BUDGET_S` sets a smaller budget for tests. A larger value is ignored.

### Live workers that nothing watches

`script/team-audit.sh --check` reads `~/.orca/logs/fleet-watch.log` (`FLEET_WATCH_LOG_PATH` names another file). When the newest `pass ok` line is over 30 minutes old or missing, it counts the live workers on every fleet host with `script/check-fleet-status.py --json`. An idle worker counts, one whose terminal is gone does not. With at least one live worker it prints one P1 `FINDING fleet-watch`. A `no coordinator run` pass watches no worker, so it does not count as a pass (#2997).

It is a `WARN` when the log is stale and the workers cannot be read, or when the fleet-watch config has no `host_caps`. The log exists only on the host that runs fleet-watch, so run the audit on the coordinator. The finding is in the daily brief and is never auto-filed, because a person has to start the coordinator again. `TEAM_AUDIT_SKIP_LIVE_CHECKS=1` skips this check (#2999).

### Scripts that wait on stdin

A worker that runs a script with a file path hangs when the script ignores the path and reads stdin. `python3 script/lib/check-stdin-scripts.py <repo root>...` reads the Python, JavaScript, TypeScript and shell scripts under `bin/` and `script/` of each repository you name. It exits 1 when it finds one, 0 when it finds none, and 2 when a repository path is missing or cannot be read. `script/team-audit.sh --check` runs it on every audited repository and prints each result as `FINDING stdin-scripts` or `WARN stdin-scripts`. These findings show in the daily brief and are never auto-filed. The check reports each one that reads all of stdin, unless the script does one of these:

* It opens a file named by a positional argument.
* It exits non-zero with its usage when stdin is a terminal (`isTTY`, `isatty()` or `[ -t 0 ]`).
* It is on the allowlist, for a script that a pipe or a hook always feeds.

The allowlist of this repository is `FILTERS` in the check itself. Any other repository keeps its own in `script/stdin-filters.list`, one path and one reason per line, separated by a space. A line with no reason does not count.

The check reads the source and runs nothing. It does not look at `while read` loops, at test files, or at Python and JavaScript written inside a shell script. A finding names files of other repositories, so never paste one into a public issue. Each repository fixes its own scripts.

Readiness checklist for a fleet host:

* [ ] `hostname -s` is set under `coordinator` or `backup` in `~/agent-state/coordinator.conf` and listed in the fleet pull config.
* [ ] `~/dotfiles/script/fleet-pull.sh` prints `ok` for `~/agent-state` and every configured repository on every host, with no `dirty` or `detached` checkouts.
* [ ] `~/dotfiles/script/fleet-toolchain-check.sh` reports all required CLIs present and aligned with the coordinator.
* [ ] `~/dotfiles/script/install-fleet-automations.sh --status` shows `wrap-up-daily` enabled on every Orca host, `fleet-watch`, `board-sweep`, `fleet-toolchain`, `daily-program-1900`, `team-audit-daily` and `team-audit-weekly` enabled on the coordinator only, and `sync-team-skills-drift` and `weekly-update` created disabled for the user to turn on (or skips cleanly on a headless host without the Orca app).
* [ ] `~/dotfiles/script/worker-startup.sh --host-check` passes cleanly.

See [Orca automations](orca-automations.md), [Fleet watch](fleet-watch.md) and [Coordinator operations](coordinator-operations.md) for full details.

### Interpreters (asdf)

The root `.tool-versions` pins python and nodejs. Every host runs both through asdf, so
`python3` and `node` resolve the same way everywhere. Scripts keep `#!/usr/bin/env python3`
and never hardcode an interpreter path.

The user runs the bootstrap once per host:

```bash
bash ~/dotfiles/script/bootstrap-asdf-tools.sh
```

It installs asdf if missing, adds the plugins, installs the pinned versions, writes the same
pins into `~/.tool-versions`, and prints the resolved `python3` and `node`. A second run
changes nothing and says so. Pass `--dotfiles <dir>` to read the pins from another checkout.

Tests that set `HOME` to a temp dir source `script/tests/lib/asdf-pin.sh` (python tests import
`asdf_pin.py`) first. It exports the version pins and `ASDF_DATA_DIR`, since asdf looks for its
installs under `$HOME/.asdf`. `script/tests/asdf-pin-coverage.test.sh` fails when a test skips it.

## Fleet status check

`script/check-fleet-status.py` compares what Orca reports with what runs. It asks this machine and every `orca environment list` host (aliases from `fleet-workers.local.json`) for live, in progress workers, then reads each worker's terminal. A worker is really active when its terminal has a live agent process and its screen changed in the last 10 minutes (`--window-minutes N`) or shows a running tool. Others are listed as "reported active, actually idle" or "actually gone" with the dispatch id and title. Load and memory come from the fleet load sensor `worker-placement.py` reads. An unreachable host is named, never counted as 0 or full. Exit 0 when report and reality match, 1 on any mismatch or unreachable host. It only reports; the coordinator nudges or frees the workers before filling seats.

`check-fleet-status.py --count` prints one number, the workers really active on every host whose worker list it can read (a failed load probe does not matter). It exits 1 and names the hosts on stderr when a list cannot be read. `elon-tick.sh` (W3) and fleet-watch (the `work order:` line, the hourly `live=` metric) print this number, with `(Orca lists N)` in W3 when Orca rows differ, and fall back to Orca rows only when the count cannot be read. Caps and start decisions still read Orca rows. `FLEET_WATCH_REAL_COUNT_COMMAND` and `ELON_TICK_REAL_COUNT` replace the command in tests.

`script/settle-orphan-task.sh` (runs `settle-orphan-task.py`) `--run <run_id> --task <task_id> [--dry-run]` settles a `dispatched` task whose dispatch record is gone. It runs `dispatch-show --task` on this machine and every paired server first and refuses when any shows a dispatch or cannot be read. Then it runs `task-update --status failed`; if Orca still refuses because a start on a paired server is active, it fences that worker with `worker-abandon` and retries once. It never edits Orca's database.
