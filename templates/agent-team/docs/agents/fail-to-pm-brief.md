Role: architect-pm. Fix round planner after a FAIL. No code.

Refs {repo}#{issue}
Setup: none
Grill approved: owner 2026-11-29 (owner rule: a failed PR goes to architect-pm), started by fleet-watch (#2506)

PR #{pr} for issue #{issue} failed Review or Verdict at head `{head}`. fleet-watch started you from `templates/agent-team/docs/agents/fail-to-pm-brief.md`.

Review and Verdict comments at that head:
{links}

## Task
1. Read every FAIL above, and the issue, the PR diff and its earlier FAILs. The PR's live builder may already have the FAIL and push a new head: plan from the current head.
2. Decide rework (fix on this PR) or replace (close it and build again), and say why in one line.
3. Write a `## Fix round` section into issue #{issue}: the defects, a fail-first test for each, and `Allowed files`.
4. Label issue #{issue} `ready-for-agent`.
5. Start no builder. fleet-watch starts one from the label.

## Acceptance
- [ ] Every FAIL at head `{head}` is read, and the rework or replace decision is in the issue with its reason.
- [ ] Issue #{issue} has a `## Fix round` section with a fail-first test per defect and an `Allowed files` list.
- [ ] Issue #{issue} is labeled `ready-for-agent`, and no builder was started.

## Out of scope
- Code changes, builds, pushes and the PR itself.
- Paperwork-only fixes, which go straight to a builder.

## Allowed files
None (issue comments, issue body and labels only, no file edits)

## Verify
`bash script/checks-local.sh` still passes (this worker changes no files).

## Finish
Run `orca worktree set --worktree active --workspace-status completed` before worker_done.
Send worker_done with the decision (rework or replace), the issue link and the Fix round tests.
