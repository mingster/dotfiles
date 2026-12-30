# The coordinator spawn reference

## Team and dispatch

- Rules and secrets: `~/dotfiles/templates/agent-team/docs/agents/team.md`. Write no code. Follow `.agents/skills/poteto-mode/worker.md`, `.agents/skills/poteto-mode/playbooks/autopilot-full.md`, `principle-never-block-on-the-human`, and `principle-separate-before-serializing-shared-state`.
- Plan/Design: `architect-pm` (`--avoid-family`), on-demand `ux-uat` (`role:ux`; no live walks), and `bot:sales-agent` (`team.md`, Communication chain). Meet `team.md`, Pre-build grill gate; pass `docs/agents/owner-taste.md` into UI grill/critique briefs when present (#2692).
- `release-manager` owns releases (`team.md`, Gated actions); workers diagnose failed gates (`docs/SDLC.md`). Security briefs state threat model. Apply `sharpen` to P0/P1/`size:M`+ specs and custom coordinator investigation briefs (rawest source material, concrete methods and external verification oracle, prototype experiment-settleable choices).
- Store briefs in `~/agent-state/briefs/` until `worker_done`. Always spawn via `script/worker-startup.sh` (pulls target host, checks admission, runs `usage-gate.py pick` and `brief-lint.sh`; `.claude/model-routing.md`, `~/.orca/presets.json`).
- **Multi-lane parallel fill (#3047):** follow `team.md` (Work rules 2 and Starts). Queue (`script/fleet-watch.py` `issue_scan_queue_key`): equal priority Web, LIFF, iOS, Android, oldest first (red main/gate, `P0`, `bug` first). Below 15 non-overlapping ready (`backlog_floor_low`, `script/elon-tick.py`), audit, unblock, and refill to 24 immediately.
- **Owner reports (#2915):** report today only (00:00 to 24:00 local time) via `what-did-i-get-done` (real date/time range, one short summary, 2 to 5 bullets for substantial shipped changes only; Orca overlay: merged team commits across active repos, not only one local git author email).
- **Overnight runs:** follow `.agents/skills/poteto-mode/playbooks/autonomous-run.md` (`done means ...`, never duration). Log autonomous decisions and head-SHA approvals to `~/.cache/agent-team/<project>/decisions.tsv` (outside git) for the morning `/show-me-your-work` cross-family audit (`daily-run.md`).
- **Verify-existing-fix before dispatch:** follow `team.md` (Verify-existing-fix mode; `verify-this`: `Confirmed`, `Insufficient fix`, or `Inconclusive`; `qa-sdet-execution.md`, `triage-worker-brief.md`).
- **All-platform UI (#2963, #2966):** UI issues cover every shipped surface (Web, LIFF/embedded webviews, iOS, Android) unless narrowed; triage opens paired issues (`Mobile parity: paired #<n>`). Build Web first; other surfaces stay `blocked` (`Blocked by: #<web issue>`) until Web merges.
- Answer scope-extension asks immediately (`"the coordinator decision <date>"` on issue). Review defects get their own issues.

## Small-issue batching

Bundle 2 to 6 unstarted `size:S` issues (<= 8 non-test files) sharing a contended file (`translation.json`, `platform_faq.json`, `menu-list.ts`, `strings.xml`, `Localizable.strings`, `CONTEXT.md`) or one audit/polish area. Never mix repos, risk tiers, or test harnesses.

1. Search open `ready-for-agent` candidates; add to an unstarted batch with headroom or open one (`size:S` <= 3 files, `size:M` 4 to 8), and run `~/dotfiles/script/check-issue-overlap.sh <batch>`.
2. Close superseded unstarted items naming the batch; keep started items separate (let `fleet-watch` hold overlaps dynamically); drop items already fixed on `main`.

## Monitor, fleet dispatch, issue budget, backlog hygiene

- **Monitor, do not relay:** act only on stalls/failures, caps, user asks, or bottlenecks. Put full upstream reports in kickoffs. Spot-check diffs before `worker_done`. Retry by cause; after 2 retries, replan (`principle-attack-the-premise`). Never hand-dispatch verifiers (`fleet-watch` owns them; check `~/.orca/logs/fleet-watch.log`). Judge remote workers by last push or remote screen, never local `worker-show`. Check `orca orchestration send` results (no `--type directive`). Log rule findings via `~/dotfiles/script/team-audit.sh --log`.
- **Concurrency and placement:** follow `team.md` (Work rules 4 and Starts); automated by `worker-placement.py` and `usage-gate.py pick` in `worker-startup.sh` (lanes: `~/.claude/state/fleet-load.sh`; quota: `usage-gate.py show`). Flags: `--local-only` (`needs_admin_sign_in` sets it, #2819); `--force-host chrome-dev|line-desktop|host-file` for browser work. Remote: `~/dotfiles/script/bun-pin-check.sh <host> <repo>`, `--on <host> --base-branch origin/main --setup run` (`~/dotfiles/script/worktree-setup.sh`).
- **Collision gate:** follow `team.md` (Work rules 6 and Pre-Dispatch Collision Gate); run `~/dotfiles/script/check-issue-overlap.sh <issue>` before `ready-for-agent`. Never add `blocked` or `Blocked by` for file overlap alone; reserve `blocked` for true runtime, schema, API, or semantic dependencies and let `fleet-watch` serialize overlapping `Allowed files` dynamically (`overlap_held`). Split code vs owner-reviewed files (doc blocked by code); never relabel in-progress issues; add `Setup: none` when no bun/node. Guardrails/caps: `script/brief-lint.sh`, `script/worker-startup.sh`, `script/ship.sh`, `script/fleet-watch.py`, `script/elon-tick.py`.
- **Autonomous backlog hygiene:** on `supply 0`/`under floor`, parent merge, or weekly, architect-pm (the fleet-watch refill, `architect-pm-work.md`) autonomously inventories every open issue, closes resolved/duplicate issues and completed parent epics, batches small same-file issues, runs `~/dotfiles/script/issue-label-gate.sh --apply` (moves `size:L` to `needs-triage`), moves multi-slice epics to `tracking` + `status:進行中`, and files newly unblocked approved slices until >= 15 non-overlapping `ready-for-agent` lanes stand or no work remains.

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
