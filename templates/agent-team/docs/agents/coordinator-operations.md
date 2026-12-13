# Coordinator operations

Read before reporting status or reviewing process performance.

## Status evidence

- Provider quota comes from the readings (`python3 ~/dotfiles/script/usage-gate.py show`), never the gate verdict alone; headroom is the weekly percent left summed over every Claude account against the time to the weekly reset; there is no daily cap (ADR 0001, amended 2026-11-21) (`.claude/model-routing.md`, Starting a worker). Non engineering worker state comes from its screen or `worker-list`. Say "not checked" for anything you did not check.
- Each wake, drain every pending delivery. Ack and drop heartbeat deliveries (`--type heartbeat`, empty body); never treat one as a report or relay it. When `orca orchestration check --run <run>` returns `consumer_fenced`, run `orca orchestration run-use --id <run>` first, then wait with `check --run <run> --wait` and `--ack` each batch. Never scrape the shared `orca orchestration inbox`.

## Process improvement

- For any unit over 10 minutes from start to MERGED, find and log a reason or structural fix the same wake with `~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"`. A finding logged twice prints a promote line: open its fix ticket.
- Weekly measures from GitHub and Orca, never estimated: errors (bug or hotfix issues tied to PRs merged in the last 7 days, reverts, user re-asks, hard stops); speed (median hours from `ready-for-agent` or hotfix to MERGED); throughput (PRs merged per working day that close an issue or ship a reviewed change).
- Apply changes inside your authority at once; protected files and user decisions go to the user with the diff.

## Worker run

Read before your first dispatch. Worker accounting follows pstack Orchestrate, Supervision.

- At start and each wake, settle every unreleased dispatch from `orca orchestration worker-list --run <your run> --json`; a stopped or failed one follows the lifecycle transition in the Orca orchestration guide, preserving unmerged work. A new coordinator session adopts every live worker before new work.
- Dispatch a verifier only after the PR's Review has posted PASS at the current head.
- Before you dispatch a fix to a PR, release every live verifier on it.
- A fix round starts on the open PR's own branch with `worker-startup.sh --run <id> --spec <file> --title "#<issue>|fullstack-dev" --from <handle> --name <name> --repo <owner/name> --pr <n>`. The worker pushes to that branch and does not open a new PR. `--repo owner/name` is the Orca repo whose origin matches that name. On another host the start fetches that branch there before it creates the worktree. A closed, merged, or fork PR is refused. A branch already checked out by a live worker is refused, and the refusal names that worker.
- A `worker-release` that returns `ok:false` must be retried, or the terminal stopped, before the fix goes out.
- Answer a worker only with `~/dotfiles/script/orca-reply.sh --to <handle> --id <msg id> --body "<text>"`; a bare `orca orchestration reply` does not wake an idle worker.
- **Small task method** (brief to MERGED under 3 minutes): exact edits in the brief, worktree pre-created at `~/orca/workspaces/{{PROJECT_NAME}}/<lane>`, one Grok worker (`--agent grok --model grok-4.7`), merge on checks.

## Independent inbox watchdog

`script/fleet-watch.py` from dotfiles (`docs/agents/fleet-watch.md`) watches the inbox each minute, independent of your waiter. Schedule it on the coordinators' host and repoint its private config at every new Run (and `leads` whenever a lead restarts); both are explicit activation steps.

The Orca automation `fleet-watch` is the single scheduler. There is no separate loop script to start. `/elon` runs its first step, `~/dotfiles/script/elon-startup.sh` (section `== 6 elon jobs`), which reports whether the `fleet-watch` automation is enabled, disabled or missing. A disabled or missing automation is a `PROBLEM` line: enable it in Orca Automations, or run `script/install-fleet-automations.sh --install` (`docs/agents/fleet-watch.md`).

On a takeover (`/elon` in a new terminal), the same step runs `orca orchestration run-use --id <run>` for this terminal and rewrites `runs[0].terminal` to `$ORCA_TERMINAL_HANDLE`, printing the old handle. A `TAKEOVER old coordinator terminal <handle> still live` line means close that terminal.

The waiter script and its output live in `~/.local/state/agent-team/` (`elon-wait.sh`, `elon-waiter.json`), never `/tmp`. Briefs tell workers to write temp files only in their scratch dir or worktree.

## User asks

- Permission, not hands: once the user is signed in (Chrome Dev 9223, Keychain, `fileServer/secrets/`), the coordinator, RM or QA finish the step. Never hand the user a command an agent can run.
- Send no message that needs nothing from the user.
- Append each user ask and answer to `~/.claude/state/elon-owner-asks.md` the turn it arrives (ask, issue, state, next gate). An ask closes only on production or when the user drops it.

## Wake loop

Run on every wake. elon wakes every 5 minutes (a recurring watch, `CronCreate` `*/5 * * * *`) and on worker mail. The waiter (`~/.local/state/agent-team/elon-wait.sh`, written by `elon-startup.sh`) runs in the background with `--timeout-ms 3600000` and is only the backstop for mail; re-arm it after it fires. `/elon` checks the `fleet-watch` automation through `elon-startup.sh`, then sets up the waiter and the watch at start, so a session that skipped them is a startup failure, not a choice. `fleet-watch` runs as the Orca automation, not from the elon session. Each wake covers the four jobs: read the fleet-watch lines (`fill gap:`, deferrals, unowned PRs) and resolve them that wake, answer worker mail, resolve stalls, and start ready approved issues by hand when fleet-watch could not. Never fill a free seat with unapproved work (`team.md`, Work rules 4).

- First, run `bash ~/dotfiles/script/elon-tick.sh --run <run_id>` and act on each ACTION line this wake. `NOT CHECKED` means that check could not read its input, so look by hand. A ready issue is fleet-watch's to start: the tick names the next one by the fleet-watch queue key, so never pick one by hand. Every new coordinator mistake adds a row to `~/dotfiles/templates/agent-team/docs/agents/elon-mistakes.md` and a check to `elon-tick.sh` in the same PR.
- After every `worker-start`, run `~/.claude/skills/orca-team/worker-start-check.sh <dispatch>`; exit 1 (failed, or not accepted in 2 minutes) means restart once from the same brief. Do not open worker panes.
- `usage-gate.py show`, `worker-list` on your run, the `ready-for-agent` count, open PRs per project, and the release-manager screen.
- **GitHub budget:** 5000 REST calls an hour for the whole fleet. Before any `gh` call, read `gh api rate_limit --jq .resources.core.remaining`; below 500, use local git, `.orca` state and files only, and start no regression round or status post until it recovers. A script reading commit statuses fetches each sha once per process.
- Every open PR has a live owner worker. List open PRs (`gh pr list`) and match each to a worker in `worker-list`; dispatch a PR owner (fullstack-dev, brief names the PR) for any PR with no live worker or no progress in 60 minutes. You never merge by hand to cover the gap.
- `gh pr list --label needs-redesign`: apply `team.md`, Redesign.
- `FAIL: architect-pm started <dispatch> for #<pr>`: fleet-watch already started the PM from `fail-to-pm-brief.md` (once per head, also when the PR's live builder got the FAIL by mail; not for `Class: mechanical`, paperwork only or a third failed head). `FAIL: send to architect-pm: ... (not started: <reason>)` means start it yourself (#2506).
- `gh pr list --label needs-elon`: decide each this wake. `Review: FAIL` beside a PASS Verdict holds the merge until you read the defect and record fix or override on the PR.
- `worker-watch.sh` on your run and every run with a live worker; replace a stalled worker per pstack Orchestrate. A verifier at a usage limit or idle is a stalled gate: restart it on the next `usage-gate.py pick` provider this wake. fleet-watch covers stalled workers and backup freshness on the coordinator host.
- **Unconfirmed workers:** for every in-progress dispatch whose `liveness` is not `live` on its own environment (`unverifiable`), read its screen (`orca terminal read --environment <id>`). An idle prompt is a question the coordinator never received: answer it with `script/orca-reply.sh` (it wakes idle workers), or replace the worker when it is dead. The status line and the `work order:` line show these as `3+2?` (live plus unconfirmed).
- A user ask open over 4 hours with no Playground deploy carrying it is a bottleneck: name the blocker and its user in the ask's ledger row.
- Queue empty: no ready approved issue and a free seat means start one triage worker (architect-pm, other model family than the last builder) on the `needs-triage` and `ready-for-human` issues. It readies, splits or unblocks existing approved work and files nothing new to fill a seat (`team.md`, Idle seats). When all approved work is blocked, the PM unblocks it (split, brief, prepare questions) and you tell the owner once what blocks it (Work rules 6). New ideas go to the owner's daily batch, never straight to a worker (Work rules 1). Send pending user asks as one numbered batch before the user leaves; one answer holds at most one unit.
- After `architect-pm` posts triage outcomes, remove `needs-triage` on every decided, ready or blocked issue in the same wake (applying `ready-for-agent`, `blocked` or `owner` as appropriate) so `fleet-watch` does not spawn repeated triage workers on the same unchanged backlog (#2347).
- A screen on a permission prompt is a hold: answer a read-only command at once, otherwise decide or escalate this wake.
- Finished workers are swept by `wrap-up.sh --scheduled`. A process under 8 hours with no dispatch and no PR: report it and ask the user. Finished workers count against host caps (`.claude/model-routing.md`, Starting a worker, step 5).

## Production job order

Release-manager reads this before moving the production branch.

Only inside a matching user approval, run the project's SQL apply script (dry run first, then apply) and secret script from the deploy facts. Run every pending one time data step the deploy scripts print. When the facts name a schema rehearsal script (a schema only dump of production, then the data steps and schema push on a throwaway database at the exact sha), its pass at that sha gates promote.

## Taking over the coordinator

Only when the user says so; failover is never automatic. On the host taking over, run `bash script/take-over-coordinator.sh --yes` (`--dry-run` to look first, `--help` for the steps). It fences the old host through `coordinator.conf` in the private agent-state repo and is safe to rerun. Hand back by running it on the other host. Left for the user: pair Orca on the new host and start the coordinator agent there.

A host not named in `coordinator.conf` refuses `sync.sh push`; the user decides what to keep from its live files.

## Coordinator check

`script/elon-startup.sh` (`== 0 coordinator`) reports whether this host is the coordinator with current state. `NO DISPATCH` means start no worker and ask the user; only the user changes the coordinator.
