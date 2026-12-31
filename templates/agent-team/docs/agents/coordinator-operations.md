# Coordinator operations

Read before status reports, dispatch, or wake loops. Supervision and stall recovery follow `autopilot-full.md` and `babysit.md` in `.agents/skills/poteto-mode/playbooks/` (overlays in `.agents/skills/orca-adapter/playbooks/`). Offload bulk reads (`principle-guard-the-context-window`); use `figure-it-out` when no playbook fits.

## Status evidence and process improvement

- Quota comes from `python3 ~/dotfiles/script/usage-gate.py show` (summed weekly % left over Claude accounts vs reset time, no daily cap, ADR 0001; `.claude/model-routing.md`). Say "not checked" for unchecked items.
- Drain pending deliveries each wake; ack/drop empty `--type heartbeat`. On `consumer_fenced`, run `orca orchestration run-use --id <run>`, then `check --run <run> --wait` with `--ack`. Never scrape `orca orchestration inbox`.
- Any unit > 10m start to MERGED: log cause/fix via `~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"` (`principle-encode-lessons-in-structure`, `correct`). Weekly measures (GitHub/Orca): post-merge errors, median hours ready to MERGED, merged PRs/working day.
- `long-run-review:` in the digest: MUST review that worker (`worker-read`, PR checks/review timeline, ask waits) for spec/process friction vs thrash, then file a concrete `dotfiles` tune-up or log why it was legitimate.

## Worker run and watchdog

- Settle unreleased dispatches (`orca orchestration worker-list --run <run> --json`) at start and each wake; adopt live workers first.
- Dispatch verifiers only after `Review: PASS` at head; release all live verifiers before dispatching a fix (retry failed `worker-release` or stop terminal first).
- Fix rounds on the PR branch: `worker-startup.sh --run <id> --spec <file> --title "#<issue>|fullstack-dev" --from <handle> --name <name> --repo <owner/name> --pr <n>`. Reply only via `~/dotfiles/script/orca-reply.sh`.
- `script/fleet-watch.py` (`docs/agents/fleet-watch.md`) is the single Orca automation. `/elon` runs `~/dotfiles/script/elon-startup.sh` (`== 0 coordinator` checks `NO DISPATCH`; `== 6 elon jobs` checks `fleet-watch`, install via `script/install-fleet-automations.sh --install`). Close live `TAKEOVER` terminals. Waiter files (`elon-wait.sh`, `elon-waiter.json`): `~/.local/state/agent-team/`; worker temp files: `~/.cache/agent-team/` or worktree.

## User asks and wake loop

- **Permission, not hands:** once signed in (Chrome Dev 9223, Keychain, `fileServer/secrets/`), agents finish the step. Log asks/answers in `~/.claude/state/elon-owner-asks.md` (open > 4h without Playground deploy = bottleneck).
- Wake every 5m (`CronCreate` `*/5 * * * *`) and on worker mail (`elon-wait.sh`, `--timeout-ms 3600000`, re-armed):
  1. Run `bash ~/dotfiles/script/elon-tick.sh --run <run_id>`; act on every ACTION (`NOT CHECKED` = manual check). Never override fleet-watch's queue key. New mistakes: check in `script/elon-tick.py` + test `script/tests/elon-tick.test.sh` (`elon-mistakes.md`).
  2. Verify new starts within 2m (`~/.claude/skills/orca-team/worker-start-check.sh <dispatch>`); check `usage-gate.py show`, `worker-list`, ready count, open PRs, `release-manager` screen.
  3. **GitHub budget (5000/hr):** below 500 (`gh api rate_limit --jq .resources.core.remaining`), stay read-only/local.
  4. Keep a live PR owner on every open PR; handle `needs-redesign`, `needs-elon`, split review, and unstarted `FAIL: send to architect-pm:` (`fail-to-pm-brief.md`, #2506).
  5. Run `worker-watch.sh`; replace stalled workers/verifiers (`babysit.md`). Inspect `unverifiable` (`3+2?`) remote screens (`orca terminal read --environment <id>`) and wake idle prompts via `script/orca-reply.sh`.
  6. Empty ready queue + free seat: cross-family `architect-pm` triage; remove `needs-triage` same wake after outcomes (#2347). Answer read-only prompts immediately. `wrap-up.sh --scheduled` sweeps finished workers.

## Production job order and coordinator takeover

- **Production job order:** `release-manager` reads this before moving `production`. Inside matching user approval, run project SQL apply (dry run then apply), secret script, and pending one-time data steps from `docs/agents/deploy-facts.md`; pass any named schema rehearsal at exact SHA before promote.
- **Takeover:** only on user direction. Run `bash script/take-over-coordinator.sh --yes` (`--dry-run` first) to fence the old host via `coordinator.conf` in `agent-state`. User pairs Orca and starts coordinator; hosts absent from `coordinator.conf` refuse `sync.sh push`.
