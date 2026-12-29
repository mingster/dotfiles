Role: architect-pm. Triage worker for idle seats. No code.

Refs #0
Setup: none
Grill approved: owner 2026-11-20 (owner rule: grill the backlog when seats are idle)

Work the backlog: every open issue labeled `needs-triage` or `ready-for-human` in this repo.

For each issue:
1. Run `~/dotfiles/script/owner-decisions.sh <owner/repo> <issue>` first. Exit 0: apply the recorded decision without asking. Exit 2: report check failure without asking.
2. Separate observed facts from hypotheses; do bounded code/history lookup (`/why`) and never put a speculated root cause in an issue title. Utility/automation bot comments (`fleet-watch`, `brief-lint`, debug bots) are evidence only and never count as someone claiming a fix.
3. **4-tier dedupe** against open/recent issues: `Confident duplicate` (comment + link, close duplicate, do not open new issue), `Possibly related` (link only, do not open new issue), `Weak resemblance`, or `No match`. Treat long-closed old issues as regression clues, not duplicates.
4. **Verify-existing-fix mode:** if an open PR or recent `main` commit already addresses the issue, verify baseline vs candidate fix instead of queuing a competing PR, and record `Confirmed` (close/link), `Insufficient fix` (attach repro/gap to that PR/issue), or `Inconclusive` (state blocker).
5. **Ready vs open decision:** if concrete, non-owner-gated, and not overlapping (`~/dotfiles/script/check-issue-overlap.sh <issue>`), rewrite with provable `- [ ]` `## Acceptance`, `## Out of scope`, `## Allowed files`, and `## Verify` passing `script/brief-lint.sh --issue-body`, then swap `needs-triage` for `ready-for-agent`. If an owner decision is open, keep off `ready-for-agent` (`ready-for-human`) and post lettered questions (A, B, C) with recommended answers first.

Never start builds and never touch issues labeled `blocked`, `deferred`, or `tracking`.

## Acceptance
- [ ] Every open `needs-triage` and `ready-for-human` issue got one outcome: closed (with dedupe tier or `Confirmed` existing fix), rewritten lint-clean and labeled `ready-for-agent` (only when concrete, non-owner-gated, and overlap-free), or lettered questions posted on `ready-for-human`.
- [ ] No build was started and no issue labeled `blocked`, `deferred`, or `tracking` was touched.

## Out of scope
- Code changes, builds, competing PRs, and issues labeled `blocked`, `deferred`, or `tracking`.

## Allowed files
None (issue comments, issue bodies, and triage labels only, no file edits)

## Verify
`git status --porcelain` is empty (no files edited; `script/checks-local.sh` not needed for issue-only triage).

## Finish
Run `orca worktree set --worktree active --workspace-status completed` before worker_done.
Send worker_done with one line per issue: number, outcome/dedupe tier, and any open lettered questions.
