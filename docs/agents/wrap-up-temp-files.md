# Worktree cleanup: agent temp files

`script/wrap-up.sh` also clears the temp files agents leave behind. Read this before changing what it removes or where agents write.

## Inventory

| Location | What it holds | Rule |
|----------|---------------|------|
| `/tmp/claude-<uid>/<worktree-slug>/<session>/` | Claude Code per-project scratch tree, including throwaway Chrome profiles | Removed per session dir. The slug is the worktree path with every non alphanumeric character turned into `-`. |
| `/tmp/claude-<uid>/qa-*` | Loose QA and screenshot dirs, including Chrome Dev throwaway profiles | Age rule only. |
| `/tmp/NNNN-*.log`, `/tmp/NNNN-*.sh` | Loose logs and scripts workers wrote straight to `/tmp` | Age rule only, files you own. |
| `/tmp/playwright-artifacts-*`, `/tmp/playwright_chromiumdev_profile-*` | Playwright output and profiles | Age rule only. |
| Per-user temp dir `com.google.Chrome*.code_sign_clone` (macOS) | Chrome launch clones | Held open check only. |
| `~/.cache/agent-team/walks/` | Fixed muggle walk slots (`slot-1/`, `slot-2/`) and `archive/` | Treated as a container by `wrap-up.sh --daily` (7 day TTL via `WRAP_UP_DAILY_SCRATCH_DAYS`). Keeps `walks/`, `walks/archive/`, `walks/slot-*/`, and skips `walks/slot-*/.claude/` regardless of age. Prunes expired entries inside `walks/archive/` and expired non `.claude` entries inside `walks/slot-*/`. |
| `~/.gemini/antigravity-cli/{conversations,brain,log}` | Antigravity CLI session data and logs | Pruned by `wrap-up.sh --daily` past `WRAP_UP_GEMINI_TTL_DAYS` (default 7 days) when not open in `lsof`. Keeps `conversation_summaries.db`, `bin/`, `skills/`, `builtin/`, `mcp/`, and settings. |
| `~/.gemini/antigravity-browser-profile/`, `~/.cursor/chrome-dev-agent-profile/` | Agent Chromium browser profile caches | Prunes only `Cache`, `Code Cache`, `GPUCache`, `GrShaderCache`, `ShaderCache`, and `Service Worker/CacheStorage` when the profile is idle (no live `SingletonLock`, no open files in `lsof`). Keeps cookies, auth, Local Storage, Preferences, and extensions. |
| `~/.claude/{projects/*/*.jsonl,file-history,debug}` | Claude Code transcripts, file history, and debug files | Muggle walk slot transcripts keep their 3 day TTL (`WRAP_UP_MUGGLE_TRANSCRIPT_TTL_DAYS`); other project `.jsonl` transcripts, `file-history/`, and `debug/` prune past `WRAP_UP_CLAUDE_TRANSCRIPT_TTL_DAYS` (default 14 days) when not open in `lsof`. Never touches `*/memory/*`, `MEMORY.md`, `~/.claude/state/`, `skills/`, `agents/`, or `settings.json`. |
| `~/.grok/{sessions,downloads,agent-host-daemon}` | Grok sessions, downloads, and daemon log/temp files | Pruned past `WRAP_UP_GROK_TTL_DAYS` (default 7 days) when not open in `lsof`. Preserves auth, config, locks, sockets, databases, and any download targeted by `~/.grok/bin/*` symlinks (fails closed if `~/.grok/bin` is unreadable). |
| `~/.local/share/*-regression/{reports,logs,artifacts,traces,screenshots,test-results,playwright-report,runs}` | Regression run output directories | Pruned past `WRAP_UP_REGRESSION_TTL_DAYS` (default 7 days) when not open in `lsof`. Preserves `checkout/`, `durations.json`, and `runtime.conf`. |
| `~/.gradle/{daemon/*/*.out.log,caches}` | Gradle daemon logs and stale build caches/transforms | Prunes `daemon/*/*.out.log` past `WRAP_UP_GRADLE_DAEMON_LOG_TTL_DAYS` (default 7 days) and stale `caches/` build caches and transforms past `WRAP_UP_GRADLE_CACHE_TTL_DAYS` (default 14 days) only when nothing under `~/.gradle/` is open in `lsof`. Never touches `jdks/`, `wrapper/`, or `modules-2/`. |

Not in the inventory, so never touched: Bun and package caches (not created by agents), anything else in `/tmp`, and anything under a worktree.

## When an item is removable

Preview (the default) lists each item with its size. `--apply` removes it. An item is removable when no process holds it open (`lsof`) and either:

- its worktree no longer exists (a session dir whose slug matches no directory on disk), or
- nothing inside it changed for 24 hours.

## Never removed

- Anything a running process holds open, or any item when `lsof` is missing or fails.
- The current session's own scratch dir (the session id env var, or a dir that contains the working directory).
- The coordinator inbox waiter files `elon-wait.sh` and `elon-waiter.json`.
- Under the state dir (`~/.local/state/agent-team/`), `wrap-up.sh --daily` prunes only explicit expired dump/log patterns (`*.log`, `*.log.*`, `*.dump`, `*.dump.*`, `*.out`, `*.err`, `fleet-watch*.bak-*`, `fleet-health*.bak-*`, `debug-dump-*`) older than `WRAP_UP_STATE_TTL_DAYS` (1 to 3650, default 14 days). Unknown files, rescued backups (`agent-state-*`, including everything under `agent-state-untracked-<date>/`, bundles, and patches), `worktree-removals.log`, `elon-wait.sh`, `elon-waiter.json`, `elon-open-work.md`, `elon-owner-asks.md`, `answered-asks.txt`, `fleet-watch*.json`, `fleet-health*.json`, `fleet-load.sh`, `host-telemetry.json`, `support-bot-health-state.json`, `usage-gate-runtime-pauses.json`, `self-regression-daily.md`, `self-regression-briefs/`, `startup-locks/`, `usage-gate/`, `wrap-up-*`, `weekly-cache-clean.*`, `weekly-cache-clean-*.stamp`, and `*.lock` are never removed.
- Standard `wrap-up.sh` (non `--daily`) still never removes anything under the state dir.
- Muggle walk slot hook folders (`~/.cache/agent-team/walks/slot-*/.claude/`) are skipped by `wrap-up.sh --daily`, regardless of age.

## Muggle walk slots

Fixed muggle walk slots live under `~/.cache/agent-team/walks/slot-1` and `~/.cache/agent-team/walks/slot-2`, with archived walks in `~/.cache/agent-team/walks/archive/`.

- `script/worker-startup.sh` accepts only a real `slot-*` folder under `~/.cache/agent-team/walks/` (refusing any other path before moving or writing), removes plain `.DS_Store` files, automatically moves earlier walk folders, briefs, and reports out of the target slot into `walks/archive/` before starting a muggle, writes the new brief inside `<slot>/<walk-id>/brief.md`, and fails closed if any stray file remains outside `.claude/` and the new walk folder.
- `script/muggle-walk-close.sh <slot> <walk-id>` refuses any folder that is not a real `slot-*` under `~/.cache/agent-team/walks/`, deletes any `shared-screenshots/` copies inside `<slot>/<walk-id>`, and archives the finished walk folder into `walks/archive/`.
- `script/agent-team.sh machine` creates `walks/slot-1`, `walks/slot-2`, and `walks/archive` and performs a one-time move of legacy `~/muggle/` and `~/.claude/state/muggle-scratch/` directories into `walks/archive/`.
- `wrap-up.sh --daily` hides idle Orca folder workspaces matching `~/.cache/agent-team/walks/slot-*` (alongside legacy `~/muggle/walk-*`, `muggle-scratch*`, `muggle-web-*`, `muggle-delta-*`, and `muggle-ios-*`) when they have zero active terminals.

## Coordinator waiter location

The inbox waiter script and its output file live in `~/.local/state/agent-team/` (`elon-wait.sh`, `elon-waiter.json`), not in `/tmp`. A coordinator that still uses the old `/tmp` paths keeps working because worktree cleanup leaves both locations alone. Switch by pointing the waiter script and its fleet-watch pattern at the new paths, then delete the old files by hand.

## Where workers write

Temp files go only inside the session scratch dir or `<worktree>/.scratch/`, never loose in `/tmp`, so this inventory stays complete.

## Testing

`script/tests/wrap-up-temp-files.test.sh`. Any test that runs `wrap-up.sh --apply` must point `WRAP_UP_SCRATCH_ROOT`, `WRAP_UP_LOOSE_ROOT` and `WRAP_UP_STATE_DIR` at disposable dirs, or it cleans the real host.

## Branch safety and planning

Both preview and apply run a real `git fetch --prune origin` before planning. Preview
updates remote-tracking refs while leaving local and remote branches, worktrees,
and files intact.

Local and remote branches are kept when they are the repository default branch,
`gh-pages`, the GitHub Pages source branch, a protected branch, or an `archive/*`
branch (kept on every delete route, including ancestor, closed-PR, patch-merged,
stale, `--worktrees-only` and `--branch`). The default comes from GitHub with
`origin/HEAD` as a fallback; Pages and protected branch metadata come from GitHub.
Unavailable or malformed safety metadata keeps all branches, with a reason, rather
than guessing that they are disposable. When `wrap-up.sh` fast-forwards a clean
`main` checkout, it runs `script/setup-orca.sh` so `~/.orca/presets.json` stays
linked on every host.

Apply checks each remote branch with `git ls-remote` immediately before deletion.
A missing branch, a changed SHA, or a failed lookup is reported as kept. Deletion
leases also reject a change after the check; batch pushes are atomic and failed
batches retry branches individually with fresh checks.

When `lsof` is missing, the summary includes one line with the counts of worktrees
and Chrome clones kept because process activity could not be checked.

Run `bash script/tests/wrap-up-branch-safety.test.sh` for branch protection,
fetch/prune and deletion races, and the missing-`lsof` summary.

## Terminals and worktrees

A fleet host (`--worktrees-only`) closes the terminals of its own Orca, by the same rules as the coordinator. Before this, it closed none, so every old terminal looked like a user and kept its worktree.

A local terminal with no dispatch and no running agent is closed, and its worktree is then removed if it is clean and merged (untracked `.orca-install-stamp`, `.continual-learning.json` and image files do not count as dirty). Kept, with the reason printed: a running agent, an unsettled or never-settled dispatch, a `lead-` worktree, uncommitted work, the main checkout, the caller's own terminal, output in the last 10 minutes, and anything the holder check cannot clear. Ended worker panes are swept within a bounded per-round budget, pruned only when `worker-list` is complete, and removed through `pane_record_rm` only after strict terminal inventory proof confirms the pane terminal is gone. Test: `script/tests/wrap-up-unknown-owner.test.sh`.

### Release and close on every environment

Each run reads every Run on this Orca and on every environment, then does two fleet wide steps before the worktree check.

Release: a worker whose state is succeeded, stopped or failed, or whose liveness is exited or sleep, and whose terminal state is not released, retained, or `release_unknown`, gets `worker-release --dispatch <id>` (with `--environment` for a remote one). A row already in `release_unknown` has a recorded terminal that no longer resolves; it is not asked again and is counted once in the summary as needing no action. Fleet watch stops counting that row once it proves the worker is gone. A ready or in progress worker that is live is never touched, nor the caller's `$ORCA_TERMINAL_HANDLE` or a Run coordinator's terminal.

Close: on a remote environment a terminal whose worktree has only settled dispatches is closed (setup and plain shell panes included), and so is one whose worktree this run removed (a second pass after the worktree step). A terminal in a worktree with no dispatch record stays kept as unknown user, since it may be a user session, a dev server or another coordinator. Kept: a terminal outside a worktree, a running agent, a main terminal, and, on a scheduled round, a local shell whose last output is inside 60 minutes. A scheduled round closes a local shell with no dispatch and no agent once that output is at least 60 minutes old. A shell whose worktree or working directory belongs to a live dispatch stays open on a scheduled round and on a manual run. A worker that has ended (worker_done, stopped, exited, or a gone terminal) does not keep its terminal open merely because release has not finished. Terminal close runs before worker release.

The dry run lists every `Release worker` and `Close terminal` line, and apply does exactly that list. Test: `script/tests/wrap-up-fleet-release.test.sh`.

### One apply at a time, and runtime bounds

`--apply` takes a lock file (`wrap-up-apply.lock` in `WRAP_UP_STATE_DIR`, default `~/.local/state/agent-team`). A second apply prints the holder and exits 75; a scheduled round logs it as a skip. A dry run takes no lock. The summary counts print before the pane close step. Worst case for `--apply`: `WRAP_UP_TOTAL_TIMEOUT` (900 s) plus the pane step, which is capped at `WRAP_UP_PANE_TIMEOUT` (1800 s) with every call inside it limited to `WRAP_UP_PANE_CALL_TIMEOUT` (10 s). A dry run takes about 5 minutes for one repo.

## Browser sweep

After the dispatch inventory, worktree cleanup closes stale throwaway browsers: a main Chrome Dev or Chromium process whose `--user-data-dir` is under a temp root, and agent-browser daemons. Stable Chrome and any profile outside temp are never candidates. It keeps a browser younger than 2 hours, with a live parent that is not pid 1, in an active dispatch path, with an unreadable working directory, or when no complete dispatch inventory was read. It stops by pid with TERM after rereading the pid. Tests: `script/tests/wrap-up-browsers.test.sh` (seams `WRAP_UP_PS_CMD`, `WRAP_UP_KILL_CMD`; in test mode the sweep runs only when both are set).
