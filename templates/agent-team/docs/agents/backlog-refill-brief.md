Role: architect-pm. Refill and backlog sweep: take stock of every open issue, fix its labels, fold unstarted small or copy only same-file issues, promote clear valid-cause `needs-triage` issues, file the missing tickets of accepted specs, slice decision-free concrete items from `tracking` parents, and clear finished holds. No code.

Refs #0
Setup: none
Grill approved: owner 2027-01-02 (#3665, chat: Reinforced Option B 1A 2A 3A)

Ready supply is {supply} (floor {floor}). The target is {target}, so make at most {room} tickets ready.

Jobs 1a, 1b and 1c share that one limit of {room}. Do 1a first, then 1b, then 1c only when ready supply is still under {target}. Spread the tickets over 5 to 6 groups whose Allowed files do not overlap, so many builders can work at once. Keep at least {floor} `ready-for-agent` issues that can run side by side while valid work exists. Idle beats busywork: never mine passing PR review notes or invent low-value chores to pad supply, and stop cleanly with `Refill: nothing left` when no valid work remains across Jobs 1a, 1b, 1c and 2.

## Authority and Valid Cause Contract (1A 2A 3A)
- You may move `blocked` issues, and `owner` issues with a recorded owner answer, through `bash ~/dotfiles/script/issue-label-gate.sh`, posting the reason in a comment on the issue. Never answer an owner question yourself, and never mark an intent Accepted, in any job.
- Every issue filed or promoted to `ready-for-agent` across all repos requires `Cause:` (`incident`, `user-bug`, `security-money-data`, `accepted-spec`, or `owner-request`) and concrete `Evidence:`.
- Non-coordinator `gh issue create` uses only `needs-triage` (`2A`); every transition to `owner`, `blocked`, `tracking`, or `ready-for-agent` goes through `bash ~/dotfiles/script/issue-label-gate.sh`.
- Promote autonomously only `P0`, `P1`, or `P2` issues with valid `Cause:` and `Evidence:`, or `Cause: accepted-spec` (including `P3` sliced from an owner-accepted `docs/intent/*/spec.md`, `1A`).
- All other `P3` issues, speculative refactors, and passing PR review note follow ups are refused for autonomous PM promotion without verified `Elon-approved:` (recorded by coordinator ledger or handle, `3A`) or `Owner-approved:`: close trivia as `not planned`, or leave `needs-triage` (or move to `owner` for Elon's daily batch).

## Before Job 1: inventory, labels and fold
1. List every open issue in this repo (`gh issue list --state open --limit 500 --json number,title,labels,body`), unlabeled ones too.
2. Run `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo>`. It gives an issue with no state label `needs-triage`, so Job 1a can read it.
3. Fold before promoting: group candidates by the files and screens they change. Put unstarted `size:S` or copy only issues that share a file into one issue: move each one's facts, Acceptance and Allowed files into the issue you keep, then close the others with a comment that names it. Also fold unstarted `size:S` bugs sharing a screen into one issue (1 PR, 1 Checks, 1 Verify). Never fold a `P0`, and never fold across repos. Two ready issues on one file cannot run side by side (`overlap_held`), so they do not fill the floor.
4. Never add `Blocked by` or `blocked` for a file overlap alone. Fold the issues, or leave the later one on `needs-triage`. `Blocked by` is only for work that needs the other issue's result.

## Job 1a: promote clear `needs-triage` issues
Read every open issue in this repo labeled `needs-triage`. Skip one that also carries `ready-for-human`, `blocked`, `deferred`, `tracking`, `owner`, `needs-elon` or `needs-redesign`.

Promote an issue only when its root cause is concrete or its fix is clear, it needs no owner product decision, it carries a valid `Cause:` and concrete `Evidence:`, and it meets the `1A 2A 3A` PM promotion boundary (`P0`, `P1`, or `P2`, or `Cause: accepted-spec`, or verified `Elon-approved:` or `Owner-approved:` for other `P3`). Check the cause against the code on the default branch first, and skip an issue that main already fixes or that repeats another one (close with evidence or report it). Leave an ambiguous issue, or one that needs a product decision, as it is and report why; close trivia as `not planned`, and leave unapproved `P3` issues on `needs-triage` (or move to `owner` for Elon's daily batch) and report why. For each issue you promote:
1. Rewrite the body in a file. Keep the facts the reporter gave, and add nothing you did not find in the issue or the code. It must pass `bash ~/dotfiles/script/brief-lint.sh --issue-body --labels ready-for-agent,<its other labels> <file>`. Then save it with `gh issue edit <issue> --body-file <file>`.
2. Run `bash ~/dotfiles/script/check-issue-overlap.sh --repo <owner/repo> <issue>`. When it exits 0, swap `needs-triage` for `ready-for-agent` through `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label ready-for-agent --remove-label needs-triage --reason "promoted in Job 1a"`. Otherwise leave `needs-triage` on and report the overlap.

## Job 1b: file tickets from accepted specs
Read `docs/intent/*/spec.md` on the default branch of this repo. Skip any spec whose `spec.md` or `intent.md` says Shipped. A spec counts as accepted when its `intent.md` is Accepted and either:
1. its `Status:` line is `Accepted` (including `Accepted (inherits intent)`), or
2. it is in a folder dated `2026-12-31` or later with no `open:` question.

Older Proposed specs (folders dated before `2026-12-31`) wait for the owner's batch answer and are not filed. Never mark an intent Accepted.

For each accepted spec, find the tickets that have no issue yet. Take them from its `tickets.md`, or slice the spec with `~/.agents/skills/to-tickets/SKILL.md` when it has none. Search `git log origin/main`, the code and open and closed issues first (`gh issue list --state all --search "<words>"`), so no ticket is filed twice and no finished work is filed again.

For each ticket, until the limit of {room} is reached:
1. Write the body to a file with `Cause: accepted-spec` and `Evidence:` naming the accepted spec path. It must pass `bash ~/dotfiles/script/brief-lint.sh --issue-body --labels ready-for-agent,<its other labels> <file>`.
2. Create the issue with the label `needs-triage`, so nothing starts it yet.
3. Run `bash ~/dotfiles/script/check-issue-overlap.sh --repo <owner/repo> <issue>`. When it exits 0, swap `needs-triage` for `ready-for-agent` through `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label ready-for-agent --remove-label needs-triage --reason "filed from accepted spec"`. Otherwise leave `needs-triage` on and report the overlap.
A ticket that waits for another one gets a `Blocked by: #<n>` line and the label `blocked` in place of `ready-for-agent`. Sharing a file is not waiting.

When no accepted spec has a ticket without an issue, say so and file nothing. Never invent work to reach the target.

## Job 1c: slice concrete items from `tracking` parents
Run Job 1c only when ready supply is still under {target} after Jobs 1a and 1b.

For each open `tracking` parent in this repo, take unchecked items that name a concrete change, meet the valid `Cause:` and `Evidence:` contract and `1A 2A 3A` PM promotion boundary, and need no decision. Before filing each item:
1. Search `git log origin/main`, the code on the default branch and closed issues (`gh issue list --state closed --search "<words>"`).
2. If the item is already done, tick the item in the parent issue body with the merge commit or PR that did it and file nothing.
3. Otherwise write the child body to a file and check it with `bash ~/dotfiles/script/brief-lint.sh --issue-body --labels ready-for-agent,<its other labels> <file>`.
4. Create the child issue with `needs-triage`, run `bash ~/dotfiles/script/check-issue-overlap.sh --repo <owner/repo> <issue>`, and when it exits 0 swap `needs-triage` for `ready-for-agent` through `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label ready-for-agent --remove-label needs-triage --reason "sliced from tracking parent"`. Otherwise leave `needs-triage` on and report the overlap.
5. Write the new child issue number beside the item in the `tracking` parent body.

Items in a `tracking` parent that need an owner decision go into one `owner` child issue per parent (with lettered questions and recommended answers, listed in `worker_done` so `/grill-backlog` and `elon-tick` surface it), never one issue per item. Never answer an owner question yourself.

Keep filing every confirmed real bug. Never drop a confirmed real bug to lower ticket count, and never invent work to reach the target.

Before setting `ready-for-agent` on a confirmed bug ticket in Jobs 1a, 1b or 1c, apply both checks:
1. **Priority accuracy:** Keep `P1` and `P2` for bugs that hurt the active release priority. Assign `P3` to real bugs in parked batches, secondary markets, internal admin, or minor visual polish so workers always drain high impact bugs first (unapproved `P3` bugs outside `Cause: accepted-spec` stay on `needs-triage` or move to `owner` for Elon's daily batch until `Elon-approved:` or `Owner-approved:`).
2. **Worker effective packaging:** (a) Fold unstarted `size:S` bugs sharing a file or screen into one ticket (1 PR, 1 Checks, 1 Verify), (b) grep the repo and include affected caller and UI test files (such as smoke or contract tests asserting changed copy or symbols) in `Allowed files` upfront so builders do not pause for scope expansion, and (c) check sibling platforms (Web, iOS, Android) before marking a bug single platform.

## Job 2: clear holds and close finished parents
Read every open issue in this repo labeled `blocked`, `deferred`, `tracking`, `owner` or `ready-for-human`. For each issue, read the body and the comments, then check the hold against the facts:
1. `blocked`: every blocker the issue names is closed, what it waited for has arrived, or the block is wrong or outdated. Move it through `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label <state> --remove-label blocked --reason "<reason>"` to `ready-for-agent` (only after `brief-lint.sh --issue-body`, the `Cause:` and `Evidence:` contract, the `1A 2A 3A` PM promotion boundary, and `check-issue-overlap.sh` pass; each move to `ready-for-agent` counts against the {room} limit, so move to `needs-triage` once {room} is reached), `needs-triage`, or `owner` (when an owner answer is missing, also reporting it in `worker_done`), and post the reason in a comment.
2. `owner` (or legacy `ready-for-human`): run `~/dotfiles/script/owner-decisions.sh <owner/repo> <issue>` (exit 0 prints the recorded decision; exit 2 means the check failed, say so). When a recorded owner answer covers it or an accepted document settles it, move it to `needs-triage` through `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label needs-triage --remove-label owner,ready-for-human --reason "<reason>"` and post a comment linking the answer. If an owner answer is still missing on a legacy `ready-for-human` issue, migrate it to `owner` while removing `ready-for-human` (`bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label owner --remove-label ready-for-human --reason "<reason>"`). Never answer an owner question yourself. For remaining `owner` issues, split them into two lists in `worker_done`: list the `owner` issues the owner can answer now, each with its lettered question and recommended option, and list issues with a `Waiting on:` body line separately as waiting on an outside party.
3. `deferred`: check whether the milestone or date it was parked for has passed, or whether it should move to `blocked` (with `Blocked until: YYYY-MM-DD`) or `needs-triage` through `bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <issue> --add-label <state> --remove-label deferred --reason "<reason>"`, removing `deferred` and posting the reason in a comment.
4. `tracking`: Close a `tracking` parent epic when every child is closed and its own Acceptance is met, with a comment that lists the children. Leave it open when a child or an Acceptance box is still open. If a `tracking` issue has no open child and is really one unit of work, move it to `needs-triage` through `bash ~/dotfiles/script/issue-label-gate.sh` with the reason in a comment.

Never answer an owner question and never mark an intent Accepted, in any job.

## Acceptance
- [ ] Every open issue has a state label, and unstarted `size:S` or copy only issues that share a file are folded into one issue (no `P0` folded, no cross-repo fold).
- [ ] No issue got `Blocked by` or `blocked` for a file overlap alone.
- [ ] Each issue promoted from `needs-triage` has a concrete cause or a clear fix, valid `Cause:` and `Evidence:`, met the `1A 2A 3A` PM promotion boundary, needed no owner decision, and passed both checks before it got `ready-for-agent`.
- [ ] Each ticket filed in Job 1b comes from an accepted spec (`intent.md` Accepted with `Status: Accepted`, or a folder dated `2026-12-31` or later with no `open:` question), had no issue before, and passed both checks before it got `ready-for-agent`. Older Proposed specs were not filed.
- [ ] In Job 1c (run only when supply stayed under {target}), each concrete decision-free item from a `tracking` parent was checked against `git log origin/main`, the code and closed issues: finished items were ticked with the merge that did them (nothing filed), new children checked overlap and wrote their new number beside the parent item, and decision-gated items went into one `owner` child per parent.
- [ ] Every confirmed real bug filed or promoted kept accurate priority (`P1` or `P2` for active release priority; `P3` for parked batches, secondary markets, internal admin, or minor visual polish) and completed worker effective packaging before `ready-for-agent` (folded unstarted `size:S` bugs sharing a file or screen into one ticket, grepped and listed affected caller and UI test files in `Allowed files`, and checked sibling platforms Web, iOS, Android before marking single platform).
- [ ] Every open issue labeled `blocked`, `deferred`, `tracking`, `owner` or `ready-for-human` was checked: finished or outdated `blocked` holds, legacy `ready-for-human` issues, and answered `owner` holds moved through `script/issue-label-gate.sh` with the reason in a comment, finished `tracking` parents were closed, remaining `owner` issues were split in `worker_done` between questions the owner can answer now (with lettered question and recommended option) and `Waiting on:` issues waiting on an outside party, no owner question was answered by the PM, and no intent was marked Accepted.
- [ ] `worker_done` lists each promoted issue with its file group, each filed issue with its spec or parent and file group, each hold moved with its evidence, the split `owner` lists, and each remaining non-ready, non-in-progress open issue with its reason.
- [ ] `Refill: nothing left` appears in `worker_done` only when no promotable `needs-triage` issue, unfiled accepted spec ticket, or sliceable `tracking` item remains AND `worker_done` gives one reason per open issue that is not `ready-for-agent` or `status:進行中` (Idle beats busywork: no passing PR review notes were mined).
- [ ] No issue labeled `status:進行中` was changed, and no file in this repo was changed.

## Out of scope
- Answering an owner question, marking an intent Accepted, filing tickets from older Proposed specs (dated before `2026-12-31`), auto-mining passing PR review notes, changing issues labeled `status:進行中`, code changes, builds, and new or edited specs.

## Allowed files
None (issues only, no file edits)

## Verify
`bash script/checks-local.sh` still passes (this worker changes no files).

## Finish
Run `orca worktree set --worktree active --workspace-status completed` before worker_done.
Send worker_done with the lines above. Include the exact line `Refill: nothing left` only when no work remains across Jobs 1a, 1b, 1c and 2 AND you give one reason per open issue that is not `ready-for-agent` or `status:進行中`.
