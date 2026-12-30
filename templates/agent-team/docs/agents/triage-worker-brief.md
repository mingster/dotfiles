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
5. **Ready vs open decision:** if concrete, non-owner-gated, and not overlapping (`~/dotfiles/script/check-issue-overlap.sh <issue>`), draft a rewrite with provable `- [ ]` `## Acceptance`, `## Out of scope`, `## Allowed files`, and `## Verify`, verify it passes `script/brief-lint.sh --issue-body` and `check-issue-overlap.sh` before editing the body, then edit the body and swap the state label to `ready-for-agent` through `~/dotfiles/script/issue-label-gate.sh` with the reason in a comment. If an owner decision is open, keep off `ready-for-agent` (`owner`) and post lettered questions (A, B, C) with recommended answers first.
6. **Holds in `## Batch`:** you may move a `blocked` issue whose block is satisfied, wrong, or outdated, and an `owner` issue with a recorded owner answer (`owner-decisions.sh` exit 0), through `~/dotfiles/script/issue-label-gate.sh`, posting the reason in a comment. Never answer an owner question yourself and never mark an intent Accepted.

End each comment you post with the last line `<!-- fleet-triage -->`. Never edit a posted comment, and edit an issue body only in the run that labels the issue `ready-for-agent`. Reading other issues for dedupe and overlap is allowed; editing or relabeling issues outside `## Batch`, or commenting on another open `needs-triage` or `ready-for-human` issue, is not (a repro may still be attached to the PR or issue that already holds the fix). Never start builds.

## Acceptance
- [ ] Each of the issues listed under `## Batch` got one outcome: closed (with dedupe tier or `Confirmed` existing fix), rewritten lint-clean and labeled `ready-for-agent` through `script/issue-label-gate.sh` (only when concrete, non-owner-gated, and overlap-free), hold moved through `script/issue-label-gate.sh` with a reason comment (for cleared `blocked` or answered `owner` issues), or lettered questions posted on `owner` with `<!-- fleet-triage -->` as the last line.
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
