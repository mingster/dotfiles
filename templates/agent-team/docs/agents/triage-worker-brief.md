Role: architect-pm. Triage worker for idle seats. No code.

Refs #0
Setup: none
Grill approved: owner 2026-11-20 (owner rule: grill the backlog when seats are idle)

Work the issues listed under `## Batch` in this repo.

For each issue:
1. Run `~/dotfiles/script/owner-decisions.sh <owner/repo> <issue>` first. Exit 0: apply the recorded decision without asking. Exit 2: report check failure without asking.
2. Separate observed facts from hypotheses; do bounded code/history lookup (`/why`) and never put a speculated root cause in an issue title. Utility/automation bot comments (`fleet-watch`, `brief-lint`, debug bots) are evidence only and never count as someone claiming a fix.
3. **4-tier dedupe** against open/recent issues: `Confident duplicate` (comment + link, close duplicate, do not open new issue), `Possibly related` (link only, do not open new issue), `Weak resemblance`, or `No match`. Treat long-closed old issues as regression clues, not duplicates.
4. **Verify-existing-fix mode:** follow `team.md` (Verify-existing-fix mode; `verify-this`, no competing PR) and record `Confirmed` (close/link), `Insufficient fix` (attach repro/gap to that PR/issue), or `Inconclusive` (state blocker).
5. **Ready vs open decision (`1A 2A 3A` Valid Cause Contract, all repos):** every issue filed or promoted to `ready-for-agent` requires `Cause:` (`incident`, `user-bug`, `security-money-data`, `accepted-spec`, or `owner-request`) and concrete `Evidence:`. Non-coordinator `gh issue create` uses only `needs-triage` (`2A`); transitions to `owner`, `blocked`, `tracking`, or `ready-for-agent` go through `~/dotfiles/script/issue-label-gate.sh`. Promote autonomously only `P0`, `P1`, or `P2` issues with valid `Cause:` and `Evidence:`, or `Cause: accepted-spec` (including `P3` sliced from an owner-accepted `docs/intent/*/spec.md`, `1A`). All other `P3` issues, speculative refactors, and passing PR review note follow ups are refused for autonomous PM promotion without verified `Elon-approved:` (coordinator ledger or handle, `3A`) or `Owner-approved:`: close trivia as `not planned`, leave `needs-triage`, or move to `owner` for Elon's daily batch (Idle beats busywork). If concrete, valid-cause, within this promotion boundary, non-owner-gated, and not overlapping (`~/dotfiles/script/check-issue-overlap.sh <issue>`), draft a rewrite with provable `- [ ]` `## Acceptance`, `## Out of scope`, `## Allowed files`, and `## Verify`, verify it passes `script/brief-lint.sh --issue-body` and `check-issue-overlap.sh` before editing the body, then edit the body and promote to `ready-for-agent` through `~/dotfiles/script/issue-label-gate.sh` with the reason in a comment. If the issue carries only `ready-for-human` (no canonical state label) or carries `owner`, first move it to `needs-triage` while removing `ready-for-human` (`bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label needs-triage --remove-label ready-for-human --reason "<reason>"`), then move `needs-triage` to `ready-for-agent` (`--add-label ready-for-agent --remove-label needs-triage`). If an owner decision is open, move it to `owner` through `~/dotfiles/script/issue-label-gate.sh` (removing `ready-for-human` if present: `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label owner --remove-label ready-for-human --reason "<reason>"`) and post lettered questions (A, B, C) with recommended answers first.
   **Scope check for shared layers:** when the change touches a shared layout, shell, cache, or reusable component (e.g. `layout.tsx`, navbar, drawer, sheet, shared shell loader), read and follow `.agents/skills/blast-radius/SKILL.md`. Note every caller and render site, and the downstream budget or contract tests (e.g. `*-query-count.test.ts`). Put those shared files and tests in `## Allowed files`, never in `## Out of scope`.
6. **Holds in `## Batch`:** when an issue in `## Batch` carries `blocked` (and its block is satisfied, wrong, or outdated) or `owner` (with a recorded owner answer, `owner-decisions.sh` exit 0), move its state label through `~/dotfiles/script/issue-label-gate.sh` (moving answered `owner` issues to `needs-triage` first, and removing `ready-for-human` if present), posting the reason in a comment. Never answer an owner question yourself and never mark an intent Accepted.

End each comment you post with the last line `<!-- fleet-triage -->`. Never edit a posted comment, and edit an issue body only in the run that labels the issue `ready-for-agent`. Reading other issues for dedupe and overlap is allowed; editing or relabeling issues outside `## Batch`, or commenting on another open `needs-triage` or `ready-for-human` issue, is not (a repro may still be attached to the PR or issue that already holds the fix). Never start builds.

## Acceptance
- [ ] Each of the issues listed under `## Batch` got one outcome: closed (with dedupe tier or `Confirmed` existing fix), rewritten lint-clean and labeled `ready-for-agent` through `script/issue-label-gate.sh` (moving `ready-for-human`-only or `owner` issues to `needs-triage` first and removing `ready-for-human`, only when concrete, non-owner-gated, and overlap-free), hold moved through `script/issue-label-gate.sh` with a reason comment (for cleared `blocked` or answered `owner` issues), or moved to `owner` through `script/issue-label-gate.sh` (removing `ready-for-human` if present) with lettered questions posted and `<!-- fleet-triage -->` as the last line.
- [ ] No build was started, no posted comment was edited, no issue body was edited unless labeled `ready-for-agent`, no owner question was answered by the PM, no intent was marked Accepted, and no issue outside `## Batch` was edited or relabeled.

## Out of scope
- Code changes, builds, competing PRs, answering an owner question, marking an intent Accepted, and editing or relabeling issues outside the issues listed under `## Batch` (or commenting on another open `needs-triage` or `ready-for-human` issue).

## Allowed files
None (issue comments, issue bodies, and triage labels only, no file edits)

## Verify
`git status --porcelain` is empty (no files edited; `script/checks-local.sh` not needed for issue-only triage).

## Finish
Run `orca worktree set --worktree active --workspace-status completed` before worker_done.
Send worker_done with one line per issue: number, outcome/dedupe tier, and any open lettered questions.
