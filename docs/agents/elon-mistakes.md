# Coordinator mistakes and their checks

Read it before adding a coordinator check or after the coordinator repeats a mistake.

Each row is a mistake the coordinator made in a real Run, and the check in `~/dotfiles/script/elon-tick.sh` that now catches it. `elon-tick.sh --run <run_id>` runs every check (read only) and prints one numbered ACTION list, or `OK nothing to do`. A check that cannot read its input prints `NOT CHECKED`, never OK.

**Rule:** every new coordinator mistake adds a row here and a check (with a fake `gh`/`orca` test in `script/tests/elon-tick.test.sh`) in the same PR. The template copy (`templates/agent-team/docs/agents/elon-mistakes.md`) differs on purpose; it has no table and points to `script/elon-tick.py`.

| Check | Mistake | What the ACTION line asks |
|-------|---------|---------------------------|
| M1 | An open PR had no live worker that owned it, so nobody fixed or shipped it. | `ORPHAN PR`: dispatch a fullstack-dev PR owner whose brief names the PR. |
| M2 | A worker that owned an open PR was released after `worker_done`, leaving the PR orphaned. | Do not release that dispatch until the PR has a live owner. |
| M3 | An issue waiting on a vendor review sat for days while the reply was already in the support mailbox. | Read the new mail and update the issue. The issue body carries `Waiting on: <sender> since YYYY-MM-DD`. |
| M4 | A `ready-for-agent` issue was started while its `Blocked by #n` was open, and `blocked` issues stayed blocked after their blockers closed. | Do not start the first until its blockers close (no label change, as fleet-watch does). Relabel the second to `ready-for-agent`. |
| M5 | A brief named a closed issue on its Refs line or a closed PR on its Role line. | Stop the worker and resend a fixed brief. |
| M6 | The inbox waiter (`orchestration check --run <run> --wait`) was not running, so worker mail went unread. | Arm the waiter. |
| M7 | A Review or Verdict FAIL at a PR's head went unanswered, including a Review FAIL beside a Verdict PASS. | Send the defect to the owner dispatch, or dispatch an owner. |
| M8 | The coordinator hand started ready issues (#10070, #10061, #1791 and others), although a ready issue is never hand dispatched and fleet-watch owns the queue order (`team.md`, Labels). | Log it here and pick no issue by hand. The line names the next ready issue by the fleet-watch queue key (`issue_scan_queue_key`, #1791). Flagged: a live worker that is not a verifier, rework or follow up, on an issue labeled `ready-for-agent` or `status:進行中` with no open PR, whose dispatch is not in fleet-watch's `own_dispatches`. Both start paths take `ready-for-agent` off, so the in progress label stands in for it. A start the coordinator ran from a fleet-watch `handoff` notice is not recorded there, so check the notice before logging. |
| W1 | The fleet-watch loop was down. | Start it from the coordinator terminal. |
| W2 | A worker was stalled, idle or on a prompt (`worker-watch.sh`). | Act on it per pstack Orchestrate. |
| W3 | Fewer live workers than `work_order.target_workers`, more live workers than `work_order.max_workers`, or `ready_supply` below `work_order.ready_floor`. | Under target: check that fleet-watch is starting the ready issues (the line names the next by its queue key); with none ready it is not an action, since only approved work fills a seat (#2212). Over the ceiling: find the hand start in `force-over-cap.log` and start nothing more until the count drops. Below floor (`backlog_floor_low`): `ready_supply` passes claimed issues, open PRs, config and live workers (failing closed when workers are unreadable) to match fleet-watch; audit open issues and refill. |
| W4 | `needs-triage` and `owner` (or retired `ready-for-human`) issues waited unseen, or ready-to-ask `owner` questions were mixed with outside-party waits. | Triage `needs-triage`. Split `owner` issues by `Waiting on:`: ready-to-ask issues print the first 10 numbers (+ count) and say to ask now with a recommended option and arm the 5 minute Autopilot timer in the same turn (reversible questions only); issues with `Waiting on:` print a separate outside-party line without asking the owner or setting a timer. |
| W5 | A worker question or escalation went unanswered for 15 minutes. | Answer it. |
| H1 | Heavy jobs (builds, full tsc, Playwright or regression runs, iOS test runs, emulators) and orphan simulators, emulators or dev servers ran with no one watching them or owning them. | `[H1] heavy job`: watch it until it ends, and stop it (worker-stop or kill its pid) only if it is stuck. `[H1] orphan`: clean it up on that host with the command the line names. |

GitHub budget: one `gh pr list` and one `gh issue list` per repo per run. Repos come from `pr_watch.repos` in the fleet-watch config; the mailbox from each repo's `repo_roots` checkout.

## Relay gate for RM config and credential asks (no automated tick check yet)

Never relay any `release-manager` config, SMTP, token, or credential ask to the owner without a verified `Checked stores:` proof line covering all fleet hosts, `~/.config/`, `/opt/secrets-gate/`, `pass`, macOS Keychain item names, and sibling service configs (`templates/agent-team/docs/agents/release-manager-work.md`). If the line is missing or incomplete, bounce the ask back to `release-manager` immediately.
