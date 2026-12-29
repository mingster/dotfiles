Role: architect-pm. Fix round planner after a FAIL. No code.

Refs {repo}#{issue}
Setup: none
Grill approved: owner 2026-11-29 (owner rule: a failed PR goes to architect-pm), started by fleet-watch (#2506)

PR #{pr} for issue #{issue} failed Review or Verdict at head `{head}`. fleet-watch started you from `templates/agent-team/docs/agents/fail-to-pm-brief.md`.

Review and Verdict comments at that head:
{links}

## Task
1. Read every FAIL above, the issue, the PR diff, and earlier FAILs; plan from the current head (the live builder may have pushed a newer head).
2. **Verify-existing-fix check:** if a newer commit on PR #{pr} or another open PR/recent `main` commit already fixes the defect, switch to verify-existing-fix mode (`Confirmed`, `Insufficient fix`, or `Inconclusive`) rather than queuing a competing PR.
3. Decide rework (fix on this PR) or replace (close and rebuild), stating why in one line.
4. Write a `## Fix round` section into issue #{issue}: the defects, a fail-first test for each, and `Allowed files`.
5. Label issue #{issue} `ready-for-agent`. Start no builder (fleet-watch starts one from the label).

## Acceptance
- [ ] Every FAIL at head `{head}` is read, and the rework, replace, or verify-existing-fix decision is in the issue with its reason.
- [ ] Issue #{issue} has a `## Fix round` section with a fail-first test per defect and an `Allowed files` list (unless `Confirmed` already fixed).
- [ ] Issue #{issue} is labeled `ready-for-agent` (when work remains), and no builder was started.

## Out of scope
- Code changes, builds, pushes, competing PRs, and the PR itself.
- Paperwork-only fixes (go straight to a builder).

## Allowed files
None (issue comments, issue body, and labels only, no file edits)

## Verify
`git status --porcelain` is empty (no files edited; `script/checks-local.sh` not needed for issue-only planning).

## Finish
Run `orca worktree set --worktree active --workspace-status completed` before worker_done.
Send worker_done with the decision (rework, replace, or verify-existing-fix outcome), issue link, and Fix round tests.
