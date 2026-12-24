# Skills inventory

Reference for the three-tier skill architecture across `~/dotfiles`, `templates/agent-team/`, and adopted projects (**<project-a>**, **<project-b>** and future adoptions).

## Three-tier skill layout

Skills are split into three tiers so general engineering skills load everywhere on a configured Mac, team workflow skills travel inside each adopted repository (working in fresh clones, cloud sessions and Orca child worktrees), and product-specific skills stay inside their own repo.

| Tier | What | Canonical source | How a project sees it |
| --- | --- | --- | --- |
| **Tier 1: General** | 21 vendored Matt Pocock skills (`.agents/skills/.mattpocock-upstream`), dotfiles shared skills (`agent-browser`, `capture-intent`, `create-pr`, `fleet-disk-audit`, `laravel-inertia-react-structure`, `orca-team`, `resolving-merge-conflicts`, `tune-agent-docs`, `ux-ui-walk`, `write-spec`), and Orca-installed skills (`orchestration`, `orca-cli`, `orca-per-workspace-env`, `orca-computer-use`, `orca-emulator`, `orca-emulator-android`, `orca-jira`, `orca-linear`, `jira-tickets`, `linear-tickets`) | `~/dotfiles/.agents/skills/<name>/` (tracked) and `orca skills install --all` (untracked in home skill dirs) | Individual symlinks in `~/.agents/skills/<name>` and `~/.claude/skills/<name>` created by `script/setup-agent-skills.sh` (`install.sh`). No project copy. |
| **Tier 2: Team** | Team workflow skills (`elon`, `ceo`, `deploy`, `grill-backlog`, `muggle-audit`, `team-audit`) and vendored pstack skills (`poteto-mode` with `ORCA-ADAPTER.md` and playbooks, `ketchup`, `recall`, `show-me-your-work`, `correct`, `unslop`, `bro`, `benchmark-checklist`, and the 25 `principle-*` skills) | `~/dotfiles/templates/agent-team/.agents/skills/<name>/` | Not copied into a project. Linked on each machine into `~/.claude/skills` and `~/.agents/skills` by `script/setup-agent-skills.sh`. `agent-team.sh check` reports a copy or link in a project as drift. |
| **Tier 3: Project** | Product-specific skills (for example a scaffold for the project's own code patterns, a translation sync, or a walk of one of its own devices) | `<project>/.agents/skills/<name>/`, tracked in that repo | Tracked relative symlinks `.claude/skills/<name>` and `.cursor/skills/<name>` pointing to `../../.agents/skills/<name>`. |

Tier 2 skills are kept out of `~/dotfiles/.agents/skills/` so they do not load into unrelated repositories on the Mac. Product facts never live inside Tier 2 skills; they live in the project's `docs/agents/team-facts.md`, `docs/agents/deploy-facts.md` and, for the Walk and the Audit, `docs/agents/ui-walk-facts.md`.

### Testing skills

| Skill | Tier | Used for |
| --- | --- | --- |
| `ux-ui-walk` | 1 | The Walk, for every platform (web, iOS, Android and chat app) in one verdict |
| `muggle-audit` | 2 | The Audit: Area Gate, two blind walks, one owner decision, spec and tickets |
| `deploy` | 2 | The smoke check and the release gates that read the Walk verdict |
| `swarm` (pstack) | 2 | The staging live lanes |

Flowchart: [Pipeline gates](pipeline-gates.md#testing-process-gate-walk-audit).

## How each IDE and CLI loads skills

| Tool | Global skills read from | Workspace skills read from | Notes |
| --- | --- | --- | --- |
| **Claude Code** | `~/.claude/skills` (real directory with individual skill links) | `<repo>/.claude/skills` | Loads every skill; skips `disable-model-invocation` skills in role `skills:` preloads. |
| **Cursor** | `~/.claude/skills` and `~/.agents/skills` | `<repo>/.cursor/skills` | No `~/.cursor/skills` link in `$HOME` (would list every shared skill twice). |
| **Antigravity** | `~/.gemini/antigravity/skills` and `~/.gemini/antigravity-cli/skills` (linked by `script/setup-antigravity.sh`) | `<repo>/.agent/skills` (relative link to `../.agents/skills`) | Hides `disable-model-invocation` skills until named in the prompt or via `/skill-name`. |

## Tier 2 team skills and `script/agent-team.sh`

```bash
~/dotfiles/script/agent-team.sh sync [<project-root>]
~/dotfiles/script/agent-team.sh check [<project-root> ...]
```

* `script/setup-agent-skills.sh` (`link_skill`) links each Tier 2 skill from `templates/agent-team/.agents/skills/` into `~/.claude/skills` and `~/.agents/skills`.
* `sync` runs project mode, whose `remove_legacy_copies` removes Tier 2 skill copies and links from `<project>/.agents/skills`, `.claude/skills` and `.cursor/skills`.
* `check` writes nothing and reports drift in `run_check`, including any Tier 2 skill copy or link in the project and any stale generated copy. `script/team-audit.sh` runs `check` on every audited project.

## Orca owns `orchestration`; dotfiles owns `orca-team`

* Orca ADE installs and updates its official `orchestration` skill into `~/.agents/skills/orchestration` and `~/.claude/skills/orchestration` via `orca skills install --all`. Dotfiles ignores `.agents/skills/orchestration/` in `.gitignore` so git never shadows Orca's copy.
* Our coordinator and pane extensions live in `.agents/skills/orca-team/`: the coordinator rules, the known role list (`role-colors.tsv`), worker terminal cleanup (`worker-pane-close.sh`, plus `worker-pane-retry.sh`, its sourced close and verify loop), stall detection (`worker-watch.sh`), and the usage-gated launcher (`worker-start-check.sh`).
* Keep `orca-team` out of `.agents/.skill-lock.json`; `script/team-audit.sh` verifies both the lock exclusion and the presence of all `orca-team` helpers.
* Run `bash script/setup-agent-skills.sh` to create real `~/.agents/skills` and `~/.claude/skills` directories, preserve non-dotfiles skills, link tracked Tier 1 skills, and run `orca skills install --all`. Run `script/check-skill-collisions.sh` to detect shadowed skills or broken links.

## Upstream Matt Pocock and pstack skill sync

* **Matt Pocock skills (`script/sync-mattpocock-skills.sh`):** `.agents/skills/.mattpocock-upstream` records the synced upstream commit SHA and the 21 vendored skill names (`code-review`, `codebase-design`, `diagnosing-bugs`, `domain-modeling`, `grill-me`, `grill-with-docs`, `grilling`, `handoff`, `implement`, `improve-codebase-architecture`, `prototype`, `research`, `retro`, `setup-matt-pocock-skills`, `tdd`, `to-spec`, `to-tickets`, `triage`, `wayfinder`, `wizard`, `writing-for-agents`). `resolving-merge-conflicts` is also in `.agents/skills/` but is a local skill, added in PR #104 and not in `skills=`, so the sync never refreshes it and it can drift from upstream. On refresh, the script reapplies two local conventions: `CONTEXT.md` naming (in place of upstream `GLOSSARY.md`) and `.agents/skills/.mattpocock-local.patch` (the machine-checkable ticket contract sections in `to-tickets`). Upstream `implement-spec` (uses subagents instead of Orca workers) and `pr` (conflicts with our PR body rules) remain unvendored.
* **pstack template skills (`script/.pstack-template-upstream`):** vendored under `templates/agent-team/.agents/skills/` with Orca translation rules in `orca-adapter/ORCA-ADAPTER.md`. The pstack `tdd` ("TDD Bug Fix") is vendored as `tdd-bugfix` through the `rename=tdd tdd-bugfix` line of that file, so Tier 1 `tdd` (the Matt Pocock red green loop) and the pstack bug fix skill never share a name (issue 1801). A rename also rewrites the `name:` line and the `/tdd`, `**tdd**`, backticked `tdd` and `tdd/SKILL.md` mentions in the copied Markdown.
* **Weekly maintenance (`script/weekly-update.sh`):**

  * Three PR slices from `origin/main` (at most): `mattpocock` (`sync-mattpocock-skills.sh` + `script/tests/sync-mattpocock-skills.test.sh`), `pstack` (`sync-pstack-template-skills.sh` + `script/tests/sync-pstack-template-skills.test.sh`), `toolchain` (Node LTS on the current major via `nodejs.org` index or fixture, `.tool-versions` pin, `script/tests/install_node.test.sh`). Never merges; push and `gh pr create` unless `WEEKLY_UPDATE_NO_PUSH=1`.
  * Project roots: optional `script/weekly-update.projects.conf` (gitignored) or `WEEKLY_UPDATE_PROJECTS`. Preflight runs `check-skill-collisions.sh` and `agent-team.sh check`. Apply to projects only when `WEEKLY_UPDATE_SYNC_PROJECTS=1`.
  * Commits `docs/agents/drafts/weekly-skill-impact-<date>.md` on the mattpocock or pstack branch (citation and diff report only; never edits role or team agent files). One section per slice: a rerun on the same date replaces the pstack section. A missing citation root prints a `WARN` line.
  * Toolchain stdout summary adds report-only lines for bun, a brew outdated sample, and agent CLIs on PATH. No `brew upgrade` in this script. Node major jumps stay on the pin until you decide.
  * Post-merge on machines (not automated here): re-run `install.sh`, `bash script/setup-agent-skills.sh`, and `orca skills install --all` after merging skill PRs. Unattended fleet schedules must not run this script (it opens branches and pushes).
