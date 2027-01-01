### Changed
- Drain ready-to-merge PRs in `fleet-watch.py` (`ship_drain_pass`) before `babysit` verifier starts and before `issue_scan` builder starts using `start_fits_pass`, with `SHIP_FALLBACK_AFTER` lowered from 120s to 30s (#3458).
- Launch `babysit` verifier and `secops-finops` workers detached via `record-start.py` (`START_COST_DETACHED`) when detached mode is active and drop the serial `probe_fence` split in detached mode (#3458).
- Pause new builder starts in `issue_scan` when open non-draft, non-owner-only PRs are deferred by PR-closing budget or worker caps, or when 4 or more open PRs await verification or merge (#3458).
- Ignore test-only and locale-only paths (`__tests__/`, `*.test.*`, `*.spec.*`, `locales/`) in shared `secops-finops` money-path gating (`script/lib/money-paths.sh`, `script/ship.sh`, `script/fleet-watch.py`) when zero production money paths changed and the linked issue does not declare `Secops: required` (#3458).
- Instruct verifiers in kickoff prompts and `team.md` to put non-bug verification scope caveats under `## Coverage` with `Verdict: PASS`, reserving `## Notes` and `Verdict: PASS+NOTES` for real defects or follow-up issues (#3458).
