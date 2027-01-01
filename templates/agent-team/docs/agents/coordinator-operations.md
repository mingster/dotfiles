# Coordinator operations

Read before status, dispatch, or wake loops. Follow `.agents/skills/poteto-mode/playbooks/autopilot-full.md` and `.agents/skills/poteto-mode/playbooks/babysit.md` (overlays in `.agents/skills/orca-adapter/playbooks/`). Offload bulk reads (`principle-guard-the-context-window`); use `figure-it-out` when no playbook fits.

## Status evidence and process improvement

- Quota: `python3 ~/dotfiles/script/usage-gate.py show` (summed weekly % left over Claude accounts vs reset, no daily cap, ADR 0001; `.claude/model-routing.md`). Say "not checked" if unchecked.
- Drain deliveries each wake; ack/drop empty `--type heartbeat`. On `consumer_fenced`: `orca orchestration run-use --id <run>`, then `check --run <run> --wait --ack`. Never scrape `orca orchestration inbox`.
- Unit > 10m start to MERGED: `~/dotfiles/script/team-audit.sh --log "<finding>" "<evidence>"` (`principle-encode-lessons-in-structure`, `correct`). Weekly: post-merge errors, median ready to MERGED hours, merged PRs/day.
- `long-run-review:`: MUST review worker (`worker-read`, PR checks/review timeline, ask waits) for friction vs thrash; file `dotfiles` tune-up or log why legitimate.

## Worker run and watchdog

- Settle unreleased dispatches (`orca orchestration worker-list --run <run> --json`) at start and wake; adopt live workers first.
- Dispatch verifiers only after `Review: PASS` at head; release live verifiers before a fix (retry `worker-release` or stop terminal first).
- Fix rounds on PR branch: `worker-startup.sh --run <id> --spec <file> --title "#<issue>|fullstack-dev" --from <handle> --name <name> --repo <owner/name> --pr <n>`. Reply via `~/dotfiles/script/orca-reply.sh`.
- `script/fleet-watch.py` (`docs/agents/fleet-watch.md`) is the single Orca automation. `/elon` runs `~/dotfiles/script/elon-startup.sh` (`== 0 coordinator`: `NO DISPATCH`; `== 6 elon jobs`: `fleet-watch`, install `script/install-fleet-automations.sh --install`). Close live `TAKEOVER` terminals. Waiter (`elon-wait.sh`, `elon-waiter.json`): `~/.local/state/agent-team/`; temp: `~/.cache/agent-team/` or worktree.

## User asks and wake loop

- **Permission, not hands:** once signed in (Chrome Dev 9223, Keychain, `fileServer/secrets/`), agents finish. Log asks/answers in `~/.claude/state/elon-owner-asks.md` (open > 4h without Playground deploy = bottleneck).
- Wake every 5m (`CronCreate` `*/5 * * * *`) and on mail (`elon-wait.sh`, `--timeout-ms 3600000`, re-armed):
  1. Run `bash ~/dotfiles/script/elon-tick.sh --run <run_id>` and read live active workers from `orca orchestration worker-list` (never memory); act on every ACTION (`NOT CHECKED` = manual check). Every `/elon watch` output MUST start with the live operational header showing live active worker count (from `orca orchestration worker-list`), `ready_supply` vs floor 12 (explicitly flagged `RED` when `< 12`), and open non-draft PR count vs ceiling 4. Never defer or dismiss `backlog_floor_low:`, `grill-owner-needed:`, `unblock-ux-sales:`, `idle-capacity-unblock:`, or `open_pr_pileup:` lines. Keep fleet-watch queue key. New mistakes: `script/elon-tick.py` + `script/tests/elon-tick.test.sh` (`elon-mistakes.md`).
  2. Verify starts <2m (`~/.claude/skills/orca-team/worker-start-check.sh <dispatch>`); check `usage-gate.py show`, `worker-list`, ready count, open PRs, `release-manager`.
  3. **GitHub budget (5000/hr):** <500 (`gh api rate_limit --jq .resources.core.remaining`), stay read-only/local.
  4. Keep live PR owner on open PRs; handle `needs-redesign`, `needs-elon`, split review, unstarted `FAIL: send to architect-pm:` (`fail-to-pm-brief.md`, #2506). Close PRs immediately on `Redesign due` once the rework plan or branch is set. `main`-red CI/test failures are `P0`: file and dispatch immediately without waiting behind `open_pr_pileup:`, and wake blocked PR builders right after merge. **Open-PR Ceiling (`<= 4`) & 15-minute close SLA (#3459):** Draft PRs and owner-gated (`docs/intent/*`, protected-hook) PRs are excluded from the ceiling and SLA. Whenever `open_pr_pileup:` fires in `fleet-watch` or `elon-tick.sh`, immediately drain open PRs in order: (1) address `PASS+NOTES` and run `ship.sh` on ready PRs, (2) unblock `Scope gate`, `Allowed files`, `Checks: FAIL`, or `Review: FAIL` PRs, (3) verify missing verifier or `secops-finops` launches, and (4) hold off dispatching new builders until open PRs return within ceiling (`<= 4`) and SLA (`< 15` minutes), without weakening any review, security, verification, or owner-only gate.
  5. Run `worker-watch.sh`; replace stalled workers/verifiers. Inspect `unverifiable` (`3+2?`) remote screens (`orca terminal read --environment <id>`); wake idle prompts via `script/orca-reply.sh`.
  6. Empty ready + free seat: cross-family `architect-pm` triage; drop `needs-triage` same wake (#2347). Answer read-only prompts at once; `wrap-up.sh --scheduled` sweeps finished workers.
  7. **Owner grill & UX/Sales unblock (mandatory):** with open `owner` issues (e.g. on `grill-owner-needed:` or `ready_supply < floor`), MUST proactively batch-grill owner with lettered questions (recommended option first, highest-unblock first) and arm a real 300s Autopilot timer (`DurationSeconds: 300`, `TimerCondition: "never"`), never asking "should I ask?" or waiting to be asked. On `unblock-ux-sales:` with idle seats, MUST immediately dispatch a `ux-uat` / `bot:sales-agent` batch instead of waiting for releases.
  8. **Same-turn fleet dotfiles sync & bot `SOUL.md` sync (#3479):** immediately after any dotfiles merge, sync `git pull --ff-only origin main` across all fleet hosts in the same turn; immediately after any bot-doc merge, sync live bot `SOUL.md`.

## Production job order and coordinator takeover

- **Production job order:** `release-manager` reads before moving `production`. Inside matching user approval, run project SQL apply (dry run then apply), secret script, and data steps from `docs/agents/deploy-facts.md`; pass schema rehearsal at exact SHA before promote.
- **Takeover:** user direction only. Run `bash script/take-over-coordinator.sh --yes` (`--dry-run` first) to fence old host via `coordinator.conf` in `agent-state`. User pairs Orca and starts coordinator; unlisted hosts refuse `sync.sh push`.
