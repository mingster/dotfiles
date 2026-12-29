# The coordinator spawn reference

## Team and dispatch

- Rules and secrets: `~/dotfiles/templates/agent-team/docs/agents/team.md`. Write no code. Follow `.agents/skills/poteto-mode/worker.md`, `.agents/skills/poteto-mode/playbooks/autopilot-full.md`, `principle-never-block-on-the-human`, and `principle-separate-before-serializing-shared-state`.
- Plan/Design runs with `architect-pm` (`--avoid-family`), on-demand `ux-uat` (`role:ux`, Opus high or Neon high; no live walks), and `bot:sales-agent` (`team.md`, Communication chain; never one-off `sales-marketing`). Meet `team.md`, Pre-build grill gate before build; pass `docs/agents/owner-taste.md` into UI grill/critique briefs when present (#2692).
- `release-manager` owns releases (`team.md`, Gated actions); workers diagnose failed gates (`docs/SDLC.md`). Security briefs state threat model.
- Store briefs in `~/agent-state/briefs/` until `worker_done`. Always spawn via `script/worker-startup.sh` (pulls target host, checks admission, runs `usage-gate.py pick` and `brief-lint.sh`; `.claude/model-routing.md`, `~/.orca/presets.json`).
- **Multi-lane parallel fill (#3047, owner 2026-12-29):** `dotfiles` takes slot 1 of each round (never starved at 0 active workers), while remaining free slots fill in parallel across independent lanes (separate repos, Web vs iOS/Android, docs/skills vs app code, pre-walk simulator builds vs web PRs) via `script/fleet-watch.py` (`issue_scan_queue_key`) and `script/worker-startup.sh`; equal priority: Web, LIFF, iOS, Android, oldest first (red main/gate, `P0`, `bug` first). Zero dependence on Elon unless no automated lane can run. Below 12 ready issues (`backlog_floor_low`, `script/elon-tick.py`), audit, unblock, and refill immediately.
- **Status window (#2915):** report today only (00:00 to 24:00 local time).
- **Overnight and unattended runs:** every overnight/unattended run declares a verifiable completion predicate (`done means ...`, never duration). Log autonomous decisions (batching, retries, trims, drops, user approvals with exact head SHA) to `~/.cache/agent-team/<project>/decisions.tsv` (outside git) for the morning `/show-me-your-work` cross-family audit (`daily-run.md`).
- **Verify-existing-fix before dispatch:** if an open PR or recent `main` commit already addresses an issue, run verify-existing-fix mode (`Confirmed`, `Insufficient fix`, or `Inconclusive`) instead of spawning a competing PR (`qa-sdet-execution.md`, `triage-worker-brief.md`).
- **All-platform UI (#2963, #2966):** UI issues cover every shipped surface (Web, LIFF/embedded webviews, iOS, Android) unless narrowed; triage opens paired issues (`Mobile parity: paired #<n>`). Build Web first; other surfaces stay `blocked` (`Blocked by: #<web issue>`) until Web merges.
- Answer scope-extension asks immediately (`"the coordinator decision <date>"` on issue). Review defects get their own issues.

## Small-issue batching

Bundle 2 to 6 unstarted `size:S` issues (<= 8 non-test files) sharing a contended file (`translation.json`, `platform_faq.json`, `menu-list.ts`, `strings.xml`, `Localizable.strings`, `CONTEXT.md`) or one audit/polish area. Never mix repos, risk tiers, or test harnesses.

1. Search open `ready-for-agent` candidates; add to an unstarted batch with headroom or open one (`size:S` <= 3 files, `size:M` 4 to 8), and run `~/dotfiles/script/check-issue-overlap.sh <batch>`.
2. Close superseded unstarted items naming the batch; keep started items separate (blocked-by on overlap); drop items already fixed on `main`.

## Monitor, fleet dispatch, issue budget, backlog hygiene

- **Monitor, do not relay:** act only on stalls/failures, caps, user asks, or bottlenecks. Put full upstream reports in kickoffs. Spot-check diffs before `worker_done`. Retry by cause; after 2 retries, replan (`principle-attack-the-premise`). Never hand-dispatch verifiers (`fleet-watch` owns them; check `~/.orca/logs/fleet-watch.log`). Judge remote workers by last push or remote screen, never local `worker-show`. Check `orca orchestration send` results (no `--type directive`). Log rule findings via `~/dotfiles/script/team-audit.sh --log`.
- **Hardware-driven concurrency, placement, and caps (owner 2026-12-29):** active worker count scales with live fleet CPU load headroom and memory pressure across online hosts, never capped at an arbitrary fixed global number (`min_active` is a floor, not a ceiling). Automated by `worker-placement.py` and `usage-gate.py pick` inside `worker-startup.sh` (lane counts: `~/.claude/state/fleet-load.sh`; quota: `usage-gate.py show`). Use `--local-only` for coordinator-only files (`needs_admin_sign_in` adds it automatically, #2819); `--force-host chrome-dev|line-desktop|host-file` for browser work. Remote hosts: `~/dotfiles/script/bun-pin-check.sh <host> <repo>`, `--on <host> --base-branch origin/main --setup run` (`~/dotfiles/script/worktree-setup.sh`).
- **Pre-Dispatch Collision Gate & Zero Same-File Overlap (owner 2026-12-29):** (1) Before `ready-for-agent`, run `~/dotfiles/script/check-issue-overlap.sh <issue>`, group overlapping multi-issue batches into zero-overlap waves, and label downstream slices `blocked` + `Blocked by: #<N>` at creation time (`issue-label-gate.sh` refuses overlapping `ready-for-agent`); `fleet-watch.py` auto-unblocks downstream waves. (2) Before spawning any worker, `worker-startup.sh` and `fleet-watch.py` atomically enforce single-writer per `<repo>#<issue>` across all build/ops roles and zero `Allowed files` overlap against live workers and open PRs. (3) One dispatch owner: `fleet-watch.py` owns automated builder/ops dispatch so manual `worker-startup.sh` runs never race it (manual starts are reserved for non-scanned walk/staging/deploy roles and run the same gate). Split code vs owner-reviewed files (doc blocked by code); never relabel in-progress issues; add `Setup: none` when no bun/node. Brief guardrails and sweep caps: `script/brief-lint.sh`, `script/worker-startup.sh`, `script/ship.sh`, `script/fleet-watch.py`, `script/elon-tick.py`.
- **Autonomous backlog hygiene:** on `supply 0`/`under floor`, parent merge, or weekly, autonomously close resolved/duplicate issues, run `~/dotfiles/script/issue-label-gate.sh --apply` (move `size:L` to `needs-triage`), move multi-slice epics to `tracking` + `status:進行中`, and file/dispatch newly unblocked approved slices.

## Walk and Audit dispatch

Standard: `team.md`, Testing standard; steps: `ux-ui-walk`, `muggle-audit` (#2878).

1. `qa-sdet` installs release SHA, seeds Day-0/rush-hour stores, returns signed-out device/URL.
2. Start muggles in reused slots (`~/.cache/agent-team/walks/slot-1` or `slot-2`, `--on <host>` for remote sims, #2953) with a blind brief (persona from `docs/agents/ui-walk-facts.md`, device, SHA, test values, shop-owner jobs; zero PR/issue/diff/file/answer) via `~/dotfiles/script/worker-startup.sh --run <run> --spec <brief> --title '#<issue>|muggle' --agent <agent> --model <id> --worktree-path <slot>`.
3. **Models (#3147):** Walk on Neon high then Opus medium (`usage-gate.py pick --role muggle`); Audit runs #1 on Neon high and #2 on Opus medium with #1's raw screenshots only. Only Claude runs the blind hook (#1940).
4. **Close (#2959):** send report/screenshots to `qa-sdet`; dispatch `ux-uat` (T1 to T4 + Gate E if visuals changed) and hand T3/T4 screenshots to `bot:sales-agent` (`--type handoff`). `qa-sdet` posts `UX-UI-WALK: PASS | HOLD` only after both arrive.
5. **Store releases (#2669, #2679):** App/Play Store submissions need `UX-UI-WALK: PASS` (`mode: full`, `platform: ios|android`) at release SHA across shipped simulators (`orca-emulator`, `orca-emulator-android`).

## Starting and watching a worker

- Write brief in one Bash call, spawn in the next. Title `#<issue>|<role>` (`--worktree new-child --name <role>-<short-job> --base-branch origin/main`, never `--no-parent`).
- Verify delivery within 2m: `~/.claude/skills/orca-team/worker-start-check.sh <dispatch>`, `worker-show`, `worker-read --source auto`. Retry only on positive exit evidence.
- Wait in <= 15m slices (`orca orchestration check --run <child> --wait --types worker_done,escalation,status,question,decision_gate --timeout-ms 900000`, no poll loops), then run `~/.claude/skills/orca-team/worker-watch.sh <run_id>` (10m slices for deploys, 20m for regression). Resume IDLE/network STOPPED with `orca terminal send --terminal <handle> --text "Resume the assigned task and report its outcome." --enter`.
- Reach workers via `~/dotfiles/script/orca-reply.sh --to <handle> --id <msg id> --body "<text>"` (or `--subject` / `dispatch:<id>`); confirm on screen within 2m.
- At ~80% context or 120 turns, worker commits (no push) and sends `worker_done --outcome failed` using `.agents/skills/poteto-mode/playbooks/pause-safely.md`. Move tasks on provider limit only after positive exit evidence; never review with author's family.
- Close settled workers via `~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>`; remove worktrees only after merge. Bound dev servers/suites with saved PIDs and `timeout 600`.
