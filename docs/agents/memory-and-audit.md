# Memory and audit

Read before saving lessons or notes, running `team-audit`, reading metrics or observations, wrapping up, or changing skills. Index: [Agent team reference](team-reference.md).

## Targets

| Measure | Target |
| --- | --- |
| Start to merge, median | 60 minutes or less |
| Checks fail on first pass | 15% or less |
| Reopened or hotfix | 2% or less |
| P0 reaching production | 0 per month |
| Ready to worker start | 15 minutes |
| Build | 40 minutes |
| Checks | 10 minutes |
| Review | 10 minutes |
| Daily staging tests | 15 minutes |
| `heavy-gate` wait, median | 2 minutes or less |
| Worktrees on a host | Running workers plus a fixed list |

Missing data reads as unknown, never zero.

## Context, notes and backups

Project instructions (`AGENTS.md`) load always. Short cross-project rules live in `~/.claude/notes/` (`.agents/claude/notes/`) and the Obsidian vault holds deep docs. Add a lesson from any project:

```bash
~/dotfiles/script/contribute-to-agents.sh nextjs "Nested route-group layouts cause dev 404s"
```

```bash
bash script/backup-claude-desktop.sh   # Claude Desktop settings into init/
```

## Skills

Reusable skills live in `.agents/skills/<name>/` and are visible to Claude Code, Cursor and Antigravity through individual links in `~/.agents/skills` and `~/.claude/skills` (also read by Cursor), and the Antigravity `skills.json`. A project skill with the same name as a central one silently wins, so keep the two sets apart:

| Kind | Lives in |
| --- | --- |
| Reusable across projects | here, `.agents/skills/<name>/`, and nowhere else |
| Project specific | `<project>/.agents/skills/<name>/`, with symlinks from `<project>/.claude/skills/` and `<project>/.cursor/skills/` |

Run `bash script/setup-agent-skills.sh` to migrate legacy tree links to real directories. It retains tool-installed skills and their lock data, leaves the old source intact, links only tracked dotfiles skills, runs `orca skills install --all` when `orca` is on `PATH`, and prints its actions. Existing tool folders and foreign links are preserved, including same-name conflicts. `DOTFILES_SKIP_SYSTEM_SETUP=1 bash install.sh` also performs this migration without installing software. The skill inventory requires a Git checkout.

Run `script/check-skill-collisions.sh` to find a project skill that shadows a central or Orca-bundled one, a broken symlink, or a missing `SKILL.md`. MCP secrets go in `~/.claude/settings.local.json` (gitignored). Paths reference: [AGENTS.md](../../AGENTS.md).

## Tools

### Cleanup, audits and weekly maintenance

| Tool | Purpose |
| --- | --- |
| `script/wrap-up.sh` | Previews and prunes finished worktrees, merged branches (protecting `archive/*` tags), ended Orca terminals/panes (25s budget), stale temp browsers, Chrome clones and agent temp files (`--fleet`, `--scheduled`, `--daily`). |
| `script/worktree-idle.py` | Exits 0 only when `orca terminal list` positively confirms a worktree has zero active terminals. |
| `script/team-audit.sh` | Six deterministic checks: skill sync (`agent-team.sh check` per project), 800-word role budget, banned wording, skills (frontmatter, lock, helpers, role `skills:` names), ready-for-agent label conflicts, and `Owner-approved:` trailers after a baseline sha. `--log` writes the observation TSV; `--report` adds the metrics. |
| `script/team-audit-metrics.ts` | `bun script/team-audit-metrics.ts --repo <owner/name> [--days <n>] [--json] [--dispatches <tsv>]` prints the weekly delivery metrics from GitHub PRs and issues (`median_ticket_start_to_merge_minutes`, `first_pass_checks_fail_rate`, `first_pass_verdict_rate`, `p0_filed_this_month`, `p1_filed_this_month`, `reopened_or_hotfix_rate`) and, with `--dispatches <tsv>` (the worker dispatch log, one `issue<TAB>dispatched_at` row per dispatch), the queue, build and merge stage times per merged PR. `--fixture <data.json>` reads a file instead of GitHub. No project keeps its own copy. |
| `script/verdict-to-merge.py` | `python3 script/verdict-to-merge.py --repo <owner/name> [--hours <n>] [--split <ISO time>] [--json]` prints the minutes from the PASS Verdict at the merged head to the merge for each PR merged in the window: p50, p75, p90, p95, max, a bucket count and the slowest PRs, each with a cause by wait time (`ship-at-verdict`, `waited-for-pass`, `waited-over-15`, `main-red`). `--split` compares the Verdicts before and after a change. `--fixture <data.json>` reads a file instead of GitHub (#1731). |
| `script/weekly-update.sh` | Weekly maintenance runner that updates Matt Pocock skills, pstack template skills, Bun and Node LTS across three tested PRs and one user summary. The summary also carries the dependency lines from `check-deps-weekly.sh`. |
| `script/check-deps-weekly.sh` | `check-deps-weekly.sh [--dry-run] [<project dir>...]` runs `bun outdated` and `bun audit --json` in each project (root and `web/`; the Orca repo list when no directory is given) and prints one line each: `ACTION REQUIRED` for critical or high advisories or an outdated `better-auth`, `next` or `prisma`, `CHECK FAILED` when bun could not answer, else `clean`. Read only: it never updates a project or calls `gh`. |
| `script/prepend-recent-change.ts` | Prepends dated change summaries to project changelog or recent-change files. |
| `script/shellcheck-dotfiles.sh` | Runs `shellcheck --severity=error` on the repository's shell entrypoints. |
