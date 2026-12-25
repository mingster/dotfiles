---
name: orca-team
description: >-
  Close ended Orca worker terminals and legacy panes after release, and
  detect stalled workers with worker-watch. Complements Orca's
  orchestration skill for projects using the agent team.
---

# Orca team tooling

This skill complements Orca's `orchestration` skill. Load its version-matched guide
with `orca skills get orchestration` before coordinating workers; Orca owns that
skill and its lifecycle commands. Dotfiles owns the close and watch helpers here.

In a project with the agent team (it has `.claude/agents/elon.md`), the default Orca coordinator
is the `elon` role. Elon owns the cross-project objective, cross-role DAG, dispatch and completion
review. `tech-lead` is a teammate that coordinates engineering integration and reports to Elon. Keep
this split explicit in task messages and completion reports; CEO recommendations never replace
human-owner approval or required independent review.

`worker-watch.sh <run_id>` next to this file flags STOPPED (provider limit or network error),
IDLE (empty input prompt without busy markers), BLOCKED_DIALOG (trust dialog), BLOCKED_APPROVAL (pending tool approval prompt) and LOW_CONTEXT;
each exits 4, while OK exits 0. Run it as `~/.claude/skills/orca-team/worker-watch.sh`.
It also prints `CONFLICTING_PR <repo>#<pr> <branch>` (exit 4) for an open PR GitHub marks CONFLICTING, read from `WORKER_WATCH_PR_REPOS` or the current repo; tell that builder to merge `origin/main` at once. A gh error or timeout only prints a note, and `WORKER_WATCH_SKIP_PR_CONFLICTS=1` skips the check.
On IDLE or network STOPPED, send the worker a resume message with
`orca terminal send --terminal <handle> --text "Resume the assigned task and report its outcome." --enter`
at once; never leave it waiting.
`worker-watch.test.sh` is its test.

Worker mirror panes (`worker-panes.sh`, `worker-pane.sh`) were retired on 2026-12-23 (#2857). Watch workers with
`worker-watch.sh` and `orca orchestration worker-show`.
The moment the coordinator validates a worker's report (or the worker fails), it runs `~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>`. To stop a live worker, run it with `--stop` instead (`worker-stop`, then the same release); add `--environment <env>` for a remote worker. Either one sets the card `completed` when the branch has no open PR. Either one also removes a `live-check-server.sh` lock the dispatch left on this host (`~/.local/state/live-check/*/lock/owner` holds `dispatch=<dispatch_id>`, or no dispatch and a `terminal=<handle>` of that worker that no live dispatch reuses), but keeps a `run` lock whose process is alive. An `acquire` lock on another host, or under a `state_dir` outside that folder, ends with its lease (600 seconds by default). `--release` runs `worker-release`, records a released marker (Orca keeps external terminals on release, so the marker lets a later sweep, wrap-up's included, close them while the worktree still exists) and closes any legacy pane record left in `~/.cache/orca-worker-panes/` (a missing or empty state dir is fine) and every terminal of the dispatch still in `orca terminal list`: the handles `worker-show` reports (agent and setup terminals) and any terminal whose `worktreePath` matches the linked git worktree the worker created or reused (its `.git` must be a file, so main checkouts are matched by worker handle only). A dispatch still running keeps its terminals, and so does a terminal that any dispatch not in a final state also uses (a retry started with `--retry-of --terminal` reuses the failed dispatch's terminal; the script reads every page of `worker-list` and keeps such a handle with its record), and the owner's own sessions and other projects' terminals are never matched. Records are removed only after verified disappearance; unfinished closes remain recorded for a later sweep. Only positively ended dispatches authorize closure, including recorded panes: state `succeeded`, `completed`, `failed`, `cancelled` or `released`, stage `released`, or liveness `exited`. `worker_state.py` reads the flat Orca JSON first and the older nested shape as a fallback. Release closes at most the agent terminal, so after a confirmed release the script closes the remaining exact handles itself (never the agent terminal, never the caller's own `ORCA_TERMINAL_HANDLE`). Run with no arguments on every wake to close recorded panes of ended dispatches whose linked worktree no longer exists (a settled dispatch whose worktree is still there may be on a correction pass, so the sweep keeps it; explicit ids skip this check) and discover leftover terminals via every page of `worker-list`, restricting newly discovered dispatches to the current project's identity from live terminal metadata (discovery is skipped if that identity is unknown), using the same worker-handle and exact linked worktree matching rules; `worker-pane-close.test.sh` is its test.
`role-colors.tsv` lists the known team roles; `script/start-remote-worker.sh` reads it to accept a task title's role. Add a line there for a new role.
