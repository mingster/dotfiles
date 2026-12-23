---
name: muggle-audit
description: Muggle (麻瓜) audit that reduces overwhelm on a product surface for non-technical users, from two blind audits to an owner decision and tickets. Use with /muggle-audit, "麻瓜分析", "麻瓜檢查", "reduce overwhelm", or "simplify <area> for non-technical users".
---

# Muggle audit

Run by the coordinator, in order. A muggle (麻瓜) is a smart, busy person on their first day with the product who knows no SaaS jargon. Product facts come from the project's `docs/agents/team-facts.md` and the audit issue.

## Phase 1: Scope and persona

Open one audit issue that states:

- **Surface:** the screen or journey, with its start point and the moment the user has succeeded.
- **Persona:** a first-day merchant or a first-day customer, their trade, and what they came to do. Pick the one the surface serves; audit both only when both use it.
- **Platforms:** each client in scope (web, iOS, Android, chat app), and each one left out with the reason.

Take what the request and repo already answer. Done when both auditors could start from the issue alone.

## Phase 2: Two blind audits in parallel

Dispatch both at once through `~/dotfiles/script/worker-startup.sh`. Each runs on a Strong model, Claude Opus high or Antigravity `gemini-4-neon-high`, never a light model: queue when neither is free. Where team facts name a Sales bot host, hand the `sales-marketing` audit to `bot:sales-agent` there.

Blind means each auditor gets the Phase 1 scope and its own list below, and reports only to you. Say so in each brief, because both roles post to the issue by default. Post both reports on the issue once both are in. Both audits are read only: zero code edits, no fix PRs.

**`ux-uat`** walks the live screens on every platform in scope first, then reads the code:

1. Parity table: one row per step or control, one column per platform, each difference marked.
2. Friction and dead ends: every step that stalls, loops, or hides the next action, with a screenshot.
3. Real bugs: each place the UI and backend disagree, confirmed in code with file path and line. Mark an unconfirmed one as a suspicion.

**`sales-marketing`** walks the same flow strictly as the persona, from screens alone:

1. Day-0 cut: sort every step and field into must have on Day 0, or defer or fold. Target at most 3 to 4 Day-0 steps, and say what breaks if a deferred one is skipped.
2. Jargon and anxiety triggers: quote each one beside its rewrite in everyday words, in the product's own language.
3. The three simplifications with the highest leverage, ranked, each with the pain it removes.

Done when both reports cover every item for every platform in scope. Send an incomplete report back to its auditor.

## Phase 3: Synthesis and owner decision

1. Have every claimed bug and every deferred step checked against the code. Drop what the code disproves. A step the backend requires is deferrable only with the change that makes it optional.
2. Where the reports conflict, pick one side and give the reason, or make it a decision for the owner.
3. Run `~/dotfiles/script/owner-decisions.sh <owner/repo> <issue>` and apply any answer it prints. Exit 2 means the check failed: fix that before you ask.
4. Send the owner ONE concise brief in Traditional Chinese (Taiwan), in everyday words:
   - Parity gaps between platforms.
   - Real bugs, confirmed in code.
   - Proposed cut: Day-0 steps beside deferred steps.
   - Numbered decisions, each lettered: A is your recommendation and the default, with one line of why, and B is the alternative with its cost.
   - A one-shot reply that approves every A (for example 「全部照 A」).

Wait for the owner's explicit answer. Silence approves nothing. Record the answer on the issue as an `Owner decision` comment. Confirmed bugs that need no product decision can go to triage now.

## Phase 4: Spec and tickets

Only after the owner approves, dispatch `architect-pm` with the issue, both reports and the recorded decisions to write `docs/intent/<YYYY-MM-DD>-<slug>/{intent.md, spec.md, tickets.md}`:

- The commit carries an `Owner-approved: <name> <date>` trailer naming that approval.
- The spec covers the approved choices only, and lists the rejected and deferred ones as out of scope.
- Tickets follow a safe cross-client rollout order: backend changes that old clients tolerate first, then each client, then removal of the old path once no supported client uses it.

After that PR merges, run `/to-tickets` on `tickets.md`. Done when every approved decision maps to a filed ticket, linked from the audit issue.
