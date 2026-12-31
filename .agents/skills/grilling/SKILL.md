---
name: grilling
description: Grill the user relentlessly about a plan, decision, or idea. Use when the user wants to stress-test their thinking, or uses any 'grill' trigger phrases.
---

Interview the user relentlessly until you reach a shared understanding. Map this as a **design tree**: every decision branches into the decisions that hang off it.

Work the tree in **rounds**. The **frontier** is every decision whose prerequisites are already settled: the questions you can ask _now_ without guessing at answers you haven't heard yet. Ask the whole frontier in one round: number each question and give your recommended answer. Then wait for the user's answers before the next round.

Format a round like so:

```
❓ **Q1** - **<question title>**: <question body, might be multiple paragraphs, including multiple choices>

➡️ <your recommended answer>

---

❓ **Q2** - **<question title>**: <question body, might be multiple paragraphs, including multiple choices>

➡️ <your recommended answer>
```

Word each question so "yes" accepts your recommended answer.

Each round the user answers reshapes the tree: settled decisions push the frontier outward and unblock questions that depended on them. Recompute the frontier and ask the next round. A question whose answer depends on another question still open in this round belongs to a _later_ round, not this one.

Finding _facts_ is your job, never the user's. When a frontier question needs a fact from the environment (filesystem, tools, etc.), dispatch a sub-agent with a fresh context window to find it; don't ask the user for anything you could look up yourself. The _decisions_ are the user's: put each to them and wait.

The session is done when the frontier is empty: every branch of the design tree visited, every fact looked up, nothing left silently assumed. Do not act on it until the user confirms you have reached a shared understanding.

## Grilling on tracker issues

When the grill covers issues that wait on a human (labels `owner`, `ready-for-human`, or `needs-triage`), the orchestrator (Elon, or whoever runs the grill) owns the labels. As each answer settles an issue, record it and relabel it at once through `~/dotfiles/script/issue-label-gate.sh`, without asking again. Move `owner` (or retired `ready-for-human`) to `needs-triage` first, then `needs-triage` to `ready-for-agent` (the state table refuses the direct `owner` to `ready-for-agent` move for `pm`):

```bash
gh issue comment <n> --body "Owner decision <date> (grill Q<k>, <option>): <what was decided, who does what>."
bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <n> --add-label needs-triage --remove-label ready-for-human --reason "Owner decision recorded in grill"
bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/repo> --issue <n> --add-label ready-for-agent --reason "Owner decision recorded in grill"
```

Keep `owner` only when the owner still has to act with his own hands or accounts; name that action and its exact command on the issue. A decision to park or defer moves `needs-triage` to `blocked` (with a typed blocker line) or closes the issue with the reason, not `ready-for-agent`. Relabelled issues go into the normal dispatch queue. For a full backlog sweep use `grill-backlog`.
